import AppKit
import AuthenticationServices
import CryptoKit
import Foundation
import os
import Security

// MARK: - Credential Storage Abstraction (Keychain Default + Testable Mock)

public protocol OAuthCredentialStorage: Sendable {
    func save(_ credentials: OAuthCredentials, forProfileID profileID: UUID) throws
    func load(forProfileID profileID: UUID) throws -> OAuthCredentials?
    func delete(forProfileID profileID: UUID) throws
}

public struct KeychainOAuthCredentialStorage: OAuthCredentialStorage {
    public init() {}

    public func save(_ credentials: OAuthCredentials, forProfileID profileID: UUID) throws {
        try KeychainStore.saveOAuthCredentials(credentials, forProfileID: profileID)
    }

    public func load(forProfileID profileID: UUID) throws -> OAuthCredentials? {
        try KeychainStore.loadOAuthCredentials(forProfileID: profileID)
    }

    public func delete(forProfileID profileID: UUID) throws {
        try KeychainStore.deleteOAuthCredentials(forProfileID: profileID)
    }
}

// MARK: - PKCE Generator

public struct PKCEPair: Sendable, Equatable {
    public let codeVerifier: String
    public let codeChallenge: String
    public let state: String

    public init(codeVerifier: String, codeChallenge: String, state: String) {
        self.codeVerifier = codeVerifier
        self.codeChallenge = codeChallenge
        self.state = state
    }
}

public enum PKCEGenerator {
    public static func generate() -> PKCEPair {
        let verifier = randomBase64URL(byteCount: 32)
        let challenge = sha256Base64URL(verifier)
        let state = randomBase64URL(byteCount: 24)
        return PKCEPair(codeVerifier: verifier, codeChallenge: challenge, state: state)
    }

    public static func sha256Base64URL(_ input: String) -> String {
        let digest = SHA256.hash(data: Data(input.utf8))
        return base64URLEncode(Data(digest))
    }

    public static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func randomBase64URL(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        let status = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        if status != errSecSuccess {
            for i in 0..<byteCount {
                bytes[i] = UInt8.random(in: 0...255)
            }
        }
        return base64URLEncode(Data(bytes))
    }
}

// MARK: - OAuth Configuration & Types

public struct GoogleOAuthConfig: Sendable, Equatable {
    public let clientID: String
    public let callbackURLScheme: String
    public let redirectURI: String
    public let scopes: [String]
    public let authorizationEndpoint: URL
    public let tokenEndpoint: URL
    public let channelsEndpoint: URL

    public static let defaultScopes: [String] = [
        "https://www.googleapis.com/auth/youtube.upload",
        "https://www.googleapis.com/auth/youtube.readonly",
        "https://www.googleapis.com/auth/youtube"
    ]

    public init(
        clientID: String,
        scopes: [String] = defaultScopes,
        authorizationEndpoint: URL = URL(string: "https://accounts.google.com/o/oauth2/v2/auth")!,
        tokenEndpoint: URL = URL(string: "https://oauth2.googleapis.com/token")!,
        channelsEndpoint: URL = URL(string: "https://www.googleapis.com/youtube/v3/channels")!
    ) {
        self.clientID = clientID
        let stripped = clientID.replacingOccurrences(of: ".apps.googleusercontent.com", with: "")
        self.callbackURLScheme = "com.googleusercontent.apps.\(stripped)"
        self.redirectURI = "\(callbackURLScheme):/oauth2redirect"
        self.scopes = scopes
        self.authorizationEndpoint = authorizationEndpoint
        self.tokenEndpoint = tokenEndpoint
        self.channelsEndpoint = channelsEndpoint
    }

    /// Reads the reversed Google OAuth client ID injected into `Info.plist` (`CFBundleURLTypes`).
    public static func fromMainBundle() -> GoogleOAuthConfig? {
        guard let urlTypes = Bundle.main.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]] else {
            return nil
        }
        for entry in urlTypes {
            guard let schemes = entry["CFBundleURLSchemes"] as? [String] else { continue }
            if let reversed = schemes.first(where: { $0.hasPrefix("com.googleusercontent.apps.") && !$0.contains("REPLACE_WITH_CLIENT_ID") }) {
                let prefix = "com.googleusercontent.apps."
                let rawID = String(reversed.dropFirst(prefix.count))
                return GoogleOAuthConfig(clientID: "\(rawID).apps.googleusercontent.com")
            }
        }
        return nil
    }
}

public struct AuthenticatedYouTubeChannel: Sendable, Equatable {
    public let channelID: String
    public let channelTitle: String
    public let credentials: OAuthCredentials

    public init(channelID: String, channelTitle: String, credentials: OAuthCredentials) {
        self.channelID = channelID
        self.channelTitle = channelTitle
        self.credentials = credentials
    }
}

public enum GoogleOAuthError: Error, LocalizedError, Sendable, Equatable {
    case missingClientConfiguration
    case userCancelled
    case stateMismatch
    case missingAuthorizationCode
    case authorizationError(String)
    case tokenExchangeFailed(Int, String)
    case tokenRefreshFailed(Int, String)
    case missingCredentials
    case missingRefreshToken
    case noYouTubeChannelFound
    case channelFetchFailed(Int, String)
    case invalidResponse

    public var errorDescription: String? {
        switch self {
        case .missingClientConfiguration:
            return "Google OAuth Client ID is not configured in this build."
        case .userCancelled:
            return "Sign-in was cancelled or blocked (Error 403: access_denied). If CamSlamm is in Testing mode in Google Cloud Console, add your Google account email under OAuth Consent Screen → Audience → Test users."
        case .stateMismatch:
            return "OAuth security state verification failed. Please try signing in again."
        case .missingAuthorizationCode:
            return "Google did not return an authorization code."
        case .authorizationError(let code):
            return "Google authorization failed (\(code))."
        case .tokenExchangeFailed(let status, _):
            return "Google token exchange failed (HTTP \(status))."
        case .tokenRefreshFailed(let status, _):
            return "Google token refresh failed (HTTP \(status)). Please reconnect your YouTube channel."
        case .missingCredentials:
            return "No saved YouTube credentials found for this profile."
        case .missingRefreshToken:
            return "Google did not return a refresh token. Please sign in again and grant offline access."
        case .noYouTubeChannelFound:
            return "No YouTube channel was found on the selected Google account."
        case .channelFetchFailed(let status, _):
            return "Could not fetch YouTube channel info (HTTP \(status))."
        case .invalidResponse:
            return "Received an unexpected response from Google sign-in."
        }
    }
}

// MARK: - ASWebAuthenticationSession Presentation Context

@MainActor
private final class WindowPresentationContextProvider: NSObject, ASWebAuthenticationPresentationContextProviding {
    private weak var anchorWindow: NSWindow?
    private var fallbackWindow: NSWindow?

    init(preferredWindow: NSWindow?) {
        self.anchorWindow = preferredWindow
        super.init()
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        if let anchorWindow {
            return anchorWindow
        }
        if let visible = NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.windows.first(where: { $0.isVisible }) ?? NSApp.windows.first {
            return visible
        }
        if let fallbackWindow {
            return fallbackWindow
        }
        let created = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 360),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: true
        )
        self.fallbackWindow = created
        return created
    }
}

// MARK: - GoogleOAuthManager

/// Multi-account Google OAuth 2.0 manager using `ASWebAuthenticationSession` + PKCE (`S256`)
/// with reversed client ID custom URI scheme (keeping the 4-entitlement App Sandbox)
/// and per-profile Keychain token isolation.
public final class GoogleOAuthManager: Sendable {
    /// Strongly retains the session AND its (weakly referenced) presentation provider.
    private final class WebAuthSessionBox: @unchecked Sendable {
        let session: ASWebAuthenticationSession
        let provider: AnyObject
        init(session: ASWebAuthenticationSession, provider: AnyObject) {
            self.session = session
            self.provider = provider
        }
    }

    private struct ActiveWebAuthState: Sendable {
        var box: WebAuthSessionBox?
    }

    public let config: GoogleOAuthConfig
    private let credentialStorage: any OAuthCredentialStorage
    private let urlSession: URLSession
    private let activeAuthState = OSAllocatedUnfairLock(initialState: ActiveWebAuthState())

    public init(
        config: GoogleOAuthConfig,
        credentialStorage: any OAuthCredentialStorage = KeychainOAuthCredentialStorage(),
        urlSession: URLSession = .shared
    ) {
        self.config = config
        self.credentialStorage = credentialStorage
        self.urlSession = urlSession
    }

    /// Constructs the Google OAuth 2.0 authorization URL with PKCE `S256`, `state`, and `select_account`.
    public func buildAuthorizationURL(pkce: PKCEPair) -> URL {
        var components = URLComponents(url: config.authorizationEndpoint, resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "client_id", value: config.clientID),
            URLQueryItem(name: "redirect_uri", value: config.redirectURI),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: config.scopes.joined(separator: " ")),
            URLQueryItem(name: "code_challenge", value: pkce.codeChallenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: pkce.state),
            URLQueryItem(name: "access_type", value: "offline"),
            URLQueryItem(name: "prompt", value: "consent select_account")
        ]
        return components.url!
    }

    /// Validates the OAuth callback URL's `state` parameter and extracts the authorization `code`.
    public static func parseCallbackURL(_ callbackURL: URL, expectedState: String) throws -> String {
        guard let components = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false),
              let items = components.queryItems else {
            throw GoogleOAuthError.invalidResponse
        }

        if let errorParam = items.first(where: { $0.name == "error" })?.value {
            if errorParam == "access_denied" {
                throw GoogleOAuthError.userCancelled
            }
            throw GoogleOAuthError.authorizationError(errorParam)
        }

        guard let returnedState = items.first(where: { $0.name == "state" })?.value,
              returnedState == expectedState else {
            throw GoogleOAuthError.stateMismatch
        }

        guard let code = items.first(where: { $0.name == "code" })?.value, !code.isEmpty else {
            throw GoogleOAuthError.missingAuthorizationCode
        }
        return code
    }

    /// Runs the interactive `ASWebAuthenticationSession` flow, exchanges the code for tokens,
    /// queries `channels.list(mine: true)` (supporting Brand Accounts), and persists credentials for `profileID`.
    @MainActor
    public func authorizeProfile(profileID: UUID) async throws -> AuthenticatedYouTubeChannel {
        let rawClient = config.clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        if rawClient.isEmpty
            || rawClient.contains("CONFIGURE_CLIENT_ID")
            || rawClient.contains("REPLACE_WITH_CLIENT_ID") {
            throw GoogleOAuthError.missingClientConfiguration
        }

        let pkce = PKCEGenerator.generate()
        let authURL = buildAuthorizationURL(pkce: pkce)

        let callbackURL = try await startWebAuthSession(url: authURL, callbackScheme: config.callbackURLScheme)
        let code = try Self.parseCallbackURL(callbackURL, expectedState: pkce.state)
        let credentials = try await exchangeAuthorizationCode(code, codeVerifier: pkce.codeVerifier)
        let channel = try await fetchAuthenticatedChannel(accessToken: credentials.accessToken)
        try credentialStorage.save(credentials, forProfileID: profileID)

        return AuthenticatedYouTubeChannel(
            channelID: channel.channelID,
            channelTitle: channel.channelTitle,
            credentials: credentials
        )
    }

    /// Exchanges an OAuth authorization code + PKCE `code_verifier` for access & refresh tokens.
    public func exchangeAuthorizationCode(
        _ code: String,
        codeVerifier: String
    ) async throws -> OAuthCredentials {
        var request = URLRequest(url: config.tokenEndpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Self.formURLEncodedBody([
            ("client_id", config.clientID),
            ("code", code),
            ("code_verifier", codeVerifier),
            ("grant_type", "authorization_code"),
            ("redirect_uri", config.redirectURI)
        ])

        let (data, response) = try await urlSession.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw GoogleOAuthError.invalidResponse
        }
        guard (200...299).contains(http.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw GoogleOAuthError.tokenExchangeFailed(http.statusCode, body)
        }

        let decoded = try JSONDecoder().decode(TokenResponse.self, from: data)
        guard let refreshToken = decoded.refreshToken, !refreshToken.isEmpty else {
            throw GoogleOAuthError.missingRefreshToken
        }

        return OAuthCredentials(
            accessToken: decoded.accessToken,
            refreshToken: refreshToken,
            expiresAt: Date().addingTimeInterval(TimeInterval(decoded.expiresIn))
        )
    }

    /// Returns a valid non-expired access token for `profileID`, automatically refreshing via Keychain if needed.
    public func validAccessToken(forProfileID profileID: UUID, forceRefresh: Bool = false) async throws -> String {
        guard let stored = try credentialStorage.load(forProfileID: profileID) else {
            throw GoogleOAuthError.missingCredentials
        }

        if !forceRefresh && !stored.isExpired {
            return stored.accessToken
        }

        let refreshed = try await refreshAccessToken(using: stored)
        try credentialStorage.save(refreshed, forProfileID: profileID)
        return refreshed.accessToken
    }

    /// Refreshes an expired access token using the stored `refresh_token`.
    public func refreshAccessToken(using existing: OAuthCredentials) async throws -> OAuthCredentials {
        guard !existing.refreshToken.isEmpty else {
            throw GoogleOAuthError.missingRefreshToken
        }

        var request = URLRequest(url: config.tokenEndpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Self.formURLEncodedBody([
            ("client_id", config.clientID),
            ("refresh_token", existing.refreshToken),
            ("grant_type", "refresh_token")
        ])

        let (data, response) = try await urlSession.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw GoogleOAuthError.invalidResponse
        }
        guard (200...299).contains(http.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw GoogleOAuthError.tokenRefreshFailed(http.statusCode, body)
        }

        let decoded = try JSONDecoder().decode(TokenResponse.self, from: data)
        return OAuthCredentials(
            accessToken: decoded.accessToken,
            refreshToken: decoded.refreshToken ?? existing.refreshToken,
            expiresAt: Date().addingTimeInterval(TimeInterval(decoded.expiresIn))
        )
    }

    /// Calls `GET /youtube/v3/channels?part=snippet&mine=true` to identify the signed-in YouTube channel / Brand Account.
    public func fetchAuthenticatedChannel(accessToken: String) async throws -> (channelID: String, channelTitle: String) {
        var components = URLComponents(url: config.channelsEndpoint, resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "part", value: "snippet"),
            URLQueryItem(name: "mine", value: "true")
        ]

        var request = URLRequest(url: components.url!)
        request.httpMethod = "GET"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")

        let (data, response) = try await urlSession.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw GoogleOAuthError.invalidResponse
        }
        guard (200...299).contains(http.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw GoogleOAuthError.channelFetchFailed(http.statusCode, body)
        }

        let decoded = try JSONDecoder().decode(ChannelsListResponse.self, from: data)
        guard let first = decoded.items?.first else {
            throw GoogleOAuthError.noYouTubeChannelFound
        }
        return (first.id, first.snippet.title)
    }

    /// Checks whether `channelID` is already attached to a different `Profile` (useful to warn on duplicate Brand Account links).
    public static func conflictingProfileName(
        forChannelID channelID: String,
        excludingProfileID: UUID,
        in profiles: [Profile]
    ) -> String? {
        profiles.first(where: {
            $0.id != excludingProfileID && $0.youtubeChannel?.channelID == channelID
        })?.name
    }

    public func hasCredentials(forProfileID profileID: UUID) -> Bool {
        (try? credentialStorage.load(forProfileID: profileID)) != nil
    }

    public func disconnectProfile(profileID: UUID) throws {
        try credentialStorage.delete(forProfileID: profileID)
    }

    // MARK: - Private

    /// Builds the Objective-C `ASWebAuthenticationSession.CompletionHandler` in a `nonisolated` context.
    /// In Swift 6 strict concurrency, defining this closure directly inside a `@MainActor` method causes
    /// the compiler to infer `@MainActor` isolation and insert a runtime main-queue assertion, which traps
    /// (`EXC_BREAKPOINT` / `SIGTRAP`) because `ASWebAuthenticationSession` invokes its completion handler
    /// on a background XPC queue.
    private nonisolated static func makeWebAuthCompletionHandler(
        finishOnce: @escaping @Sendable (Result<URL, Error>) -> Void
    ) -> ASWebAuthenticationSession.CompletionHandler {
        { callbackURL, error in
            if let error {
                if let authError = error as? ASWebAuthenticationSessionError,
                   authError.code == .canceledLogin {
                    finishOnce(.failure(GoogleOAuthError.userCancelled))
                } else {
                    finishOnce(.failure(error))
                }
                return
            }
            guard let callbackURL else {
                finishOnce(.failure(GoogleOAuthError.invalidResponse))
                return
            }
            finishOnce(.success(callbackURL))
        }
    }

    @MainActor
    private func startWebAuthSession(url: URL, callbackScheme: String) async throws -> URL {
        // Cancel any previously active web auth session cleanly before starting a new one.
        let staleBox: WebAuthSessionBox? = activeAuthState.withLock { state in
            let prev = state.box
            state.box = nil
            return prev
        }
        staleBox?.session.cancel()

        let preferredWindow = NSApp.keyWindow
            ?? NSApp.mainWindow
            ?? NSApp.windows.first(where: { $0.isVisible && !($0 is NSPanel) })
            ?? NSApp.windows.first(where: { $0.isVisible })
        let provider = WindowPresentationContextProvider(preferredWindow: preferredWindow)
        let resumedGate = OSAllocatedUnfairLock(initialState: false)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let finishOnce: @Sendable (Result<URL, Error>) -> Void = { [weak self] result in
                    let shouldResume = resumedGate.withLock { alreadyResumed -> Bool in
                        if alreadyResumed { return false }
                        alreadyResumed = true
                        return true
                    }
                    guard shouldResume else { return }

                    Task { @MainActor in
                        self?.activeAuthState.withLock { state in
                            state.box = nil
                        }
                        continuation.resume(with: result)
                    }
                }

                let completionHandler = Self.makeWebAuthCompletionHandler(finishOnce: finishOnce)
                let session = ASWebAuthenticationSession(
                    url: url,
                    callbackURLScheme: callbackScheme,
                    completionHandler: completionHandler
                )

                // Strongly retain BOTH `session` and `provider` (since `presentationContextProvider` is weak!)
                // until the completion handler finishes on `@MainActor`.
                session.presentationContextProvider = provider
                session.prefersEphemeralWebBrowserSession = false
                let box = WebAuthSessionBox(session: session, provider: provider)
                self.activeAuthState.withLock { state in
                    state.box = box
                }

                if !session.start() {
                    finishOnce(.failure(GoogleOAuthError.invalidResponse))
                }
            }
        } onCancel: {
            let toCancel: WebAuthSessionBox? = self.activeAuthState.withLock { state in
                let current = state.box
                state.box = nil
                return current
            }
            if let toCancel {
                Task { @MainActor in
                    toCancel.session.cancel()
                }
            }
        }
    }

    private static func formURLEncodedBody(_ pairs: [(String, String)]) -> Data {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+&=")
        let encoded = pairs.map { key, value in
            let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
            let v = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
            return "\(k)=\(v)"
        }.joined(separator: "&")
        return Data(encoded.utf8)
    }
}

// MARK: - Wire DTOs

private struct TokenResponse: Decodable {
    let accessToken: String
    let expiresIn: Int
    let refreshToken: String?
    let tokenType: String?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case expiresIn = "expires_in"
        case refreshToken = "refresh_token"
        case tokenType = "token_type"
    }
}

private struct ChannelsListResponse: Decodable {
    struct Item: Decodable {
        struct Snippet: Decodable {
            let title: String
        }
        let id: String
        let snippet: Snippet
    }
    let items: [Item]?
}
