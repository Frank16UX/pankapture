import Foundation
import Security
import Synchronization

/// The Mac's device token for a sharing site, in the login Keychain (PRD
/// SH-1; SHARING §11). One generic password per site origin. Like the AI
/// keys (ADR-41), reading it may prompt after the app is rebuilt, so
/// `hasToken(for:)` reads attributes only and the secret is read once per
/// launch, when a request is about to be made.
public enum DeviceTokenStore {
    static let service = "com.franklinperez.Pankapture.sharing"

    private static let cache = Mutex<[String: String]>([:])
    private static let readLock = Mutex(())

    /// "https://videos.example.com": the account name for `site`.
    public static func account(for site: URL) -> String {
        var components = URLComponents()
        components.scheme = site.scheme?.lowercased()
        components.host = site.host?.lowercased()
        components.port = site.port
        return components.string ?? site.absoluteString
    }

    /// Whether this Mac is signed in to `site`, without reading the token.
    public static func hasToken(for site: URL) -> Bool {
        let account = account(for: site)
        if cache.withLock({ $0[account] }) != nil { return true }
        var query = baseQuery(account)
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
    }

    /// The token; may ask for the Keychain password, so call it off the main actor.
    public static func token(for site: URL) -> String? {
        let account = account(for: site)
        if let cached = cache.withLock({ $0[account] }) { return cached }
        return readLock.withLock { _ in
            if let cached = cache.withLock({ $0[account] }) { return cached }
            var query = baseQuery(account)
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var item: CFTypeRef?
            guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
                  let data = item as? Data, let token = String(data: data, encoding: .utf8), !token.isEmpty else { return nil }
            cache.withLock { $0[account] = token }
            return token
        }
    }

    /// Saves `token`, replacing any earlier one, so this build owns the item.
    public static func setToken(_ token: String, for site: URL) throws {
        let account = account(for: site)
        SecItemDelete(baseQuery(account) as CFDictionary)
        var item = baseQuery(account)
        item[kSecValueData as String] = Data(token.utf8)
        item[kSecAttrLabel as String] = "Pankapture sharing (\(account))"
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else {
            cache.withLock { $0[account] = nil }
            throw KeychainError(status: status)
        }
        cache.withLock { $0[account] = token }
    }

    public static func deleteToken(for site: URL) {
        let account = account(for: site)
        SecItemDelete(baseQuery(account) as CFDictionary)
        cache.withLock { $0[account] = nil }
    }

    private static func baseQuery(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    public struct KeychainError: LocalizedError {
        public let status: OSStatus

        public var errorDescription: String? {
            let message = SecCopyErrorMessageString(status, nil) as String? ?? "status \(status)"
            return "The sign-in couldn't be saved in the Keychain: \(message)"
        }
    }
}
