@testable import CodeConnectKit
import CryptoKit
import XCTest

/// Release 4: a message card names its step, in each agent's shape, and a send card's message is read only from input
/// the card's hashed text shows.
final class MessageCardTests: XCTestCase {
    /// A card as ccd raises it: `display_text` is the tool and its canonical input, and the hash covers that text.
    private func card(_ tool: String, _ input: JSONValue, suggestions: String? = nil, display: String? = nil) throws
        -> ApprovalCard
    {
        let text = display ?? "\(tool)\n\(input.canonicalJSONString)"
        let hash = SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
        var object: [String: JSONValue] = [
            "request_id": .string("r1"), "payload_hash": .string(hash), "tool_name": .string(tool),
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
            CardWords.asks("Claude", card: card("mcp__codeconnect__msg_send", message)),
            CardWords.asks("Claude", card: card("mcp__codeconnect__msg_read", .object([:]))),
            CardWords.asks("Codex", card: codex("msg_send", arguments: message)),
            CardWords.asks("Codex", card: codex("msg_read")),
            CardWords.asks("Antigravity", card: card("mcp_codeconnect_msg_send", message)),
            CardWords.asks("Antigravity", card: card("mcp_codeconnect_msg_read", .object([:]))),
        ]
        XCTAssertEqual(
            headings,
            [
                "Claude asks to send a message", "Claude asks to read a message", "Codex asks to send a message",
                "Codex asks to read a message", "Antigravity asks to send a message",
                "Antigravity asks to read a message",
            ])
    }

    func testOtherCardsKeepTheirHeading() throws {
        XCTAssertEqual(
            try CardWords.asks("Claude", card: card("mcp__codeconnect__msg_sessions", .object([:]))),
            "Claude asks to use mcp__codeconnect__msg_sessions")
        XCTAssertEqual(
            try CardWords.asks("Codex", card: codex("msg_read", server: "other")), "Codex asks to use MCP tool")
        XCTAssertEqual(
            try CardWords.asks("Claude", card: card("Bash", .object(["command": .string("ls")]))),
            "Claude asks to use Bash")
    }

    func testAMessageCardShowsNoGrantCaption() throws {
        let suggestions = #"[{"type":"addRules","behavior":"allow","rules":[{"toolName":"mcp__codeconnect__msg_read"}]}]"#
        XCTAssertNil(
            DecisionCard.sessionRuleCaption(
                card: try card("mcp__codeconnect__msg_read", .object([:]), suggestions: suggestions)))
        // Any other card keeps its caption.
        let bash = #"[{"type":"addRules","behavior":"allow","rules":[{"toolName":"Bash","ruleContent":"ls"}]}]"#
        XCTAssertEqual(
            DecisionCard.sessionRuleCaption(card: try card("Bash", .object(["command": .string("ls")]), suggestions: bash)),
            "Bash(ls)")
    }

    func testASendCardsMessageIsReadFromEachAgentsInput() throws {
        let expected = MessageCard.Outgoing(toUID: "01ABC", computer: "studio", text: "Which checkpoint?")
        XCTAssertEqual(MessageCard.outgoing(card: try card("mcp__codeconnect__msg_send", message)), expected)
        XCTAssertEqual(MessageCard.outgoing(card: try codex("msg_send", arguments: message)), expected)
        XCTAssertEqual(MessageCard.outgoing(card: try card("mcp_codeconnect_msg_send", message)), expected)
    }

    func testASendCardsMessageIsNotReadFromUnverifiedOrMalformedInput() throws {
        // The card's text doesn't render from its input: what would be drawn isn't provably what was asked.
        XCTAssertNil(
            MessageCard.outgoing(card: try card("mcp__codeconnect__msg_send", message, display: "mcp__codeconnect__msg_send\n{}")))
        XCTAssertNil(
            MessageCard.outgoing(
                card: try card("mcp__codeconnect__msg_send", .object(["to": .string("01ABC"), "text": .string("hi")]))))
        XCTAssertNil(
            MessageCard.outgoing(
                card: try card("mcp__codeconnect__msg_send", .object(["to": .string("01ABC@studio"), "text": .int(1)]))))
        XCTAssertNil(MessageCard.outgoing(card: try card("mcp__codeconnect__msg_read", message)))
    }
}
