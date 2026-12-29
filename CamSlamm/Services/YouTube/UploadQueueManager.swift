import Foundation
import Observation

public enum UploadQueueError: Error, LocalizedError, Sendable {
    case itemNotFound(UUID)
    case alreadyUploading(UUID)
    case unresolvableVideoBookmark

    public var errorDescription: String? {
        switch self {
        case .itemNotFound:
            return "The selected recording could not be found in the Upload Queue."
        case .alreadyUploading:
            return "This recording is already uploading."
        case .unresolvableVideoBookmark:
            return "Could not locate the recorded video file on disk."
        }
    }
}

/// Manages CamSlamm's persistent manual-trigger YouTube Upload Queue (`upload_queue.json`).
/// Coordinates OAuth token refresh, resumable byte-offset recovery, HTTP 403 `quotaExceeded` pausing
/// until midnight Pacific Time, and optional `thumbnails.set` attachment.
@Observable
@MainActor
public final class UploadQueueManager {
    public private(set) var items: [UploadQueueItem] = []
    public private(set) var progressByItemID: [UUID: Double] = [:]
    public private(set) var activeUploadIDs: Set<UUID> = []

    @ObservationIgnored public let store: JSONStore
    @ObservationIgnored public let oauthManager: GoogleOAuthManager
    @ObservationIgnored public let uploader: YouTubeResumableUploader
    @ObservationIgnored private var activeTasks: [UUID: Task<Void, Never>] = [:]

    public init(
        store: JSONStore = JSONStore(),
        oauthManager: GoogleOAuthManager,
        uploader: YouTubeResumableUploader = YouTubeResumableUploader()
    ) {
        self.store = store
        self.oauthManager = oauthManager
        self.uploader = uploader
    }

    public var pendingCount: Int {
        items.filter { $0.status != .uploaded }.count
    }

    public func load() async throws {
        items = try await store.loadUploadQueue()
        for item in items where item.fileSizeBytes > 0 {
            progressByItemID[item.id] = min(1.0, Double(item.bytesUploaded) / Double(item.fileSizeBytes))
        }
    }

    public func persist() async throws {
        try await store.saveUploadQueue(items)
    }

    public func enqueue(_ item: UploadQueueItem) async throws {
        items.insert(item, at: 0)
        progressByItemID[item.id] = item.fileSizeBytes > 0
            ? min(1.0, Double(item.bytesUploaded) / Double(item.fileSizeBytes))
            : 0
        try await persist()
    }

    public func updateItem(_ updated: UploadQueueItem) async throws {
        guard let idx = items.firstIndex(where: { $0.id == updated.id }) else {
            throw UploadQueueError.itemNotFound(updated.id)
        }
        items[idx] = updated
        try await persist()
    }

    /// Removes an item from the queue without deleting the recorded video file on disk.
    public func removeItem(id: UUID) async throws {
        cancelUpload(id: id)
        items.removeAll { $0.id == id }
        progressByItemID.removeValue(forKey: id)
        try await persist()
    }

    public func cancelUpload(id: UUID) {
        activeTasks[id]?.cancel()
        activeTasks.removeValue(forKey: id)
        activeUploadIDs.remove(id)
    }

    /// Manually triggers upload (or resume) for a single queue item.
    @discardableResult
    public func uploadItem(id: UUID) async throws -> UploadQueueItem {
        guard let initialIndex = items.firstIndex(where: { $0.id == id }) else {
            throw UploadQueueError.itemNotFound(id)
        }
        guard !activeUploadIDs.contains(id) else {
            throw UploadQueueError.alreadyUploading(id)
        }

        activeUploadIDs.insert(id)
        defer { activeUploadIDs.remove(id) }

        var item = items[initialIndex]
        item.status = .uploading
        item.lastError = nil
        item.nextRetryAfter = nil
        try await saveMutatedItem(item)

        let resolved = try Self.resolveVideoURL(from: item.videoFileBookmark)
        defer {
            if resolved.didStartAccessing {
                resolved.url.stopAccessingSecurityScopedResource()
            }
        }
        if let refreshed = resolved.refreshedBookmark {
            item.videoFileBookmark = refreshed
            try await saveMutatedItem(item)
        }

        let actualSize = (try? FileManager.default.attributesOfItem(atPath: resolved.url.path)[.size] as? Int64)
            ?? item.fileSizeBytes
        if actualSize > 0 && actualSize != item.fileSizeBytes {
            item.fileSizeBytes = actualSize
            try await saveMutatedItem(item)
        }

        let mimeType = YouTubeResumableUploader.mimeType(for: resolved.url)

        do {
            var accessToken = try await oauthManager.validAccessToken(forProfileID: item.profileID)

            // 1. Upload video (if not already uploaded — e.g. retry after thumbnail-only quota failure)
            if item.uploadedVideoID == nil {
                let videoID = try await performResumableVideoUpload(
                    item: &item,
                    fileURL: resolved.url,
                    mimeType: mimeType,
                    accessToken: &accessToken
                )
                item.uploadedVideoID = videoID
                item.bytesUploaded = item.fileSizeBytes
                item.resumableSessionURI = nil
                progressByItemID[item.id] = 1.0
                try await saveMutatedItem(item)
            }

            // 2. Attach generated thumbnail if present and not yet attached
            if let videoID = item.uploadedVideoID,
               let thumbFilename = item.localThumbnailFilename,
               !item.thumbnailAttached {
                let thumbDir = try await store.thumbnailsDirectory()
                let thumbURL = thumbDir.appendingPathComponent(thumbFilename, isDirectory: false)
                if FileManager.default.fileExists(atPath: thumbURL.path) {
                    let jpegData = try Data(contentsOf: thumbURL)
                    try await uploader.uploadThumbnail(
                        videoID: videoID,
                        jpegData: jpegData,
                        accessToken: accessToken
                    )
                    item.thumbnailAttached = true
                    try await saveMutatedItem(item)
                }
            }

            item.status = .uploaded
            item.lastError = nil
            item.nextRetryAfter = nil
            try await saveMutatedItem(item)
            return item

        } catch let uploadError as YouTubeUploadError {
            switch uploadError {
            case .quotaExceeded(let nextReset, let message):
                item.status = .waitingForQuota
                item.lastError = "YouTube API quota exceeded: \(message)"
                item.nextRetryAfter = nextReset
            case .uploadLimitExceeded(let message):
                item.status = .failed
                item.lastError = "YouTube channel daily upload limit reached: \(message)"
                item.nextRetryAfter = nil
            default:
                item.status = .failed
                item.lastError = String(describing: uploadError)
            }
            try await saveMutatedItem(item)
            throw uploadError

        } catch {
            item.status = .failed
            item.lastError = error.localizedDescription
            try await saveMutatedItem(item)
            throw error
        }
    }

    /// Returns all `.waitingForQuota` items whose `nextRetryAfter` (midnight PT) has passed.
    public func itemsReadyAfterQuotaReset(at now: Date = Date()) -> [UploadQueueItem] {
        items.filter { item in
            guard item.status == .waitingForQuota else { return false }
            guard let retryAfter = item.nextRetryAfter else { return true }
            return now >= retryAfter
        }
    }

    /// Moves due `.waitingForQuota` items back to `.queued` and uploads them sequentially.
    public func retryDueQuotaItems(at now: Date = Date()) async {
        let due = itemsReadyAfterQuotaReset(at: now)
        for candidate in due {
            var queued = candidate
            queued.status = .queued
            try? await saveMutatedItem(queued)
            _ = try? await uploadItem(id: candidate.id)
        }
    }

    // MARK: - Module 4: Optional On-Device Transcription, Metadata Drafting & AI Thumbnails

    /// Runs on-device Apple Speech transcription on the item's recorded video and optionally drafts
    /// Title, Description, Tags, and Thumbnail Concept via the user's BYOK AI provider.
    @discardableResult
    public func transcribeAndDraftMetadata(
        itemID: UUID,
        profile: Profile,
        providerOverride: AIImageProvider? = nil,
        transcriptionService: any TranscriptionService = AppleSpeechTranscriptionService(),
        metadataDrafter: BYOKMetadataDrafter? = nil,
        locale: Locale = .current
    ) async throws -> UploadQueueItem {
        guard let idx = items.firstIndex(where: { $0.id == itemID }) else {
            throw UploadQueueError.itemNotFound(itemID)
        }

        var item = items[idx]
        let previousStatus = item.status
        item.status = .transcribing
        item.lastError = nil
        try await saveMutatedItem(item)

        let resolved = try Self.resolveVideoURL(from: item.videoFileBookmark)
        defer {
            if resolved.didStartAccessing {
                resolved.url.stopAccessingSecurityScopedResource()
            }
        }
        if let refreshed = resolved.refreshedBookmark {
            item.videoFileBookmark = refreshed
            try await saveMutatedItem(item)
        }

        do {
            let transcript = try await transcriptionService.transcribe(mediaURL: resolved.url, locale: locale)
            item.transcript = transcript

            if let metadataDrafter {
                let preferred = providerOverride
                    ?? profile.preferredAIProvider
                    ?? profile.youtubeChannel?.thumbnailTemplate?.provider
                let provider = metadataDrafter.resolveProvider(preferred: preferred)
                let drafted = try await metadataDrafter.draftMetadata(
                    fromTranscript: transcript,
                    provider: provider,
                    channelConfig: profile.youtubeChannel
                )
                item.title = drafted.title
                item.description = drafted.description
                item.tags = drafted.tags
                item.thumbnailPromptConcept = drafted.thumbnailConcept
            }

            item.status = (previousStatus == .uploaded) ? .uploaded : .draft
            item.lastError = nil
            try await saveMutatedItem(item)
            return item
        } catch {
            item.status = previousStatus == .transcribing ? .draft : previousStatus
            item.lastError = error.localizedDescription
            try await saveMutatedItem(item)
            throw error
        }
    }

    /// Generates a `1280x720` JPEG (`< 2 MB`) AI thumbnail using the summary of transcription + drafted metadata
    /// (when available) and the profile's `ThumbnailTemplate`, saving it under `Application Support/CamSlamm/thumbnails/`.
    @discardableResult
    public func generateThumbnail(
        itemID: UUID,
        profile: Profile,
        providerOverride: AIImageProvider? = nil,
        thumbnailGenerator: AIThumbnailGenerator = AIThumbnailGenerator()
    ) async throws -> UploadQueueItem {
        guard let idx = items.firstIndex(where: { $0.id == itemID }) else {
            throw UploadQueueError.itemNotFound(itemID)
        }

        var item = items[idx]
        let previousStatus = item.status
        item.status = .generatingThumbnail
        item.lastError = nil
        try await saveMutatedItem(item)

        var template = profile.youtubeChannel?.thumbnailTemplate ?? ThumbnailTemplate()
        let preferred = providerOverride
            ?? profile.preferredAIProvider
            ?? profile.youtubeChannel?.thumbnailTemplate?.provider
        template.provider = thumbnailGenerator.resolveProvider(preferred: preferred)

        let resolvedVideoSlug: String? = {
            if let resolved = try? Self.resolveVideoURL(from: item.videoFileBookmark) {
                defer {
                    if resolved.didStartAccessing {
                        resolved.url.stopAccessingSecurityScopedResource()
                    }
                }
                return resolved.url.deletingPathExtension().lastPathComponent
            }
            return item.sourceFilename
        }()
        let topic = Self.buildThumbnailTopicContext(for: item, fallbackSlug: resolvedVideoSlug)

        do {
            var referenceData: Data?
            if let refBookmark = template.referenceImageBookmark {
                if let resolved = try? Self.resolveVideoURL(from: refBookmark) {
                    defer {
                        if resolved.didStartAccessing {
                            resolved.url.stopAccessingSecurityScopedResource()
                        }
                    }
                    referenceData = try? Data(contentsOf: resolved.url)
                }
            }

            let thumbDir = try await store.thumbnailsDirectory()
            var cameraFrameData: Data?
            if template.captureFrameFromCamera, let camFilename = item.cameraFrameFilename {
                let camURL = thumbDir.appendingPathComponent(camFilename, isDirectory: false)
                cameraFrameData = try? Data(contentsOf: camURL)
            }

            var numberedPayloads: [NumberedPromptImagePayload] = []
            if let refs = item.thumbnailPromptImages {
                for (offset, ref) in refs.prefix(ThumbnailPromptImageRef.maxAllowedCount).enumerated() {
                    if let bytes = ref.loadImageData() {
                        numberedPayloads.append(NumberedPromptImagePayload(number: offset + 1, data: bytes))
                    }
                }
            }

            let jpegData = try await thumbnailGenerator.generateThumbnailJPEG(
                topic: topic,
                template: template,
                customPromptDescription: item.thumbnailPromptDescription,
                numberedPromptImages: numberedPayloads,
                referenceImageData: referenceData,
                cameraFrameJPEGData: cameraFrameData
            )

            let filename = "thumb_\(item.id.uuidString).jpg"
            let destURL = thumbDir.appendingPathComponent(filename, isDirectory: false)
            try jpegData.write(to: destURL, options: .atomic)

            item.localThumbnailFilename = filename
            item.thumbnailAttached = false
            item.status = (previousStatus == .uploaded) ? .uploaded : .draft
            item.lastError = nil
            try await saveMutatedItem(item)
            return item
        } catch {
            item.status = previousStatus == .generatingThumbnail ? .draft : previousStatus
            item.lastError = error.localizedDescription
            try await saveMutatedItem(item)
            throw error
        }
    }

    /// Processes a user-chosen image or extracted movie frame into a `1280×720` YouTube JPEG (`< 2 MB`)
    /// and attaches it as the queue item's local thumbnail.
    @discardableResult
    public func setThumbnailImageData(_ rawImageData: Data, forItemID itemID: UUID) async throws -> UploadQueueItem {
        guard let idx = items.firstIndex(where: { $0.id == itemID }) else {
            throw UploadQueueError.itemNotFound(itemID)
        }
        let jpegData = try ThumbnailImageProcessor.processToYouTubeJPEG(rawImageData: rawImageData)
        let thumbDir = try await store.thumbnailsDirectory()
        let filename = "thumb_\(itemID.uuidString).jpg"
        let destURL = thumbDir.appendingPathComponent(filename, isDirectory: false)
        try jpegData.write(to: destURL, options: .atomic)

        var item = items[idx]
        item.localThumbnailFilename = filename
        item.thumbnailAttached = false
        try await saveMutatedItem(item)
        return item
    }

    /// Builds a rich topic summary from available drafted metadata and transcription for AI thumbnail generation.
    public static func buildThumbnailTopicContext(
        for item: UploadQueueItem,
        fallbackSlug: String? = nil
    ) -> String {
        var sections: [String] = []
        let cleanTitle = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanTitle.isEmpty {
            sections.append("Title: \(cleanTitle)")
        }
        if let concept = item.thumbnailPromptConcept?.trimmingCharacters(in: .whitespacesAndNewlines),
           !concept.isEmpty {
            sections.append("Concept: \(concept)")
        }
        let cleanDesc = item.description.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanDesc.isEmpty {
            sections.append("Summary: \(String(cleanDesc.prefix(400)))")
        }
        if !item.tags.isEmpty {
            sections.append("Tags: \(item.tags.prefix(8).joined(separator: ", "))")
        }
        if let transcript = item.transcript?.trimmingCharacters(in: .whitespacesAndNewlines),
           !transcript.isEmpty {
            let excerpt = BYOKMetadataDrafter.condenseTranscript(transcript, maxCharacters: 600)
            sections.append("Transcript summary: \(excerpt)")
        }
        if sections.isEmpty {
            let slug = fallbackSlug?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let slug, !slug.isEmpty {
                return slug
            }
            return item.sidebarDisplayTitle
        }
        return sections.joined(separator: " | ")
    }

    /// Resolves the title sent to YouTube on upload: uses the user's title if non-empty,
    /// otherwise falls back to the recorded video's filename slug.
    public static func effectiveUploadTitle(
        userTitle: String,
        videoURL: URL?,
        fallbackSlug: String? = nil
    ) -> String {
        let trimmed = userTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return trimmed
        }
        if let urlSlug = videoURL?.deletingPathExtension().lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !urlSlug.isEmpty {
            return urlSlug
        }
        if let fallback = fallbackSlug?.trimmingCharacters(in: .whitespacesAndNewlines),
           !fallback.isEmpty {
            return fallback
        }
        return "Untitled Video"
    }

    // MARK: - Private

    private func performResumableVideoUpload(
        item: inout UploadQueueItem,
        fileURL: URL,
        mimeType: String,
        accessToken: inout String
    ) async throws -> String {
        let uploadTitle = Self.effectiveUploadTitle(
            userTitle: item.title,
            videoURL: fileURL,
            fallbackSlug: item.sourceFilename
        )
        let metadata = YouTubeUploadMetadata(
            title: uploadTitle,
            description: item.description,
            tags: item.tags,
            privacyStatus: item.privacyStatus,
            categoryID: item.categoryID
        )

        var sessionURI: String
        var startOffset: Int64 = 0

        if let existingURI = item.resumableSessionURI {
            let probe = try await uploader.queryResumeOffset(
                sessionURI: existingURI,
                totalBytes: item.fileSizeBytes,
                accessToken: accessToken
            )
            switch probe {
            case .alreadyCompleted(let videoID):
                return videoID
            case .resumeFrom(let byteOffset):
                sessionURI = existingURI
                startOffset = byteOffset
                item.bytesUploaded = byteOffset
                progressByItemID[item.id] = item.fileSizeBytes > 0
                    ? Double(byteOffset) / Double(item.fileSizeBytes)
                    : 0
                try await saveMutatedItem(item)
            case .sessionExpired:
                item.resumableSessionURI = nil
                item.bytesUploaded = 0
                sessionURI = try await initiateWithTokenRetry(
                    profileID: item.profileID,
                    metadata: metadata,
                    fileSizeBytes: item.fileSizeBytes,
                    mimeType: mimeType,
                    accessToken: &accessToken
                )
                item.resumableSessionURI = sessionURI
                try await saveMutatedItem(item)
            }
        } else {
            sessionURI = try await initiateWithTokenRetry(
                profileID: item.profileID,
                metadata: metadata,
                fileSizeBytes: item.fileSizeBytes,
                mimeType: mimeType,
                accessToken: &accessToken
            )
            item.resumableSessionURI = sessionURI
            try await saveMutatedItem(item)
        }

        let itemID = item.id
        return try await uploader.uploadFile(
            sessionURI: sessionURI,
            fileURL: fileURL,
            totalBytes: item.fileSizeBytes,
            startOffset: startOffset,
            mimeType: mimeType,
            accessToken: accessToken,
            onChunkProgress: { [weak self] uploaded, total in
                await MainActor.run {
                    guard let self else { return }
                    if let idx = self.items.firstIndex(where: { $0.id == itemID }) {
                        self.items[idx].bytesUploaded = uploaded
                        self.progressByItemID[itemID] = total > 0 ? Double(uploaded) / Double(total) : 0
                        let snapshot = self.items
                        Task { try? await self.store.saveUploadQueue(snapshot) }
                    }
                }
            }
        )
    }

    private func initiateWithTokenRetry(
        profileID: UUID,
        metadata: YouTubeUploadMetadata,
        fileSizeBytes: Int64,
        mimeType: String,
        accessToken: inout String
    ) async throws -> String {
        do {
            return try await uploader.initiateResumableSession(
                accessToken: accessToken,
                metadata: metadata,
                fileSizeBytes: fileSizeBytes,
                mimeType: mimeType
            )
        } catch YouTubeUploadError.unauthorized {
            accessToken = try await oauthManager.validAccessToken(forProfileID: profileID, forceRefresh: true)
            return try await uploader.initiateResumableSession(
                accessToken: accessToken,
                metadata: metadata,
                fileSizeBytes: fileSizeBytes,
                mimeType: mimeType
            )
        }
    }

    private func saveMutatedItem(_ updated: UploadQueueItem) async throws {
        if let idx = items.firstIndex(where: { $0.id == updated.id }) {
            items[idx] = updated
        }
        try await persist()
    }

    private static func resolveVideoURL(
        from bookmark: Data
    ) throws -> (url: URL, didStartAccessing: Bool, refreshedBookmark: Data?) {
        var isStale = false
        if let url = try? URL(
            resolvingBookmarkData: bookmark,
            options: .withSecurityScope,
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) {
            let started = url.startAccessingSecurityScopedResource()
            let refreshed = isStale ? try? BookmarkHelper.createBookmark(for: url) : nil
            return (url, started, refreshed)
        }

        if let url = try? URL(
            resolvingBookmarkData: bookmark,
            options: [],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) {
            return (url, false, nil)
        }

        if let pathString = String(data: bookmark, encoding: .utf8),
           let url = URL(string: pathString),
           url.isFileURL {
            return (url, false, nil)
        }

        throw UploadQueueError.unresolvableVideoBookmark
    }
}
