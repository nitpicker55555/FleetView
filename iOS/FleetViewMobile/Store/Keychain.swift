import Foundation
import Security

/// Device tokens, one per paired Mac, keyed by `machine.id`.
///
/// In the Keychain rather than with the rest of what the app keeps: the token is what lets this
/// phone type into every agent on that Mac. `AfterFirstUnlockThisDeviceOnly` — readable once the
/// phone has been unlocked after a restart (so a reconnect in the background works), never synced
/// to iCloud or restored onto another phone, which would then be a second device holding this one's
/// token.
enum Keychain {
    private static let service = "FleetView.deviceToken"

    static func token(for machineId: String) -> String? {
        var query = base(machineId)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    static func setToken(_ token: String, for machineId: String) -> Bool {
        let data = Data(token.utf8)
        let update: [String: Any] = [kSecValueData as String: data]
        let status = SecItemUpdate(base(machineId) as CFDictionary, update as CFDictionary)
        if status == errSecSuccess { return true }
        var add = base(machineId)
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    static func removeToken(for machineId: String) {
        SecItemDelete(base(machineId) as CFDictionary)
    }

    private static func base(_ machineId: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: machineId]
    }
}
