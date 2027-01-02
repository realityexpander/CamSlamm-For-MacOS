import AppKit
import Foundation
import UniformTypeIdentifiers

// MARK: - Shareable Scene Export & Auto-Linking Service

public struct ShareableSceneExportResult: Sendable, Equatable {
    public let folderURL: URL
    public let sceneFileURL: URL
    public let copiedAssetCount: Int
    public let movieAliasCount: Int
    public let missingFileNames: [String]
}

public struct SceneRelinkResult: Sendable {
    public let scene: Scene
    public let relinkedCount: Int
    public let stillMissingFileNames: [String]
}

public struct IndexedMediaEntry: Sendable, Equatable {
    public let fileURL: URL
    public let fileName: String
    /// `nil` for top-level files; subfolder name for files 1 folder deep.
    public let relativeSubfolder: String?
}

/// Handles shareable scene folder exports (`.camslammscene` + copied assets / movie aliases),
/// 1-subfolder-deep filename auto-linking on import, and bidirectional Finder drag-out promises.
public enum SceneMediaSharingService {
    public static let defaultMediaSubfolderName = "Media"

    // MARK: - Directory Indexing (Top-Level + 1 Subfolder Deep)

    /// Indexes all non-hidden files at the top level of `rootFolder` and strictly **one subfolder deep**.
    /// Files at depth 2 or deeper are intentionally ignored per specification.
    public static func indexMediaFiles(inRootFolder rootFolder: URL) -> [IndexedMediaEntry] {
        let fm = FileManager.default
        guard let topItems = try? fm.contentsOfDirectory(
            at: rootFolder,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isAliasFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var entries: [IndexedMediaEntry] = []

        // Pass 1: Top-level files (depth 0)
        for item in topItems {
            let vals = try? item.resourceValues(forKeys: [.isDirectoryKey, .isAliasFileKey])
            let isDir = vals?.isDirectory == true && vals?.isAliasFile != true
            if !isDir {
                entries.append(IndexedMediaEntry(
                    fileURL: item,
                    fileName: item.lastPathComponent,
                    relativeSubfolder: nil
                ))
            }
        }

        // Pass 2: One subfolder deep (depth 1)
        for item in topItems {
            let vals = try? item.resourceValues(forKeys: [.isDirectoryKey, .isAliasFileKey])
            let isDir = vals?.isDirectory == true && vals?.isAliasFile != true
            guard isDir else { continue }
            let subfolderName = item.lastPathComponent
            guard let subItems = try? fm.contentsOfDirectory(
                at: item,
                includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isAliasFileKey],
                options: [.skipsHiddenFiles]
            ) else {
                continue
            }
            for sub in subItems {
                let subVals = try? sub.resourceValues(forKeys: [.isDirectoryKey, .isAliasFileKey])
                let subIsDir = subVals?.isDirectory == true && subVals?.isAliasFile != true
                if !subIsDir {
                    entries.append(IndexedMediaEntry(
                        fileURL: sub,
                        fileName: sub.lastPathComponent,
                        relativeSubfolder: subfolderName
                    ))
                }
            }
        }

        return entries
    }

    /// Finds the best matching file in `entries` for `fileName`, preferring an exact `preferredSubfolder` match,
    /// then top-level files, then any 1-level subfolder match (case-insensitive).
    public static func matchEntry(
        fileName: String,
        preferredSubfolder: String? = nil,
        in entries: [IndexedMediaEntry]
    ) -> IndexedMediaEntry? {
        let target = fileName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return nil }
        let matches = entries.filter { $0.fileName.caseInsensitiveCompare(target) == .orderedSame }
        guard !matches.isEmpty else { return nil }

        if let pref = preferredSubfolder?.trimmingCharacters(in: .whitespacesAndNewlines), !pref.isEmpty,
           let exactSub = matches.first(where: { $0.relativeSubfolder?.caseInsensitiveCompare(pref) == .orderedSame }) {
            return exactSub
        }
        if let topLevel = matches.first(where: { $0.relativeSubfolder == nil }) {
            return topLevel
        }
        return matches.first
    }

    // MARK: - Unresolved Media Detection

    /// Returns `true` if any file-backed layer (Image, GIF, Movie, or Local HTML Web Widget) has a broken/unresolvable bookmark.
    public static func hasUnresolvedMedia(in scene: Scene) -> Bool {
        scene.layers.contains { layerHasBrokenBookmark($0) }
    }

    public static func layerHasBrokenBookmark(_ layer: VideoLayer) -> Bool {
        switch layer.sourceType {
        case .image(let bookmark), .video(let bookmark, _):
            return !BookmarkHelper.bookmarkResolvesToExistingFile(bookmark)
        case .webWidget(let cfg):
            guard let bm = cfg.localFileBookmark else { return false }
            return !BookmarkHelper.bookmarkResolvesToExistingFile(bm)
        case .camera, .screenShare, .text, .shape, .liveChat:
            return false
        }
    }

    // MARK: - Export Shareable Scene Folder

    /// Exports a self-contained shareable folder containing `<SceneName>.camslammscene` at the top level
    /// and all linked Images, GIFs, Local HTML Web Widgets, and Movies in a 1-level `Media/` subfolder.
    /// - Movies are copied in full when `includeFullMovieFiles == true`, or exported as native macOS Finder Aliases when `false`.
    public static func exportShareableSceneFolder(
        scene: Scene,
        toParentFolder parentFolderURL: URL,
        includeFullMovieFiles: Bool = true
    ) throws -> ShareableSceneExportResult {
        let fm = FileManager.default
        let baseName = StudioDocumentExporter.sanitizedFilename(scene.name, fallback: "CamSlammScene")

        var exportFolderURL = parentFolderURL.appendingPathComponent(baseName, isDirectory: true)
        var folderSuffix = 2
        while fm.fileExists(atPath: exportFolderURL.path) {
            exportFolderURL = parentFolderURL.appendingPathComponent("\(baseName) \(folderSuffix)", isDirectory: true)
            folderSuffix += 1
        }
        try fm.createDirectory(at: exportFolderURL, withIntermediateDirectories: true)

        let mediaFolderURL = exportFolderURL.appendingPathComponent(defaultMediaSubfolderName, isDirectory: true)
        var createdMediaDir = false
        func ensureMediaDir() throws {
            if !createdMediaDir {
                try fm.createDirectory(at: mediaFolderURL, withIntermediateDirectories: true)
                createdMediaDir = true
            }
        }

        var updatedScene = scene
        var copiedCount = 0
        var aliasCount = 0
        var missingNames: [String] = []
        var usedMediaNames: Set<String> = []

        func uniqueMediaFileName(for rawName: String) -> String {
            let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            let safeName = trimmed.isEmpty ? "media" : trimmed
            if !usedMediaNames.contains(safeName.lowercased()) {
                usedMediaNames.insert(safeName.lowercased())
                return safeName
            }
            let url = URL(fileURLWithPath: safeName)
            let stem = url.deletingPathExtension().lastPathComponent
            let ext = url.pathExtension
            var idx = 2
            while true {
                let candidate = ext.isEmpty ? "\(stem)-\(idx)" : "\(stem)-\(idx).\(ext)"
                if !usedMediaNames.contains(candidate.lowercased()) {
                    usedMediaNames.insert(candidate.lowercased())
                    return candidate
                }
                idx += 1
            }
        }

        for idx in updatedScene.layers.indices {
            var layer = updatedScene.layers[idx]
            switch layer.sourceType {
            case .image(let bookmark):
                if let (exportedName, _) = try? exportResolvedFile(
                    bookmark: bookmark,
                    asAlias: false,
                    into: {
                        try ensureMediaDir()
                        return mediaFolderURL
                    },
                    uniqueName: uniqueMediaFileName
                ) {
                    layer.originalFileName = exportedName
                    layer.relativeSubfolder = defaultMediaSubfolderName
                    copiedCount += 1
                } else {
                    missingNames.append(layer.expectedMediaFileName ?? layer.name)
                }

            case .video(let bookmark, _):
                if let (exportedName, wasAlias) = try? exportResolvedFile(
                    bookmark: bookmark,
                    asAlias: !includeFullMovieFiles,
                    into: {
                        try ensureMediaDir()
                        return mediaFolderURL
                    },
                    uniqueName: uniqueMediaFileName
                ) {
                    layer.originalFileName = exportedName
                    layer.relativeSubfolder = defaultMediaSubfolderName
                    if wasAlias {
                        aliasCount += 1
                    } else {
                        copiedCount += 1
                    }
                } else {
                    missingNames.append(layer.expectedMediaFileName ?? layer.name)
                }

            case .webWidget(var cfg):
                guard let bm = cfg.localFileBookmark else { continue }
                if let (exportedName, _) = try? exportResolvedFile(
                    bookmark: bm,
                    asAlias: false,
                    into: {
                        try ensureMediaDir()
                        return mediaFolderURL
                    },
                    uniqueName: uniqueMediaFileName
                ) {
                    cfg.localFileName = exportedName
                    layer.sourceType = .webWidget(cfg)
                    layer.originalFileName = exportedName
                    layer.relativeSubfolder = defaultMediaSubfolderName
                    copiedCount += 1
                } else {
                    missingNames.append(layer.expectedMediaFileName ?? layer.name)
                }

            case .camera, .screenShare, .text, .shape, .liveChat:
                break
            }
            updatedScene.layers[idx] = layer
        }

        let sceneFileURL = exportFolderURL.appendingPathComponent("\(baseName).\(CamSlammSceneDocument.fileExtension)")
        let encoded = try StudioDocumentExporter.encodeScene(updatedScene)
        try encoded.write(to: sceneFileURL, options: .atomic)

        return ShareableSceneExportResult(
            folderURL: exportFolderURL,
            sceneFileURL: sceneFileURL,
            copiedAssetCount: copiedCount,
            movieAliasCount: aliasCount,
            missingFileNames: missingNames
        )
    }

    private static func exportResolvedFile(
        bookmark: Data,
        asAlias: Bool,
        into destinationDirProvider: () throws -> URL,
        uniqueName: (String) -> String
    ) throws -> (fileName: String, wasAlias: Bool) {
        let (result, _) = try BookmarkHelper.withResolvedBookmark(bookmark) { sourceURL -> (String, Bool) in
            let resolvedSource = BookmarkHelper.resolvingAliasIfNeeded(sourceURL)
            guard FileManager.default.fileExists(atPath: resolvedSource.path) else {
                throw CocoaError(.fileNoSuchFile)
            }
            let destDir = try destinationDirProvider()
            let finalName = uniqueName(resolvedSource.lastPathComponent)
            let destURL = destDir.appendingPathComponent(finalName)
            if FileManager.default.fileExists(atPath: destURL.path) {
                try FileManager.default.removeItem(at: destURL)
            }
            if asAlias {
                try BookmarkHelper.writeFinderAlias(for: resolvedSource, to: destURL)
                return (finalName, true)
            } else {
                try FileManager.default.copyItem(at: resolvedSource, to: destURL)
                return (finalName, false)
            }
        }
        return result
    }

    // MARK: - Auto-Link Shared Scene Media

    /// Attempts to relink any broken/unresolvable media layers in `scene` by matching filenames
    /// in `searchRootFolder` (top-level and strictly 1 subfolder deep).
    public static func relinkSceneMedia(
        scene: Scene,
        searchRootFolder: URL
    ) -> SceneRelinkResult {
        let started = searchRootFolder.startAccessingSecurityScopedResource()
        defer {
            if started {
                searchRootFolder.stopAccessingSecurityScopedResource()
            }
        }

        let entries = indexMediaFiles(inRootFolder: searchRootFolder)
        var updatedScene = scene
        var relinkedCount = 0
        var stillMissing: [String] = []

        for idx in updatedScene.layers.indices {
            var layer = updatedScene.layers[idx]
            switch layer.sourceType {
            case .image(let bookmark):
                if BookmarkHelper.bookmarkResolvesToExistingFile(bookmark) {
                    if layer.originalFileName == nil {
                        layer.originalFileName = UploadQueueItem.filenameFromBookmark(bookmark)
                    }
                    updatedScene.layers[idx] = layer
                    continue
                }
                guard let expectedName = layer.expectedMediaFileName else { continue }
                if let entry = matchEntry(fileName: expectedName, preferredSubfolder: layer.relativeSubfolder, in: entries) {
                    let target = BookmarkHelper.resolvingAliasIfNeeded(entry.fileURL)
                    if FileManager.default.fileExists(atPath: target.path),
                       let freshBookmark = try? BookmarkHelper.createBookmark(for: target) {
                        layer.sourceType = .image(bookmark: freshBookmark)
                        layer.originalFileName = target.lastPathComponent
                        layer.relativeSubfolder = entry.relativeSubfolder
                        updatedScene.layers[idx] = layer
                        relinkedCount += 1
                    } else {
                        stillMissing.append(expectedName)
                    }
                } else {
                    stillMissing.append(expectedName)
                }

            case .video(let bookmark, let options):
                if BookmarkHelper.bookmarkResolvesToExistingFile(bookmark) {
                    if layer.originalFileName == nil {
                        layer.originalFileName = UploadQueueItem.filenameFromBookmark(bookmark)
                    }
                    updatedScene.layers[idx] = layer
                    continue
                }
                guard let expectedName = layer.expectedMediaFileName else { continue }
                if let entry = matchEntry(fileName: expectedName, preferredSubfolder: layer.relativeSubfolder, in: entries) {
                    let target = BookmarkHelper.resolvingAliasIfNeeded(entry.fileURL)
                    if FileManager.default.fileExists(atPath: target.path),
                       let freshBookmark = try? BookmarkHelper.createBookmark(for: target) {
                        layer.sourceType = .video(bookmark: freshBookmark, options: options)
                        layer.originalFileName = target.lastPathComponent
                        layer.relativeSubfolder = entry.relativeSubfolder
                        updatedScene.layers[idx] = layer
                        relinkedCount += 1
                    } else {
                        stillMissing.append(expectedName)
                    }
                } else {
                    stillMissing.append(expectedName)
                }

            case .webWidget(var cfg):
                guard let bm = cfg.localFileBookmark else { continue }
                if BookmarkHelper.bookmarkResolvesToExistingFile(bm) {
                    if cfg.localFileName == nil {
                        cfg.localFileName = UploadQueueItem.filenameFromBookmark(bm)
                        layer.sourceType = .webWidget(cfg)
                        layer.originalFileName = cfg.localFileName
                        updatedScene.layers[idx] = layer
                    }
                    continue
                }
                guard let expectedName = layer.expectedMediaFileName else { continue }
                if let entry = matchEntry(fileName: expectedName, preferredSubfolder: layer.relativeSubfolder, in: entries) {
                    let target = BookmarkHelper.resolvingAliasIfNeeded(entry.fileURL)
                    if FileManager.default.fileExists(atPath: target.path),
                       let freshBookmark = try? BookmarkHelper.createBookmark(for: target) {
                        cfg.localFileBookmark = freshBookmark
                        cfg.localFileName = target.lastPathComponent
                        layer.sourceType = .webWidget(cfg)
                        layer.originalFileName = target.lastPathComponent
                        layer.relativeSubfolder = entry.relativeSubfolder
                        updatedScene.layers[idx] = layer
                        relinkedCount += 1
                    } else {
                        stillMissing.append(expectedName)
                    }
                } else {
                    stillMissing.append(expectedName)
                }

            case .camera, .screenShare, .text, .shape, .liveChat:
                break
            }
        }

        return SceneRelinkResult(
            scene: updatedScene,
            relinkedCount: relinkedCount,
            stillMissingFileNames: stillMissing
        )
    }

    // MARK: - Cached Missing-Media Health Inspection & Profile-Wide Relinking (Build 80)

    public static func missingMediaInfo(for layer: VideoLayer) -> MissingLayerMediaInfo? {
        switch layer.sourceType {
        case .image(let bookmark):
            guard !BookmarkHelper.bookmarkResolvesToExistingFile(bookmark) else { return nil }
            let fileName = layer.expectedMediaFileName ?? layer.name
            let isGIF = URL(fileURLWithPath: fileName).pathExtension.lowercased() == "gif"
            return MissingLayerMediaInfo(
                layerID: layer.id,
                kind: isGIF ? .gif : .image,
                fileName: fileName
            )
        case .video(let bookmark, _):
            guard !BookmarkHelper.bookmarkResolvesToExistingFile(bookmark) else { return nil }
            let fileName = layer.expectedMediaFileName ?? layer.name
            return MissingLayerMediaInfo(
                layerID: layer.id,
                kind: .movie,
                fileName: fileName
            )
        case .webWidget(let cfg):
            guard let bm = cfg.localFileBookmark,
                  !BookmarkHelper.bookmarkResolvesToExistingFile(bm) else { return nil }
            let fileName = layer.expectedMediaFileName ?? layer.name
            return MissingLayerMediaInfo(
                layerID: layer.id,
                kind: .webWidget,
                fileName: fileName
            )
        case .camera, .screenShare, .text, .shape, .liveChat:
            return nil
        }
    }

    /// Scans all scenes, global layers, sound effects, and Finder-linked sound folders in `profile`
    /// and returns a lightweight snapshot of broken links.
    public static func inspectMediaLinkHealth(profile: Profile) -> MediaLinkHealthSnapshot {
        var missingLayers: [UUID: MissingLayerMediaInfo] = [:]
        for layer in profile.globalLayers {
            if let info = missingMediaInfo(for: layer) {
                missingLayers[layer.id] = info
            }
        }
        for scene in profile.scenes {
            for layer in scene.layers {
                if let info = missingMediaInfo(for: layer) {
                    missingLayers[layer.id] = info
                }
            }
        }

        var missingSoundIDs: Set<UUID> = []
        for item in profile.soundEffects {
            if !BookmarkHelper.bookmarkResolvesToExistingFile(item.bookmark) {
                missingSoundIDs.insert(item.id)
            }
        }

        var missingSoundFolderIDs: Set<UUID> = []
        for folder in profile.soundEffectFolders {
            if let folderBookmark = folder.sourceFolderBookmark,
               !BookmarkHelper.bookmarkResolvesToExistingFile(folderBookmark) {
                missingSoundFolderIDs.insert(folder.id)
            }
        }

        return MediaLinkHealthSnapshot(
            missingLayersByID: missingLayers,
            missingSoundIDs: missingSoundIDs,
            missingSoundFolderIDs: missingSoundFolderIDs
        )
    }

    /// Relinks all broken layers (across all scenes + global layers), broken Sound Effects,
    /// and broken Finder-linked Sound Folders in `profile` by scanning `searchRootFolder`
    /// (top-level and strictly 1 subfolder deep). Powers both Smart Sibling Relink and Recheck Media Links.
    public static func relinkProfileMedia(
        profile: Profile,
        searchRootFolder: URL
    ) -> ProfileRelinkResult {
        let started = searchRootFolder.startAccessingSecurityScopedResource()
        defer {
            if started {
                searchRootFolder.stopAccessingSecurityScopedResource()
            }
        }

        var updated = profile
        var totalRelinked = 0

        // 1. Relink all scenes' layers
        for idx in updated.scenes.indices {
            if hasUnresolvedMedia(in: updated.scenes[idx]) {
                let res = relinkSceneMedia(scene: updated.scenes[idx], searchRootFolder: searchRootFolder)
                if res.relinkedCount > 0 {
                    updated.scenes[idx] = res.scene
                    totalRelinked += res.relinkedCount
                }
            }
        }

        // 2. Relink global layers
        if updated.globalLayers.contains(where: { layerHasBrokenBookmark($0) }) {
            let tempScene = Scene(name: "Global", layers: updated.globalLayers)
            let res = relinkSceneMedia(scene: tempScene, searchRootFolder: searchRootFolder)
            if res.relinkedCount > 0 {
                updated.globalLayers = res.scene.layers
                totalRelinked += res.relinkedCount
            }
        }

        // 3. Relink Finder-linked Sound Folders (match searchRootFolder itself or immediate child subfolder by name)
        let fm = FileManager.default
        let topDirs: [URL] = {
            var dirs: [URL] = [searchRootFolder]
            if let children = try? fm.contentsOfDirectory(
                at: searchRootFolder,
                includingPropertiesForKeys: [.isDirectoryKey, .isAliasFileKey],
                options: [.skipsHiddenFiles]
            ) {
                for child in children {
                    let vals = try? child.resourceValues(forKeys: [.isDirectoryKey, .isAliasFileKey])
                    if vals?.isDirectory == true && vals?.isAliasFile != true {
                        dirs.append(child)
                    }
                }
            }
            return dirs
        }()

        for idx in updated.soundEffectFolders.indices {
            var folder = updated.soundEffectFolders[idx]
            guard let folderBookmark = folder.sourceFolderBookmark,
                  !BookmarkHelper.bookmarkResolvesToExistingFile(folderBookmark) else { continue }
            let targetName = (folder.sourceFolderName ?? folder.name).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !targetName.isEmpty else { continue }
            if let matchedDir = topDirs.first(where: { $0.lastPathComponent.caseInsensitiveCompare(targetName) == .orderedSame }),
               let freshBookmark = try? BookmarkHelper.createBookmark(for: matchedDir) {
                folder.sourceFolderBookmark = freshBookmark
                folder.sourceFolderName = matchedDir.lastPathComponent
                updated.soundEffectFolders[idx] = folder
                totalRelinked += 1
            }
        }

        // 4. Relink individual missing Sound Effects (top-level + 1 subfolder deep)
        let entries = indexMediaFiles(inRootFolder: searchRootFolder)
        for idx in updated.soundEffects.indices {
            var item = updated.soundEffects[idx]
            guard !BookmarkHelper.bookmarkResolvesToExistingFile(item.bookmark) else { continue }
            let expectedName = item.expectedFileName
            let preferredFolderName: String? = item.folderID.flatMap { fid in
                updated.soundEffectFolders.first(where: { $0.id == fid })?.sourceFolderName
                    ?? updated.soundEffectFolders.first(where: { $0.id == fid })?.name
            }
            if let entry = matchEntry(fileName: expectedName, preferredSubfolder: preferredFolderName, in: entries) {
                let target = BookmarkHelper.resolvingAliasIfNeeded(entry.fileURL)
                if fm.fileExists(atPath: target.path),
                   let freshBookmark = try? BookmarkHelper.createBookmark(for: target) {
                    item.bookmark = freshBookmark
                    item.originalFileName = target.lastPathComponent
                    updated.soundEffects[idx] = item
                    totalRelinked += 1
                }
            }
        }

        let health = inspectMediaLinkHealth(profile: updated)
        return ProfileRelinkResult(
            profile: updated,
            relinkedCount: totalRelinked,
            remainingHealth: health
        )
    }
}

// MARK: - Missing Media Models (Build 80)

public enum MissingLayerMediaKind: String, Sendable, Equatable {
    case movie = "Movie"
    case image = "Image"
    case gif = "GIF"
    case webWidget = "Web Widget"

    public var locateButtonTitle: String {
        "Locate \(rawValue)..."
    }

    public var allowedContentTypes: [UTType] {
        switch self {
        case .movie:
            return [.movie, .mpeg4Movie, .quickTimeMovie]
        case .image:
            return [.png, .jpeg, .gif, .webP, .image]
        case .gif:
            return [.gif, .image]
        case .webWidget:
            return [.html]
        }
    }
}

public struct MissingLayerMediaInfo: Equatable, Sendable {
    public let layerID: UUID
    public let kind: MissingLayerMediaKind
    public let fileName: String

    public init(layerID: UUID, kind: MissingLayerMediaKind, fileName: String) {
        self.layerID = layerID
        self.kind = kind
        self.fileName = fileName
    }

    public var warningMessage: String {
        "⚠️ Missing Media: \(fileName)"
    }
}

public struct MediaLinkHealthSnapshot: Equatable, Sendable {
    public var missingLayersByID: [UUID: MissingLayerMediaInfo]
    public var missingSoundIDs: Set<UUID>
    public var missingSoundFolderIDs: Set<UUID>

    public init(
        missingLayersByID: [UUID: MissingLayerMediaInfo] = [:],
        missingSoundIDs: Set<UUID> = [],
        missingSoundFolderIDs: Set<UUID> = []
    ) {
        self.missingLayersByID = missingLayersByID
        self.missingSoundIDs = missingSoundIDs
        self.missingSoundFolderIDs = missingSoundFolderIDs
    }

    public var hasAnyMissingMedia: Bool {
        !missingLayersByID.isEmpty || !missingSoundIDs.isEmpty || !missingSoundFolderIDs.isEmpty
    }

    public var totalMissingCount: Int {
        missingLayersByID.count + missingSoundIDs.count + missingSoundFolderIDs.count
    }
}

public struct ProfileRelinkResult: Sendable {
    public let profile: Profile
    public let relinkedCount: Int
    public let remainingHealth: MediaLinkHealthSnapshot
}

// MARK: - Finder Drag-Out Export Helpers (Copies for Images/GIFs/Widgets/Sounds; Native Aliases for Movies)

public enum FinderDragExportHelper {
    /// Returns `true` when dragging `layer` out to Finder is supported (Image, GIF, Movie, or Local HTML Web Widget).
    public static func supportsFinderDragOut(for layer: VideoLayer) -> Bool {
        switch layer.sourceType {
        case .image, .video:
            return true
        case .webWidget(let cfg):
            return cfg.localFileBookmark != nil
        case .camera, .screenShare, .text, .shape, .liveChat:
            return false
        }
    }

    /// Writes a temporary export artifact for dragging `layer` out to Finder:
    /// - Images, GIFs, and Local HTML Web Widgets -> file copy.
    /// - Movies -> native macOS Finder Alias.
    public static func prepareLayerExportForFinder(
        layer: VideoLayer,
        stagingRoot: URL = FileManager.default.temporaryDirectory
    ) throws -> (url: URL, utType: UTType) {
        let stagingDir = stagingRoot
            .appendingPathComponent("CamSlammFinderDrag", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)

        switch layer.sourceType {
        case .image(let bookmark):
            let (destURL, _) = try BookmarkHelper.withResolvedBookmark(bookmark) { sourceURL -> URL in
                let resolved = BookmarkHelper.resolvingAliasIfNeeded(sourceURL)
                let dest = stagingDir.appendingPathComponent(resolved.lastPathComponent)
                try FileManager.default.copyItem(at: resolved, to: dest)
                return dest
            }
            let type = UTType(filenameExtension: destURL.pathExtension) ?? .image
            return (destURL, type)

        case .video(let bookmark, _):
            let (aliasURL, _) = try BookmarkHelper.withResolvedBookmark(bookmark) { sourceURL -> URL in
                let resolved = BookmarkHelper.resolvingAliasIfNeeded(sourceURL)
                let dest = stagingDir.appendingPathComponent(resolved.lastPathComponent)
                try BookmarkHelper.writeFinderAlias(for: resolved, to: dest)
                return dest
            }
            return (aliasURL, .aliasFile)

        case .webWidget(let cfg):
            guard let bookmark = cfg.localFileBookmark else {
                throw CocoaError(.fileNoSuchFile)
            }
            let (destURL, _) = try BookmarkHelper.withResolvedBookmark(bookmark) { sourceURL -> URL in
                let resolved = BookmarkHelper.resolvingAliasIfNeeded(sourceURL)
                let dest = stagingDir.appendingPathComponent(resolved.lastPathComponent)
                try FileManager.default.copyItem(at: resolved, to: dest)
                return dest
            }
            return (destURL, .html)

        case .camera, .screenShare, .text, .shape, .liveChat:
            throw CocoaError(.featureUnsupported)
        }
    }

    /// Writes a temporary copy of a single Sound Effect file for dragging out to Finder.
    public static func prepareSoundExportForFinder(
        item: SoundEffectItem,
        stagingRoot: URL = FileManager.default.temporaryDirectory
    ) throws -> (url: URL, utType: UTType) {
        let stagingDir = stagingRoot
            .appendingPathComponent("CamSlammFinderDrag", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)

        let (destURL, _) = try BookmarkHelper.withResolvedBookmark(item.bookmark) { sourceURL -> URL in
            let resolved = BookmarkHelper.resolvingAliasIfNeeded(sourceURL)
            let dest = stagingDir.appendingPathComponent(resolved.lastPathComponent)
            try FileManager.default.copyItem(at: resolved, to: dest)
            return dest
        }
        let type = UTType(filenameExtension: destURL.pathExtension) ?? .audio
        return (destURL, type)
    }

    /// Writes a temporary folder containing copies of all resolved sounds in `folder` for dragging out to Finder.
    public static func prepareSoundFolderExportForFinder(
        folder: SoundEffectFolder,
        sounds: [SoundEffectItem],
        stagingRoot: URL = FileManager.default.temporaryDirectory
    ) throws -> URL {
        let safeFolderName = StudioDocumentExporter.sanitizedFilename(folder.name, fallback: "Sound Effects")
        let folderURL = stagingRoot
            .appendingPathComponent("CamSlammFinderDrag", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent(safeFolderName, isDirectory: true)
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)

        var usedNames: Set<String> = []
        for item in sounds {
            _ = try? BookmarkHelper.withResolvedBookmark(item.bookmark) { sourceURL in
                let resolved = BookmarkHelper.resolvingAliasIfNeeded(sourceURL)
                guard FileManager.default.fileExists(atPath: resolved.path) else { return }
                let rawName = resolved.lastPathComponent
                var finalName = rawName
                if usedNames.contains(finalName.lowercased()) {
                    let stem = resolved.deletingPathExtension().lastPathComponent
                    let ext = resolved.pathExtension
                    var idx = 2
                    while usedNames.contains(finalName.lowercased()) {
                        finalName = ext.isEmpty ? "\(stem)-\(idx)" : "\(stem)-\(idx).\(ext)"
                        idx += 1
                    }
                }
                usedNames.insert(finalName.lowercased())
                let dest = folderURL.appendingPathComponent(finalName)
                try FileManager.default.copyItem(at: resolved, to: dest)
            }
        }
        return folderURL
    }

    /// Builds an `NSItemProvider` for dragging a Compositing media layer out to Finder
    /// (copy for Image/GIF/Local Web Widget; native Finder Alias for Movie).
    public static func makeLayerItemProvider(for layer: VideoLayer) -> NSItemProvider? {
        guard supportsFinderDragOut(for: layer) else { return nil }
        let provider = NSItemProvider()
        let fileName = layer.expectedMediaFileName ?? layer.name
        provider.suggestedName = fileName

        let primaryType: UTType = {
            switch layer.sourceType {
            case .video:
                return .aliasFile
            case .webWidget:
                return .html
            case .image:
                return UTType(filenameExtension: URL(fileURLWithPath: fileName).pathExtension) ?? .image
            default:
                return .data
            }
        }()

        provider.registerFileRepresentation(
            forTypeIdentifier: primaryType.identifier,
            fileOptions: [],
            visibility: .all
        ) { completion in
            do {
                let prepared = try prepareLayerExportForFinder(layer: layer)
                completion(prepared.url, false, nil)
            } catch {
                completion(nil, false, error)
            }
            return nil
        }
        return provider
    }

    /// Builds an `NSItemProvider` for a Sound Effect row that supports BOTH internal folder moves
    /// (`camslamm-sfx:<UUID>`) AND Finder drag-out as a copied audio file.
    public static func makeSoundItemProvider(for item: SoundEffectItem) -> NSItemProvider {
        let provider = NSItemProvider()
        let fileName = item.expectedFileName
        provider.suggestedName = fileName

        // Internal Sound Effects drag-to-folder payload
        let payload = SoundEffectsDropHelper.internalPayload(for: item.id)
        provider.registerDataRepresentation(forTypeIdentifier: UTType.plainText.identifier, visibility: .ownProcess) { completion in
            completion(Data(payload.utf8), nil)
            return nil
        }

        // External Finder drag-out file copy
        let fileType = UTType(filenameExtension: URL(fileURLWithPath: fileName).pathExtension) ?? .audio
        provider.registerFileRepresentation(
            forTypeIdentifier: fileType.identifier,
            fileOptions: [],
            visibility: .all
        ) { completion in
            do {
                let prepared = try prepareSoundExportForFinder(item: item)
                completion(prepared.url, false, nil)
            } catch {
                completion(nil, false, error)
            }
            return nil
        }
        return provider
    }

    /// Builds an `NSItemProvider` for dragging a Sound Effect folder out to Finder as a folder of copied audio files.
    public static func makeSoundFolderItemProvider(
        for folder: SoundEffectFolder,
        sounds: [SoundEffectItem]
    ) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.suggestedName = folder.name
        provider.registerFileRepresentation(
            forTypeIdentifier: UTType.folder.identifier,
            fileOptions: [],
            visibility: .all
        ) { completion in
            do {
                let folderURL = try prepareSoundFolderExportForFinder(folder: folder, sounds: sounds)
                completion(folderURL, false, nil)
            } catch {
                completion(nil, false, error)
            }
            return nil
        }
        return provider
    }

    /// Starts an AppKit `NSDraggingSession` with an `NSFilePromiseProvider` when a user drags
    /// a media layer row out past the bounds of the Compositing window toward Finder/Desktop.
    @MainActor
    @discardableResult
    public static func beginLayerFinderDragSession(for layer: VideoLayer) -> Bool {
        guard supportsFinderDragOut(for: layer),
              let event = NSApp.currentEvent,
              let window = event.window ?? NSApp.keyWindow,
              let contentView = window.contentView else {
            return false
        }
        return LayerFinderDragSessionCoordinator.shared.beginDrag(
            for: layer,
            in: contentView,
            event: event
        )
    }
}

@MainActor
private final class LayerFinderDragSessionCoordinator: NSObject, NSDraggingSource, NSFilePromiseProviderDelegate {
    static let shared = LayerFinderDragSessionCoordinator()

    private nonisolated let workQueue: OperationQueue = {
        let q = OperationQueue()
        q.qualityOfService = .userInitiated
        q.maxConcurrentOperationCount = 2
        return q
    }()

    func beginDrag(for layer: VideoLayer, in view: NSView, event: NSEvent) -> Bool {
        let fileName = layer.expectedMediaFileName ?? layer.name
        let fileType: UTType = {
            switch layer.sourceType {
            case .video:
                return .aliasFile
            case .webWidget:
                return .html
            case .image:
                return UTType(filenameExtension: URL(fileURLWithPath: fileName).pathExtension) ?? .image
            default:
                return .data
            }
        }()

        let promise = NSFilePromiseProvider(fileType: fileType.identifier, delegate: self)
        promise.userInfo = layer

        let item = NSDraggingItem(pasteboardWriter: promise)
        let icon = NSWorkspace.shared.icon(for: fileType)
        icon.size = NSSize(width: 40, height: 40)
        let pointInView = view.convert(event.locationInWindow, from: nil)
        item.setDraggingFrame(
            NSRect(x: pointInView.x - 20, y: pointInView.y - 20, width: 40, height: 40),
            contents: icon
        )
        view.beginDraggingSession(with: [item], event: event, source: self)
        return true
    }

    nonisolated func draggingSession(
        _ session: NSDraggingSession,
        sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        context == .outsideApplication ? .copy : []
    }

    nonisolated func filePromiseProvider(
        _ filePromiseProvider: NSFilePromiseProvider,
        fileNameForType fileType: String
    ) -> String {
        if let layer = filePromiseProvider.userInfo as? VideoLayer {
            let name = layer.expectedMediaFileName ?? layer.name
            if !name.isEmpty { return name }
        }
        return "CamSlammMedia"
    }

    nonisolated func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue {
        workQueue
    }

    nonisolated func filePromiseProvider(
        _ filePromiseProvider: NSFilePromiseProvider,
        writePromiseTo url: URL,
        completionHandler: @escaping (Error?) -> Void
    ) {
        guard let layer = filePromiseProvider.userInfo as? VideoLayer else {
            completionHandler(CocoaError(.fileNoSuchFile))
            return
        }
        do {
            let prepared = try FinderDragExportHelper.prepareLayerExportForFinder(layer: layer)
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
            try FileManager.default.copyItem(at: prepared.url, to: url)
            completionHandler(nil)
        } catch {
            completionHandler(error)
        }
    }
}
