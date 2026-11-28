import XCTest

@testable import CodeConnectKit

/// The ask to start sessions as the Mac words and answers it (Release 3, 49): its heading, buttons and trail, the
/// receipt of a commit git refused, the answers it takes on either agent, and its edits kept only while it waits.
@MainActor
final class StartAskTests: XCTestCase {

    private func wire() throws -> [String: JSONValue] {
        let url = try XCTUnwrap(Bundle(for: type(of: self)).url(forResource: "r3-start-ask", withExtension: "json"))
        return try XCTUnwrap(try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url)).objectValue)
    }

    private func event(_ key: String) throws -> Event {
        let value = try XCTUnwrap(try wire()[key], "no \(key) in r3-start-ask.json")
        return try JSONDecoder().decode(Event.self, from: Data(value.canonicalJSONString.utf8))
    }

    private func ask(_ key: String) throws -> StartAsk {
        try XCTUnwrap(StartAsk(card: try XCTUnwrap(try event(key).approvalCard)))
    }

    func testTheAsksWords() throws {
        XCTAssertEqual(StartAskWords.heading(2), "Start 2 sessions?")
        XCTAssertEqual(StartAskWords.heading(1), "Start 1 session?")
        XCTAssertEqual(StartAskWords.start(2), "Start 2 Sessions")
        XCTAssertEqual(StartAskWords.start(1), "Start 1 Session")
        XCTAssertEqual(StartAskWords.keep, "Keep in This Session")
        XCTAssertEqual(StartAskWords.sayInstead, "Or say what to do instead…")
        XCTAssertEqual(
            StartAskWords.trail(try ask("card_with_commit_trail").trail), "Start commits 1 changed file on cc/settings first")
        XCTAssertEqual(
            StartAskWords.trail(.commit(files: 2, branch: "cc/settings")), "Start commits 2 changed files on cc/settings first")
        XCTAssertEqual(StartAskWords.trail(try ask("card_with_from_trail").trail), "Starts from cc/settings")
    }

    /// git refused the commit: the closed card says nothing started, and why, in the trail's place.
    func testARefusedCommitsReceiptSaysNothingStarted() throws {
        XCTAssertEqual(
            try event("refused_commit_resolved").approvalOutcome?.decisionLabel, "Nothing started · hook says no")
        XCTAssertEqual(try event("resolved_after_start").approvalOutcome?.decisionLabel, "Started")
    }

    /// Start, Keep in This Session and words go to the ask on a Codex main as on a Claude one; nothing else answers it,
    /// and Start answers nothing else.
    func testTheAskTakesItsOwnAnswersOnEitherAgent() throws {
        let rows = try ask("card_with_commit_trail").rows
        for agent in [AgentKind.claude, .codex] {
            for decision in [AnswerDecision.start(rows), .deny, .text("Do it yourself, smaller.")] {
                XCTAssertNil(
                    AppModel.decisionMismatch(decision: decision, agent: agent, answersApprovalsByHook: true, isStartAsk: true),
                    "\(decision) on \(agent)")
            }
            XCTAssertNotNil(AppModel.decisionMismatch(decision: .allow, agent: agent, isStartAsk: true))
            XCTAssertNotNil(AppModel.decisionMismatch(decision: .start(rows), agent: agent, answersApprovalsByHook: true))
        }
        // Every other card keeps its own rules: a Deny on a Codex approval is still refused.
        XCTAssertNotNil(AppModel.decisionMismatch(decision: .deny, agent: .codex))
    }

    /// An ask's edits are kept while it waits and dropped once it is answered or closed.
    func testAnAsksEditsGoWithIt() throws {
        let drafts = RunDrafts()
        drafts.starts["waiting"] = try ask("card_with_commit_trail")
        drafts.starts["answered"] = try ask("card_with_from_trail")
        drafts.keep(waiting: ["waiting"])
        XCTAssertEqual(Array(drafts.starts.keys), ["waiting"])
    }
}
