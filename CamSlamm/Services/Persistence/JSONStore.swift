import Foundation

public actor JSONStore {
    private let baseDirectory: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(baseDirectory: URL? = nil) {
        if let baseDirectory {
            self.baseDirectory = baseDirectory
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            self.baseDirectory = appSupport.appendingPathComponent("CamSlamm", isDirectory: true)
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        self.encoder = encoder

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        self.decoder = decoder
    }

    public func saveProfiles(_ profiles: [Profile]) throws {
        try save(profiles, filename: "profiles.json")
    }

    public func loadProfiles() throws -> [Profile] {
        try load([Profile].self, filename: "profiles.json") ?? []
    }

    public func saveUploadQueue(_ items: [UploadQueueItem]) throws {
        try save(items, filename: "upload_queue.json")
    }

    public func loadUploadQueue() throws -> [UploadQueueItem] {
        try load([UploadQueueItem].self, filename: "upload_queue.json") ?? []
    }

    public func saveThumbnailPresets(_ presets: [ThumbnailPromptPreset]) throws {
        try save(presets, filename: "thumbnail_presets.json")
    }

    public func loadThumbnailPresets() throws -> [ThumbnailPromptPreset] {
        try load([ThumbnailPromptPreset].self, filename: "thumbnail_presets.json") ?? []
    }

    public func thumbnailsDirectory() throws -> URL {
        let dir = baseDirectory.appendingPathComponent("thumbnails", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - Atomic JSON I/O

    private func save<T: Encodable>(_ value: T, filename: String) throws {
        try FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        let targetURL = baseDirectory.appendingPathComponent(filename, isDirectory: false)
        let data = try encoder.encode(value)
        try data.write(to: targetURL, options: .atomic)
    }

    private func load<T: Decodable>(_ type: T.Type, filename: String) throws -> T? {
        let targetURL = baseDirectory.appendingPathComponent(filename, isDirectory: false)
        guard FileManager.default.fileExists(atPath: targetURL.path) else {
            return nil
        }
        let data = try Data(contentsOf: targetURL)
        return try decoder.decode(type, from: data)
    }
}
