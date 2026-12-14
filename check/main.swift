// The Mac half of PB-1's two-device check (acceptance b), compiled with the Kit's own SyncedKeychain.swift and
// Keychain.swift, and signed as com.codeconnect.mac with the Developer ID profile. Every command works on the
// service com.codeconnect.synced.check alone, never on the app's store.
//   write    keeps "written on the Mac" under the key "check"
//   read     prints what this Mac holds for "check": the value, "removed", or "nothing"
//   pairing  counts synchronizable items under the pairing service (the iPhone's pairing must never arrive: 0)
//   clean    deletes every item under the check service, on every device it has synced to
import Foundation
import Security

SyncedKeychain.service = "com.codeconnect.synced.check"

func count(_ query: [String: Any]) -> Int {
    var query = query
    query[kSecMatchLimit as String] = kSecMatchLimitAll
    query[kSecReturnAttributes as String] = true
    var found: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &found)
    guard status == errSecSuccess else {
        if status != errSecItemNotFound { print("query: \(status)") }
        return 0
    }
    return (found as? [[String: Any]])?.count ?? 0
}

switch CommandLine.arguments.dropFirst().first {
case "write":
    do {
        try SyncedKeychain.set(Data("written on the Mac".utf8), for: "check")
        print("wrote \"written on the Mac\"")
    } catch {
        print("write failed: \(error.localizedDescription)")
        exit(1)
    }
case "read":
    switch SyncedKeychain.entry("check") {
    case .value(let data)?: print("value: \(String(decoding: data, as: UTF8.self))")
    case .removed?: print("removed")
    case nil: print("nothing")
    }
case "pairing":
    print("synchronizable pairing items: \(count([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.codeconnect.pairing", kSecAttrSynchronizable as String: true, kSecUseDataProtectionKeychain as String: true]))")
case "clean":
    let status = SecItemDelete([
        kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.codeconnect.synced.check",
        kSecAttrSynchronizable as String: kSecAttrSynchronizableAny, kSecUseDataProtectionKeychain as String: true,
    ] as CFDictionary)
    print("clean: \(status)")
default:
    print("usage: SyncCheck write|read|pairing|clean")
    exit(2)
}
