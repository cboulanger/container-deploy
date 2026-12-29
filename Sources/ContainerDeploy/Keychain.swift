import DeployCore
import Foundation
import Security

/// Passwords for sudo in the login keychain, one for each server. macOS lets only this app read them without asking
enum Keychain {
    private static func query(_ host: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "Container Deploy sudo", kSecAttrAccount as String: host]
    }

    /// Does not read the password, so macOS never asks
    static func has(_ host: String) -> Bool {
        var search = query(host)
        search[kSecReturnAttributes as String] = true
        return SecItemCopyMatching(search as CFDictionary, nil) == errSecSuccess
    }

    /// macOS may ask first, for example after the app was built again. This waits for the answer
    static func read(_ host: String) throws -> String {
        var search = query(host)
        search[kSecReturnData as String] = true
        var found: CFTypeRef?
        let status = SecItemCopyMatching(search as CFDictionary, &found)
        guard status == errSecSuccess, let data = found as? Data, let password = String(data: data, encoding: .utf8) else { throw failure("read", status) }
        return password
    }

    static func save(_ password: String, for host: String) throws {
        try remove(host)
        var item = query(host)
        item[kSecAttrLabel as String] = "Container Deploy: sudo on \(host)"
        item[kSecValueData as String] = Data(password.utf8)
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else { throw failure("save", status) }
    }

    static func remove(_ host: String) throws {
        let status = SecItemDelete(query(host) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw failure("remove", status) }
    }

    private static func failure(_ action: String, _ status: OSStatus) -> DeployError {
        DeployError("The keychain could not \(action) the password: \(SecCopyErrorMessageString(status, nil) as String? ?? String(status))")
    }
}
