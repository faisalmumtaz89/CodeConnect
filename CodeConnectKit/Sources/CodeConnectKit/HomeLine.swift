import Foundation

/// The iPhone home row's second line, by state: what a session that needs the person asks, in amber (red when it
/// failed or is at its limit); the tool a running one is using, else its state; nothing for a finished one, whose line
/// is its project and computer.
public enum HomeLine {
    public enum Tone: Sendable, Equatable {
        /// Amber: an ask or the person's turn.
        case asks
        /// Red: a failure or a usage limit.
        case failed
        /// Grey: what a running session is doing.
        case quiet
    }

    /// What `row` says after its computer, or nil for a finished session. `ask` is the card it waits on, when it is
    /// waiting on one the phone holds.
    public static func line(_ row: FleetRow, ask: ApprovalCard?) -> (text: String, tone: Tone)? {
        if row.summary.atLimit { return (limitReached, .failed) }
        switch row.status {
        case .blocked: return (ask.map { asks($0, agent: row.summary.agent) } ?? FleetStatus.blocked.label, .asks)
        case .failed: return (row.line.isEmpty ? FleetStatus.failed.label : row.line.firstLine, .failed)
        case .idle: return (firstMessage, .asks)
        case .stopping: return (FleetStatus.stopping.label, .quiet)
        case .running:
            // A command reads as itself; any other tool by its name and what it is on.
            if let activity = row.activity {
                let argument = activity.argument?.firstLine
                if isCommandTool(activity.tool), let argument { return (argument, .quiet) }
                return ([activity.tool, argument].compactMap { $0 }.joined(separator: " "), .quiet)
            }
            // With no tool under way it says its state: the row's last line may be the person's own words.
            return (FleetStatus.running.label, .quiet)
        case .done, .doneUnreviewed, .ended: return nil
        }
    }

    /// What a card asks, in a few words: "Asks to run swift test", or a question's own words.
    public static func asks(_ card: ApprovalCard, agent: AgentKind?) -> String {
        if let question = DecisionCard.questionCard(card: card, agent: agent)?.questions.first {
            return question.text.firstLine
        }
        if let start = StartAsk.verified(card) { return StartAskWords.heading(start.rows.count) }
        switch MessageCard.step(card: card, agent: agent) {
        case .send: return "Asks to send a message"
        case .read: return "Asks to read a message"
        case nil: break
        }
        // A first line with nothing on it is no argument: the card is named by its tool alone.
        let argument = words(card.argumentBesideName?.firstLine)
        if isCommandTool(card.toolName) || card.isNamedByItsCommand,
            let command = argument ?? words(card.toolInput.firstString("command", "CommandLine")?.firstLine)
        {
            return commandAsk(command)
        }
        if card.toolName == "file change" { return "Asks to change files" }
        return ["Asks to use \(card.toolName)", argument].compactMap { $0 }.joined(separator: " · ")
    }

    private static func commandAsk(_ command: String) -> String {
        "Asks to run \(command)"
    }

    /// Whether the visible words describe the entire operation. Other inputs (including an edit's contents or a
    /// second command line) need the card, even when the summary fits.
    public static func showsWholeAsk(_ card: ApprovalCard, line: String?) -> Bool {
        guard let input = card.toolInput.objectValue, input.count == 1, let (key, value) = input.first,
            let raw = value.stringValue, !raw.isEmpty, raw == raw.firstLine, raw == raw.displaySafe,
            !raw.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { return false }
        if (key == "command" || key == "CommandLine"), isCommandTool(card.toolName) || card.toolName == raw {
            return line == commandAsk(raw)
        }
        if ["Read", "NotebookRead"].contains(card.toolName), ["file_path", "notebook_path", "Path"].contains(key) {
            return line == "Asks to use \(card.toolName) · \(raw)"
        }
        return false
    }

    /// Text with something in it, else nil.
    private static func words(_ text: String?) -> String? {
        guard let text, !text.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        return text
    }

    public static let firstMessage = "Waiting for your first message"
    public static let limitReached = "Usage limit reached"
}
