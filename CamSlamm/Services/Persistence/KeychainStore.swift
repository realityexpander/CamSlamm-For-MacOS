import Foundation
import Security

public struct OAuthCredentials: Codable, Sendable, Equatable {
    public var accessToken: String
    public var refreshToken: String
    public var expiresAt: Date

    public init(accessToken: String, refreshToken: String, expiresAt: Date) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
    }

    public var isExpired: Bool {
        Date().addingTimeInterval(60) >= expiresAt
    }
}

public enum KeychainError: Error, Sendable {
    case unexpectedStatus(OSStatus)
    case encodingFailed
}

public enum KeychainStore {
    private static let service = "com.camslamm.app"

    public static func saveOAuthCredentials(_ credentials: OAuthCredentials, forProfileID profileID: UUID) throws {
        let data = try JSONEncoder().encode(credentials)
        try setData(data, account: oauthAccount(for: profileID))
    }

    public static func loadOAuthCredentials(forProfileID profileID: UUID) throws -> OAuthCredentials? {
        guard let data = try getData(account: oauthAccount(for: profileID)) else { return nil }
        return try JSONDecoder().decode(OAuthCredentials.self, from: data)
    }

    public static func deleteOAuthCredentials(forProfileID profileID: UUID) throws {
        try deleteData(account: oauthAccount(for: profileID))
    }

    public static func saveAPIKey(_ key: String, provider: AIImageProvider) throws {
        guard let data = key.data(using: .utf8) else { throw KeychainError.encodingFailed }
        try setData(data, account: apiKeyAccount(for: provider))
    }

    public static func loadAPIKey(for provider: AIImageProvider) throws -> String? {
        guard let data = try getData(account: apiKeyAccount(for: provider)) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public static func deleteAPIKey(for provider: AIImageProvider) throws {
        try deleteData(account: apiKeyAccount(for: provider))
    }

    public static func saveStreamKey(_ key: String, forProfileID profileID: UUID) throws {
        guard let data = key.data(using: .utf8) else { throw KeychainError.encodingFailed }
        try setData(data, account: streamKeyAccount(for: profileID))
    }

    public static func loadStreamKey(forProfileID profileID: UUID) throws -> String? {
        guard let data = try getData(account: streamKeyAccount(for: profileID)) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public static func deleteStreamKey(forProfileID profileID: UUID) throws {
        try deleteData(account: streamKeyAccount(for: profileID))
    }

    public static func saveLocalTrialStartDate(_ date: Date) throws {
        let raw = String(date.timeIntervalSince1970)
        guard let data = raw.data(using: .utf8) else { throw KeychainError.encodingFailed }
        try setData(data, account: localTrialAccount)
    }

    public static func loadLocalTrialStartDate() throws -> Date? {
        guard let data = try getData(account: localTrialAccount),
              let raw = String(data: data, encoding: .utf8),
              let seconds = TimeInterval(raw) else {
            return nil
        }
        return Date(timeIntervalSince1970: seconds)
    }

    // MARK: - Private

    private static let localTrialAccount = "local_trial_start_date_v1"

    private static func oauthAccount(for profileID: UUID) -> String {
        "oauth_\(profileID.uuidString)"
    }

    private static func streamKeyAccount(for profileID: UUID) -> String {
        "rtmp_stream_key_\(profileID.uuidString)"
    }

    private static func apiKeyAccount(for provider: AIImageProvider) -> String {
        switch provider {
        case .gemini: return "byok_gemini_api_key"
        case .openAI: return "byok_openai_api_key"
        }
    }

    private static func setData(_ data: Data, account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]

        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecItemNotFound {
            var newItem = query
            newItem[kSecValueData as String] = data
            newItem[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let addStatus = SecItemAdd(newItem as CFDictionary, nil)
            guard addStatus == errSecSuccess else { throw KeychainError.unexpectedStatus(addStatus) }
        } else if updateStatus != errSecSuccess {
            throw KeychainError.unexpectedStatus(updateStatus)
        }
    }

    private static func getData(account: String) throws -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw KeychainError.unexpectedStatus(status)
        }
        return result as? Data
    }

    private static func deleteData(account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let status = SecItemDelete(query as CFDictionary)
        if status != errSecSuccess && status != errSecItemNotFound {
            throw KeychainError.unexpectedStatus(status)
        }
    }
}
