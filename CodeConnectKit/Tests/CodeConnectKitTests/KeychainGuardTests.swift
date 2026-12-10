import XCTest

@testable import CodeConnectKit

/// The Kit's tests never ask a keychain for anything: a test that builds an `AppModel` and forgets to turn the
/// keychain off would otherwise ask the Mac's login keychain for access, and stop on its dialog.
final class KeychainGuardTests: XCTestCase {
    func testATestOfTheKitStartsWithNoKeychainService() {
        XCTAssertNil(Keychain.service)
        XCTAssertNil(Keychain.load(account: "machines"))
        XCTAssertTrue(Keychain.delete(account: "machines"))
        XCTAssertThrowsError(try Keychain.save(Data(), account: "machines"))
    }

    @MainActor
    func testAnAppModelMadeWithNoCareFindsNoPairing() {
        XCTAssertTrue(AppModel().pairing.machines.isEmpty)
    }
}
