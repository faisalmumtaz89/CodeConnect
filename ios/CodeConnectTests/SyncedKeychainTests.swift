import Security
import XCTest

@testable import CodeConnect
@testable import CodeConnectKit

/// The store both apps share through iCloud Keychain. Every test runs under a service of its own, so what the
/// simulator holds under the app's service is never touched, and deletes every item it made.
@MainActor
final class SyncedKeychainTests: XCTestCase {
    /// Every item a run made, removal markers included: synchronizable, in the shared group.
    private func runItems(_ service: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccessGroup as String: SyncedKeychain.group,
            kSecAttrSynchronizable as String: true,
            kSecUseDataProtectionKeychain as String: true,
        ]
    }

    /// Skipped rather than failed only where the build has no entitlement for the shared group (unsigned,
    /// `-34018`): each assertion needs an item to have really been stored there. Any other Keychain error fails.
    private func useRunService() throws -> String {
        let previous = SyncedKeychain.service
        let service = "com.codeconnect.synced.run-\(UUID().uuidString)"
        SyncedKeychain.service = service
        addTeardownBlock {
            SecItemDelete(self.runItems(service) as CFDictionary)
            SyncedKeychain.service = previous
        }
        do {
            try SyncedKeychain.set(Data(), for: "probe")
        } catch Keychain.Failure.status(errSecMissingEntitlement) {
            throw XCTSkip("this build has no Keychain entitlement for the shared group (unsigned)")
        }
        SecItemDelete(runItems(service) as CFDictionary)
        return service
    }

    /// The item as the keychain holds it, read straight through Security.
    private func stored(_ service: String, key: String) -> [String: Any]? {
        var query = runItems(service)
        query[kSecAttrAccount as String] = key
        query[kSecReturnAttributes as String] = true
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess else { return nil }
        return item as? [String: Any]
    }

    func testAValueIsKeptAndTheLaterWriteWins() throws {
        _ = try useRunService()
        XCTAssertNil(SyncedKeychain.entry("e2b.key"), "a key never written is unknown here")
        try SyncedKeychain.set(Data("first".utf8), for: "e2b.key")
        XCTAssertEqual(SyncedKeychain.entry("e2b.key"), .value(Data("first".utf8)))
        try SyncedKeychain.set(Data("second".utf8), for: "e2b.key")
        XCTAssertEqual(SyncedKeychain.entry("e2b.key"), .value(Data("second".utf8)))
    }

    /// A removal stays in the keychain as a marker, so it reaches every device as a removal; a key a device has
    /// not synced yet reads as unknown, never as removed.
    func testARemovalIsKeptAsAMarkerNotDeleted() throws {
        let service = try useRunService()
        try SyncedKeychain.set(Data("secret".utf8), for: "sandbox.one")
        try SyncedKeychain.remove("sandbox.one")
        XCTAssertEqual(SyncedKeychain.entry("sandbox.one"), .removed)
        XCTAssertNotNil(stored(service, key: "sandbox.one"), "the marker is an item that syncs")
        XCTAssertEqual(stored(service, key: "sandbox.one")?[kSecValueData as String] as? Data, Data(),
                       "the marker holds no value")

        try SyncedKeychain.remove("sandbox.two")
        XCTAssertEqual(SyncedKeychain.entry("sandbox.two"), .removed, "a key this device never held is still removed")

        try SyncedKeychain.set(Data("again".utf8), for: "sandbox.one")
        XCTAssertEqual(SyncedKeychain.entry("sandbox.one"), .value(Data("again".utf8)), "a later write wins over the marker")
    }

    /// What makes it reach the person's other devices: synchronizable, readable after first unlock (not
    /// `ThisDeviceOnly`), in the group both apps hold.
    func testItemsSyncInTheSharedGroup() throws {
        let service = try useRunService()
        try SyncedKeychain.set(Data("cap".utf8), for: "cap")
        try SyncedKeychain.remove("default")
        for key in ["cap", "default"] {
            let item = try XCTUnwrap(stored(service, key: key), key)
            XCTAssertEqual(item[kSecAttrSynchronizable as String] as? Bool, true, key)
            XCTAssertEqual(item[kSecAttrAccessible as String] as? String, kSecAttrAccessibleAfterFirstUnlock as String, key)
            XCTAssertEqual(item[kSecAttrAccessGroup as String] as? String, "2XL2264MC8.com.codeconnect.shared", key)
        }
    }

    /// The pairing token stays where it always was: `Keychain` names no group, so it goes to the app's own, on this
    /// device only, never into the group the person's devices share.
    func testThePairingStaysOutOfTheSharedGroup() throws {
        let previous = Keychain.service
        let service = "com.codeconnect.pairing.run-\(UUID().uuidString)"
        let item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "token",
        ]
        Keychain.service = service
        addTeardownBlock {
            SecItemDelete(item as CFDictionary)
            Keychain.service = previous
        }
        try Keychain.save(Data("token".utf8), account: "token")
        var query = item
        query[kSecReturnAttributes as String] = true
        var found: CFTypeRef?
        XCTAssertEqual(SecItemCopyMatching(query as CFDictionary, &found), errSecSuccess)
        let attributes = try XCTUnwrap(found as? [String: Any])
        XCTAssertNotEqual(attributes[kSecAttrAccessGroup as String] as? String, SyncedKeychain.group)
        XCTAssertEqual(
            attributes[kSecAttrAccessible as String] as? String, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        XCTAssertNotEqual(attributes[kSecAttrSynchronizable as String] as? Bool, true)
    }

    /// The iPhone half of the two-device check, on the person's own iPhone once the Mac's check app has written its
    /// item: skipped unless `CC_SYNC_CHECK` is set (`TEST_RUNNER_CC_SYNC_CHECK=1`). The Mac's item is here, no
    /// pairing item has synced here, and the removal written here is what the Mac reads next.
    func testTheMacsItemArrivesAndItsRemovalGoesBack() throws {
        guard ProcessInfo.processInfo.environment["CC_SYNC_CHECK"] != nil else {
            throw XCTSkip("the two-device check runs on the person's own iPhone, with CC_SYNC_CHECK set")
        }
        // Nothing is written here unless the Mac's item has arrived.
        continueAfterFailure = false
        let previous = SyncedKeychain.service
        SyncedKeychain.service = "com.codeconnect.synced.check"
        addTeardownBlock { SyncedKeychain.service = previous }
        XCTAssertEqual(SyncedKeychain.entry("check"), .value(Data("written on the Mac".utf8)), "the Mac's item is here")
        let pairing: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.codeconnect.pairing",
            kSecAttrSynchronizable as String: true,
        ]
        XCTAssertEqual(SecItemCopyMatching(pairing as CFDictionary, nil), errSecItemNotFound, "no pairing item syncs")
        try SyncedKeychain.remove("check")
        XCTAssertEqual(SyncedKeychain.entry("check"), .removed)
    }
}
