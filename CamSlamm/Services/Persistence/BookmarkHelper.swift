import Foundation

public enum BookmarkHelper {
    public static func createBookmark(for url: URL) throws -> Data {
        try url.bookmarkData(
            options: .withSecurityScope,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
    }

    /// Resolves a security-scoped bookmark, balances start/stop access around `operation`,
    /// and returns refreshed bookmark data if macOS marked it stale.
    public static func withResolvedBookmark<T>(
        _ data: Data,
        perform operation: (URL) throws -> T
    ) throws -> (value: T, refreshedBookmark: Data?) {
        var isStale = false
        let url = try URL(
            resolvingBookmarkData: data,
            options: .withSecurityScope,
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        )
        let started = url.startAccessingSecurityScopedResource()
        defer {
            if started {
                url.stopAccessingSecurityScopedResource()
            }
        }
        let value = try operation(url)
        let refreshed = isStale ? try? createBookmark(for: url) : nil
        return (value, refreshed)
    }
}
