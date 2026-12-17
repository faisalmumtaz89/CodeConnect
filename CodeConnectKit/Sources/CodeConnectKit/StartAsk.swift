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
        /// Where it runs (minor 100): `e2b`, `daytona` or `vercel`, a sandbox the answering device makes; none, on the
        /// asking session's computer. The asking agent's, like `branch`: an answer that changes it is refused.
        public let place: String?
        /// The sandbox's size in its provider's own terms; the asking agent's too.
        public let size: JSONValue?

        public init(
            title: String, agent: AgentKind, model: String?, effort: String?, mode: String?, brief: String,
            branch: String, place: String? = nil, size: JSONValue? = nil
        ) {
            self.title = title
            self.agent = agent
            self.model = model
            self.effort = effort
            self.mode = mode
            self.brief = brief
            self.branch = branch
            self.place = place
            self.size = size
        }
    }

    /// The provider `row` runs on, when it names one.
    public static func provider(of row: Row) -> SandboxProvider? { row.place.flatMap(SandboxProvider.init(rawValue:)) }

    /// The provider of the first row this device holds no key for: it cannot make that row's sandbox, so it cannot
    /// answer the ask.
    public func missingKey(holds: (SandboxProvider) -> Bool = { SandboxRecords.key(for: $0) != nil }) -> SandboxProvider? {
        rows.compactMap(Self.provider(of:)).first { !holds($0) }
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
    /// session's own, white once changed; a mode that asks for confirmation (Full Access) red,
    /// inherited or chosen.
    public struct Chips: Equatable, Sendable {
        public let model: String?
        public let modelChanged: Bool
        public let effort: String?
        public let effortChanged: Bool
        public let mode: String?
        public let modeChanged: Bool
        public let danger: Bool
        /// The provider a sandbox row runs on, as its place chip names it; nil for a row on the asking session's own
        /// computer, whose chip names that computer.
        public var place: String? = nil
    }

    /// `offered` is the Start pane's menu on the session's computer (`StartContext.modelChoices`), which names a model
    /// the session's menus don't; `raised` is the row as the ask raised it (`model(of:raised:session:)`).
    public static func chips(
        _ row: Row, session: SessionSummary, offered: [StartModelChoice] = [], raised: Row? = nil
    ) -> Chips {
        let chips = agentChips(row, session: session, offered: offered, raised: raised)
        guard let provider = provider(of: row) else { return chips }
        // A session in a sandbox works without asking: its mode is the agent's no-ask mode, in red.
        return Chips(
            model: chips.model, modelChanged: chips.modelChanged, effort: chips.effort, effortChanged: chips.effortChanged,
            mode: StartAskWords.noAskMode, modeChanged: true, danger: true, place: provider.displayName)
    }

    private static func agentChips(
        _ row: Row, session: SessionSummary, offered: [StartModelChoice], raised: Row?
    ) -> Chips {
        // A row of another agent: its own values only, as the Start pane names its model and the plain mode it starts
        // in; this session's menus and facts are another agent's.
        guard row.agent == session.agent else {
            let mode = row.mode.map { mode in plainMode(row.agent).flatMap { $0.value == mode ? $0.label : nil } ?? mode }
            return Chips(
                model: offered.first { chosen($0, row: row, raised: raised, session: session) }?.name ?? row.model,
                modelChanged: true,
                effort: row.effort.map(EffortConfirmation.label(for:)), effortChanged: row.effort != nil, mode: mode,
                modeChanged: row.mode != nil, danger: false)
        }
        let menus = session.menus
        let own = ownModel(session)
        let current = model(of: row, raised: raised, session: session)
        let modelChanged = current != own
        let entry = menuEntry(current, menus: menus)
        // As the reply bar names it: none on a model that offers none, "Default" on one where none is chosen.
        let effort = entry.map { entry in
            entry.efforts.isEmpty
                ? nil : RunSettings.effortInForce(on: entry, fact: startEffort(of: row, raised: raised, session: session))
                    .map(EffortConfirmation.label(for:)) ?? "Default"
        } ?? row.effort.map(EffortConfirmation.label(for:))
        let mode = row.mode ?? session.permissionMode?.value
        let shownMode = menus?.modes.first { $0.value == mode }
        // An unchanged model reads as the reply bar names the session's.
        let named = modelChanged ? row.model : session.model?.value ?? own
        return Chips(
            // A model the menus don't list reads as the Start pane names it, else as sent.
            model: modelChanged && entry == nil
                ? offered.first { chosen($0, row: row, raised: raised, session: session) }?.name ?? row.model
                : named.map { RunSettings.modelName(confirmed: $0, menus: menus, label: modelChanged ? nil : session.modelLabel).text },
            modelChanged: modelChanged,
            effort: effort,
            effortChanged: row.effort != nil && row.effort != session.effort?.value,
            mode: shownMode?.label ?? mode,
            modeChanged: row.mode != nil && row.mode != session.permissionMode?.value,
            danger: shownMode?.confirm == true)
    }

    /// This session's own model, as its menu selects it, else as its fact names it.
    private static func ownModel(_ session: SessionSummary) -> String? { session.menus?.selectedModel ?? session.model?.value }

    /// A model's entry in a run's menus, as RunSettings finds one: by its value, else (never "default") by the model it
    /// resolves to; none for a row naming no model.
    private static func menuEntry(_ model: String?, menus: RunMenus?) -> MenuModel? {
        guard let model else { return nil }
        return menus?.models.first { $0.value == model }
            ?? menus?.models.first { $0.value != "default" && $0.resolvedModel == model }
    }

    /// A start's model as a menu's row names it: none named is the agent's default, which Claude Code lists as
    /// `default`.
    private static func asListed(_ model: String?) -> String { model ?? "default" }

    /// The model a row starts on, as far as the app knows it: the one it names; naming none, the agent's default, which
    /// is this session's own only on a row of this session's agent that the ask raised naming none (ccd names the
    /// session's model whenever it knows it).
    static func model(of row: Row, raised: Row?, session: SessionSummary) -> String? {
        row.model ?? (row.agent == session.agent && raised?.model == nil ? ownModel(session) : nil)
    }

    /// The effort a row starts at, as far as the app knows it: the one it names; naming none, its model's default, which
    /// is this session's own only on a row the ask raised naming none (ccd names the session's effort whenever it knows
    /// it).
    static func startEffort(of row: Row, raised: Row?, session: SessionSummary) -> String? {
        row.effort ?? (raised?.effort == nil ? session.effort?.value : nil)
    }

    /// Whether `choice` is the row's model in its menu: the row's agent and model.
    public static func chosen(_ choice: StartModelChoice, row: Row, raised: Row? = nil, session: SessionSummary) -> Bool {
        AgentKind(choice.agent) == row.agent
            && asListed(choice.model) == asListed(model(of: row, raised: raised, session: session))
    }

    /// Whether `choice` is this session's own model, which its row in a row's menu says, so the way back is in view.
    public static func sessions(_ choice: StartModelChoice, session: SessionSummary) -> Bool {
        AgentKind(choice.agent) == session.agent && asListed(choice.model) == asListed(ownModel(session))
    }

    /// The mode a row of `agent` starts in once it is of another agent than this session's: that agent's plain default,
    /// sent as such and named as its menus name it (ccd's claude_host and codex_host `MODES`); none for an agent whose
    /// start takes no mode.
    static func plainMode(_ agent: AgentKind) -> (value: String, label: String)? {
        switch agent {
        case .claude: ("default", "Ask before edits")
        case .codex: ("auto", "Default")
        default: nil
        }
    }

    /// The row once `choice` is chosen from its model menu. A model of another agent than this session's starts that
    /// agent in its plain mode at its default effort; back on this session's agent, the row's mode and effort are as
    /// the ask raised them. On this session's agent, a row with no effort (one an earlier pick let go) takes the raised
    /// one again, and an effort the chosen model isn't known to offer is let go, as ccd would send it to the agent.
    public static func choose(_ choice: StartModelChoice, row: Row, raised: Row, session: SessionSummary) -> Row {
        var picked = row
        let agent = AgentKind(choice.agent)
        picked.agent = agent
        picked.model = choice.model
        if agent != row.agent {
            if agent == session.agent {
                picked.mode = raised.mode
                picked.effort = raised.effort
            } else {
                picked.mode = plainMode(agent)?.value
                picked.effort = nil
            }
        }
        if agent == session.agent {
            let offered = menuEntry(model(of: picked, raised: raised, session: session), menus: session.menus)?.efforts
            picked.effort = (picked.effort ?? raised.effort).flatMap { offered?.contains($0) == true ? $0 : nil }
        }
        return picked
    }

    /// The efforts a row's model menu offers, and the one in force, by the reply bar's one rule: its model's, from this
    /// session's menus. None for another agent's model, or one the menus don't list or that offers none.
    public static func efforts(
        _ row: Row, raised: Row? = nil, session: SessionSummary
    ) -> (efforts: [EffortChoice], inForce: EffortChoice?)? {
        let model = model(of: row, raised: raised, session: session)
        // A row in a sandbox on its agent's Default starts the model the sandbox's agent picks, whose efforts this
        // session's menus do not know (`StartContext.models`).
        guard row.agent == session.agent, provider(of: row) == nil || (model ?? "default") != "default",
            let entry = menuEntry(model, menus: session.menus),
            !entry.efforts.isEmpty
        else { return nil }
        let choice = { EffortChoice(value: $0, label: EffortConfirmation.label(for: $0)) }
        return (
            entry.efforts.map(choice),
            RunSettings.effortInForce(on: entry, fact: startEffort(of: row, raised: raised, session: session)).map(choice)
        )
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

    /// The ask, only when what its rows are read from is what ccd hashed: `display_text` matches the card's hash, and
    /// `tool_input` renders as that text. The iPhone draws and answers no other.
    public static func verified(_ card: ApprovalCard) -> StartAsk? {
        let verification = card.verification
        guard verification.hashMatchesDisplayText, verification.renderMatchesDisplayText else { return nil }
        return StartAsk(card: card)
    }

    /// A closed ask's receipt where it was asked: why nothing started and, when a person answered, on which device
    /// ("Nothing started · kept in this session from a Mac"). Nil when it started its sessions.
    public static func receipt(_ outcome: AnswerOutcome, on host: HostDevice = .current) -> String? {
        guard let line = closedLine(outcome) else { return nil }
        if case .start = outcome.decision { return line }
        return outcome.resolvedBy == .phone ? "\(line) \(outcome.provenance(on: host))" : line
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
