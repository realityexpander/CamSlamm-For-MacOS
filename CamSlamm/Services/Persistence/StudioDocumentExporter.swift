import Foundation
import UniformTypeIdentifiers

// MARK: - Portable File Document Envelopes (No Secrets / No Keychain Tokens)

public enum StudioDocumentError: Error, LocalizedError, Sendable {
    case unsupportedSchemaVersion(Int)
    case emptySceneCollection

    public var errorDescription: String? {
        switch self {
        case .unsupportedSchemaVersion(let version):
            return "Unsupported CamSlamm document schema version (\(version))."
        case .emptySceneCollection:
            return "The selected scenes file contains no scenes."
        }
    }
}

public struct CamSlammProfileDocument: Codable, Sendable {
    public static let currentSchemaVersion = 1
    public static let fileExtension = "camslammprofile"

    public var schemaVersion: Int
    public var exportedAt: Date
    public var profile: Profile

    public init(
        profile: Profile,
        schemaVersion: Int = Self.currentSchemaVersion,
        exportedAt: Date = Date()
    ) {
        self.schemaVersion = schemaVersion
        self.exportedAt = exportedAt
        self.profile = profile
    }
}

public struct CamSlammSceneCollectionDocument: Codable, Sendable {
    public static let currentSchemaVersion = 1
    public static let fileExtension = "camslammscenes"

    public var schemaVersion: Int
    public var exportedAt: Date
    public var profileName: String
    public var scenes: [Scene]
    public var globalLayers: [VideoLayer]

    public init(
        profileName: String,
        scenes: [Scene],
        globalLayers: [VideoLayer] = [],
        schemaVersion: Int = Self.currentSchemaVersion,
        exportedAt: Date = Date()
    ) {
        self.schemaVersion = schemaVersion
        self.exportedAt = exportedAt
        self.profileName = profileName
        self.scenes = scenes
        self.globalLayers = globalLayers
    }
}

public struct CamSlammSceneDocument: Codable, Sendable {
    public static let currentSchemaVersion = 1
    public static let fileExtension = "camslammscene"

    public var schemaVersion: Int
    public var exportedAt: Date
    public var scene: Scene

    public init(
        scene: Scene,
        schemaVersion: Int = Self.currentSchemaVersion,
        exportedAt: Date = Date()
    ) {
        self.schemaVersion = schemaVersion
        self.exportedAt = exportedAt
        self.scene = scene
    }
}

// MARK: - StudioDocumentExporter

/// Encodes and decodes portable CamSlamm Profile, Scene Collection, and Individual Scene files.
/// OAuth tokens and AI API keys live exclusively in macOS Keychain and are never serialized to disk.
public enum StudioDocumentExporter {
    public static var profileContentType: UTType {
        UTType(filenameExtension: CamSlammProfileDocument.fileExtension, conformingTo: .json) ?? .json
    }

    public static var sceneCollectionContentType: UTType {
        UTType(filenameExtension: CamSlammSceneCollectionDocument.fileExtension, conformingTo: .json) ?? .json
    }

    public static var sceneContentType: UTType {
        UTType(filenameExtension: CamSlammSceneDocument.fileExtension, conformingTo: .json) ?? .json
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    // MARK: - Profile

    public static func encodeProfile(_ profile: Profile) throws -> Data {
        let doc = CamSlammProfileDocument(profile: profile)
        return try makeEncoder().encode(doc)
    }

    public static func decodeProfile(from data: Data, regenerateIDs: Bool = true) throws -> Profile {
        let doc = try makeDecoder().decode(CamSlammProfileDocument.self, from: data)
        guard doc.schemaVersion <= CamSlammProfileDocument.currentSchemaVersion else {
            throw StudioDocumentError.unsupportedSchemaVersion(doc.schemaVersion)
        }
        return regenerateIDs ? cloneWithFreshIDs(doc.profile) : doc.profile
    }

    // MARK: - Scene Collection (All Scenes)

    public static func encodeSceneCollection(
        profileName: String,
        scenes: [Scene],
        globalLayers: [VideoLayer]
    ) throws -> Data {
        let doc = CamSlammSceneCollectionDocument(
            profileName: profileName,
            scenes: scenes,
            globalLayers: globalLayers
        )
        return try makeEncoder().encode(doc)
    }

    public static func decodeSceneCollection(
        from data: Data,
        regenerateIDs: Bool = true
    ) throws -> (scenes: [Scene], globalLayers: [VideoLayer], profileName: String) {
        let doc = try makeDecoder().decode(CamSlammSceneCollectionDocument.self, from: data)
        guard doc.schemaVersion <= CamSlammSceneCollectionDocument.currentSchemaVersion else {
            throw StudioDocumentError.unsupportedSchemaVersion(doc.schemaVersion)
        }
        guard !doc.scenes.isEmpty else {
            throw StudioDocumentError.emptySceneCollection
        }
        if regenerateIDs {
            let freshScenes = doc.scenes.map(cloneWithFreshIDs(_:))
            let freshGlobals = doc.globalLayers.map(cloneWithFreshIDs(_:))
            return (freshScenes, freshGlobals, doc.profileName)
        }
        return (doc.scenes, doc.globalLayers, doc.profileName)
    }

    // MARK: - Individual Scene

    public static func encodeScene(_ scene: Scene) throws -> Data {
        let doc = CamSlammSceneDocument(scene: scene)
        return try makeEncoder().encode(doc)
    }

    public static func decodeScene(from data: Data, regenerateIDs: Bool = true) throws -> Scene {
        let doc = try makeDecoder().decode(CamSlammSceneDocument.self, from: data)
        guard doc.schemaVersion <= CamSlammSceneDocument.currentSchemaVersion else {
            throw StudioDocumentError.unsupportedSchemaVersion(doc.schemaVersion)
        }
        return regenerateIDs ? cloneWithFreshIDs(doc.scene) : doc.scene
    }

    // MARK: - UUID Regeneration Helpers

    public static func cloneWithFreshIDs(_ profile: Profile, clearYouTubeLink: Bool = false) -> Profile {
        var copy = profile
        copy.id = UUID()
        copy.scenes = profile.scenes.map(cloneWithFreshIDs(_:))
        if copy.scenes.isEmpty {
            copy.scenes = [Scene(name: "Main Camera", sourceMode: .camera)]
        }
        copy.globalLayers = profile.globalLayers.map(cloneWithFreshIDs(_:))

        var folderIDMap: [UUID: UUID] = [:]
        copy.soundEffectFolders = profile.soundEffectFolders.map { folder in
            var clonedFolder = folder
            let newID = UUID()
            folderIDMap[folder.id] = newID
            clonedFolder.id = newID
            return clonedFolder
        }
        copy.soundEffects = profile.soundEffects.map { item in
            var clonedItem = item
            clonedItem.id = UUID()
            if let oldFolderID = item.folderID {
                clonedItem.folderID = folderIDMap[oldFolderID]
            }
            return clonedItem
        }

        if clearYouTubeLink {
            copy.youtubeChannel = nil
        }
        return copy
    }

    public static func cloneWithFreshIDs(_ scene: Scene) -> Scene {
        var copy = scene
        copy.id = UUID()
        copy.layers = scene.layers.map(cloneWithFreshIDs(_:))
        return copy
    }

    public static func cloneWithFreshIDs(_ layer: VideoLayer) -> VideoLayer {
        var copy = layer
        copy.id = UUID()
        return copy
    }

    public static func sanitizedFilename(_ raw: String, fallback: String) -> String {
        let invalid = CharacterSet(charactersIn: "/:\\?%*|\"<>")
        let cleaned = raw
            .components(separatedBy: invalid)
            .joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? fallback : cleaned
    }
}
