import Foundation

/// Claude's `AskUserQuestion`, read from the card's verified `tool_input`.
///
/// Every string Claude wrote is held `displaySafe`: this is what the card draws
/// and speaks, and nothing here is sent — an answer is option indices, the
/// "Other" text and notes the person typed (`QuestionAnswer`).
///
/// Claude Code asks every such question through a `PermissionRequest`, so it
/// arrives as an approval card. From protocol minor 21 the daemon answers it
/// through Claude's own hook, or, for a run started from an app, through the
/// run's agent host: the phone sends the choices as option indices and
/// the daemon builds Claude's answer from the question it stored
/// (`mac/ccd/src/question.rs`). Nothing is typed, and this card has no Allow.
public struct QuestionCard: Sendable, Hashable {
    public static let toolName = "AskUserQuestion"
    /// Codex's question tool. A `request_user_input` card carries the same
    /// `{questions:[…]}` shape, so the same parser reads it; `DecisionCard.questionCard`
    /// pairs it with a Codex run and `AskUserQuestion` with a Claude one.
    public static let codexToolName = "request_user_input"
    /// Whether a card's tool name is a question card's — Claude's or Codex's. The
    /// one place the two are checked, so a new agent's question tool is added once.
    public static func isQuestionToolName(_ name: String) -> Bool {
        name == toolName || name == codexToolName
    }

    /// The card's heading — "<Agent> has a question" for one, "<Agent> has N
    /// questions" for more. The one place the attribution is composed, so the Mac
    /// reads this rather than writing the agent's name itself.
    public static func heading(agent: AgentKind?, count: Int) -> String {
        let who = agent?.displayName ?? "Claude"
        return count == 1 ? "\(who) has a question" : "\(who) has \(count) questions"
    }

    public struct Option: Sendable, Hashable {
        public let label: String
        public let description: String?
        /// What the option would look like, drawn monospace under it. Nil when
        /// absent or blank, which is how the daemon reads it too.
        public let preview: String?
    }

    public struct Question: Sendable, Hashable {
        /// The short chip Claude puts above the question.
        public let header: String?
        public let text: String
        public let multiSelect: Bool
        /// Whether this question accepts free-text `"Other"` write-in (defaults to `true` when omitted
        /// on Claude/Codex cards; ACP providers set `false` for closed-choice questions).
        public let allowOther: Bool
        public let options: [Option]

        public init(
            header: String?, text: String, multiSelect: Bool, options: [Option],
            allowOther: Bool = true
        ) {
            self.header = header
            self.text = text
            self.multiSelect = multiSelect
            self.allowOther = allowOther
            self.options = options
        }

        /// Notes are taken on a single choice whose options carry a preview,
        /// and nowhere else — the terminal's `n to add notes`, and the only
        /// questions the daemon accepts notes on.
        public var takesNotes: Bool { !multiSelect && options.contains { $0.preview != nil } }

        /// "Other" is offered wherever the terminal offers "Type something":
        /// everywhere but the preview layout (which has none) and closed-choice
        /// ACP questions that explicitly set `allowOther: false`.
        public var takesOther: Bool { !takesNotes && allowOther }
    }

    public let questions: [Question]

    /// Nil for any other card, and for a question whose shape this build cannot
    /// read — which is then shown read-only, never guessed at.
    public init?(card: ApprovalCard) {
        guard Self.isQuestionToolName(card.toolName),
            let list = card.toolInput["questions"]?.arrayValue, !list.isEmpty
        else { return nil }
        var questions: [Question] = []
        for item in list {
            guard let text = item["question"]?.stringValue,
                let rawOptions = item["options"]?.arrayValue, !rawOptions.isEmpty
            else { return nil }
            var options: [Option] = []
            for option in rawOptions {
                guard let label = option["label"]?.stringValue else { return nil }
                // Whether there is a preview is read on the bytes the daemon
                // read, before anything is mapped for the screen.
                let preview = option["preview"]?.stringValue
                options.append(
                    Option(
                        label: label.displaySafe,
                        description: option["description"]?.stringValue?.displaySafe,
                        preview: preview?.trimmingCharacters(in: .whitespacesAndNewlines)
                            .isEmpty == false ? preview?.displaySafe : nil))
            }
            questions.append(
                Question(
                    header: item["header"]?.stringValue?.displaySafe, text: text.displaySafe,
                    multiSelect: item["multiSelect"]?.boolValue ?? false, options: options,
                    allowOther: item["allowOther"]?.boolValue ?? true))
        }
        self.questions = questions
    }

    /// What was chosen for one question — the chosen labels in the order they
    /// were chosen, then the "Other" text — each on its own, for the reader to
    /// check. Claude gets them joined into one string, which the daemon builds.
    public func choices(of answer: QuestionAnswer, for index: Int) -> [String] {
        let options = questions[index].options
        var items = answer.selected.compactMap { selected in
            Int(selected) < options.count ? options[Int(selected)].label : nil
        }
        if let other = answer.other { items.append(other) }
        return items
    }
}

/// The reader's choices on a question card, before they are sent.
///
/// The rules are the daemon's (`question.rs`): a single choice is exactly one
/// option or "Other"; several choices keep the order they were tapped in, plus
/// at most one "Other"; an "Other" with nothing typed is not an answer; notes
/// only where the question takes them.
public struct QuestionDraft: Sendable, Hashable {
    public struct Entry: Sendable, Hashable {
        /// Option indices, in the order they were tapped.
        public var selected: [Int] = []
        public var otherChosen = false
        public var otherText = ""
        public var notes = ""
    }

    public var entries: [Entry]

    public init(card: QuestionCard) {
        entries = Array(repeating: Entry(), count: card.questions.count)
    }

    /// A tap on option `option` of question `question`.
    public mutating func tap(option: Int, of question: Int, in card: QuestionCard) {
        if card.questions[question].multiSelect {
            if let at = entries[question].selected.firstIndex(of: option) {
                entries[question].selected.remove(at: at)
            } else {
                entries[question].selected.append(option)
            }
        } else {
            entries[question].selected = [option]
            entries[question].otherChosen = false
        }
    }

    /// A tap on the "Other" row of question `question`.
    public mutating func tapOther(of question: Int, in card: QuestionCard) {
        guard card.questions[question].takesOther else { return }
        if card.questions[question].multiSelect {
            entries[question].otherChosen.toggle()
        } else {
            entries[question].selected = []
            entries[question].otherChosen = true
        }
    }

    /// This question's answer as the wire carries it, or nil while it has none.
    public func answer(for question: Int, in card: QuestionCard) -> QuestionAnswer? {
        let entry = entries[question]
        let otherChosen = card.questions[question].takesOther && entry.otherChosen
        if otherChosen,
            entry.otherText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            return nil
        }
        guard !entry.selected.isEmpty || otherChosen else { return nil }
        // As typed: the daemon trims notes exactly as Claude's dialog does.
        return QuestionAnswer(
            selected: entry.selected.map { UInt32($0) },
            other: otherChosen ? entry.otherText : nil,
            notes: card.questions[question].takesNotes && !entry.notes.isEmpty ? entry.notes : nil)
    }

    /// How many of the card's questions have an answer.
    public func answered(in card: QuestionCard) -> Int {
        card.questions.indices.filter { answer(for: $0, in: card) != nil }.count
    }

    /// Every question's answer, in card order — or nil until all of them have
    /// one. Submit is offered on exactly this.
    public func answers(in card: QuestionCard) -> [QuestionAnswer]? {
        var all: [QuestionAnswer] = []
        for index in card.questions.indices {
            guard let answer = answer(for: index, in: card) else { return nil }
            all.append(answer)
        }
        return all
    }
}

/// Where a question card stands, and so what it may offer.
public enum QuestionCardStatus: Sendable, Hashable {
    /// Claude is waiting on the daemon, and the phone may answer.
    case answerable
    /// The phone's hold was never stated, or is one this build does not know;
    /// the question may still be open at the Mac.
    case answerAtMac
    /// The Mac's CodeConnect predates answering questions from the phone.
    case macTooOld
    /// Nothing is known of the Mac: its link is down and took its
    /// capabilities with it. Carries the link's own reason.
    case unreachable(String)
    /// Claude ran with exactly the answers sent from a paired device, which
    /// carries them, with the kind of device that sent them when the record
    /// says. Which device is not recorded, and the same answers chosen at the
    /// Mac would read no differently.
    case answeredOnPhone([QuestionAnswer], from: AnsweredOn?)
    case answeredAtMac
    /// Declined from a phone, and recorded as taken.
    case declined
    /// The daemon took the answer and could not confirm Claude received it.
    case unconfirmed
    /// The answer left this phone but its outcome never came back — a transport
    /// timeout, not a confirmation the Mac took it. The controls stay closed; the
    /// computer's own record settles it when it arrives.
    case sentUnconfirmed
    /// No longer open, with no answer known: it left the Mac (Escape, the
    /// session or turn ending) without the daemon seeing how.
    case closed
    /// No live state backs this card any more.
    case unavailable

    public var isAnswerable: Bool { self == .answerable }

    /// One decision for the whole card, so no control can be offered that the
    /// status withholds. A recorded ending outranks everything; a card nothing
    /// backs is never answerable; then the daemon's age, then the hold.
    ///
    /// `answersQuestions` is nil while nothing is known of the Mac. Unknown is
    /// not old: the card says what is known, the link (`linkReason`), and with
    /// no reason to give it is as it is once the hold ended.
    public static func resolve(
        outcome: AnswerOutcome?, attempt: AnswerAttempt?, isBacked: Bool,
        hold: QuestionHold?, answersQuestions: Bool?, linkReason: String?,
        codex: CodexResolution? = nil, resolvesCodexCards: Bool = true, agent: AgentKind? = nil
    ) -> QuestionCardStatus {
        // A Codex card's authoritative ending is its own resolution, not an
        // `AnswerOutcome`. Like a Claude outcome it is a recorded ending, so it
        // outranks this phone's own optimistic attempt — a `.sentUnconfirmed` send
        // whose ack was lost — and it lets an app that did not answer show what
        // was answered.
        if let codex { return endedByCodex(codex) }
        switch attempt {
        case .applied(let outcome), .indeterminate(let outcome), .duplicate(let outcome, _):
            return ended(by: outcome)
        case .answeredAtKeyboard:
            // The refusal is read as the Mac answering first; what was
            // recorded, once it arrives, says what happened.
            if let outcome { return ended(by: outcome) }
            return .answeredAtMac
        case .sentUnconfirmed:
            // Sent, no confirmation: the controls stay closed until the
            // computer's own outcome arrives, which wins the moment it does.
            if let outcome { return ended(by: outcome) }
            return .sentUnconfirmed
        case .staleCard, .rejected, .failed, nil:
            break
        }
        if let outcome { return ended(by: outcome) }
        guard isBacked else { return .unavailable }
        // **A Codex question has no hold.** It is answerable for exactly as long as
        // the daemon can retire it — `resolvesCodexCards`, the same capability the
        // Codex approval card is answered under — over the same live-backing guard
        // above. No hook, no `answersQuestions`.
        if agent == .codex {
            guard resolvesCodexCards else { return linkReason.map(Self.unreachable) ?? .answerAtMac }
            return .answerable
        }
        guard let answersQuestions else { return linkReason.map(Self.unreachable) ?? .answerAtMac }
        guard answersQuestions else { return .macTooOld }
        switch hold {
        case .held: return .answerable
        case .unrecognised, nil: return .answerAtMac
        }
    }

    /// Where a question the timeline holds stands, by the same rule as the card.
    ///
    /// The timeline's item is the live one, so it is backed; no answer attempt
    /// is consulted, because the row states what was recorded and the card owns
    /// what this phone is in the middle of sending.
    public static func recorded(
        _ approval: ApprovalItem, answersQuestions: Bool?, linkReason: String?,
        resolvesCodexCards: Bool = true, agent: AgentKind? = nil
    ) -> QuestionCardStatus {
        resolve(
            outcome: approval.outcome, attempt: nil, isBacked: true,
            hold: approval.questionHold, answersQuestions: answersQuestions, linkReason: linkReason,
            codex: approval.codexResolution, resolvesCodexCards: resolvesCodexCards, agent: agent)
    }

    /// The one line a timeline row says about where the question stands, in the
    /// card's own words, or nil while the phone can answer it. An answer from
    /// the phone is the answer itself: what was chosen, question by question.
    public func summary(of card: QuestionCard) -> String? {
        switch self {
        case .answerable:
            return nil
        case .answeredOnPhone(let answers, _):
            let chosen = zip(card.questions.indices, answers).map { index, answer in
                card.choices(of: answer, for: index).joined(separator: ", ")
            }
            return "Answered: " + chosen.joined(separator: " · ")
        case .unreachable(let reason):
            return reason
        default:
            return banner?.title
        }
    }

    /// Only what the daemon observed is stated: an ending nobody answered, and a
    /// decision a question cannot carry, is closed.
    private static func ended(by outcome: AnswerOutcome) -> QuestionCardStatus {
        if outcome.indeterminate { return .unconfirmed }
        switch (outcome.resolvedBy, outcome.decision) {
        case (.phone, .answers(let answers)): return .answeredOnPhone(answers, from: outcome.answeredOn)
        case (.phone, .decline), (.phone, .deny): return .declined
        default: return .closed
        }
    }

    /// A Codex card's end, read from its own resolution: the phone's answers or
    /// decline show as themselves, a write the daemon could not confirm is
    /// unconfirmed, and everything else is closed.
    private static func endedByCodex(_ resolution: CodexResolution) -> QuestionCardStatus {
        switch resolution {
        case .answered(let by, let decision, let answeredOn):
            // `by` names a paired device; `answeredOn` (minor 41) names the device KIND, so a Mac's
            // answer reads "from a Mac" on both apps and an iPhone's "from an iPhone" — named by the
            // resolver, not whoever is reading it. Absent (an older daemon) it is nil and the banner falls
            // back to "a phone", as before.
            switch (by, decision) {
            case (.phone, .some(.answers(let answers))): return .answeredOnPhone(answers, from: answeredOn)
            case (.phone, .some(.decline)): return .declined
            default: return .closed
            }
        case .unknown: return .unconfirmed
        case .cleared, .timeout, .unrecognisedStatus: return .closed
        }
    }

    /// The banner a card in this status carries, or nil when it needs none.
    public var banner: (title: String, message: String, tone: CodexProse.CodexTone, icon: String)? {
        banner(on: .current)
    }

    /// The banner in the words of `host`: an answer names the device that sent it, not the one reading.
    public func banner(on host: HostDevice, agent: AgentKind? = nil) -> (title: String, message: String, tone: CodexProse.CodexTone, icon: String)? {
        // The agent that asked — "Codex" on a Codex card — defaulting to Claude for
        // a caller that has not said, and for every Claude card.
        let who = agent?.displayName ?? "Claude"
        switch self {
        case .answerable:
            return nil
        case .answerAtMac:
            return (
                "Answer at \(host.computer("the computer"))",
                "This question can no longer be answered from the \(host.noun). It may still be open "
                    + "at \(host.computer("the computer")).",
                .warning, "desktop"
            )
        case .macTooOld:
            return (
                "Answer at \(host.computer("the computer"))",
                "\(host.computer("This computer"))’s CodeConnect is too old to answer \(who)’s questions from the "
                    + "\(host.noun). Answer it at \(host.computer("the computer")), or update it to answer here.",
                .warning, "desktop"
            )
        case .unreachable(let reason):
            return ("Not connected", reason, .warning, "desktop")
        case .answeredOnPhone(_, let device):
            let sender = AnswerOutcome.answeringDevice(device, on: host) ?? "the \(host.noun)"
            return (
                "Answered",
                "\(who) has the answers sent from \(sender).",
                .success,
                "check-circle-fill"
            )
        case .answeredAtMac:
            return (
                "Answered at \(host.computer("the computer"))",
                "This question was answered at \(host.computer("the computer")). Nothing from this \(host.noun) was used.",
                .info, "desktop"
            )
        case .declined:
            // `.declined` carries no device, so the sentence stays neutral rather than
            // naming whoever is reading it.
            return (
                "Declined", "Declined, as Escape does at \(host.computer("the computer")).",
                .info,
                "x-circle"
            )
        case .unconfirmed:
            return (
                "Unconfirmed",
                "\(host.computer("The computer")) took this answer but could not confirm \(who) received it. "
                    + "Check \(host.computer("the computer")).",
                .warning, "question"
            )
        case .sentUnconfirmed:
            return (
                "Sent",
                "The answer left this \(host.noun); \(host.computer("your computer")) hasn’t confirmed it landed.",
                .warning, "question"
            )
        case .closed:
            return ("Closed", "This question is no longer open.", .info, "question")
        case .unavailable:
            return (
                "No longer available",
                "This question can’t be answered here. The session is no longer on \(host.computer("the computer")), or its "
                    + "log was reset.",
                .warning, "question"
            )
        }
    }
}
