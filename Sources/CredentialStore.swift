import Foundation
import Security

/// Saves the Apple ID email + password so SnoopGet can sign back in by itself.
/// Uses the iOS keychain; if that's unavailable (common for LiveContainer
/// guests) it falls back to a protected file inside the app's sandbox.
enum CredentialStore {
    struct Credentials: Codable { var email: String; var password: String }

    private static let service = "com.snooptools.snoopget.appleid"
    private static let account = "default"

    private static var fallbackURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("saved-login.json")
    }

    private static var baseQuery: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    static func save(_ c: Credentials) {
        guard let data = try? JSONEncoder().encode(c) else { return }
        SecItemDelete(baseQuery as CFDictionary)
        var add = baseQuery
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        if SecItemAdd(add as CFDictionary, nil) == errSecSuccess {
            try? FileManager.default.removeItem(at: fallbackURL)
            return
        }
        try? data.write(to: fallbackURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    static func load() -> Credentials? {
        var q = baseQuery
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        if SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
           let data = out as? Data,
           let c = try? JSONDecoder().decode(Credentials.self, from: data) {
            return c
        }
        if let data = try? Data(contentsOf: fallbackURL) {
            return try? JSONDecoder().decode(Credentials.self, from: data)
        }
        return nil
    }

    static func clear() {
        SecItemDelete(baseQuery as CFDictionary)
        try? FileManager.default.removeItem(at: fallbackURL)
    }
}
