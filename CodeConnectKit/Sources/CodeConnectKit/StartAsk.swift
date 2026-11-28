import Foundation

/// **A session's ask to start other sessions** (`sessions_start`): the sessions it would start, each on its own branch,
/// and what Start does first — commit the main's changes on its branch, or start from that branch as it is.
///
/// Read from the card's structured `tool_input`. Nil for any other card, and for an ask whose shape this build cannot
/// read.
public struct StartAsk: Sendable, Hashable {
    public static let toolName = "sessions_start"

    /// One session to start, as the daemon sends it and as Start sends it back. `branch` is fixed when the card is
    /// raised; the rest may be edited.
    public struct Row: Codable, Sendable, Hashable {
        public var title: String
        public var agent: AgentKind
        public var model: String?
        public var effort: String?
        public var mode: String?
        public var brief: String
        public let branch: String

        public init(
            title: String, agent: AgentKind, model: String?, effort: String?, mode: String?, brief: String,
            branch: String
        ) {
            self.title = title
            self.agent = agent
            self.model = model
            self.effort = effort
            self.mode = mode
            self.brief = brief
            self.branch = branch
        }
    }

    /// What Start does to the main's branch before the sessions start.
    public enum Trail: Sendable, Hashable {
        /// Commits the main's `files` changed files on `branch` first.
        case commit(files: Int, branch: String)
        /// Starts from `branch` as it is.
        case from(branch: String)
    }

    public var rows: [Row]
    public let trail: Trail

    /// A row's model, effort and mode as its chips show them, against the session that asks: grey while they are that
    /// session's own, white once changed; a mode that asks for confirmation (Bypass permissions, Full access) red,
    /// inherited or chosen.
    public struct Chips: Equatable, Sendable {
        public let model: String?
        public let modelChanged: Bool
        public let effort: String?
        public let effortChanged: Bool
        public let mode: String?
        public let modeChanged: Bool
        public let danger: Bool
    }

    public static func chips(_ row: Row, session: SessionSummary) -> Chips {
        // A row of another agent: its own values only, as sent; this session's menus and facts are another agent's.
        guard row.agent == session.agent else {
            return Chips(
                model: row.model, modelChanged: true, effort: row.effort.map(EffortConfirmation.label(for:)),
                effortChanged: row.effort != nil, mode: row.mode, modeChanged: row.mode != nil, danger: false)
        }
        let menus = session.menus
        let own = menus?.selectedModel ?? session.model?.value
        let modelChanged = row.model != nil && row.model != own
        let model = modelChanged ? row.model : own
        // The entry as RunSettings finds a model: by its value, else (never "default") by the model it resolves to.
        let entry = menus?.models.first { $0.value == model }
            ?? menus?.models.first { $0.value != "default" && $0.resolvedModel == model }
        // As the reply bar names it: none on a model that offers none, "Default" on one where none is chosen.
        let effort = entry.map { entry in
            entry.efforts.isEmpty
                ? nil : RunSettings.effortInForce(on: entry, fact: row.effort ?? session.effort?.value)
                    .map(EffortConfirmation.label(for:)) ?? "Default"
        } ?? row.effort.map(EffortConfirmation.label(for:))
        let mode = row.mode ?? session.permissionMode?.value
        let shownMode = menus?.modes.first { $0.value == mode }
        // An unchanged model reads as the reply bar names the session's.
        let named = modelChanged ? row.model : session.model?.value ?? own
        return Chips(
            // A model the menus don't list reads as sent.
            model: modelChanged && entry == nil
                ? row.model
                : named.map { RunSettings.modelName(confirmed: $0, menus: menus, label: modelChanged ? nil : session.modelLabel).text },
            modelChanged: modelChanged,
            effort: effort,
            effortChanged: row.effort != nil && row.effort != session.effort?.value,
            mode: shownMode?.label ?? mode,
            modeChanged: row.mode != nil && row.mode != session.permissionMode?.value,
            danger: shownMode?.confirm == true)
    }

    /// What an ask that started nothing says where its trail was, once closed; nil when it started its sessions.
    public static func closedLine(_ outcome: AnswerOutcome) -> String? {
        switch outcome.decision {
        case .start: outcome.detail.map(StartAskWords.nothingStarted)
        case .deny:
            StartAskWords.nothingStarted(
                outcome.resolvedBy == .timeout ? StartAskWords.closedUnanswered : StartAskWords.kept)
        case .text: StartAskWords.nothingStarted(StartAskWords.repliedInstead)
        default: nil
        }
    }

    public init?(card: ApprovalCard) {
        guard card.toolName == Self.toolName,
            let rows = card.toolInput["sessions"]?.decoded([Row].self), !rows.isEmpty
        else { return nil }
        let trail = card.toolInput["trail"]
        if let commit = trail?["commit"], let files = commit["files"]?.intValue, let branch = commit["branch"]?.stringValue {
            self.trail = .commit(files: files, branch: branch)
        } else if let branch = trail?["from"]?.stringValue {
            self.trail = .from(branch: branch)
        } else {
            return nil
        }
        self.rows = rows
    }
}
