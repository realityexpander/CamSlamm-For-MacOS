import AppKit
import Foundation

public struct AppStoreLookupInfo: Equatable, Sendable {
    public let version: String
    public let trackId: Int
    public let releaseNotes: String?
    public let trackViewUrl: URL?

    public init(version: String, trackId: Int, releaseNotes: String? = nil, trackViewUrl: URL? = nil) {
        self.version = version
        self.trackId = trackId
        self.releaseNotes = releaseNotes
        self.trackViewUrl = trackViewUrl
    }
}

public enum AppUpdateCheckResult: Equatable, Sendable {
    case updateAvailable(latestVersion: String, currentVersion: String, buildNumber: String, releaseNotes: String?, appStoreURL: URL)
    case upToDate(currentVersion: String, buildNumber: String)
    case testFlightBuild(currentVersion: String, buildNumber: String)
    case notFoundInStore(currentVersion: String, buildNumber: String)
    case failed(message: String, currentVersion: String, buildNumber: String)
}

/// Mac App Store & TestFlight–safe update checker triggered from `CamSlamm -> Check for Update...`.
@MainActor
public final class AppUpdateChecker {
    public static let shared = AppUpdateChecker()

    public static let appStoreUpdatesPageURL = URL(string: "macappstore://showUpdatesPage")!
    public static let testFlightAppURL = URL(string: "itms-beta://")!

    private var isChecking = false
    private var hasCheckedOnLaunch = false

    private init() {}

    // MARK: - Pure Helpers (Testable)

    /// Compares two dot-separated version strings (e.g. `"0.1.2"` vs `"0.1.1"`).
    /// Returns `true` strictly when `candidate` is newer than `current`.
    public static func isVersion(_ candidate: String, newerThan current: String) -> Bool {
        let lhs = parseVersionComponents(candidate)
        let rhs = parseVersionComponents(current)
        let count = max(lhs.count, rhs.count)
        guard count > 0 else { return false }
        for idx in 0..<count {
            let a = idx < lhs.count ? lhs[idx] : 0
            let b = idx < rhs.count ? rhs[idx] : 0
            if a != b {
                return a > b
            }
        }
        return false
    }

    private static func parseVersionComponents(_ version: String) -> [Int] {
        version
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: ".")
            .map { segment in
                let digits = segment.prefix { $0.isNumber }
                return Int(digits) ?? 0
            }
    }

    public static func appStoreURL(forTrackID trackId: Int, fallback: URL? = nil) -> URL {
        if trackId > 0, let macURL = URL(string: "macappstore://apps.apple.com/app/id\(trackId)") {
            return macURL
        }
        return fallback ?? appStoreUpdatesPageURL
    }

    public static func parseLookupResponse(_ data: Data) throws -> AppStoreLookupInfo? {
        struct LookupPayload: Decodable {
            struct Entry: Decodable {
                let version: String?
                let trackId: Int?
                let releaseNotes: String?
                let trackViewUrl: String?
            }
            let results: [Entry]
        }
        let payload = try JSONDecoder().decode(LookupPayload.self, from: data)
        guard let first = payload.results.first,
              let version = first.version?.trimmingCharacters(in: .whitespacesAndNewlines),
              !version.isEmpty else {
            return nil
        }
        let url = first.trackViewUrl.flatMap { URL(string: $0) }
        return AppStoreLookupInfo(
            version: version,
            trackId: first.trackId ?? 0,
            releaseNotes: first.releaseNotes,
            trackViewUrl: url
        )
    }

    public static var isTestFlightReceipt: Bool {
        Bundle.main.appStoreReceiptURL?.lastPathComponent == "sandboxReceipt"
    }

    // MARK: - Network Check & UI Presentation

    public func checkForUpdates(
        bundleId: String? = Bundle.main.bundleIdentifier,
        currentVersion: String? = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
        buildNumber: String? = Bundle.main.infoDictionary?["CFBundleVersion"] as? String,
        isTestFlight: Bool = AppUpdateChecker.isTestFlightReceipt
    ) async -> AppUpdateCheckResult {
        let curVer = currentVersion ?? "0.0.0"
        let curBuild = buildNumber ?? "0"
        let resolvedBundleID = (bundleId?.isEmpty == false) ? bundleId! : "com.camslamm.app"

        var components = URLComponents(string: "https://itunes.apple.com/lookup")!
        components.queryItems = [
            URLQueryItem(name: "bundleId", value: resolvedBundleID)
        ]
        guard let url = components.url else {
            return .failed(message: "Invalid update check URL.", currentVersion: curVer, buildNumber: curBuild)
        }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        request.setValue("CamSlamm/\(curVer)", forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                return .failed(
                    message: "App Store returned HTTP \(http.statusCode).",
                    currentVersion: curVer,
                    buildNumber: curBuild
                )
            }
            guard let info = try Self.parseLookupResponse(data) else {
                if isTestFlight {
                    return .testFlightBuild(currentVersion: curVer, buildNumber: curBuild)
                }
                return .notFoundInStore(currentVersion: curVer, buildNumber: curBuild)
            }
            if Self.isVersion(info.version, newerThan: curVer) {
                return .updateAvailable(
                    latestVersion: info.version,
                    currentVersion: curVer,
                    buildNumber: curBuild,
                    releaseNotes: info.releaseNotes,
                    appStoreURL: Self.appStoreURL(forTrackID: info.trackId, fallback: info.trackViewUrl)
                )
            }
            return .upToDate(currentVersion: curVer, buildNumber: curBuild)
        } catch {
            return .failed(
                message: error.localizedDescription,
                currentVersion: curVer,
                buildNumber: curBuild
            )
        }
    }

    public func presentCheckForUpdatesUI() {
        guard !isChecking else { return }
        isChecking = true
        Task { @MainActor in
            defer { isChecking = false }
            let result = await checkForUpdates()
            showAlert(for: result)
        }
    }

    /// Runs once on app launch in the background and only displays a dialog if an update is available.
    public func checkForUpdatesInBackgroundOnLaunch() {
        guard !hasCheckedOnLaunch, !isChecking else { return }
        hasCheckedOnLaunch = true
        isChecking = true
        Task { @MainActor in
            defer { isChecking = false }
            let result = await checkForUpdates()
            if case .updateAvailable = result {
                showAlert(for: result)
            }
        }
    }

    private func showAlert(for result: AppUpdateCheckResult) {
        let alert = NSAlert()
        alert.alertStyle = .informational

        switch result {
        case .updateAvailable(let latestVersion, let currentVersion, let buildNumber, let releaseNotes, let appStoreURL):
            alert.messageText = "A New Version of CamSlamm is Available"
            var body = "CamSlamm \(latestVersion) is now available on the Mac App Store. You are currently running version \(currentVersion) (Build \(buildNumber))."
            if let notes = releaseNotes?.trimmingCharacters(in: .whitespacesAndNewlines), !notes.isEmpty {
                let preview = notes.count > 260 ? String(notes.prefix(260)) + "…" : notes
                body += "\n\nWhat's New:\n\(preview)"
            }
            alert.informativeText = body
            alert.addButton(withTitle: "Update in App Store")
            alert.addButton(withTitle: "Later")
            if alert.runModal() == .alertFirstButtonReturn {
                NSWorkspace.shared.open(appStoreURL)
            }

        case .upToDate(let currentVersion, let buildNumber):
            alert.messageText = "CamSlamm is Up to Date"
            alert.informativeText = "You are running the latest version of CamSlamm (version \(currentVersion), Build \(buildNumber))."
            alert.addButton(withTitle: "OK")
            alert.runModal()

        case .testFlightBuild(let currentVersion, let buildNumber):
            alert.messageText = "TestFlight Beta Build"
            alert.informativeText = "You are running CamSlamm \(currentVersion) (Build \(buildNumber)) via TestFlight. Check the TestFlight app for the latest beta build."
            alert.addButton(withTitle: "Open TestFlight")
            alert.addButton(withTitle: "OK")
            if alert.runModal() == .alertFirstButtonReturn {
                if !NSWorkspace.shared.open(Self.testFlightAppURL) {
                    NSWorkspace.shared.open(Self.appStoreUpdatesPageURL)
                }
            }

        case .notFoundInStore(let currentVersion, let buildNumber):
            alert.messageText = "Check for Updates"
            alert.informativeText = "You are running CamSlamm \(currentVersion) (Build \(buildNumber)). Open the Mac App Store Updates page to check for available updates."
            alert.addButton(withTitle: "Open App Store Updates")
            alert.addButton(withTitle: "OK")
            if alert.runModal() == .alertFirstButtonReturn {
                NSWorkspace.shared.open(Self.appStoreUpdatesPageURL)
            }

        case .failed(let message, let currentVersion, let buildNumber):
            alert.alertStyle = .warning
            alert.messageText = "Unable to Check for Updates"
            alert.informativeText = "You are running CamSlamm \(currentVersion) (Build \(buildNumber)).\n\n\(message)"
            alert.addButton(withTitle: "Open App Store Updates")
            alert.addButton(withTitle: "OK")
            if alert.runModal() == .alertFirstButtonReturn {
                NSWorkspace.shared.open(Self.appStoreUpdatesPageURL)
            }
        }
    }
}
