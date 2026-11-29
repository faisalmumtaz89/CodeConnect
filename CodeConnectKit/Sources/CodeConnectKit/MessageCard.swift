import Foundation

/// **A card for CodeConnect's own message tools**: a session sending another session a message (`msg_send`), or
/// reading the messages sent to it (`msg_read`). Each agent names the tools its own way, so the card is recognised by
/// all three shapes; any other card, `msg_sessions` included, is not a message card.
public enum MessageCard {
    public enum Step: Sendable, Hashable {
        case send
        case read
    }

    /// The MCP server every agent is given for the message tools.
    static let server = "codeconnect"

    public static func step(card: ApprovalCard) -> Step? {
        let tool: String?
        if card.toolName == CodexCard.mcpToolName {
            // Codex names the server and the tool apart, in the card's input.
            tool = card.toolInput["server"]?.stringValue == server ? card.toolInput["tool"]?.stringValue : nil
        } else if card.toolName.hasPrefix("mcp__\(server)__") {
            // Claude: `mcp__<server>__<tool>`.
            tool = String(card.toolName.dropFirst("mcp__\(server)__".count))
        } else if card.toolName.hasPrefix("mcp_\(server)_") {
            // Antigravity: `mcp_<server>_<tool>`.
            tool = String(card.toolName.dropFirst("mcp_\(server)_".count))
        } else {
            tool = nil
        }
        switch tool {
        case "msg_send": return .send
        case "msg_read": return .read
        default: return nil
        }
    }

    /// A send card's message: who it goes to, on which computer, and its words.
    public struct Outgoing: Sendable, Hashable {
        public let toUID: String
        public let computer: String
        public let text: String
    }

    /// Read from the card's input only when the card's text is the hashed text and that text is what the input renders
    /// to, so what is drawn is what was asked. Codex puts the tool's arguments under `arguments`. Nil for any other card,
    /// or for an address that isn't `<uid>@<computer>`.
    public static func outgoing(card: ApprovalCard) -> Outgoing? {
        let verification = card.verification
        guard step(card: card) == .send, verification.hashMatchesDisplayText, verification.renderMatchesDisplayText
        else { return nil }
        let input = card.toolName == CodexCard.mcpToolName ? card.toolInput["arguments"] : card.toolInput
        guard let to = input?["to"]?.stringValue, let text = input?["text"]?.stringValue else { return nil }
        let address = to.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false)
        guard address.count == 2, !address[0].isEmpty, !address[1].isEmpty else { return nil }
        return Outgoing(toUID: String(address[0]), computer: String(address[1]), text: text)
    }
}
