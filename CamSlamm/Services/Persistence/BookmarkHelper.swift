import Foundation

public enum BookmarkHelper {
    public static func createBookmark(for url: URL) throws -> Data {
        do {
            return try url.bookmarkData(
                options: .withSecurityScope,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
        } catch {
            // Fallback for non-sandboxed environments / ephemeral unit test directories.
            return try url.bookmarkData(
                options: [],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
        }
    }

    /// Resolves a security-scoped (or standard) bookmark, balances start/stop access around `operation`,
    /// and returns refreshed bookmark data if macOS marked it stale.
    public static func withResolvedBookmark<T>(
        _ data: Data,
        perform operation: (URL) throws -> T
    ) throws -> (value: T, refreshedBookmark: Data?) {
        var isStale = false
        let url: URL
        let isScoped: Bool
        if let scopedURL = try? URL(
            resolvingBookmarkData: data,
            options: .withSecurityScope,
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) {
            url = scopedURL
            isScoped = true
        } else {
            url = try URL(
                resolvingBookmarkData: data,
                options: [],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
            isScoped = false
        }
        let started = isScoped ? url.startAccessingSecurityScopedResource() : false
        defer {
            if started {
                url.stopAccessingSecurityScopedResource()
            }
        }
        let value = try operation(url)
        let refreshed = isStale ? try? createBookmark(for: url) : nil
        return (value, refreshed)
    }

    /// Returns `true` if `data` resolves to a readable file or directory that currently exists on disk.
    public static func bookmarkResolvesToExistingFile(_ data: Data) -> Bool {
        guard let result = try? withResolvedBookmark(data, perform: { url in
            FileManager.default.fileExists(atPath: url.path)
        }) else {
            return false
        }
        return result.value
    }

    /// Writes a native macOS Finder Alias file at `aliasDestinationURL` pointing to `targetURL`.
    public static func writeFinderAlias(for targetURL: URL, to aliasDestinationURL: URL) throws {
        let aliasData = try targetURL.bookmarkData(
            options: .suitableForBookmarkFile,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        if FileManager.default.fileExists(atPath: aliasDestinationURL.path) {
            try FileManager.default.removeItem(at: aliasDestinationURL)
        }
        try URL.writeBookmarkData(aliasData, to: aliasDestinationURL)
    }

    /// Resolves a macOS Finder Alias file to its underlying target URL if `url` is an alias; otherwise returns `url`.
    public static func resolvingAliasIfNeeded(_ url: URL) -> URL {
        let isAlias = (try? url.resourceValues(forKeys: [.isAliasFileKey]).isAliasFile) == true
        guard isAlias else { return url }
        if let resolved = try? URL(resolvingAliasFileAt: url, options: [.withoutUI, .withoutMounting]) {
            return resolved
        }
        return url
    }
}
