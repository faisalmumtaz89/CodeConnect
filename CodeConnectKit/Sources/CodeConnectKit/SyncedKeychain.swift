import Foundation
import Security

/// The store the Mac and iPhone apps share through iCloud Keychain: what one of the person's devices writes, the
/// others read. Items are kept in the group both apps hold, synchronizable, in the data-protection keychain (on the
/// Mac too), and readable after the device's first unlock, never `ThisDeviceOnly`. A removal is written as a removal
/// marker, never as a delete, so absence only ever means "not here yet": a device that has not synced a key finds
/// nothing and clears nothing. The pairing token is not kept here: `Keychain` keeps it on its device.
public enum SyncedKeychain {
    public enum Entry: Equatable {
        case value(Data)
        case removed
    }

    /// The group both apps' entitlements name, `$(AppIdentifierPrefix)com.codeconnect.shared`, for team 2XL2264MC8.
    static let group = "2XL2264MC8.com.codeconnect.shared"

    #if DEBUG
        /// Test seam: the service every item is kept under, so a test run keeps its items apart from the app's.
        nonisolated(unsafe) public static var service = "com.codeconnect.synced"
    #else
        private static let service = "com.codeconnect.synced"
    #endif

    /// The description a removal marker carries; a value carries `value`.
    private static let removedKind = "removed"

    private static func item(_ key: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecAttrAccessGroup as String: group,
            kSecAttrSynchronizable as String: true,
            kSecUseDataProtectionKeychain as String: true,
        ]
    }

    /// The key's value, `.removed` once a removal marker is written for it, or nil when this device holds neither
    /// (never written, not synced here yet, or the keychain cannot be read).
    public static func entry(_ key: String) -> Entry? {
        var query = item(key)
        query[kSecReturnData as String] = true
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var found: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &found) == errSecSuccess,
            let attributes = found as? [String: Any]
        else { return nil }
        if attributes[kSecAttrDescription as String] as? String == removedKind { return .removed }
        return (attributes[kSecValueData as String] as? Data).map(Entry.value)
    }

    public static func set(_ value: Data, for key: String) throws {
        try write(key, value: value, kind: "value")
    }

    /// Writes the key's removal marker, whether or not this device holds the key.
    public static func remove(_ key: String) throws {
        try write(key, value: Data(), kind: removedKind)
    }

    private static func write(_ key: String, value: Data, kind: String) throws {
        let attributes: [String: Any] = [
            kSecValueData as String: value,
            kSecAttrDescription as String: kind,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        let updated = SecItemUpdate(item(key) as CFDictionary, attributes as CFDictionary)
        if updated == errSecSuccess { return }
        guard updated == errSecItemNotFound else { throw Keychain.Failure.status(updated) }
        let added = SecItemAdd(item(key).merging(attributes) { _, new in new } as CFDictionary, nil)
        guard added == errSecSuccess else { throw Keychain.Failure.status(added) }
    }
}
