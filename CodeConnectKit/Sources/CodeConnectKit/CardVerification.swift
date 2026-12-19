import CryptoKit
import Foundation

extension ApprovalCard {
    /// Whether what the card shows is provably what the daemon hashed. The bytes
    /// are checked; the screen draws some of them as U+FFFD (`displaySafe`), so
    /// the card claims the hash and never "the exact text".
    ///
    /// Two independent checks, because they fail for different reasons:
    ///   * `hashMatchesDisplayText` — SHA-256 of `display_text` against
    ///     `payload_hash`. Exact, with no canonicalisation involved, so this is
    ///     the check that gates the UI.
    ///   * `renderMatchesDisplayText` — our own `"{tool}\n{input}"` rendering
    ///     against `display_text`. Proves the *structured* fields being shown
    ///     are the hashed ones; if it fails we fall back to showing
    ///     `display_text` itself rather than a prettier version we cannot
    ///     vouch for.
    public struct Verification: Sendable, Hashable {
        public var hashMatchesDisplayText: Bool
        public var renderMatchesDisplayText: Bool

        /// The check's words, naming what sent the card: `sandbox`, the sandbox the session runs in, whose own daemon
        /// raised and hashed it; else the computer.
        public func summary(sandbox: String?) -> String {
            let sender = sandbox ?? HostDevice.current.computer("your computer")
            return hashMatchesDisplayText
                ? "Matches what \(sender) sent."
                : "This card’s text doesn’t match what \(sender) sent."
        }
    }

    /// The gate's own hash of `display_text`, exposed so nothing has to
    /// re-implement it. A second copy of this expression in a test helper is a
    /// copy that agrees with itself by construction.
    var sha256OfDisplayText: String {
        SHA256.hash(data: Data(displayText.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    public var verification: Verification {
        let hex = sha256OfDisplayText
        return Verification(
            hashMatchesDisplayText: hex == payloadHash,
            renderMatchesDisplayText: "\(toolName)\n\(toolInput.canonicalJSONString)" == displayText)
    }

    /// **The pending card's promise, and the one card that must not make it.**
    ///
    /// "Nothing decides this but you. There is no timer on this card." is the
    /// card's standing promise and it survives every redesign — on a card that
    /// can be answered. On one that cannot, it is false in the most misleading
    /// direction available: something other than the reader has already decided
    /// that the reader does not decide, and a reader who believes the sentence
    /// waits at a control that is never coming. It was drawn directly above
    /// "it cannot be answered from here", so the card said both at once.
    ///
    /// A function rather than a `let`, so the condition is stated once, next to
    /// the words, and can be asserted without standing up a `View`.
    public static func pendingPromise(isAnswerable: Bool) -> String? {
        guard isAnswerable else { return nil }
        return "Nothing decides this but you. There is no timer on this card."
    }

    /// What a Codex card says when the phone cannot vouch for its rendering.
    /// One sentence, and never the daemon's `tool\n{JSON}`.
    public static let unverifiableCodexLine =
        "This card could not be verified on the \(HostDevice.current.noun). Answer it at \(HostDevice.current.computer("the computer"))."

    /// The single line that identifies what will run.
    ///
    /// Falls back to the hashed text, `displaySafe`, whenever the
    /// structured parse cannot be vouched for — **for Claude**, whose
    /// `display_text` is the tool's own arguments and is what its reader is
    /// checking.
    ///
    /// For Codex, and for a card whose agent nobody knows, that fallback was a
    /// raw-JSON hole: `display_text` there is literally `"{tool}\n{input}"`, so
    /// an unverifiable card printed the wire onto the one product screen that
    /// must never show it. Those get one sentence instead, and the card is
    /// not answerable (see `DecisionCard.answerSurface`) — a rendering
    /// nobody can vouch for is not a question anybody should answer from here.
    public func primaryText(verification: Verification, agent: AgentKind?) -> String {
        guard verification.renderMatchesDisplayText,
            let argument = ToolSummary.principalArgument(tool: toolName, input: toolInput)
        else { return agent?.runsInAgentHost == true ? displayText.displaySafe : Self.unverifiableCodexLine }
        return argument
    }

    /// The argument drawn beside the card's name (a fleet row, a timeline row, what VoiceOver says): nil where it is
    /// the name again, as on an Antigravity command card, which agy titles by its own command line.
    public var argumentBesideName: String? {
        let argument = ToolSummary.principalArgument(tool: toolName, input: toolInput)
        return argument?.firstLine == toolName.firstLine ? nil : argument
    }

    /// Whether the card asks to change files: a call the conversation draws as an edit (`ToolItem.Category.edit`), as
    /// Claude's Edit, MultiEdit, Write and NotebookEdit and Codex's file change are.
    public func isFileChange(agent: AgentKind?) -> Bool {
        ToolItem.Category.of(name: toolName, source: agent == .codex ? .codex : .hook, acpKind: nil, input: toolInput)
            == .edit
    }

    /// Whether the card is named by the command it runs, as agy names a command card by its own command line.
    var isNamedByItsCommand: Bool {
        toolInput.firstString("command", "CommandLine")?.firstLine == toolName.firstLine
    }

    /// The card's name on an answered card's line: a message step's act; "command", Codex's own word, for a card
    /// named by its command; else the tool's name.
    public func shownName(agent: AgentKind?) -> String {
        switch MessageCard.step(card: self, agent: agent) {
        case .send: "Send message"
        case .read: "Read messages"
        case nil: isNamedByItsCommand ? "command" : toolName
        }
    }

    /// The card's "Full tool input": every field the tool was called with.
    public var shownToolInput: String {
        toolInput.prettyJSONString
    }
}
