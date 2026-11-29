@testable import CodeConnectKit
import CryptoKit
import XCTest

/// Every Codex card asks what Claude's cards ask (02, owner 2026-11-29), so it is answered Allow, Deny, and Allow for
/// this session where Codex offers it, and each answer goes to ccd as Codex's decision that means the same: `accept`,
/// `acceptForSession`, and Codex's own "No": `decline` on a message card, `cancel` on a command or a file change. "Don't
/// ask again for commands that start with…" is never sent. A card offering no accept or no "No" keeps its numbered
/// options.
@MainActor
final class CodexMCPCardTests: XCTestCase {
    /// A Codex card as ccd raises it: its options in the input, `display_text` its tool and canonical input.
    private func card(
        _ tool: String, options: [String], extra: [String: JSONValue] = [:], display: String? = nil, hash: String? = nil
    ) throws -> ApprovalCard {
        var input = extra
        input["options"] = .array(options.map { .object(["id": .string($0), "label": .string($0)]) })
        let text = display ?? "\(tool)\n\(JSONValue.object(input).canonicalJSONString)"
        let hash = hash ?? SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
        let object: [String: JSONValue] = [
            "request_id": .string("r1"), "payload_hash": .string(hash), "tool_name": .string(tool),
            "tool_input": .object(input), "display_text": .string(text),
        ]
        return try JSONDecoder().decode(ApprovalCard.self, from: Data(JSONValue.object(object).canonicalJSONString.utf8))
    }

    private let call: [String: JSONValue] = [
        "tool": .string("create_issue"), "server": .string("github"), "message": .string(""), "arguments": .object([:]),
    ]

    private func surface(_ card: ApprovalCard) -> DecisionCard.AnswerSurface {
        DecisionCard.answerSurface(card: card, agent: .codex, hold: nil, hookOnlyApprovals: true)
    }

    func testAnMCPCardIsAnsweredAllowOrDeny() throws {
        XCTAssertEqual(
            surface(try card("MCP tool", options: ["accept", "acceptForSession", "decline"], extra: call)),
            .allowDeny(allowForSession: true))
        // Codex offers the session grant only when the request allows it.
        XCTAssertEqual(
            surface(try card("MCP tool", options: ["accept", "decline"], extra: call)), .allowDeny(allowForSession: false))
    }

    /// ccd's command and file-change options (codex_approval.rs `Family::labels`): no session grant on a command, one
    /// on a file change.
    func testACommandOrAFileChangeIsAnsweredAllowOrDeny() throws {
        let command = try card(
            "command", options: ["accept", "acceptWithExecpolicyAmendment", "cancel"], extra: ["command": .string("ls")])
        XCTAssertEqual(surface(command), .allowDeny(allowForSession: false))
        let change = try card("file change", options: ["accept", "acceptForSession", "cancel"], extra: ["changes": .array([])])
        XCTAssertEqual(surface(change), .allowDeny(allowForSession: true))
    }

    func testACardWithNoAcceptOrNoNoKeepsItsOptions() throws {
        let noNo = try card("command", options: ["accept", "acceptWithExecpolicyAmendment"], extra: ["command": .string("ls")])
        guard case .codexOptions(let options) = surface(noNo) else { return XCTFail("\(surface(noNo))") }
        XCTAssertEqual(options.map(\.id), ["accept", "acceptWithExecpolicyAmendment"])
        let noAccept = try card("command", options: ["acceptWithExecpolicyAmendment", "cancel"], extra: ["command": .string("ls")])
        guard case .codexOptions = surface(noAccept) else { return XCTFail("\(surface(noAccept))") }
    }

    func testEachAnswerGoesAsTheOptionItStandsFor() throws {
        let mcp = try card("MCP tool", options: ["accept", "acceptForSession", "decline"], extra: call)
        XCTAssertEqual(AppModel.wire(.allow, card: mcp, agent: .codex).decision, .optionId("accept"))
        XCTAssertEqual(AppModel.wire(.deny, card: mcp, agent: .codex).decision, .optionId("decline"))
        XCTAssertEqual(AppModel.wire(.optionId("acceptForSession"), card: mcp, agent: .codex).decision, .optionId("acceptForSession"))
    }

    /// Through the one path both apps' buttons take: each tap leaves as the option it stands for.
    func testEachTapLeavesAsItsOption() async throws {
        let uid = "01K1B3XQ8ZC0DE5FGH7JKMNPQR"
        let model = AppModel(
            cache: EventCache(),
            codexSpentLedger: CodexSpentLedger(defaults: UserDefaults(suiteName: "cc.tests.\(UUID().uuidString)")!))
        model.connection.simulateConnectedForTesting()
        model.connection.simulateCapabilitiesForTesting(
            Capabilities(canApproveReliably: true, sendText: true, extra: [:]), minor: 19)
        let summary = try JSONDecoder().decode(
            SessionSummary.self,
            from: Data(
                #"{"session_uid":"\#(uid)","session_id":"cc-1","cwd":"/work","project_label":"work","lifecycle":"live","link":"attached","last_seq":1,"created_at":"2026-09-04T21:31:59.000Z","updated_at":"2026-09-04T21:31:59.000Z","blocked_on":[],"agent":"codex","codex_link":"subscribed"}"#
                    .utf8))
        model.connection.injectForTesting(.sessions([summary]))
        var sent: [AnswerDecision] = []
        model.connection.sendStub = { message in
            if case .answer(_, _, let decision, _) = message { sent.append(decision) }
            throw ConnectionError.notConnected
        }
        let card = try card("MCP tool", options: ["accept", "acceptForSession", "decline"], extra: call)
        for decision in [AnswerDecision.allow, .deny, .optionId("acceptForSession")] {
            let item = ApprovalItem(
                card: card, requestedAt: Date(), sessionKey: uid, outcome: nil, codexResolution: nil, risk: nil)
            _ = await model.answer(item: item, decision: decision)
        }
        XCTAssertEqual(sent, [.optionId("accept"), .optionId("decline"), .optionId("acceptForSession")])
    }

    func testACommandsAndAFileChangesNoIsCancel() throws {
        let command = try card(
            "command", options: ["accept", "acceptWithExecpolicyAmendment", "cancel"], extra: ["command": .string("ls")])
        XCTAssertEqual(AppModel.wire(.allow, card: command, agent: .codex).decision, .optionId("accept"))
        XCTAssertEqual(AppModel.wire(.deny, card: command, agent: .codex).decision, .optionId("cancel"))
        XCTAssertTrue(AppModel.wire(.text("Use make."), card: command, agent: .codex) == (.optionId("cancel"), "Use make."))
        let change = try card("file change", options: ["accept", "acceptForSession", "cancel"], extra: ["changes": .array([])])
        XCTAssertEqual(AppModel.wire(.deny, card: change, agent: .codex).decision, .optionId("cancel"))
        XCTAssertEqual(
            AppModel.wire(.optionId("acceptForSession"), card: change, agent: .codex).decision, .optionId("acceptForSession"))
    }

    func testOtherCardsAreSentAsAnswered() throws {
        let numbered = try card("command", options: ["accept", "acceptWithExecpolicyAmendment"], extra: ["command": .string("ls")])
        XCTAssertEqual(AppModel.wire(.allow, card: numbered, agent: .codex).decision, .allow)
        XCTAssertEqual(AppModel.wire(.deny, card: numbered, agent: .codex).decision, .deny)
        // The same card's shape on another agent's session is that agent's to answer.
        let mcp = try card("MCP tool", options: ["accept", "decline"], extra: call)
        XCTAssertEqual(AppModel.wire(.allow, card: mcp, agent: .claude).decision, .allow)
    }

    func testAnMCPCardShowsTheArgumentsItWouldCallWith() throws {
        let withArguments = try card(
            "MCP tool", options: ["accept", "decline"],
            extra: call.merging(["arguments": .object(["title": .string("Flaky test")])]) { $1 })
        XCTAssertEqual(CodexCard.callArguments(withArguments), JSONValue.object(["title": .string("Flaky test")]).prettyJSONString)
        // None for a call with no arguments, or for a card whose input isn't what its hashed text shows.
        XCTAssertNil(CodexCard.callArguments(try card("MCP tool", options: ["accept", "decline"], extra: call.merging(["arguments": .null]) { $1 })))
        XCTAssertNil(CodexCard.callArguments(try card("command", options: ["accept"], extra: ["arguments": .object([:])])))
        // An empty call has nothing to check, as a read of messages has.
        XCTAssertNil(
            CodexCard.callArguments(
                try card("MCP tool", options: ["accept", "decline"], extra: call.merging(["arguments": .object([:])]) { $1 })))
        // Its input renders to its text, but the hash doesn't cover that text.
        XCTAssertNil(
            CodexCard.callArguments(
                try card(
                    "MCP tool", options: ["accept", "decline"],
                    extra: call.merging(["arguments": .object(["title": .string("Flaky test")])]) { $1 },
                    hash: String(repeating: "0", count: 64))))
        XCTAssertNil(
            CodexCard.callArguments(
                try card(
                    "MCP tool", options: ["accept", "decline"],
                    extra: call.merging(["arguments": .object(["title": .string("Flaky test")])]) { $1 },
                    display: "MCP tool\n{}")))
    }

    func testAnMCPCardNamesTheToolItWouldCall() throws {
        let mcp = try card("MCP tool", options: ["accept", "decline"], extra: call)
        XCTAssertEqual(mcp.primaryText(verification: mcp.verification, agent: .codex), "github · create_issue")
    }
}
