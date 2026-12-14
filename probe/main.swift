// One synchronizable item in the shared group, in the data-protection keychain: added, read back, deleted.
// Prints each OSStatus; exits 0 only when all three succeed.
import Foundation
import Security

let base: [String: Any] = [
    kSecClass as String: kSecClassGenericPassword,
    kSecAttrService as String: "pb1-probe",
    kSecAttrAccount as String: "pb1-probe-\(UUID().uuidString)",
    kSecAttrAccessGroup as String: "2XL2264MC8.com.codeconnect.shared",
    kSecAttrSynchronizable as String: true,
    kSecUseDataProtectionKeychain as String: true,
]

func said(_ status: OSStatus) -> String {
    "\(status) (\(SecCopyErrorMessageString(status, nil) as String? ?? "?"))"
}

var add = base
add[kSecValueData as String] = Data("probe".utf8)
add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
let added = SecItemAdd(add as CFDictionary, nil)
print("add: \(said(added))")

var query = base
query[kSecReturnData as String] = true
var found: CFTypeRef?
let read = SecItemCopyMatching(query as CFDictionary, &found)
print("read: \(said(read)) value=\((found as? Data).map { String(decoding: $0, as: UTF8.self) } ?? "-")")

let deleted = SecItemDelete(base as CFDictionary)
print("delete: \(said(deleted))")

exit(added == errSecSuccess && read == errSecSuccess && deleted == errSecSuccess ? 0 : 1)
