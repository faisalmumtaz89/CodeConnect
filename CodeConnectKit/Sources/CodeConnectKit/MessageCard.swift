import Foundation

/// **A card for CodeConnect's own message tools**: a session sending another session a message (`msg_send`), or
/// reading the messages sent to it (`msg_read`). Each agent names the tools its own way, so the card is recognised by
/// its session's agent, as the daemon reports it, and that agent's one spelling; any other card, `msg_sessions`
/// included, is not a message card. Only a card whose text is the hashed text, and is what its name and input render
/// to, is read as a message card: the heading, and the grant caption it drops, are never decided by fields the hash
/// doesn't cover.
public enum MessageCard {
    public enum Step: Sendable, Hashable {
        case send
        case read
    }

    /// The MCP server every agent is given for the message tools.
    static let server = "codeconnect"

    public static func step(card: ApprovalCard, agent: AgentKind?) -> Step? {
        let tool: String?
        switch agent {
        case .codex:
            // Codex names the server and the tool apart, in the card's input.
            tool = card.toolName == CodexCard.mcpToolName && card.toolInput["server"]?.stringValue == server
                ? card.toolInput["tool"]?.stringValue : nil
        case .claude:
            tool = named(card.toolName, prefix: "mcp__\(server)__")
        case .antigravity:
            tool = named(card.toolName, prefix: "mcp_\(server)_")
        case .unsupported, nil:
            tool = nil
        }
        let step: Step
        switch tool {
        case "msg_send": step = .send
        case "msg_read": step = .read
        default: return nil
        }
        let verification = card.verification
        return verification.hashMatchesDisplayText && verification.renderMatchesDisplayText ? step : nil
    }

    private static func named(_ toolName: String, prefix: String) -> String? {
        toolName.hasPrefix(prefix) ? String(toolName.dropFirst(prefix.count)) : nil
    }

    /// A send card's message: who it goes to, on which computer, and its words.
    public struct Outgoing: Sendable, Hashable {
        public let toUID: String
        public let computer: String
        public let text: String
    }

    /// Read from a send card's input, which `step` has verified, so what is drawn is what was asked. Codex puts the
    /// tool's arguments under `arguments`. Nil for any other card, or for an address that isn't `<uid>@<computer>`.
    public static func outgoing(card: ApprovalCard, agent: AgentKind?) -> Outgoing? {
        guard step(card: card, agent: agent) == .send else { return nil }
        let input = agent == .codex ? card.toolInput["arguments"] : card.toolInput
        guard let to = input?["to"]?.stringValue, let text = input?["text"]?.stringValue else { return nil }
        let address = to.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false)
        guard address.count == 2, !address[0].isEmpty, !address[1].isEmpty else { return nil }
        return Outgoing(toUID: String(address[0]), computer: String(address[1]), text: text)
    }
}
