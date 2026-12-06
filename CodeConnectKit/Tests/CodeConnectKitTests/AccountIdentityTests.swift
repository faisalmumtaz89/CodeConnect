import XCTest
@testable import CodeConnectKit

final class AccountIdentityTests: XCTestCase {
    func testPlacementContainsOnlyAddedAccounts() throws {
        let book = AccountBook(accounts: [], active: [])
        XCTAssertTrue(book.placement(for: .qwenCode).rows.isEmpty)
    }

    func testClaudeTitleFollowsTheVerifiedPerson() throws {
        func row(_ liveID: String) throws -> AgentAccount {
            let frame = """
            {"id":"work","agent":"claude","label":"Work","provider_id":"one","email":"saved@example.test",
            "facts":{"provider_id":"\(liveID)","email":"live@example.test","read_at":"today"}}
            """
            return try JSONDecoder().decode(AgentAccount.self, from: Data(frame.utf8))
        }
        let matched = try row("one")
        XCTAssertEqual(matched.displayName, "live@example.test")
        XCTAssertFalse(matched.reconnectRequired)
        let changed = try row("two")
        XCTAssertEqual(changed.displayName, "saved@example.test")
        XCTAssertTrue(changed.reconnectRequired)
    }
}
