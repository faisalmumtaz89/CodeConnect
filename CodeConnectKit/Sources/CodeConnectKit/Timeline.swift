import Foundation

// MARK: - Items

public struct ToolItem: Sendable, Hashable {
    public var toolUseID: String?
    public var name: String
    public var argument: String?
    public var status: ToolStatus
    public var durationMS: Int?
    public var input: JSONValue?
    public var output: String?
    /// The call's input was cut short by the computer. A result cut short is `isOutputTruncated`.
    public var isTruncated: Bool
    /// What kind of call it is (`Category`): its run's words count calls by it (`SessionWords.run`).
    public var category: Category = .other
    /// False for a row built from a result alone, its call never seen (a resumed Codex history, a call on a page not
    /// loaded): it stands alone and ends a run (`ConversationRows`).
    public var callSeen = true
    /// The result's output was cut short by the computer: `output` is nil, and nothing is counted from it. What the
    /// computer kept of the result (its status, whether it was interrupted) still says how the call ended.
    public var isOutputTruncated = false
    /// What the result says beyond its text; nil from a computer that sends none, and for a result cut short.
    public var details: ToolResultDetails?
    /// When the call's own event and its result's were filed; nil where there is no such event (a result whose call
    /// was never seen). A start is never guessed.
    public var startedAt: Date?
    public var endedAt: Date?
    /// The family that sent the call; nil for an item built by hand.
    public var source: EventSource?
    /// The answered approval its line carries ("Ran … · Allowed"); nil for a call with none, or whose approval is not
    /// joined to it (`ApprovalJoin`). A call with one is drawn on its own line and ends a run (`ConversationRows.runs`).
    public var approval: ToolApproval?

    /// The call or its result was cut short by the computer.
    public var isCutShort: Bool { isTruncated || isOutputTruncated }

    /// The call's measured milliseconds: the provider's own duration when it gave one (a Codex duration leaves the
    /// wait out already), else the time from its call to its result less the wait for its approval, when that wait lies
    /// inside the call; nil when either end is missing or the result is dated before the call.
    public var measuredMS: Int? {
        if let durationMS { return durationMS }
        guard let startedAt, let endedAt, endedAt >= startedAt else { return nil }
        let wait = approval?.wait(from: startedAt, to: endedAt) ?? 0
        return Int(((endedAt.timeIntervalSince(startedAt) - wait) * 1000).rounded())
    }

    /// A page fetched, not a web search: Claude's WebFetch, ACP's Fetch. The call's line and its run's sentence both
    /// tell the two apart by this.
    public var isFetch: Bool { name.lowercased() == "webfetch" || name == "Fetch" }

    /// The kinds of call. The declaration order is the order a run's sentence names them (`SessionWords.run`).
    public enum Category: Sendable, Hashable, CaseIterable {
        case read, search, list, command, edit, web, mcp, agent, plan, other

        /// Antigravity by the kind its agent gave the call, never by its name, which for a call of no known kind is
        /// only its title. A Codex command by the actions Codex parsed from it (`command_actions`): one kind for all it
        /// names, else a command. Every other call by its name.
        static func of(name: String, source: EventSource, acpKind: String?, input: JSONValue?) -> Category {
            if source == .acp {
                switch acpKind {
                case "read": return .read
                case "search": return .search
                case "execute": return .command
                case "edit": return .edit
                default: return .other
                }
            }
            if source == .codex, name == "command" { return codexCommand(input) }
            if source == .codex, name == "file change" { return .edit }
            let word = name.lowercased()
            if word.hasPrefix("mcp__") { return .mcp }
            if commandNames.contains(word) { return .command }
            switch word {
            case "read": return .read
            case "search", "grep", "glob": return .search
            case "list": return .list
            case "edit", "multiedit", "write", "str_replace", "apply_patch", "diff", "notebookedit": return .edit
            case "task", "agent", "subagent": return .agent
            case "webfetch", "websearch", "web search", "web_search": return .web
            case "todowrite", "update_plan": return .plan
            default: return .other
            }
        }

        private static let commandNames: Set<String> = [
            "bash", "shell", "powershell", "terminal", "execute", "run_command", "run_commands", "run_shell_command",
            "shell_command", "exec_command", "run_terminal_cmd", "run_terminal_command", "exec", "local_shell",
        ]

        private static func codexCommand(_ input: JSONValue?) -> Category {
            var found: Category?
            for action in input?["command_actions"]?.arrayValue ?? [] {
                let kind: Category
                switch action["type"]?.stringValue {
                case "read": kind = .read
                case "search": kind = .search
                case "listFiles": kind = .list
                default: continue
                }
                if let found, found != kind { return .command }
                found = kind
            }
            return found ?? .command
        }
    }
}

public struct ApprovalItem: Sendable, Hashable, Identifiable {
    public var card: ApprovalCard
    public var requestedAt: Date
    /// Which *run* this card belongs to. Carried on the item because the Deck
    /// mixes cards from the whole fleet, where "the session you are looking at"
    /// is not a thing that exists — and because the answer has to name the run
    /// it came from, or a daemon holding two cards with one `request_id` cannot
    /// tell which of them was tapped.
    public var sessionKey: String
    /// `nil` while nobody has answered. Silence is never consent.
    public var outcome: AnswerOutcome?
    /// What became of a **Codex** card, which the wire reports in an entirely
    /// different shape — a bare `CodexResolution` carrying no decision, no
    /// actor's transport and no timestamp on most arms.
    ///
    /// Kept beside `outcome` rather than mapped onto it, because the two say
    /// different things and mapping would have to invent the difference: a
    /// `cleared(turn_aborted)` is not "denied", an answer may name no decision
    /// at all, and `AnswerOutcome` has no way to express either
    /// without claiming something. Both make the card non-actionable; only this
    /// one is allowed to describe a Codex ending.
    public var codexResolution: CodexResolution?
    /// The daemon's own classification, or nil on a daemon too old to send one.
    public var risk: WireRisk?
    /// Whether the phone can answer this card now: the card's own
    /// `question_hold`. Nil from a daemon below minor 21.
    public var questionHold: QuestionHold? = nil
    /// An answered card that its call's own line carries (`ToolItem.approval`). The timeline keeps it, for what reads a
    /// card by its id after the answer (the open decision sheet, `AppModel.resolution(of:)`); `TimelineBuilder.drawn`
    /// leaves it out.
    public var onItsCall = false

    /// Whether this card is still waiting on a human. **Either** ending
    /// retires it: a card the Mac already answered is not pending just because
    /// the ending arrived in Codex's shape rather than Claude's.
    public var isPending: Bool { outcome == nil && codexResolution == nil }

    /// The run *and* the request, because a `request_id` is only unique within
    /// one run. Two runs of the same project can raise the same id — the daemon
    /// says so in `ccd/src/state.rs`, where an unscoped answer to a shared id is
    /// refused rather than guessed at — and the Deck mixes the whole fleet into
    /// one list.
    public var id: String { "\(sessionKey)#\(card.requestID)" }

    /// The gate this card actually gets. See `RiskAssessment` for why the two
    /// classifiers are combined by taking the stricter one.
    public func assessment(profile: DaemonProfile) -> RiskAssessment {
        RiskAssessment.resolve(
            wire: risk, tool: card.toolName, input: card.toolInput, profile: profile)
    }

    /// The risk a row, a card or a count tags this request with, or nil for an ask to start sessions: no tool of the
    /// agent's runs on it, and the MEDIUM it would carry is only the default for a tool nothing recognises.
    public func shownRisk(profile: DaemonProfile) -> RiskClass? {
        StartAsk.verified(card) == nil ? assessment(profile: profile).effective : nil
    }
}

/// What a notice *means*, separate from what it says. Fleet status is derived
/// from this, never from the display copy — rewording a string must not be able
/// to change which band a session sorts into.
public enum NoticeKind: Sendable, Hashable {
    /// A `Stop` hook: the turn finished, the session is still alive.
    case turnComplete
    /// The person stopped the turn at the Mac. A boundary, like `turnComplete`:
    /// after an Esc, Claude writes no other end.
    case turnInterrupted
    case sessionEnded
    /// The run starting again after its first start: a restart or resume under
    /// the reader. Not work, so not activity.
    case sessionStart
    /// A background task's report handed to the agent. Claude Code delivers it
    /// as input, which wakes the agent — a turn the report starts, or the one it
    /// lands in — so it is activity, and never a boundary. A report recorded
    /// without being delivered (`queueTranscriptOnly`) is `.other`: it starts
    /// nothing.
    case taskReport
    /// Observation-about-our-observation; never evidence about the agent.
    case link
    case failure
    case other
}

/// One notice, as the timeline draws it. Its title and detail are often
/// someone else's words — a notification's message, a background task's
/// summary, an error, a command's output — so both are held `displaySafe`.
public struct NoticeItem: Sendable, Hashable {
    public var kind: NoticeKind
    public var symbol: String
    public var title: String
    public var detail: String?
    public var severity: NoticeSeverity
    /// The provider’s own words when the turn failed.
    public var failureMessage: String?
    /// A turn end that closes a command's own turn (`local_command`). The item stays, for the fleet's status; the
    /// session screen draws no row for it (`TimelineBuilder.drawn`), as a terminal run files no turn end there.
    public var endsCommand = false
    /// The sessions a main's ask started (`sessions_started`), by uid, in ccd's order: the block under its row.
    public var started: [String] = []
    /// The latest report from each of them on this timeline, by uid: what their block rows say once reported.
    public var reports: [String: Report] = [:]
    /// Who started this session, and when the ask was approved (`started_by`): its opening's first row (52).
    public var startedBy: StartedBy?

    public struct StartedBy: Sendable, Hashable {
        public let mainUID: String
        public let at: Date
    }
    /// A started session's report on its main (`report`): drawn as who, how it ended and when, over its words.
    public var report: Report?
    /// A started session that finished in its sandbox and is coming home (`coming_home`): its uid. Drawn by the block of
    /// what the main started, never as a row.
    public var comingHome: String?
    /// The sessions of this notice's block that are coming home, by uid, wherever on the timeline the notice came.
    public var homing: Set<String> = []
    /// A message this session sent (`mail_sent`, minor 74), at its latest state (`mail_state`).
    public var sentMail: SentMail?
    /// A message this session read (`mail_received`, minor 74).
    public var receivedMail: MailFact?
    /// The session this conversation went on in, or came from (`provider_handoff`, minor 89): its uid. The title says
    /// which, in the computer's words ("Continued in Codex", "Continued from Claude Code").
    public var continuation: String?
    /// A later state of a message this session sent (`mail_state`): folded into that message's row, never drawn.
    var mailState: MailStateChange?

    public struct SentMail: Sendable, Hashable {
        public let messageID: String
        public let toUID: String
        public let toComputer: String
        /// The receiving session's project, when it is on this computer.
        public let toProject: String?
        public let text: String
        public var state: MailLabel
        /// When it came to stand at `state`.
        public var at: Date
    }

    struct MailStateChange: Sendable, Hashable {
        let messageID: String
        let state: MailLabel
        let at: Date
    }

    public struct Report: Sendable, Hashable {
        public let fromUID: String
        /// How its turn ended, in ccd's words: the list's own.
        public let outcome: String
        public let at: Date
        /// Its words, whole: its last reply, "" when the turn wrote none.
        public let text: String
        public var commits = 0
        public var branch = ""
        public var uncommitted = false
        /// Sent to the main as mail (`mailed`, absent: true). False for an End whose last message had already come
        /// back: the notice only brings the main's block row up to date, and draws no row of its own on the Mac.
        public var mailed = true
        /// The message it went as (minor 74): the received box it stands for.
        public var messageID: String?
    }

    init(kind: NoticeKind, symbol: String, title: String, detail: String?, severity: NoticeSeverity) {
        self.kind = kind
        self.symbol = symbol
        self.title = title.displaySafe
        self.detail = detail?.displaySafe
        self.severity = severity
    }

    static let stopped = NoticeItem(kind: .turnInterrupted, symbol: "stop-circle", title: SessionWords.stopped, detail: nil, severity: .info)

    /// An agent woken to read its CodeConnect messages: a Codex wake line, or ccd's `mail_nudge` notice on a Claude run.
    /// A task report, so a woken run reads Running until the agent replies.
    static let mailWake = NoticeItem(
        kind: .taskReport, symbol: "chat-text", title: "Reading CodeConnect messages", detail: nil, severity: .info)

    /// The conversation was reset: a terminal run's `/clear` invocation, or ccd's `conversation_cleared` notice on a
    /// hosted run.
    static let conversationCleared = NoticeItem(
        kind: .other, symbol: "eraser", title: "Conversation cleared.", detail: nil, severity: .info)
}

public struct TimelineItem: Sendable, Hashable, Identifiable {
    public enum Content: Sendable, Hashable {
        case userMessage(String, isCommand: Bool = false)
        /// `isInterrupted` is the wire's own `interrupted` flag on a Codex
        /// message item: the reply was cut short by an abort, and a row that
        /// draws it as a finished thought is the phone contradicting the Mac.
        case agentMessage(String, isInterrupted: Bool = false)
        case tool(ToolItem)
        case approval(ApprovalItem)
        case notice(NoticeItem)
    }

    public let id: String
    public let seq: UInt64
    public let date: Date
    public let content: Content
    /// A person's message a Stop cancelled ("Not sent: stopped"): set only on a
    /// `userMessage` row whose send a `send_not_sent` notice named. Every other row
    /// is false. The row model carries it rather than the enum, so nothing that
    /// pattern-matches `Content` changes.
    public let notSent: Bool
    public fileprivate(set) var stoppedRequestID: String?
    /// A started session's first message, its brief, as its main sent it: the main's uid (52). Nil on every other row.
    public var briefFrom: String?

    public init(id: String, seq: UInt64, date: Date, content: Content, notSent: Bool = false) {
        self.id = id
        self.seq = seq
        self.date = date
        self.content = content
        self.notSent = notSent
    }

    var pendingApproval: ApprovalItem? {
        if case .approval(let item) = content, item.isPending { return item }
        return nil
    }

    /// Each row's place in a column that keeps the reader's row while a page of earlier history lands, in the order of
    /// `items`. A tool call is one row built from whichever of its events the loaded window holds (its call, the
    /// transcript's `tool_use`, or its result alone), and its id is that event's, so the id changes when the page brings
    /// the call; its place is the call itself (`toolUseID`), the same before and after. Every other row is placed by its
    /// id: a tool row with no `toolUseID`, a second row of a call already placed (two results drawn while their call is
    /// not loaded), and anything that is not a tool. Unique within `items`.
    public static func places(_ items: [TimelineItem]) -> [String] {
        var calls: Set<String> = []
        return items.map { item in
            guard case .tool(let tool) = item.content, let call = tool.toolUseID, calls.insert(call).inserted else {
                return item.id
            }
            return "tool.\(call)"
        }
    }
}

// MARK: - Builder

/// Turns the raw event log into the semantic timeline.
///
/// Two facts drive the whole design:
///   * the same tool call is reported by up to three sources (PreToolUse hook,
///     PostToolUse hook, transcript `tool_result`), and showing it three times
///     would be worse than showing nothing;
///   * an event log is append-only, so the builder is a pure function of the
///     events — no incremental state to get out of sync.
public enum TimelineBuilder {
    /// The seq of the newest prompt handed to the agent (`Event.startsTurn`),
    /// drawn or not, or 0 when there is none. A prompt Claude Code annulled is
    /// none: resuming a session whose last prompt went unanswered, it writes
    /// its placeholder reply, and that prompt will never be answered.
    static func lastPromptSeq(_ events: [Event]) -> UInt64 {
        for event in events.reversed() {
            if event.isClaudePlaceholderReply { return 0 }
            if event.startsTurn { return event.seq }
        }
        return 0
    }

    /// **The rows the session screen draws: every item, less a "Turn complete"
    /// that something on screen already ends, and an ask to start sessions that started them.**
    ///
    /// A turn that ends on Claude's words needs no second line saying so, nor
    /// one that ends on "Stopped", which says where the turn ended. A
    /// command's own turn end (`/clear`, `/compact`, `/effort low` on a run
    /// CodeConnect started) draws none either, as a terminal run files none. One
    /// that ends on a tool call, a card or nothing at all has no other end on
    /// screen, so its line stays, as does a turn's that failed, which a reply never ends. Only the row goes: the item stays in the timeline, where fleet
    /// status reads it.
    /// `keepingMail`: whether the app draws a message as a box or a row (`sentMail`, `receivedMail`). One that doesn't
    /// draws none of them, and keeps the tool rows that carry its messages.
    /// A message card once answered draws no row: what it sent or let in is drawn as its own row or box (54–60).
    public static func withoutAnsweredMessageCards(_ items: [TimelineItem], agent: AgentKind?) -> [TimelineItem] {
        items.filter { item in
            guard case .approval(let approval) = item.content, !approval.isPending else { return true }
            return MessageCard.step(card: approval.card, agent: agent) == nil
        }
    }

    /// A conversation draws no `sessions_start` call: its ask stands in for it, then what the ask started (49, 50). Why
    /// one started nothing is ccd's result, which only the agent reads. Nor Claude's search that only loads CodeConnect's
    /// own tools (`select:mcp__codeconnect__…`), whose names the person never sees.
    public static func withoutStartCalls(_ items: [TimelineItem]) -> [TimelineItem] {
        items.filter { item in
            guard case .tool(let tool) = item.content else { return true }
            return !tool.name.hasSuffix(StartAsk.toolName) && !loadsOnlyOurTools(tool)
        }
    }

    /// While its sandbox is paused or waking (`AppModel.sandboxPaused`) a session runs nothing, and a call still at work
    /// there waits on its card: only a turn held by a card lets a sandbox go quiet (ccd's quiet rule). A call waiting on
    /// its card has not run, and the card stands for it, as a waiting card stands for its call (tool calls, board 3): the
    /// conversation draws no line of the call, which would say that it runs or that it ran.
    public static func withoutHeldCalls(_ items: [TimelineItem], paused: Bool) -> [TimelineItem] {
        guard paused else { return items }
        return items.filter { item in
            guard case .tool(let tool) = item.content else { return true }
            return tool.status != .running
        }
    }

    private static func loadsOnlyOurTools(_ tool: ToolItem) -> Bool {
        guard tool.name == "ToolSearch", let query = tool.input?["query"]?.stringValue, query.hasPrefix("select:") else {
            return false
        }
        return query.dropFirst("select:".count).split(separator: ",")
            .allSatisfy { $0.trimmingCharacters(in: .whitespaces).hasPrefix("mcp__codeconnect__") }
    }

    public static func drawn(_ items: [TimelineItem], keepingMail: Bool = false) -> [TimelineItem] {
        items.enumerated().compactMap { index, item in
            if !keepingMail, case .notice(let notice) = item.content, notice.sentMail != nil || notice.receivedMail != nil {
                return nil
            }
            if case .notice(let notice) = item.content, notice.comingHome != nil { return nil }
            // An answered card its call's line carries draws no row of its own.
            if case .approval(let card) = item.content, card.onItsCall { return nil }
            // An ask that started its sessions draws nothing: the started notice and its block stand there (50).
            if case .approval(let ask) = item.content, ask.card.toolName == StartAsk.toolName, let outcome = ask.outcome,
                case .start = outcome.decision, outcome.detail == nil
            {
                return nil
            }
            guard case .notice(let notice) = item.content, notice.kind == .turnComplete, notice.severity != .failure
            else { return item }
            if notice.endsCommand { return nil }
            guard index > 0 else { return item }
            switch items[index - 1].content {
            case .agentMessage: return nil
            case .notice(let before) where before.kind == .turnInterrupted: return nil
            // A command's output row (`terminal-window`, its only user) already ends the turn on screen,
            // so a hosted command whose end carries no `local_command` — a declined `/help`, whose words
            // are the daemon's not claude's — draws no second "Turn complete" after it.
            case .notice(let before) where before.symbol == "terminal-window": return nil
            default: return item
            }
        }
    }

    /// `accountName` names an account by its id as this app's account book knows it, or nil
    /// when it does not; a failed switch's row reads it, else the label its event carries. `keepsWorktree`: the run
    /// works in a worktree of its own that stays (`SessionSummary.inWorktree`), which the end the person asked for
    /// says. `sandbox` names the provider and the agent of a session in a sandbox, whose daemon's notices of its cap and of
    /// its agent's refused sign-in read in their words.
    static func build(
        _ events: [Event], accountName: (String?) -> String? = { _ in nil }, keepsWorktree: Bool = false,
        sandbox: (provider: String, agent: String)? = nil
    ) -> [TimelineItem] {
        guard !events.isEmpty else { return [] }

        var resultsByToolUse: [String: ToolOutcome] = [:]
        var outcomesByRequest: [String: AnswerOutcome] = [:]
        var codexResolutionsByRequest: [String: CodexResolution] = [:]
        var codexAnsweredAtByRequest: [String: Date] = [:]
        var hookToolCallIDs: Set<String> = []
        // Where Claude's transcript puts each call. The hook files a call when
        // Claude runs it, which for a prompt queued during a turn can be before
        // the daemon has read the last turn's end; the transcript has the call
        // after that end, in the turn it belongs to.
        var transcriptToolUseSeqs: [String: UInt64] = [:]
        /// Claude's questions, by tool-use id. A question is one thing to the
        /// reader: its card says everything its tool call does — the question,
        /// and how it ended — and the call's own duration is Claude's, not the
        /// minute the reader took to answer.
        var questionToolUseIDs: Set<String> = []
        var lastTurnEndSeq: UInt64 = 0
        // The turns whose end says they failed (run state 04): that end's row says what failed, so the turn's own
        // error words (Claude's API error reply, an agent's `error`) draw no row of their own.
        var failedTurns: Set<String> = []
        // The sends a Stop cancelled, by request_id: their person-message rows read
        // "Not sent: stopped" and the `send_not_sent` notice itself draws no row.
        var stoppedSends: Set<String> = []

        for event in events {
            switch event.kind {
            case .toolCall:
                if let id = event.toolUseID { hookToolCallIDs.insert(id) }
            case .agentMessage:
                for use in event.agentToolUses { transcriptToolUseSeqs[use.id] = event.seq }
            case .toolResult:
                absorbResult(event, into: &resultsByToolUse)
            case .approvalResolved:
                if let outcome = event.approvalOutcome {
                    outcomesByRequest[outcome.requestID] = outcome
                } else if let requestID = event.codexResolvedRequestID,
                    let resolution = event.codexResolution
                {
                    // The second arm, and the order matters: Claude's shape is
                    // tried first and wins where both could apply, so the Codex arm
                    // cannot change what a Claude session does. A Codex payload
                    // fails the first read (it has no `request_id` *inside* an
                    // `AnswerOutcome`, and none of that struct's other required
                    // fields) and lands here.
                    codexResolutionsByRequest[requestID] = resolution
                    codexAnsweredAtByRequest[requestID] = ISO8601.parse(event.ts)
                }
            case .approvalRequest:
                if let card = event.approvalCard, card.toolName == QuestionCard.toolName {
                    questionToolUseIDs.insert(card.requestID)
                }
            case .notification:
                if let requestID = event.sendNotSentStoppedRequestID {
                    stoppedSends.insert(requestID)
                }
            case .sessionEnd, .turnComplete:
                // Both close a turn, which is what an unresolved tool call is
                // measured against. Only one of them also ends the session.
                lastTurnEndSeq = max(lastTurnEndSeq, event.seq)
                if event.turnFailure != nil, let turn = event.turnID { failedTurns.insert(turn) }
            default:
                break
            }
        }

        var items: [TimelineItem] = []
        items.reserveCapacity(events.count)
        // The cards and the calls an answered card may be joined to (`ApprovalJoin`), by their items' ids.
        var joinCards: [ApprovalJoin.Card] = []
        var joinCalls: [ApprovalJoin.Call] = []
        /// Whether the link has been anything but attached. Until then an
        /// `attached` is the agent host registering at spawn, which says
        /// nothing to the reader; after it, `attached` is the recovery.
        var linkWasDown = false
        /// Whether the run has ended. Its agent host's link coming and going
        /// around the end — it lets go of the daemon to say the run is over —
        /// is the ending itself, which the end's own row already says; until a
        /// new start, the link says nothing about anything still running.
        var runEnded = false
        let opening = openingEvent(in: events)?.seq
        /// The model Codex's settings named last: a Codex start names none of its own, and its settings come first.
        var codexModel: String?
        /// The run was moved to another account and has not started again yet: the start that follows is that
        /// restart, which says nothing to the reader.
        var switched = false
        // The conversation went on in another agent's session: the stop that followed was the computer's, not the person's.
        var continuedAway = false
        var stoppedTurns: Set<String> = []
        // Older Claude transcripts can carry an interrupt marker without a turn id.
        var unmatchedMarker: Event?

        for event in events {
            switch event.kind {
            case .userMessage:
                let isInterrupt = event.isClaudeInterrupt
                if !isInterrupt { unmatchedMarker = nil }
                // Local-command lines first: a built-in slash command records
                // itself as XML-ish markup in user-type lines (measured:
                // caveat, invocation, stdout), and rendering those as a
                // person's words shows tag soup under a YOU label. The
                // invocation renders as the command the user actually issued;
                // Claude Code's stdout renders as the notice it is; the
                // caveat is boilerplate addressed to the model, not a message.
                if let local = event.localCommand {
                    switch local {
                    case .caveat:
                        break
                    case .invocation(let command, _):
                        if let text = local.invocationText {
                            // `/clear` rotates the transcript: Claude Code
                            // opens a NEW file whose first user entry is this
                            // very invocation (measured), so its arrival IS
                            // the observable completion — the daemon is
                            // following the fresh conversation. Rendered as
                            // the fact it proves rather than as typed input.
                            // By name: it takes an optional one (`/clear
                            // next-task`), and `/new` and `/reset` are recorded
                            // as `/clear` (2.1.289).
                            if command == "/clear" {
                                items.append(event.item(.notice(.conversationCleared)))
                            } else {
                                items.append(
                                    event.item(
                                        .userMessage(text, isCommand: true),
                                        notSent: event.sendRequestID.map(stoppedSends.contains) ?? false))
                            }
                        }
                    case .output(let text):
                        // A full sentence is not a title. The title names the
                        // kind of fact; the verbatim output is the detail.
                        if !text.isEmpty {
                            // **The verb decides the title.** `Kept model as X`
                            // is Claude Code's *no-change* receipt — what it
                            // prints when its confirmation was cancelled or the
                            // same model re-chosen. Filed under "Model changed"
                            // it is a permanent contradiction: the title saying
                            // one thing and the verbatim detail directly below
                            // it the other.
                            let title: String
                            switch ModelConfirmation.parse(text) {
                            case .set: title = "Model changed"
                            case .kept: title = "Model unchanged"
                            case nil: title = "Command output"
                            }
                            items.append(
                                event.item(
                                    .notice(
                                        NoticeItem(
                                            kind: .other,
                                            symbol: "terminal-window",
                                            title: title,
                                            detail: text,
                                            severity: .info))))
                        }
                    }
                } else if isInterrupt {
                    if let turn = event.turnID, !stoppedTurns.insert(turn).inserted { break }
                    unmatchedMarker = event
                    items.append(event.item(.notice(.stopped)))
                } else if let notification = event.taskNotification {
                    // The Mac's one row: `⏺ <summary> · <time>`, its dot
                    // coloured by the task's status. A report with no summary
                    // draws nothing, as it says nothing the reader can use.
                    if let line = notification.line {
                        items.append(
                            event.item(
                                .notice(
                                    NoticeItem(
                                        kind: event.isTranscriptOnly ? .other : .taskReport,
                                        symbol: "circle-fill",
                                        title: line,
                                        detail: nil,
                                        severity: notification.severity))))
                    }
                } else if event.source == .codex, let text = event.userText,
                    MailNudge.all.contains(text) {
                    // ccd files a Codex mail wake (protocol::ipc MAIL_NUDGE_*) as the turn's
                    // user message, but it is not the person speaking — so it draws as the
                    // mail notice, like `/clear` above, never a `you:` bubble. `.taskReport`
                    // (not `.other`) keeps a mail-woken run Running: Codex emits no
                    // turn-start event, so the wake line is the only activity until the
                    // agent's first reply.
                    items.append(event.item(.notice(.mailWake)))
                } else if event.sentCommand == "clear" {
                    // A `/clear` an app sent a run CodeConnect started draws no row of its own: ccd's
                    // `conversation_cleared` notice is the row, as a terminal run's clear draws the notice alone.
                } else if event.isPersonsWords, let text = event.userText {
                    // A command an app sent (`command`) draws as a command row, as a terminal run's invocation
                    // does; it starts its turn by `Event.startsTurn`, so the run reads Running until that turn ends.
                    items.append(
                        event.item(
                            .userMessage(text, isCommand: event.sentCommand != nil),
                            notSent: event.sendRequestID.map(stoppedSends.contains) ?? false))
                }

            case .agentMessage:
                // Claude's resume placeholder is not a reply: no row, and so
                // no activity on the fleet.
                if event.isClaudePlaceholderReply { break }
                if event.payload["isApiErrorMessage"]?.boolValue == true, event.turnID.map(failedTurns.contains) == true {
                    break
                }
                if let text = event.agentText {
                    items.append(
                        event.item(.agentMessage(text, isInterrupted: event.isInterruptedItem)))
                }
                // Only when the PreToolUse hook missed the call entirely.
                for use in event.agentToolUses
                where !hookToolCallIDs.contains(use.id) && !questionToolUseIDs.contains(use.id) {
                    let outcome = resultsByToolUse[use.id]
                    let tool = ToolItem(
                        toolUseID: use.id,
                        name: use.name,
                        argument: ToolSummary.principalArgument(tool: use.name, input: use.input),
                        status: status(
                            for: use.id, outcome: outcome, eventSeq: event.seq,
                            approvals: outcomesByRequest, turnEnd: lastTurnEndSeq),
                        durationMS: outcome?.durationMS,
                        input: use.input,
                        output: outcome?.text,
                        isTruncated: event.isTruncated,
                        category: .of(name: use.name, source: event.source, acpKind: nil, input: use.input),
                        isOutputTruncated: outcome?.isTruncated ?? false,
                        details: outcome?.details,
                        startedAt: event.time,
                        endedAt: outcome?.endedAt,
                        source: event.source)
                    // One assistant turn can announce several tool uses, so the
                    // event id alone would not be unique.
                    let item = event.item(.tool(tool), suffix: "#\(use.id)")
                    joinCalls.append(.init(
                        item: item.id, sessionKey: event.sessionKey, id: use.id, turnID: event.turnID, source: event.source))
                    items.append(item)
                }

            case .toolCall:
                let id = event.toolUseID
                if let id, questionToolUseIDs.contains(id) { break }
                let outcome = id.flatMap { resultsByToolUse[$0] }
                let name = event.toolName ?? "tool"
                if let id {
                    joinCalls.append(.init(
                        item: event.id, sessionKey: event.sessionKey, id: id, turnID: event.turnID, source: event.source))
                }
                items.append(
                    event.item(
                        .tool(
                            ToolItem(
                                toolUseID: id,
                                name: name,
                                argument: ToolSummary.principalArgument(
                                    tool: name, input: event.toolInput),
                                status: status(
                                    for: id, outcome: outcome,
                                    eventSeq: id.flatMap { transcriptToolUseSeqs[$0] } ?? event.seq,
                                    approvals: outcomesByRequest, turnEnd: lastTurnEndSeq),
                                durationMS: outcome?.durationMS,
                                input: event.toolInput,
                                output: outcome?.text,
                                isTruncated: event.isTruncated,
                                category: .of(
                                    name: name, source: event.source,
                                    acpKind: event.payload["kind"]?.stringValue ?? outcome?.kind,
                                    input: event.toolInput),
                                isOutputTruncated: outcome?.isTruncated ?? false,
                                details: outcome?.details,
                                startedAt: event.time,
                                endedAt: outcome?.endedAt,
                                source: event.source))))

            case .toolResult:
                // Folded into its call above, the hook's or the transcript's,
                // unless the call was never seen.
                guard let id = event.toolUseID, !hookToolCallIDs.contains(id),
                    transcriptToolUseSeqs[id] == nil, !questionToolUseIDs.contains(id)
                else { break }
                let outcome = resultsByToolUse[id]
                let name = event.toolName ?? "tool"
                items.append(
                    event.item(
                        .tool(
                            ToolItem(
                                toolUseID: id,
                                name: name,
                                argument: ToolSummary.principalArgument(
                                    tool: name, input: event.toolInput),
                                status: outcome?.status ?? .unresolved,
                                durationMS: outcome?.durationMS,
                                // What the result says its call was given, never the outcome as if it were the input.
                                input: event.callInput,
                                output: outcome?.text,
                                // The result is all there is: its call's input is absent, not cut.
                                isTruncated: false,
                                category: .of(
                                    name: name, source: event.source, acpKind: outcome?.kind, input: event.callInput),
                                callSeen: false,
                                isOutputTruncated: outcome?.isTruncated ?? false,
                                details: outcome?.details,
                                endedAt: outcome?.endedAt,
                                source: event.source))))

            case .other("codex_mcpToolCall"):
                // A Codex MCP call (msg_read/msg_send) is call+result in one event, filed as
                // Other by ccd; without this it drew no row (the person never saw what messages Codex
                // read or sent). Its result is an MCP content-block array, read via the shared mcpBlocksText.
                guard let call = event.codexMcpToolCall else { break }
                items.append(
                    event.item(
                        .tool(
                            ToolItem(
                                toolUseID: event.itemID,
                                name: call.name,
                                argument: ToolSummary.principalArgument(
                                    tool: call.name, input: call.input),
                                status: call.status,
                                durationMS: call.durationMS,
                                input: call.input,
                                output: call.output,
                                isTruncated: event.isTruncated,
                                category: .mcp,
                                isOutputTruncated: event.isTruncated,
                                source: event.source))))

            case .other("codex_plan"):
                // Codex's plan, filed as Other by ccd, is the turn's reply in Plan mode: drawn as the agent's
                // prose, where it happened.
                guard let text = event.codexPlanText else { break }
                items.append(event.item(.agentMessage(text, isInterrupted: event.isInterruptedItem)))

            case .approvalRequest:
                guard let card = event.approvalCard else {
                    items.append(
                        event.item(
                            .notice(
                                NoticeItem(
                                    kind: .failure,
                                    symbol: "warning",
                                    title: "Approval request could not be read",
                                    detail: "\(HostDevice.current.computer("The computer")) sent a card this app couldn’t read.",
                                    severity: .warning))))
                    break
                }
                if ApprovalJoin.approvesACall(card) {
                    joinCards.append(.init(
                        item: event.id, sessionKey: event.sessionKey, requestID: card.requestID, itemID: event.itemID,
                        turnID: event.turnID))
                }
                items.append(
                    event.item(
                        .approval(
                            ApprovalItem(
                                card: card,
                                requestedAt: event.date,
                                sessionKey: event.sessionKey,
                                outcome: outcomesByRequest[card.requestID],
                                codexResolution: codexResolutionsByRequest[card.requestID],
                                risk: card.risk ?? event.declaredRisk,
                                questionHold: card.questionHold))))

            case .approvalResolved:
                break  // shown on the card it resolves

            case .notification:
                // A send_not_sent notice is consumed into the person's row it cancelled
                // (its `notSent`, set above), not drawn as its own row.
                if event.sendNotSentStoppedRequestID != nil { break }
                guard let notice = notice(for: event, accountName: accountName, sandbox: sandbox) else {
                    break
                }
                if notice.continuation != nil, event.payload["direction"]?.stringValue == "to" { continuedAway = true }
                items.append(event.item(.notice(notice)))

            case .sessionEnd:
                unmatchedMarker = nil
                while case .notice(let notice)? = items.last?.content, notice.kind == .link {
                    items.removeLast()
                }
                // A switch of account is no end: the run reads live throughout and nothing is drawn for it; its link
                // letting go and coming back, and its next process's start, are the switch itself. The person's message
                // that moved it is its one row. Nor is a move to another place: the run carries on there.
                if event.switchedToLabel != nil || event.endedForMove || event.payload["rewinding"]?.boolValue == true {
                    switched = true
                    linkWasDown = false
                    break
                }
                switched = false
                runEnded = true
                items.append(event.item(.notice(endNotice(for: event, keepsWorktree: keepsWorktree, continuedAway: continuedAway))))

            case .turnComplete:
                defer { unmatchedMarker = nil }
                if event.turnFailure == nil, event.isStoppedTurnEnd {
                    if let turn = event.turnID, !stoppedTurns.insert(turn).inserted { break }
                    if let marker = unmatchedMarker, marker.turnID == nil || event.turnID == nil { break }
                    items.append(event.item(.notice(.stopped)))
                    break
                }
                var end = endNotice(for: event)
                end.failureMessage = event.turnFailure?.message?.displaySafe
                end.endsCommand = event.endedCommand != nil
                items.append(event.item(.notice(end)))

            case .sessionStart:
                unmatchedMarker = nil
                runEnded = false
                if switched {
                    switched = false
                    break
                }
                if event.seq != opening, let start = startItem(event, model: event.modelName ?? codexModel) {
                    items.append(start)
                }

            case .linkState:
                guard !runEnded, let fact = event.linkStateFact else { break }
                let wasDown = linkWasDown
                linkWasDown = fact.link != "attached"
                if fact.link == "attached", !wasDown { break }
                items.append(
                    event.item(
                        .notice(
                            NoticeItem(
                                kind: .link,
                                symbol: fact.link == "attached" ? "link" : "link-simple",
                                title: "Link \(fact.link)",
                                detail: fact.reason,
                                severity: fact.link == "attached" ? .info : .warning))))

            case .error:
                if event.turnID.map(failedTurns.contains) == true { break }
                items.append(
                    event.item(
                        .notice(
                            NoticeItem(
                                kind: .failure,
                                symbol: "warning-octagon",
                                title: "Error",
                                detail: event.payload.firstString("message", "error")
                                    ?? event.payload.prettyJSONString,
                                severity: .failure))))

            case .other("codex_settings"):
                codexModel = event.payload["model"]?.stringValue

            case .resync, .usage, .reasoning, .other:
                // resync is a banner, not a row; usage/reasoning are noise
                break
            }

        }

        // A session opens with its start, then the person's first message, for every agent, however ccd filed the
        // two (a hosted Claude start's message before Claude's start); only while its first event is loaded and its
        // start is one of the rows, so a restart or a later page is never put above a message.
        if opening == nil, events.contains(where: { $0.seq == 1 }),
            let first = items.firstIndex(where: { item in
                switch item.content {
                case .userMessage: true
                case .notice(let notice): notice.kind == .sessionStart
                default: false
                }
            }),
            case .userMessage = items[first].content, items.indices.contains(first + 1),
            case .notice(let start) = items[first + 1].content, start.title == SessionWords.sessionStarted
        {
            items.swapAt(first, first + 1)
        }

        // A started session opens with who started it, then its brief, marked as theirs (52), however ccd filed the two;
        // only while its first event is loaded, so a page further on never marks a later message as the brief.
        if events.contains(where: { $0.seq == 1 }),
            let at = items.firstIndex(where: { if case .notice(let n) = $0.content { n.startedBy != nil } else { false } }),
            case .notice(let notice) = items[at].content, let main = notice.startedBy?.mainUID,
            let brief = items.firstIndex(where: { if case .userMessage = $0.content { true } else { false } })
        {
            items[brief].briefFrom = main
            // The two together, the opening first, where the earlier of them stood.
            if at < brief { items.insert(items.remove(at: brief), at: at + 1) } else { items.insert(items.remove(at: at), at: brief) }
        }

        joinApprovals(in: &items, cards: joinCards, calls: joinCalls, codexAnsweredAt: codexAnsweredAtByRequest)
        items = foldingMailStates(items)

        // A started notice's block reads each session's latest report, wherever on the timeline it came.
        let reports = latestReports(items)
        let homing = Set(items.compactMap { item -> String? in
            if case .notice(let notice) = item.content { notice.comingHome } else { nil }
        })
        if !reports.isEmpty || !homing.isEmpty {
            for index in items.indices {
                guard case .notice(var notice) = items[index].content, !notice.started.isEmpty else { continue }
                notice.reports = reports.filter { notice.started.contains($0.key) }
                notice.homing = homing.intersection(notice.started)
                let item = items[index]
                items[index] = TimelineItem(id: item.id, seq: item.seq, date: item.date, content: .notice(notice), notSent: item.notSent)
            }
        }
        return items
    }

    /// Each answered card that belongs to a call (`ApprovalJoin`) is marked as on it, and its call carries the approval.
    private static func joinApprovals(
        in items: inout [TimelineItem], cards: [ApprovalJoin.Card], calls: [ApprovalJoin.Call],
        codexAnsweredAt: [String: Date]
    ) {
        let joined = ApprovalJoin.calls(of: cards, among: calls)
        guard !joined.isEmpty else { return }
        let places = Dictionary(items.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        for (cardID, callID) in joined {
            guard let cardItem = places[cardID], let callItem = places[callID],
                case .approval(var card) = items[cardItem].content, !card.isPending,
                case .tool(var tool) = items[callItem].content
            else { continue }
            card.onItsCall = true
            tool.approval = ToolApproval(
                verdict: ToolApproval.verdict(outcome: card.outcome, resolution: card.codexResolution),
                requestedAt: card.requestedAt,
                answeredAt: card.outcome.flatMap { ISO8601.parse($0.resolvedAt) } ?? codexAnsweredAt[card.card.requestID])
            for (index, content) in [(cardItem, TimelineItem.Content.approval(card)), (callItem, .tool(tool))] {
                let item = items[index]
                items[index] = TimelineItem(id: item.id, seq: item.seq, date: item.date, content: content, notSent: item.notSent)
            }
        }
    }

    /// What a start that draws a row says, by what Claude Code reports started
    /// it (2.1.289: `startup`, `resume`, `clear`, `compact`, `fork`). A resume
    /// or a compaction is the same session going on; `/clear` already has its
    /// row, "Conversation cleared.", so its start draws none.
    ///
    /// A hosted run's agent host files a start for every init claude sends: a
    /// launch's first says `startup`, a clear's says `clear`, and each later
    /// turn's says nothing, so a hosted start with no source is a turn going
    /// on and draws none. A Codex start never says what started it (ccd's Codex
    /// adapter files the thread's folder, rollout and CLI version only), so it
    /// keeps its row.
    /// Only a complete beginning identifies the session's own start. A start after a message or on a later page is
    /// a restart in the timeline. Link and engine notices can precede either.
    private static func openingEvent(in events: [Event]) -> Event? {
        guard events.first?.seq == 1,
            let first = events.first(where: { $0.kind != .linkState && $0.kind != .error && $0.kind != .notification }),
            first.kind == .sessionStart
        else { return nil }
        return first
    }

    static func opening(in events: [Event]) -> TimelineItem? {
        openingEvent(in: events).flatMap { startItem($0, model: $0.modelName) }
    }

    /// The start's row, naming `model`, the model the agent started on.
    private static func startItem(_ event: Event, model: String?) -> TimelineItem? {
        guard let title = startTitle(source: event.payload["source"]?.stringValue, origin: event.source) else { return nil }
        return event.item(.notice(NoticeItem(
            kind: .sessionStart, symbol: "play-circle", title: title, detail: model, severity: .info)))
    }

    private static func startTitle(source: String?, origin: EventSource) -> String? {
        switch source {
        case "resume": return "Session resumed"
        case "compact": return "Conversation compacted"
        case "clear": return nil
        case nil where origin == .sdk: return nil
        default: return SessionWords.sessionStarted
        }
    }

    // MARK: Tool results

    private struct ToolOutcome {
        var status: ToolStatus
        var durationMS: Int?
        var text: String?
        /// A result the computer cut short has been seen and no whole one yet: `text` is nil.
        var isTruncated = false
        var sawWhole = false
        var details: ToolResultDetails?
        /// When the first result for the call was filed.
        var endedAt: Date?
        /// An Antigravity result's ACP kind (`tool`), which names what its call did.
        var kind: String?
    }

    /// Merges the PostToolUse hook and the transcript `tool_result` for one
    /// call. They disagree usefully: the hook has the timing, the transcript has
    /// Claude's own `is_error` verdict.
    private static func absorbResult(_ event: Event, into table: inout [String: ToolOutcome]) {
        guard let id = event.toolUseID else { return }
        var outcome = table[id] ?? ToolOutcome(status: .succeeded, durationMS: nil, text: nil)

        if let response = event.toolResponse {
            if response["interrupted"]?.boolValue == true { outcome.status = .interrupted }
            let stdout = response["stdout"]?.stringValue ?? ""
            let stderr = response["stderr"]?.stringValue ?? ""
            let combined = [stdout, stderr].filter { !$0.isEmpty }.joined(separator: "\n")
            if !combined.isEmpty { outcome.text = combined }
            if outcome.text == nil, let plain = response.stringValue { outcome.text = plain }
        }
        // **The Codex adapter's own result shape**, which is not the hook's:
        // `tool_result_payload` writes `status`, `interrupted`, `exit_code` and
        // `aggregated_output` at the top level, and there is no `tool_response`
        // for the block above to read. Left unread, every Codex command in the
        // daemon's own capture rendered as "done" — including a non-zero exit,
        // which is the outcome a reader most needs the truth about.
        if let codex = event.codexToolOutcome {
            outcome.status = codex.status
            if let text = codex.output, outcome.text == nil { outcome.text = text }
        }
        if let duration = event.durationMS { outcome.durationMS = duration }

        if let transcript = event.transcriptToolResult {
            if transcript.isError { outcome.status = .failed }
            if outcome.text == nil { outcome.text = transcript.text }
        }
        if event.isTruncated {
            // A whole result is never undone by a cut copy of it. What ccd kept of the replaced result (the block's
            // `is_error`; the `status`, `exit_code` and `interrupted` read above) still says how the call ended.
            if !outcome.sawWhole { outcome.isTruncated = true }
            if event.payload["is_error"]?.boolValue == true { outcome.status = .failed }
        } else {
            outcome.sawWhole = true
            outcome.isTruncated = false
            if let details = event.resultDetails { outcome.details = details }
        }
        if let at = event.time, outcome.endedAt.map({ at < $0 }) ?? true { outcome.endedAt = at }
        if event.source == .acp, let kind = event.payload["tool"]?.stringValue { outcome.kind = kind }

        table[id] = outcome
    }

    /// A call with no result is only "running" while there is still a turn it
    /// could belong to.
    ///
    /// A deny given from an app, and confirmed, means the call never ran, so it
    /// outranks the error result Claude then files for it. A deny the computer
    /// recorded is no such proof (a Yes at the Mac followed by Esc records one),
    /// so the result keeps its reading.
    private static func status(
        for toolUseID: String?, outcome: ToolOutcome?, eventSeq: UInt64,
        approvals: [String: AnswerOutcome], turnEnd: UInt64
    ) -> ToolStatus {
        if let toolUseID, approvals[toolUseID]?.resolvedBy == .phone,
            let denied = statusFromApproval(toolUseID: toolUseID, approvals: approvals)
        {
            return denied
        }
        if let outcome { return outcome.status }
        if let fromApproval = statusFromApproval(toolUseID: toolUseID, approvals: approvals) {
            return fromApproval
        }
        return eventSeq < turnEnd ? .unresolved : .running
    }

    /// The tool status an approval *alone* justifies, or `nil` when it justifies
    /// none and the timing verdict should stand. Internal (not private) and free
    /// of the private `ToolOutcome` type so the honesty rule is unit-testable.
    ///
    /// An indeterminate answer is one the daemon could not confirm reached the
    /// agent, so it is no evidence the call was blocked and must never stamp a
    /// definitive `denied` — it falls through exactly as an unrecognised decision
    /// does. A `timeout` is a card nobody answered, so its `deny` blocked nothing
    /// anyone decided, and it falls through too.
    static func statusFromApproval(
        toolUseID: String?, approvals: [String: AnswerOutcome]
    ) -> ToolStatus? {
        guard let toolUseID, let answer = approvals[toolUseID], !answer.indeterminate,
            answer.resolvedBy != .timeout
        else {
            return nil
        }
        switch answer.decision {
        case .deny, .decline: return .denied
        case .allow, .option, .optionId, .text, .answers, .start, .unrecognised: return nil
        }
    }

    // MARK: Notices

    /// A main's ask started sessions: from which commit, when it was approved, and the sessions, for the block under its
    /// row (50); nil for one missing them, which is drawn as any other notice.
    private static func startedNotice(_ event: Event) -> NoticeItem? {
        guard let oid = event.payload["oid"]?.stringValue,
            let at = event.payload["approved_at"]?.stringValue.flatMap(ISO8601.parse),
            let uids = event.payload["session_uids"]?.arrayValue?.compactMap(\.stringValue), !uids.isEmpty
        else { return nil }
        var notice = NoticeItem(
            kind: .other, symbol: "check-circle", title: StartAskWords.started(uids.count, sha: oid, at: at),
            detail: nil, severity: .info)
        notice.started = uids
        return notice
    }

    /// A started session's opening row (52): who started it, named where it is drawn, and when the ask was approved. Nil
    /// for one missing them, which is drawn as any other notice.
    private static func startedByNotice(_ event: Event) -> NoticeItem? {
        guard let main = event.payload["main_uid"]?.stringValue,
            let at = event.payload["approved_at"]?.stringValue.flatMap(ISO8601.parse)
        else { return nil }
        var notice = NoticeItem(
            kind: .other, symbol: "arrow-elbow-down-right", title: StartAskWords.startedBy(nil, at: at), detail: nil,
            severity: .info)
        notice.startedBy = NoticeItem.StartedBy(mainUID: main, at: at)
        return notice
    }

    /// A started session that finished in its sandbox (`coming_home`): it draws no row; its block names it. Nil for one
    /// missing its uid, which is drawn as any other notice.
    private static func comingHomeNotice(_ event: Event) -> NoticeItem? {
        guard let uid = event.payload["from_uid"]?.stringValue else { return nil }
        var notice = NoticeItem(kind: .other, symbol: "house", title: StartAskWords.comingHome, detail: nil, severity: .info)
        notice.comingHome = uid
        return notice
    }

    /// The line a conversation's other session leaves in this one (`provider_handoff`): the computer's own words, and
    /// the session they point to. Nil for one missing either, which is drawn as any other notice.
    private static func continuationNotice(_ event: Event) -> NoticeItem? {
        guard let message = event.notificationMessage, let uid = event.payload["session_uid"]?.stringValue,
            !uid.isEmpty
        else { return nil }
        var notice = NoticeItem(
            kind: .other, symbol: "arrow-elbow-down-right", title: message, detail: nil, severity: .info)
        notice.continuation = uid
        return notice
    }

    /// A started session's report on its main (51): its title is the fleet's, so the row is named where it is drawn; the
    /// notice's own title names no one. Nil for one missing its fields, which is drawn as any other notice.
    private static func reportNotice(_ event: Event) -> NoticeItem? {
        guard let uid = event.payload["from_uid"]?.stringValue, let outcome = event.payload["outcome"]?.stringValue,
            let at = event.payload["at"]?.stringValue.flatMap(ISO8601.parse)
        else { return nil }
        var notice = NoticeItem(
            kind: .other, symbol: "chat-text", title: StartAskWords.report(from: nil, outcome: outcome, at: nil),
            detail: event.payload["text"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }, severity: .info)
        notice.report = NoticeItem.Report(
            fromUID: uid, outcome: outcome, at: at, text: event.payload["text"]?.stringValue ?? "",
            commits: event.payload["commits"]?.intValue ?? 0, branch: event.payload["branch"]?.stringValue ?? "",
            uncommitted: event.payload["uncommitted"]?.boolValue ?? false,
            mailed: event.payload["mailed"]?.boolValue ?? true,
            messageID: event.payload["message_id"]?.stringValue)
        return notice
    }

    /// A message this run sent (minor 74); nil for one missing its fields, which is drawn as any other notice.
    private static func sentMailNotice(_ event: Event) -> NoticeItem? {
        let p = event.payload
        guard let id = p["message_id"]?.stringValue, let uid = p["to_uid"]?.stringValue,
            let computer = p["to_computer"]?.stringValue, let text = p["text"]?.stringValue,
            let state = p["state"]?.stringValue.flatMap(MailLabel.init(rawValue:)),
            let at = p["at"]?.stringValue.flatMap(ISO8601.parse)
        else { return nil }
        var notice = NoticeItem(
            kind: .other, symbol: "arrow-up-right",
            title: MessageWords.messageTo(nil, project: p["to_project"]?.stringValue, computer: computer),
            detail: text, severity: .info)
        notice.sentMail = NoticeItem.SentMail(
            messageID: id, toUID: uid, toComputer: computer, toProject: p["to_project"]?.stringValue, text: text,
            state: state, at: at)
        return notice
    }

    private static func mailStateNotice(_ event: Event) -> NoticeItem? {
        let p = event.payload
        guard let id = p["message_id"]?.stringValue,
            let state = p["state"]?.stringValue.flatMap(MailLabel.init(rawValue:)),
            let at = p["at"]?.stringValue.flatMap(ISO8601.parse)
        else { return nil }
        var notice = NoticeItem(kind: .other, symbol: "arrow-up-right", title: "", detail: nil, severity: .info)
        notice.mailState = NoticeItem.MailStateChange(messageID: id, state: state, at: at)
        return notice
    }

    /// Each sent message at its latest state: a `mail_state` updates its message's row and is gone. One whose message
    /// isn't on these pages stays out too: its row is on a page not loaded.
    static func foldingMailStates(_ items: [TimelineItem]) -> [TimelineItem] {
        var items = items
        var rows: [String: Int] = [:]
        var gone = Set<Int>()
        for index in items.indices {
            guard case .notice(let notice) = items[index].content else { continue }
            if let sent = notice.sentMail {
                rows[sent.messageID] = index
            } else if let change = notice.mailState {
                gone.insert(index)
                guard let row = rows[change.messageID], case .notice(var message) = items[row].content else { continue }
                message.sentMail?.state = change.state
                message.sentMail?.at = change.at
                let item = items[row]
                items[row] = TimelineItem(id: item.id, seq: item.seq, date: item.date, content: .notice(message), notSent: item.notSent)
            }
        }
        return items.enumerated().filter { !gone.contains($0.offset) }.map(\.element)
    }

    /// Each started session's latest report, by its uid.
    public static func latestReports(_ items: [TimelineItem]) -> [String: NoticeItem.Report] {
        var latest: [String: NoticeItem.Report] = [:]
        for item in items {
            if case .notice(let notice) = item.content, let report = notice.report { latest[report.fromUID] = report }
        }
        return latest
    }

    /// The Mac's rows, its report rows standing for their wakes (`reportWakes`), and no row for a report never mailed.
    /// The iPhone, which draws no report row of its own, keeps them.
    public static func withoutReportWakes(_ items: [TimelineItem]) -> [TimelineItem] {
        let hidden = reportWakes(items)
        return items.enumerated().filter { !hidden.contains($0.offset) }.map(\.element)
    }

    /// **The rows of a daemon that files its mail (minor 74)**, for an app that draws its messages as boxes and rows:
    /// each message is drawn by its own `mail_sent` or `mail_received` notice, so a CodeConnect mail row goes unless it
    /// carries a message no notice carries: its result names a message that was never filed (ccd's "Message <id> …"), as
    /// a send or read from before minor 74 does. `msg_sessions`, a read with nothing waiting, and a send that was denied
    /// or is still going name none, a session's first calls included. A mail wake goes with the read it leads to. A report
    /// never mailed draws no row, and a report's own message no box.
    public static func withoutMailRows(_ items: [TimelineItem]) -> [TimelineItem] {
        // A report that names its message (minor 74) is drawn where that message was read, as its box carrying the
        // report: a report whose read was denied never reached this session and draws nothing. One that names no
        // message keeps its own row.
        var reports: [String: NoticeItem.Report] = [:]
        for item in items {
            if case .notice(let notice) = item.content, let report = notice.report, let id = report.messageID {
                reports[id] = report
            }
        }
        let items = items.compactMap { item -> TimelineItem? in
            guard case .notice(var notice) = item.content else { return item }
            if notice.report?.messageID != nil { return nil }
            guard let id = notice.receivedMail?.messageID, let report = reports[id] else { return item }
            notice.report = report
            return TimelineItem(id: item.id, seq: item.seq, date: item.date, content: .notice(notice), notSent: item.notSent)
        }
        let filed = Set(items.compactMap { item -> String? in
            guard case .notice(let notice) = item.content else { return nil }
            return notice.sentMail?.messageID ?? notice.receivedMail?.messageID
        })
        /// For a CodeConnect mail row: whether it stays, as the one copy of a message never filed.
        func mailRowStays(_ item: TimelineItem) -> Bool? {
            guard case .tool(let tool) = item.content,
                tool.name.hasPrefix("mcp__codeconnect__msg_") || tool.name.hasPrefix("mcp_codeconnect_msg_")
            else { return nil }
            guard let output = tool.output else { return false }
            // ccd's own lines only (mcp.rs), never a message's words: each read message's header, a send's status at the
            // start of its result. Any other mail tool carries no message.
            let named: [String]
            if tool.name.hasSuffix("msg_read") {
                named = output.matches(of: #/(?m)^Message (\S+) from /#).map { String($0.1) }
            } else if tool.name.hasSuffix("msg_send") {
                named = output.prefixMatch(of: #/Message (\S+) /#).map { [String($0.1)] } ?? []
            } else {
                named = []
            }
            return named.contains { !filed.contains($0) }
        }
        func isWake(_ item: TimelineItem) -> Bool {
            guard case .notice(let notice) = item.content else { return false }
            return notice.kind == .taskReport && notice.title == NoticeItem.mailWake.title
        }
        let kept = items.indices.compactMap { index -> TimelineItem? in
            let item = items[index]
            if let stays = mailRowStays(item) { return stays ? item : nil }
            if isWake(item) {
                // The read it leads to: the next mail read before the next wake.
                let read = items[(index + 1)...].prefix { !isWake($0) }.first { candidate in
                    if case .tool(let tool) = candidate.content { mailRowStays(candidate) != nil && tool.name.hasSuffix("msg_read") } else { false }
                }
                return read.flatMap(mailRowStays) == true ? item : nil
            }
            return item
        }
        return withoutReportWakes(kept)
    }

    /// The wakes that delivered reports (51): a msg_read row whose every message is a report still awaiting delivery (its
    /// sender named by uid, "Message <id> from <uid>@…", as ccd's msg_read names it), and the mail nudge that led to
    /// it. Each report is delivered once, by the read that holds it, hidden or not; any other mail keeps its rows. A
    /// report never mailed has no wake: its own row is what goes.
    static func reportWakes(_ items: [TimelineItem]) -> Set<Int> {
        var hidden = Set<Int>()
        var awaiting: [String: Int] = [:]
        var nudge: Int?
        for (index, item) in items.enumerated() {
            switch item.content {
            case .notice(let notice):
                if let report = notice.report {
                    // A report never mailed has no wake, and draws no row of its own.
                    if report.mailed { awaiting[report.fromUID, default: 0] += 1 } else { hidden.insert(index) }
                } else if notice.kind == .taskReport, notice.title == NoticeItem.mailWake.title {
                    nudge = index
                }
            case .tool(let tool) where tool.name.hasSuffix("msg_read"):
                let senders = (tool.output ?? "").matches(of: #/(?m)^Message \S+ from ([^@\s]+)@/#).map { String($0.1) }
                var left = awaiting
                var reportsOnly = !senders.isEmpty
                for sender in senders {
                    if let count = left[sender], count > 0 { left[sender] = count - 1 } else { reportsOnly = false }
                }
                for sender in senders where (awaiting[sender] ?? 0) > 0 { awaiting[sender]! -= 1 }
                if reportsOnly {
                    hidden.insert(index)
                    if let nudge { hidden.insert(nudge) }
                }
                nudge = nil
            default: break
            }
        }
        return hidden
    }

    private static func notice(
        for event: Event, accountName: (String?) -> String?, sandbox: (provider: String, agent: String)?
    ) -> NoticeItem? {
        let type = event.notificationType ?? "notification"
        if type == EngineNotice.sessionsStarted, let started = startedNotice(event) { return started }
        if type == EngineNotice.report, let report = reportNotice(event) { return report }
        if type == EngineNotice.comingHome, let homing = comingHomeNotice(event) { return homing }
        if type == EngineNotice.startedBy, let startedBy = startedByNotice(event) { return startedBy }
        if type == EngineNotice.providerHandoff, let continued = continuationNotice(event) { return continued }
        if type == EngineNotice.mailSent, let sent = sentMailNotice(event) { return sent }
        if type == EngineNotice.mailState, let change = mailStateNotice(event) { return change }
        if type == EngineNotice.mailReceived, let fact = event.payload.decoded(MailFact.self) {
            var notice = NoticeItem(
                kind: .other, symbol: "chat-text", title: MessageWords.from(nil), detail: fact.text, severity: .info)
            notice.receivedMail = fact
            return notice
        }
        switch type {
        case EngineNotice.conversationCleared:
            // ccd's own notice that a hosted run's `/clear` reset the conversation: the row a terminal run's clear
            // draws, once. Drawn by its type, it said the words twice, as title and detail.
            return .conversationCleared
        case EngineNotice.compacted:
            // A hosted run's compaction, which ccd files from claude's own boundary: the row a terminal run's
            // compaction draws, without the model its start carries. Drawn by its type, it read "Compacted" over it.
            return NoticeItem(
                kind: .sessionStart, symbol: "play-circle", title: "Conversation compacted", detail: nil,
                severity: .info)
        case EngineNotice.modelSet:
            // ccd's record of an effort an app set on a hosted run, which claude echoes nothing for, in the effort
            // menu's own words. Drawn by its type, it read "Model Set" over "Effort set to low".
            let effort = event.payload["effort"]?.stringValue.map(EffortConfirmation.label(for:))
            return NoticeItem(
                kind: .other, symbol: "gauge", title: effort.map { "Effort set to \($0)" } ?? "Effort set",
                detail: nil, severity: .info)
        case "account_continued":
            guard let line = event.notificationMessage else { return nil }
            return NoticeItem(kind: .other, symbol: "arrows-clockwise", title: line, detail: nil, severity: .info)
        case EngineNotice.switchFailed:
            // ccd's own notice that a run moved to another account could not start there: a warning by the account
            // it names, ccd's sentence beneath. Drawn by its type, it read a grey "Switch Failed".
            return NoticeItem(
                kind: .other, symbol: "warning",
                title: "Couldn’t move to \(accountName(event.switchedToID) ?? event.switchedToLabel ?? "the account")",
                detail: event.notificationMessage, severity: .warning)
        case EngineNotice.modelUnavailable:
            // ccd's own notice that a run moved onto a plan without its model goes on with that plan's default: one
            // quiet row from its typed names, as the switch's own row is. Drawn by its type, it read "Model Unavailable".
            let to = event.payload["to_label"]?.stringValue ?? ""
            let from = event.payload["from_label"]?.stringValue ?? ""
            let account = accountName(event.payload["account"]?["id"]?.stringValue)
                ?? event.payload["account"]?["label"]?.stringValue ?? ""
            return NoticeItem(
                kind: .other, symbol: "arrows-clockwise", title: "Now on \(to): \(from) isn’t in \(account)’s plan.",
                detail: nil, severity: .info)
        // The computer's note of a commit made from the Changes panel: how many files, and the commit. One without
        // them is drawn as any other notice.
        case EngineNotice.committed
        where event.payload["files"]?.intValue != nil && event.payload["oid"]?.stringValue != nil:
            return NoticeItem(
                kind: .other, symbol: "check-circle",
                title: ChangesWords.committed(
                    files: event.payload["files"]?.intValue ?? 0, sha: event.payload["oid"]?.stringValue ?? "",
                    message: event.payload["message"]?.stringValue),
                detail: nil, severity: .info)
        // The computer's note that the run was archived: its worktree and local branch are gone.
        case EngineNotice.archived:
            return NoticeItem(
                kind: .other, symbol: "check-circle", title: FleetWords.archived, detail: nil, severity: .info)
        // Home's note that the run's work came back on a branch of its own, as home's copy changed while it was away.
        // One without its branch is drawn as any other notice.
        case EngineNotice.cameBack where event.payload["branch"]?.stringValue != nil:
            return NoticeItem(
                kind: .other, symbol: "check-circle",
                title: SandboxMoveWords.cameBack(on: event.payload["branch"]?.stringValue ?? ""), detail: nil,
                severity: .info)
        // A sandbox's daemon stopped its agent at the cap, or found its sign-in refused: what is kept, and when.
        case EngineNotice.sandboxCap where sandbox != nil:
            return NoticeItem(
                kind: .other, symbol: "warning", title: SandboxStateWords.capNotice(sandbox!.provider),
                detail: SandboxStateWords.kept(sandbox!.provider, at: event.date), severity: .failure)
        case EngineNotice.sandboxSignIn where sandbox != nil:
            return NoticeItem(
                kind: .other, symbol: "warning", title: SandboxStateWords.signInNotice(sandbox!.agent),
                detail: SandboxStateWords.kept(sandbox!.provider, at: event.date), severity: .failure)
        case EngineNotice.mailNudge:
            // ccd's own notice that it woke a Claude run for its mail; its message is the wake line, which is ccd's
            // words to the agent, not the reader's, so the row is the one a Codex wake draws.
            return .mailWake
        // The owner's one line where the conversation was cut (board 64), on every device.
        case EngineNotice.rewound:
            return NoticeItem(
                kind: .other, symbol: "clock-counter-clockwise", title: RewindWords.notice(restored: event.payload["restored_files"]?.intValue ?? 0), detail: nil, severity: .info)
        default:
            return NoticeItem(
                kind: .other,
                symbol: "bell",
                title: type.replacingOccurrences(of: "_", with: " ").capitalized,
                detail: event.notificationMessage,
                severity: .info)
        }
    }

    private static func endNotice(for event: Event, keepsWorktree: Bool = false, continuedAway: Bool = false)
        -> NoticeItem
    {
        if event.endedByPerson, !continuedAway {
            return NoticeItem(
                kind: .sessionEnded, symbol: "power",
                title: SessionWords.ended(byPerson: true, inWorktree: keepsWorktree), detail: nil, severity: .info)
        }
        if let failure = event.turnFailure {
            // As artboard 04 says it: what stopped the run, then when, and that a message carries on.
            let at = Format.clock(event.date, now: event.date)
            let why = failure.status.map { "API Error \($0)" + ($0 == 529 ? " · overloaded" : "") }
                ?? failure.message?.split(separator: "\n").first.map(String.init)
            let carryOn = "Nothing was lost; send a message to carry on."
            return NoticeItem(
                kind: .turnComplete, symbol: "warning-octagon",
                title: why.map { "The session stopped: \($0)" } ?? "The session stopped",
                detail: failure.status == 529
                    ? "Anthropic’s API was overloaded at \(at). \(carryOn)" : "It stopped at \(at). \(carryOn)",
                severity: .failure)
        }
        if event.isTurnComplete {
            return NoticeItem(
                kind: .turnComplete,
                symbol: "check-circle",
                title: "Turn complete",
                // A boundary, not a bearer: the hook's copy of the message
                // rendered here, clamped, directly above the transcript's own
                // message row — the same words twice, which read as a
                // duplicated render. The transcript row is the record
                // (`event.rs` calls transcripts authoritative and slightly
                // lagging), and a briefly content-less boundary is honest
                // where an adjacency fallback would flicker.
                detail: nil,
                severity: .success)
        }
        if let code = event.exitCode {
            return NoticeItem(
                kind: .sessionEnded,
                symbol: code == 0 ? "power" : "warning-octagon",
                title: code == 0 ? "Session ended" : "Session ended (exit \(code))",
                detail: nil,
                severity: code == 0 ? .info : .failure)
        }
        return NoticeItem(
            kind: .sessionEnded, symbol: "power", title: "Session ended", detail: nil,
            severity: .info)
    }
}

// MARK: - Helpers

extension Event {
    /// When the event was filed; nil where its time does not read.
    fileprivate var time: Date? { ISO8601.parse(ts) }

    fileprivate func item(_ content: TimelineItem.Content, suffix: String = "", notSent: Bool = false)
        -> TimelineItem
    {
        var item = TimelineItem(id: id + suffix, seq: seq, date: date, content: content, notSent: notSent)
        if notSent { item.stoppedRequestID = sendRequestID }
        return item
    }
}
