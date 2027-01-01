import AVFoundation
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

    /// Removes an item from the queue AND deletes (moves to Trash or removes) its video file on disk.
    public func removeItemAndDeleteVideoFile(
        id: UUID,
        outputFolderBookmark: Data? = nil,
        useTrash: Bool = true
    ) async throws {
        guard let existing = items.first(where: { $0.id == id }) else {
            throw UploadQueueError.itemNotFound(id)
        }
        cancelUpload(id: id)

        let resolvedFolder = outputFolderBookmark.flatMap { try? Self.resolveVideoURL(from: $0) }
        defer {
            if resolvedFolder?.didStartAccessing == true {
                resolvedFolder?.url.stopAccessingSecurityScopedResource()
            }
        }

        if let resolvedVideo = try? Self.resolveVideoURL(from: existing.videoFileBookmark) {
            defer {
                if resolvedVideo.didStartAccessing {
                    resolvedVideo.url.stopAccessingSecurityScopedResource()
                }
            }
            if FileManager.default.fileExists(atPath: resolvedVideo.url.path) {
                if useTrash {
                    do {
                        try FileManager.default.trashItem(at: resolvedVideo.url, resultingItemURL: nil)
                    } catch {
                        try FileManager.default.removeItem(at: resolvedVideo.url)
                    }
                } else {
                    try FileManager.default.removeItem(at: resolvedVideo.url)
                }
            }
        }

        items.removeAll { $0.id == id }
        progressByItemID.removeValue(forKey: id)
        try await persist()
    }

    /// Imports an existing video file from disk into the Upload Queue using the profile's defaults.
    @discardableResult
    public func importVideoFile(url: URL, profile: Profile) async throws -> UploadQueueItem {
        let started = url.startAccessingSecurityScopedResource()
        defer {
            if started {
                url.stopAccessingSecurityScopedResource()
            }
        }

        let bookmark = (try? BookmarkHelper.createBookmark(for: url)) ?? Data(url.absoluteString.utf8)
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let fileSize = (attrs?[.size] as? Int64) ?? 0
        let createdDate = (attrs?[.creationDate] as? Date) ?? Date()

        let asset = AVURLAsset(url: url)
        let cmDuration = try? await asset.load(.duration)
        let durationSeconds: TimeInterval
        if let seconds = cmDuration?.seconds, seconds.isFinite, seconds > 0 {
            durationSeconds = seconds
        } else {
            durationSeconds = 0
        }

        let defaultThumbnailPreset: ThumbnailPromptPreset?
        if let defaultThumbID = profile.defaultThumbnailPresetID {
            if let local = profile.thumbnailPromptPresets.first(where: { $0.id == defaultThumbID }) {
                defaultThumbnailPreset = local
            } else {
                let legacy = (try? await store.loadThumbnailPresets()) ?? []
                defaultThumbnailPreset = legacy.first(where: { $0.id == defaultThumbID })
            }
        } else {
            defaultThumbnailPreset = nil
        }

        let item = UploadQueueItem(
            profileID: profile.id,
            createdAt: createdDate,
            videoFileBookmark: bookmark,
            sourceFilename: url.lastPathComponent,
            durationSeconds: durationSeconds,
            fileSizeBytes: fileSize,
            title: profile.effectiveDefaultVideoTitle,
            description: profile.effectiveDefaultVideoDescription,
            tags: profile.effectiveDefaultVideoTags,
            privacyStatus: profile.effectiveDefaultPrivacyStatus,
            categoryID: profile.effectiveDefaultCategoryID,
            thumbnailPromptDescription: defaultThumbnailPreset?.promptDescription,
            thumbnailPromptImages: defaultThumbnailPreset.flatMap { $0.images.isEmpty ? nil : $0.images },
            selectedVideoTitlePresetID: profile.defaultVideoTitlePresetID,
            selectedThumbnailPresetID: defaultThumbnailPreset?.id,
            selectedVideoDescriptionPresetID: profile.defaultVideoDescriptionPresetID,
            selectedVideoTagsPresetID: profile.defaultVideoTagsPresetID,
            status: .draft
        )
        try await enqueue(item)
        return item
    }

    /// Starts a tracked, cancellable upload task for a queue item.
    public func startUpload(
        id: UUID,
        onComplete: (@MainActor (Result<UploadQueueItem, Error>) -> Void)? = nil
    ) {
        guard !activeUploadIDs.contains(id) else { return }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.activeTasks.removeValue(forKey: id) }
            do {
                let uploaded = try await self.uploadItem(id: id)
                onComplete?(.success(uploaded))
            } catch is CancellationError {
                // Clean user cancellation; status already reset to .draft
            } catch let urlError as URLError where urlError.code == .cancelled {
                // Clean URLSession cancellation
            } catch {
                onComplete?(.failure(error))
            }
        }
        activeTasks[id] = task
    }

    public func cancelUpload(id: UUID) {
        activeTasks[id]?.cancel()
        activeTasks.removeValue(forKey: id)
        activeUploadIDs.remove(id)
        if let idx = items.firstIndex(where: { $0.id == id }),
           items[idx].status == .uploading || items[idx].status == .queued {
            items[idx].status = .draft
            items[idx].lastError = nil
            progressByItemID[id] = 0
            let snapshot = items
            Task {
                try? await store.saveUploadQueue(snapshot)
            }
        }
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
            try Task.checkCancellation()
            var accessToken = try await oauthManager.validAccessToken(forProfileID: item.profileID)
            try Task.checkCancellation()

            // 1. Upload video (if not already uploaded — e.g. retry after thumbnail-only quota failure)
            if item.uploadedVideoID == nil {
                let videoID = try await performResumableVideoUpload(
                    item: &item,
                    fileURL: resolved.url,
                    mimeType: mimeType,
                    accessToken: &accessToken
                )
                try Task.checkCancellation()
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
                try Task.checkCancellation()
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

        } catch is CancellationError {
            item.status = .draft
            item.lastError = nil
            progressByItemID[item.id] = 0
            try? await saveMutatedItem(item)
            throw CancellationError()

        } catch let urlError as URLError where urlError.code == .cancelled {
            item.status = .draft
            item.lastError = nil
            progressByItemID[item.id] = 0
            try? await saveMutatedItem(item)
            throw CancellationError()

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
        customMetadataPromptTemplate: String? = nil,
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
                    channelConfig: profile.youtubeChannel,
                    customPromptTemplate: customMetadataPromptTemplate
                )
                item.title = drafted.title
                item.description = drafted.description
                item.tags = drafted.tags
                item.thumbnailPromptConcept = drafted.thumbnailConcept
                item.aiDraftTitle = drafted.title
                item.aiDraftDescription = drafted.description
                item.aiDraftSynopsis = drafted.thumbnailConcept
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

    /// Generates 1...5 `1280x720` JPEG (`< 2 MB`) AI thumbnail variations using the summary of transcription +
    /// drafted metadata (when available) and the profile's `ThumbnailTemplate`, saving them under
    /// `Application Support/CamSlamm/thumbnails/`.
    @discardableResult
    public func generateThumbnail(
        itemID: UUID,
        profile: Profile,
        variationCount: Int = 1,
        providerOverride: AIImageProvider? = nil,
        thumbnailGenerator: AIThumbnailGenerator = AIThumbnailGenerator(),
        promptDescriptionOverride: String? = nil,
        promptImagesOverride: [ThumbnailPromptImageRef]? = nil,
        useAutoTranscriptPrompt: Bool = false,
        customAutoPromptScript: String? = nil
    ) async throws -> UploadQueueItem {
        guard let idx = items.firstIndex(where: { $0.id == itemID }) else {
            throw UploadQueueError.itemNotFound(itemID)
        }

        let clampedVariations = min(max(1, variationCount), 5)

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

            let effectivePromptImages = promptImagesOverride ?? item.thumbnailPromptImages
            var numberedPayloads: [NumberedPromptImagePayload] = []
            if let refs = effectivePromptImages {
                for (offset, ref) in refs.prefix(ThumbnailPromptImageRef.maxAllowedCount).enumerated() {
                    if let bytes = ref.loadImageData() {
                        numberedPayloads.append(NumberedPromptImagePayload(number: offset + 1, data: bytes))
                    }
                }
            }

            var generatedFilenames: [String] = []
            var firstDestURL: URL?
            for variationIdx in 1...clampedVariations {
                let variationTopic: String
                if clampedVariations > 1 {
                    variationTopic = "\(topic) (Creative variation \(variationIdx) of \(clampedVariations) — use a distinct layout/composition)"
                } else {
                    variationTopic = topic
                }
                let jpegData = try await thumbnailGenerator.generateThumbnailJPEG(
                    topic: variationTopic,
                    template: template,
                    customPromptDescription: promptDescriptionOverride ?? item.thumbnailPromptDescription,
                    numberedPromptImages: numberedPayloads,
                    referenceImageData: referenceData,
                    cameraFrameJPEGData: cameraFrameData,
                    transcriptText: item.transcript,
                    useAutoTranscriptPrompt: useAutoTranscriptPrompt,
                    customAutoPromptScript: customAutoPromptScript
                )

                let filename = "thumb_\(item.id.uuidString)_var_\(variationIdx)_\(UUID().uuidString.prefix(8)).jpg"
                let destURL = thumbDir.appendingPathComponent(filename, isDirectory: false)
                try jpegData.write(to: destURL, options: .atomic)
                generatedFilenames.append(filename)
                if firstDestURL == nil {
                    firstDestURL = destURL
                }
            }

            if let first = generatedFilenames.first {
                item.localThumbnailFilename = first
                item.localThumbnailFilePath = firstDestURL?.path
            }
            item.generatedThumbnailFilenames = generatedFilenames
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

    /// Selects a generated AI thumbnail variation as the item's active thumbnail and saves a `1280×720` JPEG copy
    /// into the same folder as the recording, named `<Video Title or slug>_thumb.jpg`.
    @discardableResult
    public func selectAndDownloadGeneratedThumbnail(
        variationFilename: String,
        forItemID itemID: UUID,
        userTitleOverride: String? = nil,
        outputFolderBookmark: Data? = nil
    ) async throws -> (item: UploadQueueItem, savedURL: URL) {
        guard let idx = items.firstIndex(where: { $0.id == itemID }) else {
            throw UploadQueueError.itemNotFound(itemID)
        }
        let thumbDir = try await store.thumbnailsDirectory()
        let sourceURL = thumbDir.appendingPathComponent(variationFilename, isDirectory: false)
        let rawData = try Data(contentsOf: sourceURL)
        // Enforce <= 1280x720 YouTube JPEG
        let jpegData = try ThumbnailImageProcessor.processToYouTubeJPEG(rawImageData: rawData)

        var item = items[idx]
        if let overrideTitle = userTitleOverride {
            item.title = overrideTitle
        }

        // Resolve video URL (for naming slug & parent directory)
        let resolvedVideo = try? Self.resolveVideoURL(from: item.videoFileBookmark)
        defer {
            if resolvedVideo?.didStartAccessing == true {
                resolvedVideo?.url.stopAccessingSecurityScopedResource()
            }
        }
        let outputFilename = Self.sanitizedThumbnailFilename(
            userTitle: item.title,
            videoURL: resolvedVideo?.url,
            fallbackSlug: item.sourceFilename
        )

        // Write into the recording's folder. Prefer security-scoped outputFolderBookmark if it matches
        // the recording folder (for App Sandbox write permission), then video's parent folder, then thumbnails dir.
        var savedURL: URL?
        if let folderBookmark = outputFolderBookmark,
           let resolvedFolder = try? Self.resolveVideoURL(from: folderBookmark) {
            defer {
                if resolvedFolder.didStartAccessing {
                    resolvedFolder.url.stopAccessingSecurityScopedResource()
                }
            }
            let targetDir = resolvedFolder.url
            let candidate = targetDir.appendingPathComponent(outputFilename, isDirectory: false)
            if (try? jpegData.write(to: candidate, options: .atomic)) != nil {
                savedURL = candidate
            }
        }

        if savedURL == nil, let videoParent = resolvedVideo?.url.deletingLastPathComponent() {
            let candidate = videoParent.appendingPathComponent(outputFilename, isDirectory: false)
            if (try? jpegData.write(to: candidate, options: .atomic)) != nil {
                savedURL = candidate
            }
        }

        let finalURL: URL
        if let savedURL {
            finalURL = savedURL
        } else {
            let fallback = thumbDir.appendingPathComponent(outputFilename, isDirectory: false)
            try jpegData.write(to: fallback, options: .atomic)
            finalURL = fallback
        }

        item.localThumbnailFilename = variationFilename
        item.localThumbnailFilePath = finalURL.path
        item.thumbnailAttached = false
        try await saveMutatedItem(item)
        return (item, finalURL)
    }

    /// Processes a user-chosen image or extracted movie frame into a `1280×720` YouTube JPEG (`< 2 MB`)
    /// and attaches it as the queue item's local thumbnail.
    @discardableResult
    public func setThumbnailImageData(
        _ rawImageData: Data,
        sourceFilePath: String? = nil,
        forItemID itemID: UUID
    ) async throws -> UploadQueueItem {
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
        item.localThumbnailFilePath = sourceFilePath ?? destURL.path
        item.thumbnailAttached = false
        try await saveMutatedItem(item)
        return item
    }

    /// Removes the assigned thumbnail from a queue item without deleting the user's original image file on disk.
    @discardableResult
    public func removeThumbnail(forItemID itemID: UUID) async throws -> UploadQueueItem {
        guard let idx = items.firstIndex(where: { $0.id == itemID }) else {
            throw UploadQueueError.itemNotFound(itemID)
        }
        var item = items[idx]
        item.localThumbnailFilename = nil
        item.localThumbnailFilePath = nil
        item.thumbnailAttached = false
        try await saveMutatedItem(item)
        return item
    }

    /// Deletes a generated AI thumbnail variation file from disk and removes it from the queue item.
    /// If that variation was the active main thumbnail, clears the active thumbnail assignment too.
    @discardableResult
    public func deleteGeneratedThumbnailVariation(
        filename: String,
        forItemID itemID: UUID
    ) async throws -> UploadQueueItem {
        guard let idx = items.firstIndex(where: { $0.id == itemID }) else {
            throw UploadQueueError.itemNotFound(itemID)
        }
        let thumbDir = try await store.thumbnailsDirectory()
        let fileURL = thumbDir.appendingPathComponent(filename, isDirectory: false)
        if FileManager.default.fileExists(atPath: fileURL.path) {
            try FileManager.default.removeItem(at: fileURL)
        }

        var item = items[idx]
        if var existing = item.generatedThumbnailFilenames {
            existing.removeAll { $0 == filename }
            item.generatedThumbnailFilenames = existing.isEmpty ? nil : existing
        }
        if item.localThumbnailFilename == filename {
            item.localThumbnailFilename = nil
            item.localThumbnailFilePath = nil
            item.thumbnailAttached = false
        }
        try await saveMutatedItem(item)
        return item
    }

    /// Proportionally reduces an oversized prompt image to fit inside `1280×1280` and saves it in the same folder
    /// as the queue item's video file with `"_reduced"` postfixed to the base filename (`<name>_reduced.<ext>`).
    public func saveReducedPromptImage(
        sourceURL: URL,
        sourceBookmark: Data? = nil,
        forItem item: UploadQueueItem,
        outputFolderBookmark: Data? = nil
    ) async throws -> (ref: ThumbnailPromptImageRef, savedURL: URL) {
        try Task.checkCancellation()

        let rawData: Data = try {
            if let sourceBookmark,
               let resolved = try? Self.resolveVideoURL(from: sourceBookmark) {
                defer {
                    if resolved.didStartAccessing {
                        resolved.url.stopAccessingSecurityScopedResource()
                    }
                }
                if let bytes = try? Data(contentsOf: resolved.url), !bytes.isEmpty {
                    return bytes
                }
            }
            let started = sourceURL.startAccessingSecurityScopedResource()
            defer {
                if started { sourceURL.stopAccessingSecurityScopedResource() }
            }
            return try Data(contentsOf: sourceURL)
        }()

        try Task.checkCancellation()
        let preferredExt = sourceURL.pathExtension
        let reduced = try await Task.detached(priority: .userInitiated) {
            try ThumbnailImageProcessor.reduceImageToMaxDimensions(
                rawData: rawData,
                preferredExtension: preferredExt
            )
        }.value
        try Task.checkCancellation()

        let outputFilename = ThumbnailImageProcessor.reducedOutputFilename(
            originalURL: sourceURL,
            outputExtension: reduced.fileExtension
        )

        let resolvedFolder = outputFolderBookmark.flatMap { try? Self.resolveVideoURL(from: $0) }
        defer {
            if resolvedFolder?.didStartAccessing == true {
                resolvedFolder?.url.stopAccessingSecurityScopedResource()
            }
        }
        let resolvedVideo = try? Self.resolveVideoURL(from: item.videoFileBookmark)
        defer {
            if resolvedVideo?.didStartAccessing == true {
                resolvedVideo?.url.stopAccessingSecurityScopedResource()
            }
        }

        var writtenURL: URL?
        if let videoParent = resolvedVideo?.url.deletingLastPathComponent() {
            let candidate = videoParent.appendingPathComponent(outputFilename, isDirectory: false)
            if (try? reduced.data.write(to: candidate, options: .atomic)) != nil {
                writtenURL = candidate
            }
        }
        if writtenURL == nil, let folderURL = resolvedFolder?.url {
            let candidate = folderURL.appendingPathComponent(outputFilename, isDirectory: false)
            if (try? reduced.data.write(to: candidate, options: .atomic)) != nil {
                writtenURL = candidate
            }
        }

        let finalURL: URL
        if let writtenURL {
            finalURL = writtenURL
        } else {
            let thumbDir = try await store.thumbnailsDirectory()
            let fallback = thumbDir.appendingPathComponent(outputFilename, isDirectory: false)
            try reduced.data.write(to: fallback, options: .atomic)
            finalURL = fallback
        }

        let savedBookmark = try? BookmarkHelper.createBookmark(for: finalURL)
        let ref = ThumbnailPromptImageRef(filePath: finalURL.path, bookmark: savedBookmark)
        return (ref, finalURL)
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
            let stripped = (fallback as NSString).deletingPathExtension
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return stripped.isEmpty ? fallback : stripped
        }
        return "Untitled Video"
    }

    /// Produces a filesystem-safe `<Title or slug>_thumb.jpg` filename for saving a chosen AI thumbnail.
    public static func sanitizedThumbnailFilename(
        userTitle: String,
        videoURL: URL?,
        fallbackSlug: String? = nil
    ) -> String {
        let rawBase = effectiveUploadTitle(
            userTitle: userTitle,
            videoURL: videoURL,
            fallbackSlug: fallbackSlug
        )
        let forbidden = CharacterSet(charactersIn: "/:\\\n\r\t\0\"?*<>|")
        let parts = rawBase.components(separatedBy: forbidden)
        let cleaned = parts.joined(separator: "_")
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        let base = cleaned.isEmpty ? "thumbnail" : cleaned
        return "\(base)_thumb.jpg"
    }

    /// Resolves the recorded video's filesystem path for Queue hover tooltips without holding a security scope.
    public static func resolvedVideoPath(for item: UploadQueueItem) -> String? {
        guard let resolved = try? Self.resolveVideoURL(from: item.videoFileBookmark) else {
            return nil
        }
        if resolved.didStartAccessing {
            resolved.url.stopAccessingSecurityScopedResource()
        }
        return resolved.url.path
    }

    /// Formats Queue sidebar metadata as `"<File_size> MB • Rec <elapsed> ago"` with non-padded units:
    /// - `< 1 hr`: `"Rec M min(s) S sec(s) ago"`
    /// - `1 hr ..< 1 day`: `"Rec H hr(s) M min(s) ago"`
    /// - `>= 1 day`: `"Rec D day(s) H hr(s) ago"`
    /// Uses `"s"` postfix for `0` and `> 1` values (e.g., `0 hrs`, `1 hr`, `2 hrs`).
    public static func recordedAgoDescription(
        fileSizeBytes: Int64,
        createdAt: Date,
        now: Date = Date()
    ) -> String {
        let mb = Double(max(0, fileSizeBytes)) / 1_000_000.0
        let sizeText = String(format: "%.1f MB", mb)
        let elapsed = max(0, Int(now.timeIntervalSince(createdAt)))

        func unit(_ value: Int, singular: String, plural: String) -> String {
            "\(value) \(value == 1 ? singular : plural)"
        }

        let agoText: String
        if elapsed < 3_600 {
            let minutes = elapsed / 60
            let seconds = elapsed % 60
            agoText = "Rec \(unit(minutes, singular: "min", plural: "mins")) \(unit(seconds, singular: "sec", plural: "secs")) ago"
        } else if elapsed < 86_400 {
            let hours = elapsed / 3_600
            let minutes = (elapsed % 3_600) / 60
            agoText = "Rec \(unit(hours, singular: "hr", plural: "hrs")) \(unit(minutes, singular: "min", plural: "mins")) ago"
        } else {
            let days = elapsed / 86_400
            let hours = (elapsed % 86_400) / 3_600
            agoText = "Rec \(unit(days, singular: "day", plural: "days")) \(unit(hours, singular: "hr", plural: "hrs")) ago"
        }
        return "\(sizeText) • \(agoText)"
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
            categoryID: item.categoryID,
            publishAt: item.privacyStatus == .scheduled ? item.scheduledPublishAt : nil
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
