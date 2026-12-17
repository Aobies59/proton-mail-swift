import Foundation
import Security

/// What is kept between launches so the user doesn't log in every time.
/// Same idea as the official Bridge vault: tokens plus the salted key
/// passphrase (never the login password).
struct StoredSession: Codable {
    var uid: String
    var accessToken: String
    var refreshToken: String
    var username: String
    var keyPassphrases: [String: String] // user key ID -> base64 salted passphrase
}

enum Keychain {
    private static let service = "com.aobies.protonmailswift"

    static func load() -> StoredSession? {
        guard let data = loadData(account: "session") else { return nil }
        return try? JSONDecoder().decode(StoredSession.self, from: data)
    }

    static func save(_ s: StoredSession) {
        guard let data = try? JSONEncoder().encode(s) else { return }
        saveData(data, account: "session")
    }

    static func delete() { deleteData(account: "session") }

    // MARK: Raw items

    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    static func loadData(account: String) -> Data? {
        var q = query(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess else { return nil }
        return out as? Data
    }

    static func saveData(_ data: Data, account: String) {
        let q = query(account)
        if SecItemUpdate(q as CFDictionary, [kSecValueData as String: data] as CFDictionary) == errSecItemNotFound {
            var add = q
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            SecItemAdd(add as CFDictionary, nil)
        }
    }

    static func deleteData(account: String) { SecItemDelete(query(account) as CFDictionary) }
}
