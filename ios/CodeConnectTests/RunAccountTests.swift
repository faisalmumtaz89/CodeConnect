import XCTest

@testable import CodeConnectKit

final class RunAccountTests: XCTestCase {

    private func wire(_ name: String) throws -> [String: JSONValue] {
        let url = try XCTUnwrap(Bundle(for: type(of: self)).url(forResource: name, withExtension: "json"))
        return try XCTUnwrap(try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url)).objectValue)
    }

    private func decoded(_ value: JSONValue) throws -> SessionSummary {
        try JSONDecoder().decode(SessionSummary.self, from: Data(value.canonicalJSONString.utf8))
    }

    func testARunCodeConnectStartedNamesItsAccount() throws {
        let run = try decoded(try XCTUnwrap(try wire("codex-settings-wire")["session_codex_live"]))
        let account = try XCTUnwrap(run.account)
        XCTAssertEqual(account.id, "fixture-codex")
        XCTAssertEqual(account.label, "Personal")
    }

    func testAnOlderDaemonsRunNamesNoAccount() throws {
        let sessions = try XCTUnwrap(try wire("restart-link-state-wire")["before_restart"]?["sessions"]?.arrayValue)
        XCTAssertFalse(sessions.isEmpty)
        for value in sessions { XCTAssertNil(try decoded(value).account) }
    }

    /// **Where a move stands** (`switching`), listing by listing across the daemon's recorded moves: moved while the
    /// person's message ends the run's process and starts the next, gone once that one is linked; failed while a
    /// refused start stands, gone once a message has started it.
    func testEachListingSaysWhereTheMoveStands() throws {
        func states(_ resource: String) throws -> [RunSwitching?] {
            let url = try XCTUnwrap(Bundle(for: type(of: self)).url(forResource: resource, withExtension: "json"))
            let frames = try XCTUnwrap(try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url)).arrayValue)
            return try frames.compactMap { $0["sessions"]?[0] }.map { try decoded($0).switching }
        }
        XCTAssertEqual(try states("switch-codex-wire"), [.moved, .moved, nil])
        XCTAssertEqual(
            try states("switch-failed-then-recovered-claude-wire"),
            [.moved, .moved, .failed, .failed, .failed, nil, nil, nil, nil])
    }
}
