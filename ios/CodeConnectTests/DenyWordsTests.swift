@testable import CodeConnectKit
import CryptoKit
import XCTest

/// Release 4: words typed on a Deny whose agent's denial carries none (a Codex MCP card's `decline`, Antigravity's
/// `reject_once`) go to the session as its next message, once the Deny is applied, one message per card.
@MainActor
final class DenyWordsTests: XCTestCase {
    private let uid = "01K1B3XQ8ZC0DE5FGH7JKMNPQR"

    private func card(_ tool: String, _ input: [String: JSONValue], id: String = "r1") throws -> ApprovalCard {
        let text = "\(tool)\n\(JSONValue.object(input).canonicalJSONString)"
        let hash = SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
        let object: [String: JSONValue] = [
            "request_id": .string(id), "payload_hash": .string(hash), "tool_name": .string(tool),
            "tool_input": .object(input), "display_text": .string(text),
        ]
        return try JSONDecoder().decode(ApprovalCard.self, from: Data(JSONValue.object(object).canonicalJSONString.utf8))
    }

    private func mcpCard(id: String = "r1") throws -> ApprovalCard {
        try card(
            "MCP tool",
            [
                "tool": .string("create_issue"), "server": .string("github"), "message": .string(""),
                "arguments": .object([:]),
                "options": .array(["accept", "decline"].map { .object(["id": .string($0), "label": .string($0)]) }),
            ], id: id)
    }

    // MARK: The split

    func testADenysWordsAreSplitOffWhereTheDenialCarriesNone() throws {
        let words = "Use the tests in Tests/ instead."
        let mcp = try mcpCard()
        XCTAssertTrue(AppModel.wire(.text(words), card: mcp, agent: .codex) == (.optionId("decline"), words))
        let bash = try card("Bash", ["command": .string("rm -rf build")])
        XCTAssertTrue(AppModel.wire(.text(words), card: bash, agent: .antigravity) == (.deny, words))
    }

    func testOtherDenialsKeepTheirWords() throws {
        let words = "Use the tests."
        let bash = try card("Bash", ["command": .string("rm -rf build")])
        // Claude's denial carries them.
        XCTAssertTrue(AppModel.wire(.text(words), card: bash, agent: .claude) == (.text(words), nil))
        // Antigravity's ask to start sessions takes them as its own answer.
        let ask = try card(StartAsk.toolName, ["sessions": .array([])])
        XCTAssertTrue(AppModel.wire(.text(words), card: ask, agent: .antigravity) == (.text(words), nil))
        // A Codex card answered by its numbered options takes no words: the mismatch check still refuses them.
        let command = try card("command", ["command": .string("ls")])
        XCTAssertTrue(AppModel.wire(.text(words), card: command, agent: .codex) == (.text(words), nil))
    }

    // MARK: Through the model

    private final class Sent {
        var texts: [String] = []
        var composeIDs: [String] = []
    }

    /// A model with one session of `agent`, whose answers the stub applies (or refuses), and whose sends it records.
    private func model(agent: String, applies: Bool = true) async throws -> (AppModel, Sent) {
        let model = AppModel(
            cache: EventCache(),
            codexSpentLedger: CodexSpentLedger(defaults: UserDefaults(suiteName: "cc.tests.\(UUID().uuidString)")!))
        model.connection.simulateConnectedForTesting()
        let codex = agent == "codex"
        model.connection.simulateCapabilitiesForTesting(
            Capabilities(
                canApproveReliably: true, sendText: true,
                extra: codex ? ["codex_compose": .bool(true)] : ["hook_only_approvals": .bool(true)]),
            minor: 19)
        model.connection.injectForTesting(.sessions([try summary(agent: agent)]))
        try await XCTUnwrap(model.statesForTesting[uid]).settleForTesting()
        let sent = Sent()
        model.connection.sendStub = { [weak connection = model.connection] message in
            switch message {
            case .answer(let requestID, _, let decision, _):
                guard applies else { throw ConnectionError.notConnected }
                connection?.injectForTesting(
                    .answerResult(
                        requestID: requestID,
                        result: .applied(
                            outcome: AnswerOutcome(
                                requestID: requestID, sessionID: "cc-1", decision: decision, resolvedBy: .phone,
                                appliedVia: .hookReturn, resolvedAt: "2026-09-04T21:32:00.000Z", detail: nil))))
            case .compose(let session, let requestID, let text, _, _):
                sent.composeIDs.append(requestID)
                sent.texts.append(text)
                connection?.injectForTesting(
                    .composeResult(sessionID: session, requestID: requestID, result: .started(turnID: "turn-9")))
            default:
                break
            }
        }
        model.connection.sendTextStub = { _, text in
            sent.texts.append(text)
            return .sent(matched: "work")
        }
        return (model, sent)
    }

    /// The session as ccd lists it: a Codex run with its link, an Antigravity one with none, and any cards it waits on.
    private func summary(agent: String, pending: [String] = []) throws -> SessionSummary {
        let link = agent == "codex" ? #","codex_link":"subscribed""# : ""
        let cards = pending.enumerated().map { #"{"request_id":"\#($1)","seq":\#($0 + 2)}"# }.joined(separator: ",")
        return try JSONDecoder().decode(
            SessionSummary.self,
            from: Data(
                #"{"session_uid":"\#(uid)","session_id":"cc-1","cwd":"/work","project_label":"work","lifecycle":"live","link":"attached","last_seq":1,"created_at":"2026-09-04T21:31:59.000Z","updated_at":"2026-09-04T21:31:59.000Z","blocked_on":[],"pending":[\#(cards)],"agent":"\#(agent)"\#(link)}"#
                    .utf8))
    }

    private func item(_ card: ApprovalCard) -> ApprovalItem {
        ApprovalItem(card: card, requestedAt: Date(), sessionKey: uid, outcome: nil, codexResolution: nil, risk: nil)
    }

    /// The follow-up runs after `answer` returns; give it the moments it takes.
    private func settle(until done: () -> Bool) async {
        for _ in 0..<40 where !done() { try? await Task.sleep(for: .milliseconds(50)) }
    }

    func testAnAntigravityDenysWordsArriveAsTheNextMessage() async throws {
        let (model, sent) = try await model(agent: "antigravity")
        let bash = try card("Bash", ["command": .string("rm -rf build")])
        let attempt = await model.answer(item: item(bash), decision: .text("Use the tests."))
        guard case .applied(let outcome) = attempt else { return XCTFail("\(attempt)") }
        XCTAssertEqual(outcome.decision, .deny)
        await settle { !sent.texts.isEmpty }
        XCTAssertEqual(sent.texts, ["Use the tests."])
    }

    func testTheSameWordsOnTwoCodexDenialsAreTwoMessages() async throws {
        let (model, sent) = try await model(agent: "codex")
        for id in ["r1", "r2"] {
            let attempt = await model.answer(item: item(try mcpCard(id: id)), decision: .text("Use the tests."))
            guard case .applied(let outcome) = attempt else { return XCTFail("\(attempt)") }
            XCTAssertEqual(outcome.decision, .optionId("decline"))
            await settle { sent.composeIDs.count == (id == "r1" ? 1 : 2) }
        }
        XCTAssertEqual(sent.texts, ["Use the tests.", "Use the tests."])
        XCTAssertEqual(Set(sent.composeIDs).count, 2, "\(sent.composeIDs)")
    }

    /// A Codex run takes no message while a card waits on it: the words wait for the card to leave, then go.
    func testCodexWordsWaitForTheSessionToTakeAMessage() async throws {
        let (model, sent) = try await model(agent: "codex")
        model.connection.injectForTesting(.sessions([try summary(agent: "codex", pending: ["r9"])]))
        let attempt = await model.answer(item: item(try mcpCard()), decision: .text("Use the tests."))
        guard case .applied = attempt else { return XCTFail("\(attempt)") }
        try? await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(sent.texts, [], "nothing goes while a card waits on the run")
        model.connection.injectForTesting(.sessions([try summary(agent: "codex")]))
        await settle { !sent.texts.isEmpty }
        XCTAssertEqual(sent.texts, ["Use the tests."])
    }

    func testADenyThatDidntApplySendsNothing() async throws {
        let (model, sent) = try await model(agent: "antigravity", applies: false)
        let bash = try card("Bash", ["command": .string("rm -rf build")])
        let attempt = await model.answer(item: item(bash), decision: .text("Use the tests."))
        if case .applied = attempt { XCTFail("\(attempt)") }
        try? await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(sent.texts, [])
    }

    func testWordsThatDontGoReturnToTheReplyBox() async throws {
        let (model, _) = try await model(agent: "antigravity")
        model.connection.sendTextStub = { _, _ in .refused(reason: "This computer isn’t answering.") }
        let drafts = try XCTUnwrap(model.drafts(for: uid))
        drafts.reply = "and the docs"
        let bash = try card("Bash", ["command": .string("rm -rf build")])
        _ = await model.answer(item: item(bash), decision: .text("Use the tests."))
        await settle { drafts.lastSend != nil }
        XCTAssertEqual(drafts.reply, "and the docs\n\nUse the tests.")
        XCTAssertNotNil(drafts.lastSend)
    }

    /// Words that may have landed (the send left, no answer came back) are not offered again: a second send of them
    /// could be a second message.
    func testWordsThatMayHaveLandedAreNotOfferedAgain() async throws {
        let (model, _) = try await model(agent: "antigravity")
        var tried = false
        model.connection.sendTextStub = { _, _ in
            tried = true
            throw ConnectionError.sentButUnanswered
        }
        let drafts = try XCTUnwrap(model.drafts(for: uid))
        drafts.reply = "and the docs"
        let bash = try card("Bash", ["command": .string("rm -rf build")])
        _ = await model.answer(item: item(bash), decision: .text("Use the tests."))
        await settle { tried }
        try? await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(tried)
        XCTAssertEqual(drafts.reply, "and the docs")
        // The reply box says their outcome is unknown.
        guard case .indeterminate = drafts.lastSend else { return XCTFail("\(String(describing: drafts.lastSend))") }
    }

    /// The Deny's own answer never came back: it may stand, but its words never left, so they wait in the reply box.
    func testWordsOfADenyWhoseAnswerWasLostWaitInTheReplyBox() async throws {
        let (model, sent) = try await model(agent: "antigravity")
        model.connection.sendStub = { message in
            if case .answer = message { throw ConnectionError.sentButUnanswered }
        }
        let drafts = try XCTUnwrap(model.drafts(for: uid))
        let bash = try card("Bash", ["command": .string("rm -rf build")])
        let attempt = await model.answer(item: item(bash), decision: .text("Use the tests."))
        guard case .sentUnconfirmed = attempt else { return XCTFail("\(attempt)") }
        XCTAssertEqual(drafts.reply, "Use the tests.")
        try? await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(sent.texts, [])
    }
}
