import XCTest
@testable import CodeConnectKit

final class AccountLoginTests: XCTestCase {
    @MainActor
    func testOnlyTheStartingRequestCanFinishTheLogin() async throws {
        let connection = DaemonConnection()
        connection.simulateCapabilitiesForTesting(Capabilities(), minor: 84)
        var sent: [ClientMessage] = []
        connection.sendStub = { sent.append($0) }
        let login = connection.startAccountLogin(agent: .antigravity, label: "")
        let id = login.requestID
        func receive(_ json: String) throws {
            connection.injectForTesting(try JSONDecoder().decode(ServerMessage.self, from: Data(json.utf8)))
        }
        try receive(#"{"type":"accounts","accounts":[],"active":[]}"#)
        try receive(#"{"type":"account_login_started","request_id":"\#(id)","link":"https://example.test/login","needs_code":true,"hint":"Paste the code."}"#)
        var events = login.events.makeAsyncIterator()
        guard case .started(_, true, _, nil) = try await events.next() else { return XCTFail("missing link") }
        try await connection.submitAccountLoginCode("first", requestID: id)
        try receive(#"{"type":"account_login_started","request_id":"\#(id)","link":"https://example.test/login","needs_code":true,"hint":"This URL belongs to another sign-in."}"#)
        guard case let .started(link, true, hint, nil) = try await events.next() else {
            return XCTFail("missing retry prompt")
        }
        XCTAssertEqual(link.absoluteString, "https://example.test/login")
        XCTAssertEqual(hint, "This URL belongs to another sign-in.")
        try await connection.submitAccountLoginCode("corrected", requestID: id)
        try receive(#"{"type":"accounts","request_id":"\#(id)","signed_in_account_id":"new","accounts":[{"id":"new","agent":"antigravity","label":"","email":"user@example.test","signed_in":true,"provider_id":"subject"}],"active":[]}"#)
        guard case .finished("new", _) = try await events.next() else { return XCTFail("missing row") }
        let end = try await events.next()
        XCTAssertNil(end)
        XCTAssertEqual(sent.count, 3)
    }

    @MainActor
    func testMissingIdentityRefusesACorrelatedFinishedRow() async throws {
        let connection = DaemonConnection()
        connection.simulateCapabilitiesForTesting(Capabilities(), minor: 84)
        connection.sendStub = { _ in }
        let login = connection.startAccountLogin(agent: .antigravity, label: "")
        let json = #"{"type":"accounts","request_id":"\#(login.requestID)","signed_in_account_id":"new","accounts":[{"id":"new","agent":"antigravity","label":"","signed_in":true}],"active":[]}"#
        connection.injectForTesting(try JSONDecoder().decode(ServerMessage.self, from: Data(json.utf8)))
        var events = login.events.makeAsyncIterator()
        do {
            _ = try await events.next()
            XCTFail("expected an unverified row to fail")
        } catch let error as ConnectionError {
            guard case .transport = error else { return XCTFail("unexpected error") }
        }
    }

    @MainActor
    func testCancelBeforeTheFirstLinkReceivesTheCorrelatedRefusal() async throws {
        let connection = DaemonConnection()
        connection.simulateCapabilitiesForTesting(Capabilities(), minor: 84)
        var sent: [ClientMessage] = []
        connection.sendStub = { sent.append($0) }
        let login = connection.reconnectAccountLogin(accountID: "existing")
        try await connection.cancelAccountLogin(requestID: login.requestID)
        guard case .cancelAccountLogin(login.requestID) = sent.last else { return XCTFail("missing cancel") }
        connection.injectForTesting(.accountsRefused(requestID: login.requestID, code: "login_cancelled", message: "Sign-in cancelled."))
        var iterator = login.events.makeAsyncIterator()
        do {
            _ = try await iterator.next()
            XCTFail("expected refusal")
        } catch let refusal as AccountsRefusal {
            XCTAssertEqual(refusal.code, "login_cancelled")
        }
    }
}
