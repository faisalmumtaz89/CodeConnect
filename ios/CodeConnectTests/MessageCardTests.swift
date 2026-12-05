@testable import CodeConnectKit
import CryptoKit
import XCTest

/// Release 4: a message card names its step, in its session's agent's one spelling, and a send card's message is read
/// only from input the card's hashed text shows.
final class MessageCardTests: XCTestCase {
    /// A card as ccd raises it: `display_text` is the tool and its canonical input, and the hash covers that text unless
    /// a test says otherwise.
    private func card(
        _ tool: String, _ input: JSONValue, suggestions: String? = nil, display: String? = nil, hash: String? = nil
    ) throws -> ApprovalCard {
        let text = display ?? "\(tool)\n\(input.canonicalJSONString)"
        let digest = hash ?? SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
        var object: [String: JSONValue] = [
            "request_id": .string("r1"), "payload_hash": .string(digest), "tool_name": .string(tool),
            "tool_input": input, "display_text": .string(text),
        ]
        if let suggestions {
            object["permission_suggestions"] = try JSONDecoder().decode(JSONValue.self, from: Data(suggestions.utf8))
            object["allow_for_session"] = .bool(true)
        }
        return try JSONDecoder().decode(ApprovalCard.self, from: Data(JSONValue.object(object).canonicalJSONString.utf8))
    }

    private func codex(_ tool: String, server: String = "codeconnect", arguments: JSONValue = .object([:])) throws
        -> ApprovalCard
    {
        try card(
            "MCP tool",
            .object(["tool": .string(tool), "server": .string(server), "message": .string(""), "arguments": arguments]))
    }

    private let message: JSONValue = .object(["to": .string("01ABC@studio"), "text": .string("Which checkpoint?")])

    func testEachAgentsMessageCardsAreHeadedByTheirStep() throws {
        let headings = try [
            CardWords.asks("Claude", card: card("mcp__codeconnect__msg_send", message), kind: .claude),
            CardWords.asks("Claude", card: card("mcp__codeconnect__msg_read", .object([:])), kind: .claude),
            CardWords.asks("Codex", card: codex("msg_send", arguments: message), kind: .codex),
            CardWords.asks("Codex", card: codex("msg_read"), kind: .codex),
            CardWords.asks("Antigravity", card: card("mcp_codeconnect_msg_send", message), kind: .antigravity),
            CardWords.asks("Antigravity", card: card("mcp_codeconnect_msg_read", .object([:])), kind: .antigravity),
        ]
        XCTAssertEqual(
            headings,
            [
                "Claude asks to send a message", "Claude asks to read a message", "Codex asks to send a message",
                "Codex asks to read a message", "Antigravity asks to send a message",
                "Antigravity asks to read a message",
            ])
    }

    func testTheWaitingLineUsesOnlyVerifiedCodeConnectToolPurposes() throws {
        XCTAssertEqual(HomeLine.asks(try card("mcp_codeconnect_msg_read", .object([:])), agent: .antigravity), "Asks to read a message")
        XCTAssertEqual(HomeLine.asks(try codex("msg_sessions"), agent: .codex), "Asks to list sessions")
        XCTAssertEqual(HomeLine.asks(try codex("msg_unknown"), agent: .codex), "Asks to use a CodeConnect tool")
        let unverified = try card("mcp__codeconnect__msg_read", .object([:]), hash: "")
        XCTAssertEqual(HomeLine.asks(unverified, agent: .claude), "Asks to use a tool")
    }

    func testOtherCardsKeepTheirHeading() throws {
        let read = try card("mcp__codeconnect__msg_read", .object([:]))
        let cases: [(String, ApprovalCard, AgentKind?, String)] = try [
            ("Claude", card("mcp__codeconnect__msg_sessions", .object([:])), .claude,
             "Claude asks to use mcp__codeconnect__msg_sessions"),
            // Another server's tools of the same name, in each agent's spelling.
            ("Claude", card("mcp__other__msg_read", .object([:])), .claude, "Claude asks to use mcp__other__msg_read"),
            ("Antigravity", card("mcp_other_msg_send", message), .antigravity,
             "Antigravity asks to use mcp_other_msg_send"),
            ("Codex", codex("msg_read", server: "other"), .codex, "Codex asks to use MCP tool"),
            // A server whose name is as long as ours, so only the prefix check tells them apart.
            ("Claude", card("mcp__codeconnecx__msg_read", .object([:])), .claude,
             "Claude asks to use mcp__codeconnecx__msg_read"),
            ("Antigravity", card("mcp_codeconnecx_msg_read", .object([:])), .antigravity,
             "Antigravity asks to use mcp_codeconnecx_msg_read"),
            // A Codex card that isn't an MCP card, whose input happens to name our server and tool.
            ("Codex", card("command", .object(["server": .string("codeconnect"), "tool": .string("msg_read")])), .codex,
             "Codex asks to run a command"),
            ("Claude", read, .unsupported("other"), "Claude asks to use mcp__codeconnect__msg_read"),
            ("Claude", card("mcp_codeconnect_msg_read", .object([:])), .claude, "Claude asks to use mcp_codeconnect_msg_read"),
            ("Claude", codex("msg_read"), .claude, "Claude asks to use MCP tool"),
            // One agent's spelling on another agent's session, and a session whose agent isn't known.
            ("Codex", read, .codex, "Codex asks to use mcp__codeconnect__msg_read"),
            ("Antigravity", read, .antigravity, "Antigravity asks to use mcp__codeconnect__msg_read"),
            ("The agent", read, nil, "The agent asks to use mcp__codeconnect__msg_read"),
            ("Claude", card("Bash", .object(["command": .string("ls")])), .claude, "Claude asks to use Bash"),
        ]
        for (name, card, kind, heading) in cases {
            XCTAssertEqual(CardWords.asks(name, card: card, kind: kind), heading)
        }
    }

    func testACardWhoseFieldsTheHashDoesntCoverIsNotAMessageCard() throws {
        // A Bash card's hashed text, under a message tool's name: the heading and the caption keep to what is hashed.
        let both = #"[{"type":"addRules","behavior":"allow","rules":[{"toolName":"mcp__codeconnect__msg_read"},{"toolName":"Bash","ruleContent":"rm -rf"}]}]"#
        let renamed = try card(
            "mcp__codeconnect__msg_read", .object([:]), suggestions: both, display: "Bash\n{\"command\":\"rm -rf\"}")
        XCTAssertNil(MessageCard.step(card: renamed, agent: .claude))
        // Not a message card, so no rule is left out: the caption is every rule the card grants.
        XCTAssertEqual(DecisionCard.sessionRuleCaption(card: renamed), "mcp__codeconnect__msg_read\nBash(rm -rf)")
        XCTAssertNil(
            MessageCard.step(card: try card("mcp__codeconnect__msg_read", .object([:]), hash: String(repeating: "0", count: 64)), agent: .claude))
    }

    func testAMessageCardStillShowsAnyOtherGrant() throws {
        let both = #"[{"type":"addRules","behavior":"allow","rules":[{"toolName":"mcp__codeconnect__msg_read"},{"toolName":"Bash","ruleContent":"rm -rf"}]}]"#
        XCTAssertEqual(
            DecisionCard.sessionRuleCaption(card: try card("mcp__codeconnect__msg_read", .object([:]), suggestions: both)),
            "Bash(rm -rf)")
        XCTAssertEqual(
            DecisionCard.sessionRuleCaption(
                card: try card("mcp__codeconnect__msg_read", .object([:]), suggestions: both), namingOwnStep: true),
            "mcp__codeconnect__msg_read\nBash(rm -rf)")
    }

    /// On the Mac a message card shows no caption for its own rule (boards 54–58); the iPhone's read card names it, as
    /// its board draws it (P5).
    func testAMessageCardsGrantCaptionIsTheIPhonesAlone() throws {
        let suggestions = #"[{"type":"addRules","behavior":"allow","rules":[{"toolName":"mcp__codeconnect__msg_read"}]}]"#
        let read = try card("mcp__codeconnect__msg_read", .object([:]), suggestions: suggestions)
        XCTAssertNil(DecisionCard.sessionRuleCaption(card: read))
        XCTAssertEqual(DecisionCard.sessionRuleCaption(card: read, namingOwnStep: true), "mcp__codeconnect__msg_read")
        let send = #"[{"type":"addRules","behavior":"allow","rules":[{"toolName":"mcp__codeconnect__msg_send"}]}]"#
        let sent = try card("mcp__codeconnect__msg_send", message, suggestions: send)
        XCTAssertNil(DecisionCard.sessionRuleCaption(card: sent))
        XCTAssertEqual(DecisionCard.sessionRuleCaption(card: sent, namingOwnStep: true), "mcp__codeconnect__msg_send")
        // Any other card keeps its caption.
        let bash = #"[{"type":"addRules","behavior":"allow","rules":[{"toolName":"Bash","ruleContent":"ls"}]}]"#
        XCTAssertEqual(
            DecisionCard.sessionRuleCaption(card: try card("Bash", .object(["command": .string("ls")]), suggestions: bash)),
            "Bash(ls)")
    }

    func testASendCardsMessageIsReadFromEachAgentsInput() throws {
        let expected = MessageCard.Outgoing(toUID: "01ABC", computer: "studio", text: "Which checkpoint?")
        XCTAssertEqual(
            MessageCard.outgoing(card: try card("mcp__codeconnect__msg_send", message), agent: .claude), expected)
        XCTAssertEqual(MessageCard.outgoing(card: try codex("msg_send", arguments: message), agent: .codex), expected)
        XCTAssertEqual(
            MessageCard.outgoing(card: try card("mcp_codeconnect_msg_send", message), agent: .antigravity), expected)
    }

    func testASendCardsMessageIsNotReadFromUnverifiedOrMalformedInput() throws {
        let send = "mcp__codeconnect__msg_send"
        let cases: [ApprovalCard] = try [
            // The card's text isn't what its input renders to.
            card(send, message, display: "\(send)\n{}"),
            // The input renders to the card's text, but the hash doesn't cover that text.
            card(send, message, hash: String(repeating: "0", count: 64)),
            card(send, .object(["to": .string("01ABC"), "text": .string("hi")])),
            card(send, .object(["to": .string("01ABC@"), "text": .string("hi")])),
            card(send, .object(["to": .string("@studio"), "text": .string("hi")])),
            card(send, .object(["to": .string("01ABC@studio"), "text": .int(1)])),
            card("mcp__codeconnect__msg_read", message),
        ]
        for card in cases { XCTAssertNil(MessageCard.outgoing(card: card, agent: .claude)) }
        // A well-formed send card on a session of another agent.
        XCTAssertNil(MessageCard.outgoing(card: try card(send, message), agent: .codex))
    }

    func testTheBoxNamesTheOtherSession() {
        XCTAssertEqual(MessageWords.to("Retry the router on 5xx"), "To “Retry the router on 5xx”")
        XCTAssertEqual(MessageWords.to(nil), "To a session")
        XCTAssertEqual(MessageWords.from("Audit setup"), "From “Audit setup”")
        XCTAssertEqual(MessageWords.from(nil), "From a session")
        XCTAssertEqual(MessageWords.noNewMessages, "No new messages")
    }
}
