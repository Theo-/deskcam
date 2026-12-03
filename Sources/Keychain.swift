import Foundation
import Security
import os

private let log = Logger(subsystem: "com.local.desktopcam", category: "keychain")

/// Stores the Nanit session tokens in the login keychain. The password is never stored.
enum Keychain {
    private static let service = "com.local.nanitdesktop"
    private static let account = "session"

    static func loadTokens() -> NanitTokens? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return try? JSONDecoder().decode(NanitTokens.self, from: data)
    }

    static func save(_ tokens: NanitTokens) {
        guard let data = try? JSONEncoder().encode(tokens) else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        var status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status != errSecSuccess {
            // An item written by an earlier build of the app cannot always be updated in place
            // (a locally signed app looks like a different app after every rebuild). Replace it,
            // otherwise a stale token stays behind and the next launch is signed out.
            SecItemDelete(query as CFDictionary)
            var add = query
            add[kSecValueData as String] = data
            status = SecItemAdd(add as CFDictionary, nil)
        }
        if status != errSecSuccess {
            log.error("could not save session to the keychain (status \(status))")
        }
    }

    static func clear() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
