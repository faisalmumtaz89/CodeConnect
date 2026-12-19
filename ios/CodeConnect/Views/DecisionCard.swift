import CodeConnectKit
import SwiftUI

/// An approval is a document, not a dialog.
///
/// One implementation, two homes: the per-session sheet and the cross-fleet
/// Deck. They must not diverge — a risk gate that applies in one place and not
/// the other is worse than no gate, because it is the one you stop checking for.
///
/// **One read gate for every class.** A card waits until its command has been on
/// screen, then Allow is a single tap, with a fill morph and a haptic at the
/// moment it opens when the reader had to scroll for it. At reading sizes a
/// command usually fits above the action bar on the first frame, so the gate is
/// already open by the time the card is drawn and the reader never meets it. At
/// AX5 it is the only thing standing between one tap and approving a path the
/// product never rendered. The class shows as the tag in the header; the
/// controls look the same at every class: Allow is the filled white
/// affirmative, Deny the bordered alternative.
///
/// **Risk never changes chrome.** An earlier version inverted the
/// hierarchy at HIGH — Deny took the white fill, Allow was drawn in `danger` —
/// on the reasoning that the safe action should carry the weight when the stakes
/// are highest. It reads well and it is wrong twice: it moves the primary
/// treatment onto something that is not the primary action, and it spends `red`
/// on approving, which is not destruction. Red belongs to `Unpair and erase
/// cache` and to failures. A reader who learns
/// that red means "destroys something" is then told, on the busiest screen, that
/// it also means "the ordinary affirmative, but carefully" — and the signal is
/// gone from both.
///
/// Deny is never gated by any of it. Denying is the safe direction, and a
/// product whose promise is "silence never decides anything" cannot put friction
/// in front of saying no.
struct DecisionCardView: View {
    let approval: ApprovalItem
    /// Called once the card reaches a terminal state, so the Deck can advance.
    var onSettled: (() -> Void)?
    /// Called when the person answered but the computer has not confirmed it
    /// (`.sentUnconfirmed`): the card stays on the Deck, so the Deck records it
    /// as answered and counts it once the confirmation removes it.
    var onSent: (() -> Void)?
    /// The Deck's own footer control, rendered inside the card's action bar so
    /// it reads as clearly subordinate to Deny.
    var comeBackToThis: (() -> Void)?

    @Environment(AppModel.self) private var model

    /// The read-before-you-decide gate. A geometry test, never a lifecycle one —
    /// see `ReadGate`.
    @State private var gate = DecisionCard.ReadGate()
    /// Where the gate's five measurements live — **deliberately outside the
    /// view's own state.**
    ///
    /// Writing a scroll-varying number into `@State` re-runs `body`, which
    /// re-creates the `GeometryReader`s, which re-emit the preference. Inside a
    /// scroll view that loop never settles: measured, the app stopped reporting
    /// itself idle for the whole of a drag and XCUITest's quiescence wait timed
    /// out on every scroll. A reference type in `@State` keeps its identity
    /// across body evaluations and mutating it invalidates nothing, so the
    /// *decision* is the only thing that is view state — and the decision is
    /// sticky, so it can change at most twice in a card's life.
    @State private var probe = ReadGateProbe()
    /// When this card was first laid out. A gate satisfied by the first frame
    /// was not satisfied by a scroll, and a haptic never fires on entrance.
    @State private var appearedAt = Date()
    /// The reason a Deny carries, typed in the box: the run's (`RunDrafts`), so it outlives this card, as on the Mac.
    private var denyReason: String {
        get { model.drafts(for: approval.sessionKey)?.reasons[approval.id] ?? "" }
        nonmutating set { model.drafts(for: approval.sessionKey)?.reasons[approval.id] = newValue }
    }
    @State private var showDenyField = false
    /// The reason box is open when asked for, and while it holds a kept reason.
    private var denyFieldShown: Bool { showDenyField || !denyReason.isEmpty }
    /// Which control is spinning. Purely cosmetic — whether an answer is
    /// actually in flight lives on the model, keyed by request id, so dismissing
    /// and re-presenting this card cannot start a second one.
    @State private var spinningControl: String?
    /// What a tap in the sample fleet would have done. See `submit`.
    @State private var sampleNotice: String?
    /// When the answer left, so an unconfirmed one can say how long it has been
    /// unconfirmed rather than spinning forever.
    @State private var sentAt: Date?
    /// How wide the inline patch may be drawn, once a layout pass has said.
    /// `nil` until then, and the fallback below it is a reading-size iPhone —
    /// one frame at a slightly wrong wrap column, never a clipped one.
    @State private var diffWidth: CGFloat?
    /// Whether the reader has asked for the files beyond the fold. Sticky: a
    /// card that has been opened out stays open out.
    @State private var showAllChanges = false
    @Environment(\.dynamicTypeSize) private var typeSize

    private var assessment: RiskAssessment { approval.assessment(profile: model.daemonProfile) }
    /// LOW draws no tag, and neither does an ask to start sessions (`shownRisk`).
    private var risk: RiskClass { approval.shownRisk(profile: model.daemonProfile) ?? .low }

    /// An ask to start sessions whose rows are what ccd hashed: read whole here, and answered Keep or Start.
    private var startAsk: StartAsk? {
        var ask = StartAsk.verified(approval.card)
        #if DEBUG
            // `-CC_START_ASK_PLACE <provider>`: a render runs the ask's rows in that provider's sandboxes.
            if let place = UserDefaults.standard.string(forKey: "CC_START_ASK_PLACE"), let rows = ask?.rows {
                ask?.rows = rows.map {
                    StartAsk.Row(
                        title: $0.title, agent: $0.agent, model: $0.model, effort: $0.effort, mode: $0.mode, brief: $0.brief,
                        branch: $0.branch, place: place)
                }
            }
        #endif
        return ask
    }

    /// How the ask closed: as the computer recorded it, or as this card's own answer was applied.
    private var askOutcome: AnswerOutcome? {
        if let effectiveOutcome { return effectiveOutcome }
        if case .applied(let outcome) = attempt { return outcome }
        return nil
    }

    /// Two guards, because they cover different windows: `spinningControl`
    /// blocks a fast second tap before the model has even been entered, and the
    /// model's own flag survives this card being dismissed and re-presented.
    private var inFlight: String? {
        if let spinningControl { return spinningControl }
        return model.isAnswering(approval) ? "allow" : nil
    }
    private var attempt: AnswerAttempt? { model.lastAttempt(for: approval) }
    private var verification: ApprovalCard.Verification { approval.card.verification }

    /// **Which agent this card belongs to, or nil when nobody knows.**
    ///
    /// The single source for every branch below. It used to be re-derived per
    /// site from `codexOptions.isEmpty` — presentation state standing in for
    /// identity — and that is what put `Deny with a reason` back on a read-only
    /// Codex card at accessibility sizes and printed "If you deny, Claude…"
    /// over a Codex refusal.
    private var sessionAgent: AgentKind? {
        model.shownSummary(for: approval.sessionKey)?.agent
    }

    private var isCodexCard: Bool { sessionAgent == .codex }
    private var isClaudeCard: Bool { sessionAgent == .claude }

    private var answerSurface: DecisionCard.AnswerSurface {
        model.answerSurface(for: live ?? approval)
    }

    /// What Allow and Deny act on, as VoiceOver says it: a message card's step, or the tool's call.
    private var spokenCall: String {
        switch MessageCard.step(card: approval.card, agent: sessionAgent) {
        case .send: "message send"
        case .read: "message read"
        case nil: "\(approval.card.toolName) call"
        }
    }

    /// The Codex option table, or empty for a Claude card.
    private var codexOptions: [CodexCard.Option] {
        if case .codexOptions(let options) = answerSurface { return options }
        return []
    }

    /// Whether the computer offers "Allow for this session" on this Claude card.
    private var offersAllowForSession: Bool {
        if case .allowDeny(let session) = answerSurface { return session }
        return false
    }

    var body: some View {
        if let questions = DecisionCard.questionCard(card: approval.card, agent: sessionAgent) {
            QuestionCardView(
                approval: approval, questions: questions, onSettled: onSettled,
                comeBackToThis: comeBackToThis)
        } else {
            approvalBody
        }
    }

    private var approvalBody: some View {
        ScrollView {
            // Deliberately **not** a `LazyVStack`. The gate used to rely on one:
            // a 1pt marker with `onAppear` was nested inside a lazy child on the
            // premise that laziness would turn the callback into "scrolled into
            // view". Laziness applies to a stack's *direct children*, the marker
            // was one level deeper, and the gate armed at first layout with the
            // command off screen. The gate is a geometry test now, and a stack
            // whose probes only report once a child has been materialised is a
            // hazard this card cannot carry. Eight children do not need laziness.
            VStack(alignment: .leading, spacing: CC.rhythm.sections) {
              if let startAsk {
                StartAskDocument(
                    ask: startAsk, session: model.shownSummary(for: approval.sessionKey),
                    title: model.shownSummary(for: approval.sessionKey)?.title?.displaySafe ?? label.inline,
                    closedLine: askOutcome.flatMap { StartAsk.receipt($0) })
                    .background { bottomProbe(CommandBottomKey.self) }
                Color.clear.frame(height: CC.space.xs)
              } else {
                header
                if MessageCard.step(card: approval.card, agent: sessionAgent) == .read {
                    readBlock
                } else if let message = MessageCard.outgoing(card: approval.card, agent: sessionAgent) {
                    OutgoingMessageBox(message: message, id: "card.\(approval.card.requestID).message")
                        .background { bottomProbe(CommandBottomKey.self) }
                } else {
                    commandBlock
                }
                // Between the command and the consequence of refusing it: a
                // Codex `fileChange` card ships its whole patch inline, and
                // *what would be written* is part of the question, not a
                // disclosure underneath the answer.
                if !changes.isEmpty || changesOmitted != nil { fileChangeBlock }
                consequenceBlock
                // Codex's own options are the ONLY way to answer its card, so
                // they sit above the disclosures rather than below them, and
                // they render at any count.
                if !codexOptions.isEmpty, isActionable { codexOptionsBlock }
                whatWasChosenBlock
                disclosures
                verificationLine
                // **The read-only note leaves the pinned bar at accessibility
                // sizes**, for the same measured reason the subordinate controls
                // do — and it is the same trap, one surface along.
                //
                // A pinned footer is capped at 45% of the screen
                // (`ccScrollCap`), because a bar that owns the screen leaves the
                // command unreadable. That cap is right for a bar of controls,
                // which must stay reachable however far the reader scrolls. This
                // footer has no controls: it is one sentence saying there is
                // nothing to tap. Pinned, it bought nothing and cost twice —
                // measured at AX5 on a 6.9" phone, it covered the COMMAND
                // block and still clipped its own last word off the bottom of
                // the screen.
                //
                // In the document it scrolls with the card it is about, so it
                // can neither cover the command nor be cut off. Below
                // accessibility sizes the bar fits comfortably and keeps its
                // place, so the card's geometry — and the read gate that
                // measures against it — are unchanged there.
                if Self.readOnlyNoteInDocument(
                    isAccessibilitySize: typeSize.isAccessibilitySize,
                    isActionable: isActionable, isAnswerable: isAnswerable)
                {
                    unanswerableNote
                        .padding(.top, CC.rhythm.textSurface)
                }
                // The status banner is **not** here any more; it is pinned above
                // the action bar. See `pinnedFooter`.
                //
                // At accessibility sizes the two subordinate controls leave the
                // pinned bar and land here, in the card's own footer — which is
                // where `Come back to this` belongs anyway. Measured at AX5:
                // four stacked controls made the bar 440pt tall and left the
                // document a four-line sliver, so the command you are being
                // asked to approve could not be read at all.
                // Gated on `isActionable` exactly like the action bar (which
                // carries `subordinateControls` at non-accessibility sizes): at
                // accessibility sizes this is the ONLY place the "Deny with a
                // reason" affordance lives, so without the gate an unbacked /
                // `.unavailable` card would still expose a working deny path at
                // AX sizes — the same answer surface the bar withholds.
                // Not on a card answered by Codex's numbered options: their own
                // `Come back to this` rides in the bar above instead, at every
                // size, because that one is a queue control and not an answer.
                if Self.footerHoldsSubordinates(
                    surface: answerSurface, isAccessibilitySize: typeSize.isAccessibilitySize,
                    isActionable: isActionable)
                {
                    subordinateControls
                }
                Color.clear.frame(height: CC.space.xs)
              }
            }
            .padding(.horizontal, CC.space.md)
            .padding(.top, CC.space.md)
        }
        .scrollIndicators(.hidden)
        .background(CC.color.bg)
        .background {
            GeometryReader { proxy in
                Color.clear.preference(
                    key: ViewportBottomKey.self,
                    value: proxy.frame(in: .named(Self.readGateSpace)).maxY)
            }
        }
        // The read gate's space: the scroll view's own frame, after the reader
        // above and before the bar, so the viewport and every edge inside it are
        // measured from the same origin wherever the card is on the screen.
        .coordinateSpace(name: Self.readGateSpace)
        .safeAreaInset(edge: .bottom, spacing: 0) { pinnedFooter }
        // The card's whole height, bar included. The bar is pinned to the
        // card's bottom, so its top is this height less the bar's own: two
        // sizes, which are reported again whenever they change, where the
        // bar's position was not.
        .background {
            GeometryReader { proxy in
                Color.clear.preference(key: CardHeightKey.self, value: proxy.size.height)
            }
        }
        // After `safeAreaInset`, so the bar's own geometry reaches these.
        .onPreferenceChange(CommandBottomKey.self) { value in
            probe.commandBottom = value
            updateGate()
        }
        .onPreferenceChange(ViewportBottomKey.self) { value in
            probe.viewportBottom = value
            updateGate()
        }
        .onPreferenceChange(ActionBarHeightKey.self) { value in
            probe.actionBarHeight = value
            updateGate()
        }
        .onPreferenceChange(CardHeightKey.self) { value in
            probe.cardHeight = value
            updateGate()
        }
        .onPreferenceChange(DiffWidthKey.self) { value in
            // Guarded: assigning an equal width would re-run `body`, which
            // re-creates the reader, which re-emits the preference.
            if value > 0, diffWidth != value { diffWidth = value }
        }
        .onAppear { appearedAt = Date() }
    }

    // MARK: Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 0) {
            // The tag goes under the name at accessibility sizes, as on the
            // timeline's approval row. Beside it at AX5 the name had half the
            // card, and a name a whole line holds broke mid-word.
            CCAdaptiveStack(
                horizontalSpacing: CC.space.sm, verticalSpacing: CC.space.xs,
                verticalAlignment: .firstTextBaseline
            ) {
                // Its own accessibility element, deliberately: "Bash" is the
                // first thing a reader — human or automated — looks for.
                Text(CardWords.asks(sessionAgent?.displayName ?? "The agent", card: approval.card, kind: sessionAgent))
                    .ccType(CC.type.title)
                    .foregroundStyle(CC.text.primary)
                    // Two lines at most, so a long tool name never stands between the reader and the command; whole at
                    // the accessibility sizes, as the timeline's rows are.
                    .ccFade(lines: typeSize.isAccessibilitySize ? nil : 2)
                CCAdaptiveSpacer(minLength: CC.space.xs)
                CCRiskTag(risk)
                    // A tag is a piece of text that happens to have a border.
                    // `CCRiskTag` publishes the spelled-out class ("Risk HIGH") but
                    // its own element carries no trait, so assistive technology
                    // — and the approval tests, which read the same tree —
                    // classify it as an untyped container rather than as
                    // something to read out with the heading.
                    .accessibilityAddTraits(.isStaticText)
            }

            // One left edge for the whole card. The pulsing dot that used to
            // lead this line pushed the identity 21pt right of every other line
            // on the card — a third vertical edge on a screen that gets exactly
            // two — and it was a fourth encoding of "pending" beside the
            // risk badge above it and the amber wait clock below. The dot went;
            // the column came back.
            // Prose: a project is a name someone gave a folder, set as names
            // are everywhere else in the app. The path below it is the code.
            HStack(spacing: CC.space.xs) {
                Text(verbatim: label.project)
                    .ccType(CC.type.footnote)
                    .foregroundStyle(CC.text.secondary)
                    // **Bounded, because the decision comes first.** A project's
                    // name may be long, and at the largest accessibility sizes
                    // that is lines of provenance standing between the reader
                    // and the command they came to answer. It fades at its
                    // start, keeping its end; the full path is on the line
                    // below, so nothing here is the only copy of anything.
                    .ccFade(lines: 2, .start)
                if let qualifier = label.qualifier {
                    Text("·")
                        .ccType(CC.type.footnote)
                        .foregroundStyle(CC.text.disabled)
                    Text(verbatim: qualifier)
                        .ccType(CC.type.footnote)
                        .foregroundStyle(CC.text.disabled)
                }
                Spacer(minLength: 0)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label.spoken)
            .padding(.top, 6)

            if let cwd = model.shownSummary(for: approval.sessionKey)?.shownCwd {
                Text(cwd)
                    .ccType(CC.type.monoSmall)
                    .foregroundStyle(CC.text.disabled)
                    .ccFade(.start)
                    .padding(.top, 2)
                    .accessibilityLabel("Working directory, \(cwd)")
            }

            // The promise, stated where the decision is made. Verbatim, and it
            // survives every redesign — but only on a card there is a decision
            // to make on. `ApprovalCard.pendingPromise` holds that condition.
            //
            // The running clock that used to sit above it is gone. It answered
            // a question this screen does not ask: how long a card has waited
            // cannot make a command safer or more dangerous, so the only thing
            // a ticking number adds at the moment of deciding is pressure — on
            // a card whose next line promises there is no timer. Age is real
            // triage information and it still exists, on Fleet and on the deck,
            // where choosing *which* card to open is the actual question.
            if approval.isPending, let promise = ApprovalCard.pendingPromise(isAnswerable: isAnswerable) {
                Text(promise)
                    .ccType(CC.type.footnote)
                    .foregroundStyle(CC.text.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, CC.rhythm.textSurface)
            }
        }
    }

    /// What to call the run this decision belongs to — see `RunLabel`.
    private var label: RunLabel { model.runLabel(for: approval.sessionKey) }

    // MARK: Command

    /// A read card (P5): each message it would read, whole, in its box; or, when they didn't come with it, that it is
    /// answered at the computer.
    @ViewBuilder
    private var readBlock: some View {
        Group {
            if let mail = approval.card.mail {
                ReadMailBoxes(mail: mail, cardID: "card.\(approval.card.requestID)")
            } else {
                Text(MessageWords.readAtTheComputer)
                    .ccType(CC.type.reading)
                    .foregroundStyle(CC.text.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("card.readAtTheComputer")
            }
        }
        .background { bottomProbe(CommandBottomKey.self) }
    }

    private var commandBlock: some View {
        // Three relationships, so three spacings — one stack could only ever get
        // two of them wrong. Label and block are text meeting a surface (12); the
        // block and the prose beneath it likewise (12); the prose lines are one
        // thought and sit on text rhythm (8). Written as a single 8pt stack this
        // read as a command jammed against its own explanation.
        VStack(alignment: .leading, spacing: CC.rhythm.textSurface) {
            CCSectionHeader(commandHeader)
            CCMonoBlock(command).onContainerEdge()
                // The gate, measured on the block that carries the command
                // itself rather than on a marker somewhere beneath it.
                .background { bottomProbe(CommandBottomKey.self) }

            if let intent = describedIntent {
                Text(intent)
                    .ccType(CC.type.callout)
                    .foregroundStyle(CC.text.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var command: String {
        approval.card.primaryText(verification: verification, agent: sessionAgent)
    }

    /// What the block beneath the header actually holds.
    ///
    /// A Codex `file change` card's principal argument is a **path**, and this
    /// header read `COMMAND` over it — a noun for a thing that is not
    /// there, on the card whose whole job is to say precisely what will happen.
    /// Caught by looking at `codex-card-filechange-wide--L.png`.
    ///
    /// The block itself stays, even though the patch below repeats the path: it
    /// is what the read gate measures (`CommandBottomKey`), and a gate that
    /// measured a block that sometimes does not exist is a gate that sometimes
    /// does not exist.
    private var commandHeader: String {
        if !changes.isEmpty || changesOmitted != nil { return "First file changed" }
        return approval.card.toolName == CodexCard.mcpToolName ? "Tool call" : "Command"
    }

    /// The tool's own description, unless it is the command again in sentence case.
    ///
    /// `ToolSummary.intent` hands back whatever the tool supplied, and for a shell
    /// command that is frequently the command itself — `echo SECONDCARD` printed
    /// under `echo SECONDCARD`, one line apart. A restatement is not a second
    /// source; it is the same source taking up the space where a reason should be,
    /// and on a card whose whole job is *decide this* that is worse than blank.
    ///
    /// Compared on letters and digits alone, so punctuation, case and the sentence
    /// capitalisation tools add cannot smuggle a duplicate past. Anything that adds
    /// a goal, a destination or a consequence survives, because it will not reduce
    /// to the same string.
    private var describedIntent: String? {
        guard
            let intent = ToolSummary.intent(
                tool: approval.card.toolName, input: approval.card.toolInput)
        else { return nil }
        return Self.saysSomethingNew(intent, beyond: command) ? intent : nil
    }

    /// `nonisolated` because it reads nothing: two strings in, a Bool out. Without
    /// it the compiler inherits the view's `@MainActor` and every caller from a
    /// synchronous test is a concurrency warning, which is how eight of them
    /// accumulated unnoticed behind incremental builds.
    nonisolated static func saysSomethingNew(_ intent: String, beyond command: String) -> Bool {
        func core(_ text: String) -> String {
            text.lowercased().filter { $0.isLetter || $0.isNumber }
        }
        return core(intent) != core(command)
    }

    /// The scroll view's frame, which the read gate measures every edge in.
    private static let readGateSpace = "decisionReadGate"

    /// Reports a view's bottom edge in the read gate's space.
    ///
    /// The scroll view's own space, not the screen's: the cover and the stack
    /// move a card into place without laying it out again, so an edge measured
    /// on the screen while the card arrived was the only one it ever reported,
    /// and a command fully on screen stayed "unseen". Measured against the
    /// scroll view's frame, where the card is on the screen does not matter.
    /// The **pinned action bar** still has to be cleared, which
    /// `ReadGateProbe.visibleBottom` does from the card's height and the bar's.
    private func bottomProbe<K: PreferenceKey>(_ key: K.Type) -> some View
    where K.Value == CGFloat? {
        GeometryReader { proxy in
            Color.clear.preference(key: key, value: proxy.frame(in: .named(Self.readGateSpace)).maxY)
        }
    }

    /// The arming moment. The phone is telling you *"you may now
    /// decide"*, so it says so with a fill morph and a light impact rather than
    /// by silently enabling a control.
    ///
    /// Sticky: a flag, once set, stays set. Scrolling *past* the command does
    /// not un-read it, and a fling that never produced a frame with the block
    /// inside the viewport leaves the gate shut — which is the safe direction.
    private func updateGate() {
        // Nothing to say until the scroll view itself has been laid out. Not a
        // fallback, not a sentinel: no measurement means no arming.
        guard let visibleBottom = probe.visibleBottom else { return }
        var next = gate
        if DecisionCard.ReadGate.isVisible(bottom: probe.commandBottom, visibleBottom: visibleBottom) {
            next.hasSeenCommand = true
        }
        guard next != gate else { return }
        let wasOpen = gate.isOpen
        withAnimation(CC.motion.medium) { gate = next }
        // Never on entrance: a card whose command already fits on the first
        // frame arms silently. If a notification brought the reader here it has
        // already buzzed, and a second buzz inside the entrance window below
        // reads as a second event rather than as this one.
        guard !wasOpen, next.isOpen, approval.isPending else { return }
        if Date().timeIntervalSince(appearedAt) > Self.entranceWindow { CCHaptic.light.fire() }
    }

    /// How long after the card appears an arming still counts as "it was
    /// already on screen" rather than "you scrolled to it".
    private static let entranceWindow: TimeInterval = 0.6

    // MARK: If you deny

    /// **Whose consequence, in whose words.**
    ///
    /// A Codex card gets the reason *it* supplied and no "if you deny" at all;
    /// a Claude card keeps the block it has always had. They are not
    /// interchangeable and running one on the other is not a wording slip: a
    /// Codex card was rendering `Claude receives "denied". What it does next is
    /// up to it.` — the wrong agent, and a decision (`deny`) that a Codex card
    /// does not offer and the Mac refuses by name. Caught by looking at
    /// `codex-card-command-worst--L.png`.
    @ViewBuilder
    private var consequenceBlock: some View {
        if isCodexCard {
            codexReasonBlock
        } else if sessionAgent?.runsInAgentHost == true {
            ifYouDenyBlock
        }
    }

    /// **Why Codex is asking**, in the words the app-server sent — present on
    /// every measured command card and absent on every measured file-change one.
    ///
    /// Nothing is invented in its place. There is no Codex equivalent of "if you
    /// deny": what refusing does is decided by Codex, the card's own third
    /// option already says it in the daemon's words ("No, and tell Codex what to
    /// do differently"), and a sentence this app made up about an agent it does
    /// not run would be a guess printed as guidance.
    @ViewBuilder
    private var codexReasonBlock: some View {
        if let reason = CodexCard.reason(in: approval.card.toolInput) {
            VStack(alignment: .leading, spacing: CC.rhythm.textSurface) {
                CCSectionHeader("Why Codex is asking")
                Text(reason)
                    .ccType(CC.type.footnote)
                    .foregroundStyle(CC.text.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// The consequence of saying no, stated beside the consequence of saying yes.
    ///
    /// **Only what is true wherever the call came from.** A deny stops the main
    /// conversation's turn, which then waits for you; inside a background agent
    /// it ends that agent and the main turn goes on. The card cannot tell the two
    /// apart, so it states only what both share.
    private var ifYouDenyBlock: some View {
        VStack(alignment: .leading, spacing: CC.rhythm.textSurface) {
            CCSectionHeader("If you deny")
            Text(CardWords.denyTells(sessionAgent?.displayName ?? "the agent"))
                .ccType(CC.type.footnote)
                .foregroundStyle(CC.text.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: The patch (Codex file-change cards)

    private var changes: [CodexCard.Change] { CodexCard.changes(in: approval.card.toolInput) }
    private var changesOmitted: CodexCard.ChangesOmitted? {
        CodexCard.changesOmitted(in: approval.card.toolInput)
    }

    /// **The patch, inline, on the card.**
    ///
    /// A Codex `fileChange` card ships its whole diff in `tool_input.changes[]`,
    /// bounded at the Mac to 32 files, 16 KiB per diff and 128 KiB across the
    /// card. `get_diff` is the wrong instrument for it: that answers *"what has
    /// this agent changed so far"*, and this asks *"may I write this"*. Sending
    /// somebody to a separate sheet to find out what they are approving is the
    /// same failure as hiding the command.
    ///
    /// Drawn with `CCDiffPrimitives` rather than `DiffView`, so it inherits the
    /// diff sheet's wrapping, folding and AX5 behaviour without its request
    /// machinery — there is nothing to request; the bytes are already here.
    private var fileChangeBlock: some View {
        VStack(alignment: .leading, spacing: CC.rhythm.textSurface) {
            CCSectionHeader(changesHeader)
            // **Bounded.** A valid card carries up to 32 files and 128 KiB of
            // diff, and every row was built eagerly in a non-lazy `VStack` with
            // the diff reparsed during `body` — thousands of `CCDiffRow`s
            // constructed synchronously on the surface whose whole job is to be
            // read before a decision. The first few files are what a reader
            // checks; the rest are behind one tap that says how many.
            ForEach(Array(shownChanges.enumerated()), id: \.element.id) { index, change in
                changeView(change, allowance: diffPlan.allowances[index])
            }
            if diffPlan.heldBack > 0 { heldBackLine(diffPlan.heldBack) }
            if foldedChangeCount > 0 { foldedChangesControl }
            if let changesOmitted { omittedLine(changesOmitted) }
        }
    }

    /// How many files are drawn before the fold. Four is what fits above the
    /// action bar at reading size, which is the number a reader scans before
    /// they start scrolling anyway.
    private static let foldedChangeThreshold = 4

    private var shownChanges: [CodexCard.Change] {
        showAllChanges ? changes : Array(changes.prefix(Self.foldedChangeThreshold))
    }

    private var foldedChangeCount: Int {
        showAllChanges ? 0 : max(0, changes.count - Self.foldedChangeThreshold)
    }

    /// How the card's row budget is spent on the files it is showing.
    private var diffPlan: CodexCard.DiffPlan { CodexCard.diffPlan(for: shownChanges) }

    /// **What is not drawn, said out loud.**
    ///
    /// The alternative is a diff that simply stops, which reads as "that was all
    /// of it" — and on the surface where somebody is about to approve a write,
    /// that is the one misreading this card cannot afford. There is no "show
    /// more": the card is bounded on purpose, and the whole patch is at the Mac.
    private func heldBackLine(_ rows: Int) -> some View {
        Text(CardWords.linesNotDrawn(rows))
            .ccType(CC.type.footnote)
            .foregroundStyle(CC.text.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("diff-rows-held-back")
    }

    /// **The read gate is not weakened by the fold.** It measures the *command*
    /// block, which is above this and always drawn; folding files below it
    /// changes what is on screen, never what the gate requires to have been.
    private var foldedChangesControl: some View {
        CCButton(
            CardWords.showMoreFiles(foldedChangeCount),
            icon: "caret-down", variant: .ghost, size: .sm, fullWidth: true
        ) {
            withAnimation(CC.motion.small) { showAllChanges = true }
        }
        .accessibilityIdentifier("show-all-changes")
    }

    /// **Always the whole count**, whatever the fold is showing. The header
    /// answers "how much would this write", and hiding rows must never change
    /// that number.
    private var changesHeader: String {
        let carried = changes.count
        guard let changesOmitted else {
            return carried == 1 ? "1 file" : "\(carried) files"
        }
        return "\(carried) of \(carried + changesOmitted.count) files"
    }

    @ViewBuilder
    private func changeView(_ change: CodexCard.Change, allowance: Int) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: CC.space.xs) {
                Text(change.path)
                    .ccType(CC.type.monoSmall)
                    .foregroundStyle(CC.text.primary)
                    // Faded at its start: the file name is the end of a path, and
                    // it is the part that identifies the change.
                    .ccFade(lines: 2, .start)
                Spacer(minLength: CC.space.xs)
                Text(change.kind)
                    .ccType(CC.type.monoSmall)
                    .foregroundStyle(CC.text.tertiary)
            }
            .padding(.bottom, CC.space.xxs)

            if let movePath = change.movePath {
                Text("moves to \(movePath)")
                    .ccType(CC.type.monoSmall)
                    .foregroundStyle(CC.text.tertiary)
                    .ccFade(lines: 2, .start)
                    .padding(.bottom, CC.space.xxs)
            }

            if let file = CodexCard.parsedDiff(for: change) {
                // **A file the budget never reached keeps its name and loses its
                // body.** Not "no diff was sent" — one was; the card simply
                // stopped drawing, and the line below the list says how much.
                if allowance > 0 { diffRows(file, allowance: allowance) }
            } else {
                // A change with no diff is a real shape — a deletion, or a file
                // whose contents the app-server did not send. Saying so is the
                // honest render; a blank space would read as "no changes".
                Text("No diff was sent for this file.")
                    .ccType(CC.type.footnote)
                    .foregroundStyle(CC.text.tertiary)
            }
        }
    }

    private func diffRows(_ file: UnifiedDiff.FileDiff, allowance: Int) -> some View {
        // **Measured, and on the kit's own Dynamic Type rules.**
        //
        // `CCDiffMetrics` derives its wrap column count from the width it is
        // given, so a hard-coded number is the diff sheet's oldest bug in a new
        // place: wrong at AX5, it breaks a path in the middle of a filename.
        // `gutter(for:)` drops the line-number column entirely at accessibility
        // sizes — four advances is a quarter of the visible line there — and
        // `typeScale` stops growing the glyphs at `xxLarge`, because a 24pt line
        // of code at AX5 would be four characters wide.
        //
        // The width is measured into `@State` rather than read inside a
        // `GeometryReader` wrapping the rows: a `GeometryReader` takes the whole
        // height it is proposed, and these rows self-size — a wrapped line is
        // two visual lines — so wrapping them in one would either clip the last
        // line or reserve a screen of blank space. Width is stable (it changes
        // on rotation, not on scroll), so unlike the read gate's edges it is
        // safe to route through view state.
        let metrics = CCDiffMetrics(
            fontSize: 12 * CCDiffMetrics.typeScale(for: typeSize),
            availableWidth: diffWidth ?? 320,
            gutter: CCDiffMetrics.gutter(for: typeSize))
        return CCCard(padding: 0) {
            VStack(alignment: .leading, spacing: 0) {
                // **The budget, spent.** Flattened first so the cap is a count
                // of rows the reader sees, not of hunks — a single hunk at the
                // ceiling is longer than the whole allowance.
                ForEach(file.hunks.flatMap(\.lines).prefix(allowance)) { line in
                    CCDiffRow(line: line, metrics: metrics)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                GeometryReader { proxy in
                    Color.clear.preference(key: DiffWidthKey.self, value: proxy.size.width)
                }
            }
        }
    }

    /// **The one card state no capture proves**: the patch
    /// exceeded 32 files and the Mac sent a count and a digest instead of the
    /// rest. Rendered as exactly that — never as a list of paths the phone does
    /// not have, and never elided, because approving a patch whose size you were
    /// not told is the failure this whole card exists to prevent.
    private func omittedLine(_ omitted: CodexCard.ChangesOmitted) -> some View {
        VStack(alignment: .leading, spacing: CC.space.xxs) {
            Text(
                CardWords.filesNotShown(omitted.count)
            )
            .ccType(CC.type.footnote)
            .foregroundStyle(CC.color.warning)
            .fixedSize(horizontal: false, vertical: true)
            Text(CardWords.approvesThoseToo)
                .ccType(CC.type.footnote)
                .foregroundStyle(CC.text.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Codex's options

    /// **The only way a Codex card can be answered.**
    ///
    /// Not Claude's Allow and Deny drawn again: those send `allow` and `deny`,
    /// which a Codex session refuses by name. A Codex card offers two options
    /// whenever its amendment argv contains a line break — the daemon withholds
    /// the label rather than shorten it — and those two are still the only
    /// answers the Mac will take.
    private var codexOptionsBlock: some View {
        VStack(alignment: .leading, spacing: CC.rhythm.textSurface) {
            CCSectionHeader(CardWords.chooseOne)
            CCCard(padding: 0) {
                VStack(spacing: 0) {
                    ForEach(Array(codexOptions.enumerated()), id: \.element.id) { index, option in
                        codexOptionRow(
                            option, number: index + 1, separator: index < codexOptions.count - 1)
                    }
                }
            }
            .ccDisabled(CCDisabledReason(blockedReason))
        }
    }

    private func codexOptionRow(
        _ option: CodexCard.Option, number: Int, separator: Bool
    ) -> some View {
        Button {
            // The id **verbatim**. The daemon validates it against its own
            // stored option table and rebuilds the wire decision from that
            // option's own payload, so a synthesised or shortened id is not a
            // near miss — it is refused, and the reader's tap does nothing.
            submit(.optionId(option.id), key: "option-\(option.id)")
        } label: {
            OptionRowLabel(
                index: UInt32(number), label: option.label,
                isBusy: inFlight == "option-\(option.id)",
                // **No two-line clamp on a Codex option.**
                //
                // A Codex amendment label is the whole consequence of the
                // choice — *"don't ask again for
                // commands that start with `touch '/tmp/cc-label-d.… spaced.txt'`"*
                // — and the daemon builds it from the exact argv it would
                // whitelist. Clamped at two it read `…'/tmp/cc-label-d.…`, which
                // hides precisely which commands the reader would be
                // whitelisting for ever. Measured at 110 characters, four lines
                // at reading size, and it must be all four.
                lineLimit: nil)
        }
        .buttonStyle(
            CCPressReporter { label, pressed in
                label
                    .background(pressed ? CCSurfaceLevel.surface.pressed : CC.color.surface)
                    .overlay(alignment: .bottom) {
                        if separator { CCHairline() }
                    }
                    .ccAnimation(CC.motion.micro, value: pressed)
            }
        )
        .accessibilityLabel("Option \(number): \(option.label)")
    }

    // MARK: Disclosures

    @ViewBuilder
    private var disclosures: some View {
        VStack(alignment: .leading, spacing: 0) {
            // **A Codex card shows no wire on a product screen.**
            //
            // This drew `toolInput.prettyJSONString` plus the `request_id` and
            // `payload_hash` lines for every card — so every Codex card had raw
            // JSON one tap away, and the 159-character composite id whose whole
            // documented purpose is that nothing renders it was rendered.
            //
            // Claude's disclosure is untouched and out of scope: its
            // `tool_input` is the tool's own arguments, which is what a Claude
            // reader is checking, and its `request_id` is a short opaque token.
            // Claude's, and only on a card known to be Claude's. An unknown
            // agent gets no raw disclosure: the JSON may be Codex's.
            if isClaudeCard || sessionAgent?.isAcp == true {
                CCDisclosure("Full tool input", labelOnContentColumn: false) {
                    VStack(alignment: .leading, spacing: CC.space.sm) {
                        CCMonoBlock(approval.card.shownToolInput).onContainerEdge()
                        VStack(alignment: .leading, spacing: 2) {
                            Text("request_id     \(approval.card.requestID)")
                            Text("payload_hash   \(approval.card.payloadHash)")
                            if let mode = approval.card.permissionMode {
                                Text("permission_mode \(mode)")
                            }
                            if let declared = approval.risk {
                                Text("risk.class     \(declared.cls)")
                            }
                        }
                        .ccType(CC.type.monoSmall)
                        .foregroundStyle(CC.text.tertiary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } else if isCodexCard {
                codexDetails
            }
        }
    }

    /// **The same facts, as facts.** What a reader checks on a Codex card is
    /// where the command would run and what it would touch — not the JSON that
    /// carried it. Nothing here is an id or a hash.
    @ViewBuilder
    private var codexDetails: some View {
        if let arguments = CodexCard.callArguments(approval.card) {
            CCDisclosure("Full tool input", labelOnContentColumn: false) {
                CCMonoBlock(arguments).onContainerEdge()
            }
        }
        let cwd = CodexCard.cwd(in: approval.card.toolInput)
        if cwd != nil || !changes.isEmpty {
            CCDisclosure("Details", labelOnContentColumn: false) {
                VStack(alignment: .leading, spacing: CC.space.sm) {
                    if let cwd {
                        detailRow("Runs in", cwd)
                    }
                    ForEach(changes) { change in
                        detailRow(change.kind.capitalized, change.path)
                    }
                    if let omitted = changesOmitted {
                        detailRow(
                            "Not shown",
                            "\(omitted.count) more file\(omitted.count == 1 ? "" : "s")")
                    }
                }
            }
        }
    }

    /// What the reader actually chose, once a Codex card has ended — a
    /// sentence, never the wire's option table replayed.
    ///
    /// Prose rather than a status block, on purpose (no wire on a product
    /// screen): `status answered / by local / decision absent` is the *evidence*
    /// for this sentence, and it belongs in a capture, not on the screen of
    /// somebody who wants to know whether their file got written.
    @ViewBuilder
    private var whatWasChosenBlock: some View {
        if let resolution = effectiveCodexResolution {
            VStack(alignment: .leading, spacing: CC.rhythm.textSurface) {
                CCSectionHeader("What was chosen")
                Text(CodexProse.whatWasChosen(resolution, card: approval.card))
                    .ccType(CC.type.callout)
                    .foregroundStyle(CC.text.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func detailRow(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .ccType(CC.type.micro)
                .foregroundStyle(CC.text.tertiary)
            Text(value)
                .ccType(CC.type.monoSmall)
                .foregroundStyle(CC.text.secondary)
                .ccFade(lines: 3, .start)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Verification

    /// A footnote when it passes. On mismatch it is not a footnote — it becomes
    /// the card's banner and both actions die, because a card we cannot vouch
    /// for is not a card.
    @ViewBuilder
    private var verificationLine: some View {
        if verification.hashMatchesDisplayText {
            HStack(alignment: .firstTextBaseline, spacing: CC.space.xs) {
                CCIcon("shield-check", size: 14, weight: .semibold, relativeTo: .footnote)
                    .foregroundStyle(CC.color.success)
                    .ccMark(beside: CC.type.footnote)
                // Deliberately its own element rather than combined with the
                // glyph: this sentence is the one a reader — and the approval
                // test — goes looking for by name.
                Text(
                    model.sampleFleetActive
                        ? "Matches the sample data."
                        : verification.summary(sandbox: model.shownSummary(for: approval.sessionKey)?.sandboxProvider))
                    .ccType(CC.type.footnote)
                    .foregroundStyle(CC.color.success)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
        }
    }

    /// **One banner**, as a value rather than as an `if` ladder in a
    /// `ViewBuilder`.
    ///
    /// A hash mismatch outranks a resolution, which outranks an
    /// already-resolved notice, which outranks the sample fleet's. Choosing it
    /// here rather than in the body is what lets `pinnedFooter` ask *whether
    /// there is one* — `some View` cannot be asked that, and the answer decides
    /// whether the card reserves a strip above the action bar at all.
    /// The authoritative, LIVE card for this identity — the single source every
    /// actionability/outcome decision below derives from. `nil` when nothing in
    /// the fleet still backs it (session departed, log reset/rewound, or the card
    /// left the timeline). The passed `approval` supplies identity and a
    /// last-known display only; it never decides whether the card is actionable.
    private var live: ApprovalItem? {
        model.shownApproval(sessionKey: approval.sessionKey, id: approval.id)
    }

    /// The outcome that governs this card, from **either** the live lookup or the
    /// snapshot the card was opened from. A recorded outcome only ever makes the
    /// card *more* restrictive (non-actionable) — it can never turn a card
    /// actionable — so taking it from either source closes a regression our own
    /// live-only derivation opened: a card opened from a RESOLVED row would go
    /// `.unavailable` after reset and then revert to ACTIONABLE if a behind/replay
    /// re-supplied the same request id as pending. A resolved card must never
    /// revert to actionable, and its resolved/indeterminate banner must stand.
    ///
    /// A genuinely *pending* card whose backing vanished still has `nil` from both
    /// sources, so the `isBacked` gate below still renders it `.unavailable`.
    private var effectiveOutcome: AnswerOutcome? {
        DecisionCard.effectiveOutcome(live: live?.outcome, snapshot: approval.outcome)
    }

    private var statusBanner: StatusBanner? {
        if !verification.hashMatchesDisplayText { return .hashMismatch }
        // **Above the Claude ladder, below the hash gate.** A Codex resolution
        // is authoritative — the daemon watched the question end — and it is the
        // only thing that can describe a Codex ending at all: the Claude ladder
        // below would render `.unavailable` ("the run is no longer on your
        // computer, or its log was reset"), which is the wrong sentence for a question that
        // was answered at the keyboard thirty seconds ago.
        if let resolution = effectiveCodexResolution { return .codex(resolution) }
        let resolved = DecisionCard.resolvedBanner(attempt: attempt, persisted: effectiveOutcome, isBacked: live != nil)
        // A closed ask that started nothing says why in its own document, in the trail's place, and not "Denied"; one
        // that started its sessions keeps the banner that confirms it.
        if startAsk != nil, askOutcome.flatMap({ StartAsk.receipt($0) }) != nil {
            switch resolved {
            case .attempt(.applied), .persisted: return nil
            default: break
            }
        }
        switch resolved {
        case .attempt(let attempt): return .resolution(attempt)
        case .persisted(let outcome): return .alreadyResolved(outcome)
        case .unavailable: return .unavailable
        case .none: break
        }
        if let sampleNotice { return .sample(sampleNotice) }
        return nil
    }

    /// The card's one banner slot, by case.
    private enum StatusBanner {
        case hashMismatch
        case resolution(AnswerAttempt)
        case alreadyResolved(AnswerOutcome)
        /// What became of a **Codex** question, in Codex's own vocabulary.
        case codex(CodexResolution)
        /// No live state backs this card — a decision that is no longer available.
        case unavailable
        /// What this tap would have done, had there been a Mac to send it to.
        case sample(String)
    }

    @ViewBuilder
    private func bannerView(_ banner: StatusBanner) -> some View {
        switch banner {
        case .hashMismatch:
            CCBanner(
                CardWords.cantBeVerified,
                message: DecisionCard.hashMismatchSentence,
                tone: .danger, icon: "shield-warning-fill")
        case .resolution(let attempt):
            ResolutionBanner(attempt: attempt, agent: sessionAgent ?? .claude)
        case .alreadyResolved(let outcome):
            let banner = DecisionCard.alreadyResolvedBanner(for: outcome, now: model.now)
            CCBanner(banner.title, message: banner.message, tone: banner.tone.ccTone, icon: banner.icon)
        case .codex(let resolution):
            let banner = CodexProse.resolution(resolution)
            CCBanner(
                banner.title, message: banner.message, tone: banner.tone.ccTone,
                icon: banner.icon)
        case .unavailable:
            let banner = DecisionCard.unavailableBanner()
            CCBanner(banner.title, message: banner.message, tone: banner.tone.ccTone, icon: banner.icon)
        case .sample(let notice):
            // The fleet banner's own title and glyph: this is the same fact,
            // arriving where the reader is looking.
            CCBanner("Sample fleet", message: notice, tone: .info, icon: "eye")
        }
    }

    // MARK: Actions

    /// **Everything pinned to the bottom of the card: the banner, then the bar.**
    ///
    /// The banner used to live in the scroll content, as the seventh child of a
    /// document the reader has already scrolled to the end of — so it appeared
    /// *underneath* the bar. Measured on a render of a banner in that slot: the
    /// banner box at y=613.33 h=53.00 against a bar top edge of y=631.00, which
    /// hides 66.6% of it, and its message — the only part that says *what went
    /// wrong* — at y=640.33 h=14.00, **100% occluded**. A banner that cannot state
    /// its reason is, measured, indistinguishable from a tap that did nothing.
    ///
    /// The link-failure banner is already pinned above the bar. This puts the
    /// card's whole banner slot in the same place, so the fix is structural
    /// rather than one case's: a hash mismatch, a resolution receipt and an
    /// already-resolved notice all arrive at the moment the reader is looking at
    /// the bottom of the card, and all were in the same trap.
    ///
    /// Pinned as a **sibling of the bar rather than inside it**, because the bar
    /// disappears the moment an answer is terminal (`actionBar` draws nothing
    /// once `attempt?.isTerminal`), and that is precisely when the resolution
    /// receipt has to be readable.
    private var pinnedFooter: some View {
        VStack(spacing: 0) {
            if let statusBanner {
                bannerView(statusBanner)
                    .padding(.horizontal, CC.space.md)
                    .padding(.top, CC.space.sm)
                    .padding(.bottom, CC.space.xs)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    // Opaque, and the same fill as the document: the strip is
                    // drawn *over* the scroll view, and a transparent one would
                    // let the last line of the command run under the banner.
                    .background(CC.color.bg)
                    .transition(.opacity)
            }
            actionBar
        }
        // The 45% ceiling, applied to the footer as a whole rather than to the
        // bar alone — otherwise a banner and a bar could each keep inside 45%
        // and together own the screen. Applied *before* the height probe below
        // on purpose: what the read gate has to clear is the height the footer
        // actually draws at, not the height its content wanted.
        .ccScrollCap()
        .ccActionBarSafeAreaFill(drawsActionBar)
        .background {
            GeometryReader { proxy in
                // How much of the document the pinned footer is covering, and so
                // what the command block has to clear to count as read. The
                // banner is part of that: a command hidden behind a notice has
                // not been seen either.
                Color.clear.preference(
                    key: ActionBarHeightKey.self, value: CGFloat?.some(proxy.size.height))
            }
        }
        .ccAnimation(CC.motion.small, value: statusBanner != nil)
    }

    /// The single actionability verdict for this card — the one computed the
    /// action bar, the in-body option rows and `submit` all read, so no answer
    /// surface can be offered (or acted on) that the others withhold. False the
    /// moment the card carries an outcome, the local attempt is terminal, or —
    /// the class this closes — no live state backs it at all.
    private var isActionable: Bool {
        DecisionCard.actionBarAvailable(
            outcome: effectiveOutcome, codex: effectiveCodexResolution, attempt: attempt,
            isBacked: live != nil)
    }

    /// The Codex ending that governs this card, from the live lookup **or** the
    /// snapshot it was opened from — the same precedence `effectiveOutcome`
    /// uses, and for the same reason: a recorded ending can only ever make the
    /// card less actionable, so taking it from either source cannot make a
    /// resolved card revert to actionable when a replay re-supplies its id.
    private var effectiveCodexResolution: CodexResolution? {
        live?.codexResolution ?? approval.codexResolution
    }

    /// Whether this card offers any answer at all. A `noneAnswerable` surface
    /// is readable and not answerable — and it says which, rather than drawing a
    /// control the Mac would refuse.
    private var isAnswerable: Bool {
        if startAsk != nil { return true }
        if case .noneAnswerable = answerSurface { return false }
        return true
    }

    /// **Where the "nothing to tap here" sentence is drawn.** In the pinned bar
    /// at reading sizes, in the card's own document at accessibility sizes —
    /// never both, and never nowhere. Static and pure so the choice can be
    /// asserted without a `View`, exactly like `subordinateControlsShown`.
    static func readOnlyNoteInDocument(
        isAccessibilitySize: Bool, isActionable: Bool, isAnswerable: Bool
    ) -> Bool {
        isAccessibilitySize && isActionable && !isAnswerable
    }

    static func readOnlyNoteInPinnedBar(
        isAccessibilitySize: Bool, isActionable: Bool, isAnswerable: Bool
    ) -> Bool {
        !isAccessibilitySize && isActionable && !isAnswerable
    }

    /// The sentence itself, drawn the same way in either home. Where it is its paused or waking sandbox's place
    /// ("E2B · Paused"), the place's mark stands before it, as the session's bar draws it, at the large scale the
    /// navigation bar gives its symbols.
    private var unanswerableNote: some View {
        HStack(spacing: 4) {
            if model.sandboxPaused, unanswerableReason == model.actionsBlockedReason {
                Image(systemName: "cloud").font(.system(size: 10)).imageScale(.large).accessibilityHidden(true)
            }
            Text(unanswerableReason)
                .ccType(CC.type.footnote)
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(CC.text.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Whether `actionBar` draws a bar: the read-only note's, or an
    /// answerable card's. Every other branch draws nothing.
    /// A kept-but-closed card (`.sentUnconfirmed`) that still needs its queue
    /// control — see `queueControlOnlyShown`.
    private var showsQueueControlOnly: Bool {
        guard let attempt else { return false }
        return Self.queueControlOnlyShown(
            isTerminal: attempt.isTerminal, settlesCard: attempt.settlesCard,
            hasComeBack: comeBackToThis != nil)
    }

    private var drawsActionBar: Bool {
        Self.readOnlyNoteInPinnedBar(
            isAccessibilitySize: typeSize.isAccessibilitySize,
            isActionable: isActionable, isAnswerable: isAnswerable)
            || (isActionable && isAnswerable)
            || showsQueueControlOnly
    }

    @ViewBuilder
    private var actionBar: some View {
        if Self.readOnlyNoteInPinnedBar(
            isAccessibilitySize: typeSize.isAccessibilitySize,
            isActionable: isActionable, isAnswerable: isAnswerable)
        {
            CCActionBar { unanswerableNote }
        } else if isActionable, !isAnswerable {
            // Accessibility sizes: the sentence is in the document above, and
            // the bar draws nothing rather than an empty chrome strip.
            EmptyView()
        } else if isActionable, let startAsk {
            // Keep in This Session and Start, at once: the ask is read in the sheet above, and nothing else answers it.
            // Each closes for whatever stops any answer (`sharedBlockedReason`), and Start says why.
            CCActionBar {
                VStack(spacing: CC.space.sm) {
                    CCButton(
                        StartAskWords.keep, variant: .filled, size: .lg, fullWidth: true,
                        isLoading: inFlight == "deny"
                    ) {
                        submit(.deny, key: "deny")
                    }
                    .disabled(sharedBlockedReason != nil)
                    CCButton(
                        StartAskWords.start(startAsk.rows.count), variant: .primary, size: .lg, fullWidth: true,
                        isLoading: inFlight == "start", disabledReason: CCDisabledReason(sharedBlockedReason ?? startAsk.missingKey().map { StartAskWords.keyMissing($0) })
                    ) {
                        submit(.start(startAsk.rows), key: "start")
                    }
                }
                if let sentAt, inFlight != nil, model.now.timeIntervalSince(sentAt) >= 3 {
                    unconfirmedNotice(sentAt)
                }
                // The Deck's queue control: not an answer, so the ask keeps it, as every card does.
                if let comeBackToThis {
                    CCButton(
                        "Come back to this", icon: "arrow-u-down-left", variant: .ghost,
                        size: .md, fullWidth: true, haptic: nil
                    ) {
                        comeBackToThis()
                    }
                    .accessibilityIdentifier("deck-later")
                    .accessibilityHint("Moves this decision to the back of the queue. It stays unanswered.")
                }
            }
        } else if isActionable, case .codexOptions = answerSurface {
            // **A Codex card gets no Allow and no Deny**, at any option count.
            // Both are refused by name at the Mac, so a bar offering them would
            // be two controls whose only behaviour is a refusal — and the option
            // rows above are the whole answer surface. The bar keeps its place
            // so the card's geometry, and the read gate that measures against
            // it, are unchanged.
            CCActionBar {
                Text(codexBarNote)
                    .ccType(CC.type.footnote)
                    .foregroundStyle(CC.text.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let sentAt, inFlight != nil, model.now.timeIntervalSince(sentAt) >= 3 {
                    unconfirmedNotice(sentAt)
                }
                // **`Come back to this` survives.** It is not an answer — it is
                // the Deck's queue control — so it belongs on a Codex card
                // exactly as much as on a Claude one, and losing it would leave
                // the Deck with no way past a card the reader is not ready for.
                // `Deny with a reason` does not survive, and must not: it is
                // Claude's decision, which a Codex card refuses, and the card's
                // own third option is the daemon's way of saying no with a
                // reason.
                if let comeBackToThis {
                    CCButton(
                        "Come back to this", icon: "arrow-u-down-left", variant: .ghost,
                        size: .md, fullWidth: true, haptic: nil
                    ) {
                        comeBackToThis()
                    }
                    .accessibilityIdentifier("deck-later")
                    .accessibilityHint(
                        "Moves this decision to the back of the queue. It stays unanswered.")
                }
            }
        } else if isActionable {
            CCActionBar {
                buttonRow

                // The answer left, the daemon has not answered, and the card
                // says so with a live counter rather than spinning forever. It
                // never advances and it never resolves itself.
                if let sentAt, inFlight != nil, model.now.timeIntervalSince(sentAt) >= 3 {
                    unconfirmedNotice(sentAt)
                }

                if denyFieldShown {
                    denyReasonField
                } else if !typeSize.isAccessibilitySize {
                    subordinateControls
                }
            }
            // The 45% ceiling is applied one level up, on `pinnedFooter`, so
            // that the banner pinned above this bar counts against the same 45%
            // rather than against nothing.
            //
            // Nothing measures this bar's *width* any more — see `buttonRow`.
        } else if showsQueueControlOnly, let comeBackToThis {
            // `.sentUnconfirmed`: the answer is sent but unconfirmed, so the
            // answer controls are closed — re-answering is the collision this
            // state exists to stop — while the card stays on the Deck because
            // the agent is still blocked. The queue control is not an answer, so
            // it survives, exactly as it does on a Codex card: without it the
            // Deck (no swipe, button-only) has no way past this card to the ones
            // waiting behind it.
            CCActionBar {
                CCButton(
                    "Come back to this", icon: "arrow-u-down-left", variant: .ghost,
                    size: .md, fullWidth: true, haptic: nil
                ) {
                    comeBackToThis()
                }
                .accessibilityIdentifier("deck-later")
                .accessibilityHint(
                    "Moves this decision to the back of the queue. It stays unanswered.")
            }
        }
    }

    /// What the Codex bar says instead of Allow and Deny.
    ///
    /// **Short at accessibility sizes, and it never says "above".** It read
    /// *"Answer by choosing one of Codex's options above."* and cost three
    /// lines at AX5 — a quarter of the screen, drawn over the command,
    /// which is the same failure the subordinate controls were relocated out of
    /// this bar to avoid. And "above" was false as printed: at AX5 the option
    /// rows are far below the fold, so the one word telling the reader where to
    /// look pointed the wrong way. Measured on
    /// `codex-card-command-worst--ax5.png`.
    /// Why there is nothing to tap. Named for the reader, not for the wire.
    private var unanswerableReason: String {
        // Unknown agent: the run is gone or has not been described yet, and
        // there is no vocabulary to offer. Never Claude's sentence by default.
        guard let agent = sessionAgent else { return DecisionCard.notOnTheFleetReason }
        switch agent {
        case .codex:
            return DecisionCard.codexUnanswerableReason(
                isKnown: model.daemonProfile.isConnected,
                isVerified: verification.renderMatchesDisplayText,
                linkReason: model.actionsBlockedReason)
        case .unsupported(let raw):
            return DecisionCard.unsupportedAgentReason(raw)
        // An ACP card is a hosted card, as a Claude one is.
        case .claude, .acp:
            return DecisionCard.claudeUnanswerableReason(
                isQuestion: QuestionCard.isQuestionToolName(approval.card.toolName),
                hookOnlyApprovals: model.daemonProfile.capabilities?.hookOnlyApprovals,
                linkReason: model.actionsBlockedReason)
        }
    }

    private var codexBarNote: String {
        typeSize.isAccessibilitySize
            ? "Choose one of Codex’s options."
            : "Answer by choosing one of Codex’s options."
    }

    private func unconfirmedNotice(_ sentAt: Date) -> some View {
        let elapsed = model.now.timeIntervalSince(sentAt)
        return CCAdaptiveStack(horizontalSpacing: CC.space.xs, verticalSpacing: CC.space.xxs) {
            HStack(alignment: .firstTextBaseline, spacing: CC.space.xxs + 1) {
                CCIcon(
                    "warning-circle-fill", size: 11, weight: .semibold,
                    relativeTo: .caption
                )
                .foregroundStyle(CC.color.warning)
                .ccMark(beside: CC.type.footnote)
                Text(DecisionCard.stillWaiting(after: elapsed))
                    .ccType(CC.type.footnote)
                    .foregroundStyle(CC.color.warning)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel(DecisionCard.stillWaiting(after: elapsed, spoken: true))
            }
            if elapsed >= 20 {
                CCButton("Check link", variant: .ghost, size: .sm) {
                    model.connection.retryNow()
                }
            }
            CCAdaptiveSpacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Whether the accessibility-size relocation of `subordinateControls` (the
    /// "Deny with a reason" affordance) is shown. It appears only at accessibility
    /// sizes AND only when the card `isActionable` — so an unbacked / `.unavailable`
    /// card exposes no answer/deny affordance at ANY text size, consistently with
    /// the action bar. Static and pure so the gate is testable off the real
    /// `isActionable` the view computes, matching every other surface's methodology.
    static func subordinateControlsShown(isAccessibilitySize: Bool, isActionable: Bool) -> Bool {
        isAccessibilitySize && isActionable
    }

    /// Whether the card's footer holds `subordinateControls` at this size: every card but one answered by Codex's
    /// numbered options, whose own bar keeps `Come back to this` at every size. A card the phone can't answer keeps it
    /// here, its only way past in the Deck.
    static func footerHoldsSubordinates(
        surface: DecisionCard.AnswerSurface, isAccessibilitySize: Bool, isActionable: Bool
    ) -> Bool {
        if case .codexOptions = surface { return false }
        return subordinateControlsShown(isAccessibilitySize: isAccessibilitySize, isActionable: isActionable)
    }

    /// Whether the card draws **only** the queue control and no answer. True for
    /// a terminal attempt that does not settle the card — only `.sentUnconfirmed`:
    /// its answer controls are closed (re-answering could collide with the one
    /// already sent) yet the card stays on the Deck because the agent is still
    /// blocked. The Deck has no swipe and advances only by button, so without
    /// `Come back to this` the reader could not reach the cards waiting behind
    /// this one. Gated on there being one to reach (`hasComeBack`), so a lone
    /// waiting card draws no orphan control. Static and pure, tested off the same
    /// `isTerminal`/`settlesCard` the view computes, like every other gate here.
    static func queueControlOnlyShown(isTerminal: Bool, settlesCard: Bool, hasComeBack: Bool)
        -> Bool
    {
        isTerminal && !settlesCard && hasComeBack
    }

    /// `Deny with a reason` and, in the Deck, `Come back to this`. Both are
    /// deliberately quieter than Deny: one is a longer way of saying no and the
    /// other is not an answer at all.
    @ViewBuilder
    private var subordinateControls: some View {
        VStack(spacing: CC.space.sm) {
            // **"Allow for this session", with what it grants.** The computer
            // offers it only on a card whose rule it would apply; the caption
            // names that rule as Claude writes it, because the rule can be
            // broader than the one command on the card and a person must not
            // grant more than they can read — so it wraps to three lines before
            // it truncates, at the tail, never the middle. It is an affirmative
            // that outlives the card, so it waits on the same read gate as
            // Allow — never less than a one-time Allow.
            if offersAllowForSession {
                if let caption = DecisionCard.sessionRuleCaption(card: approval.card, namingOwnStep: sessionAgent != .claude) {
                    // The whole sentence on screen, as the Mac shows it: the
                    // bare rule above the button did not say it is a grant.
                    Text(CardWords.allowingGrants(caption))
                        .ccType(CC.type.footnote)
                        .foregroundStyle(CC.text.secondary)
                        .ccFade(lines: DecisionCard.sessionCaptionLineLimit)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                CCButton(
                    CardWords.allowForSession, icon: "clock", variant: .ghost, size: .md,
                    fullWidth: true,
                    isLoading: inFlight == "acceptForSession",
                    disabledReason: CCDisabledReason(blockedReason)
                ) {
                    submit(.optionId("acceptForSession"), key: "acceptForSession")
                }
                .accessibilityIdentifier("allow-for-session")
            }
            if !denyFieldShown, sessionAgent?.takesDenyReason == true, case .allowDeny = answerSurface {
                CCButton(
                    "Deny with a reason", icon: "chat-text", variant: .ghost, size: .md,
                    fullWidth: true,
                    disabledReason: CCDisabledReason(denyBlockedReason)
                ) {
                    withAnimation(CC.motion.small) { showDenyField = true }
                }
            }
            if let comeBackToThis {
                CCButton(
                    "Come back to this", icon: "arrow-u-down-left", variant: .ghost,
                    size: .md, fullWidth: true, haptic: nil
                ) {
                    comeBackToThis()
                }
                .accessibilityIdentifier("deck-later")
                .accessibilityHint(
                    "Moves this decision to the back of the queue. It stays unanswered.")
            }
        }
    }

    /// 40 : 60 — Deny leading, Allow trailing — with a 12pt gap, and at
    /// accessibility sizes a stack, because two 52pt buttons and an AX5 label
    /// cannot share 361pt.
    ///
    /// **The ratio is laid out, not measured.** This was a `GeometryReader` in
    /// the action bar's `.background` writing a `PreferenceKey` into `@State`,
    /// with a `denyWidth` that returned `nil` until the measurement landed "so
    /// the first frame is an even split rather than a zero-width button". Both
    /// buttons still measured exactly **179.00pt = 358/2** four seconds after
    /// launch, at both type sizes, on the card and in the sheet — the signature
    /// of `denyWidth == nil`. The first frame was the only frame, because
    /// `safeAreaInset` renders its content into the hierarchy more than once and
    /// the spare instance reports **zero width**; `ActionBarWidthKey.reduce`
    /// took last-wins, so the phantom zero survived forever. (The height key
    /// beside it reduced with `max` and was therefore correct, which is why the
    /// read gate works and this did not — the same hazard, guarded once.)
    ///
    /// `CCActionPair` asks SwiftUI for the width it is *already* being given and
    /// divides it during layout, so there is no state, no preference and nothing
    /// to fail to propagate.
    private var buttonRow: some View {
        CCActionPair {
            denyButton
        } allow: {
            allowControl
        }
    }

    /// **Deny is always the same control.** It used to become the filled white
    /// primary at HIGH while Allow was drawn in `danger` — an inverted hierarchy
    /// plus a red approve button, on the one screen where approving is the
    /// ordinary thing to do. Both were wrong for the same reason: risk is
    /// already stated by the class badge, and
    /// restating it in the *chrome* spends the two strongest signals the kit has
    /// — a white fill and the colour red — on something that is neither the
    /// primary action nor destructive.
    ///
    /// Red is reserved for destroying something (`Unpair and erase cache`) and
    /// for reporting a failure.
    @ViewBuilder
    private var denyButton: some View {
        CCButton(
            CardWords.deny,
            variant: .secondary,
            size: .lg,
            fullWidth: true,
            isLoading: inFlight == "deny"
        ) {
            submit(.deny, key: "deny")
        }
        // Disabled without a second copy of the reason: everything that can stop
        // Deny also stops Allow, and Allow is where the sentence lives. Two
        // identical warnings side by side read as two problems.
        .disabled(denyBlockedReason != nil)
        .accessibilityHint(denyBlockedReason ?? "")
        .accessibilityLabel("Deny this \(spokenCall)")
    }

    private var allowControl: some View {
        CCButton(
            CardWords.allow,
            variant: .primary,
            size: .lg,
            fullWidth: true,
            isLoading: inFlight == "allow",
            disabledReason: CCDisabledReason(blockedReason)
        ) {
            submit(.allow, key: "allow")
        }
        // The arming morph: the fill animates in when the gate opens.
        .ccAnimation(CC.motion.medium, value: gate)
        .accessibilityLabel("Allow this \(spokenCall)")
    }

    private var denyReasonField: some View {
        VStack(alignment: .leading, spacing: CC.space.xs) {
            // Vertical axis so the dictation key has room to fill: denying with
            // a reason is the highest-leverage control in the product and it has
            // to be usable by voice.
            CCField(
                label: "Reason for denying",
                text: Binding(get: { denyReason }, set: { denyReason = $0 }),
                placeholder: CardWords.denyPrompt(sessionAgent?.displayName ?? "the agent"),
                axis: .vertical,
                lineLimit: 1...4)

            CCAdaptiveStack(
                horizontalSpacing: CC.space.sm, verticalSpacing: CC.space.xs,
                verticalAlignment: .top
            ) {
                CCButton("Cancel", variant: .ghost, size: .sm) {
                    denyReason = ""
                    withAnimation(CC.motion.small) { showDenyField = false }
                }
                CCAdaptiveSpacer(minLength: CC.space.xs)
                CCButton(
                    CardWords.denyAndSend,
                    // Denying is the safe direction. It was drawn `destructive`,
                    // which said the opposite in the loudest colour available.
                    variant: .secondary,
                    size: .md,
                    isLoading: inFlight == "deny-reason",
                    // Only a *stated* reason goes here. An empty field is not a
                    // blocked control — the placeholder above already says what
                    // is missing, and drawing a warning under the button made it
                    // wrap two lines and knocked Cancel off its baseline.
                    disabledReason: CCDisabledReason(denyBlockedReason)
                ) {
                    submitDenyWithReason()
                }
                .disabled(denyReason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            Text(CardWords.denyWithReasonTells(sessionAgent?.displayName ?? "the agent", kind: sessionAgent))
                .ccType(CC.type.footnote)
                .foregroundStyle(CC.text.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Every reason an action cannot be taken, in the order that matters.
    private var blockedReason: String? {
        if let shared = sharedBlockedReason { return shared }
        // A message card asks nothing to be scrolled first (P5): its messages are the card.
        if MessageCard.step(card: approval.card, agent: sessionAgent) != nil { return nil }
        return gate.blockedReason
    }

    /// Denying skips the read-it-first gate. Refusing is the safe direction, and
    /// a product that promises silence never decides anything cannot put a
    /// scroll requirement between you and "no".
    private var denyBlockedReason: String? { sharedBlockedReason }

    private var sharedBlockedReason: String? {
        model.answerBlockedReason(for: approval, inFlight: inFlight != nil)
    }

    /// Send `decision` as every surface that answers a card sends one: to the
    /// daemon, the outcome with its haptic.
    static func send(_ decision: AnswerDecision, for approval: ApprovalItem, model: AppModel) async -> AnswerAttempt {
        let result = await model.answer(item: approval, decision: decision)
        report(result)
        return result
    }

    // MARK: Submission

    /// What a decision would have been called on the wire, in the words the
    /// control the reader just pressed uses.
    static func sampleNotice(for decision: AnswerDecision) -> String {
        let sent: String
        switch decision {
        case .allow: sent = "Approve"
        case .deny: sent = "Deny"
        case .option(let index): sent = "option \(index)"
        case .optionId(let id): sent = "option \(id)"
        case .answers: sent = "your answers"
        case .decline: sent = "Decline"
        case .text: sent = "Deny with your reason"
        case .start, .unrecognised: sent = "this answer"
        }
        return "In a live session this would send \(sent) to your computer."
    }

    private func submit(_ decision: AnswerDecision, key: String) {
        // The answer-path safety net for the whole class: never act on a card
        // that carries an outcome, is terminally resolved locally, or has no live
        // state backing it. The action bar and the option rows are already hidden
        // when this is false; this guards the path itself so no future re-exposure
        // of a control can answer a card no daemon would accept.
        guard isActionable else { return }
        guard inFlight == nil else { return }
        // **Before the model**, because in the sample fleet there is nothing on
        // the other end: no Mac to send to, so the card says what the tap would
        // have done rather than resolving an answer no daemon ever asked for.
        if model.sampleFleetActive {
            withAnimation(CC.motion.small) { sampleNotice = Self.sampleNotice(for: decision) }
            CCHaptic.warning.fire()
            return
        }
        spinningControl = key
        sentAt = Date()
        Task {
            let result = await Self.send(decision, for: approval, model: model)
            spinningControl = nil
            // `.sentUnconfirmed` closes the controls but must NOT settle the
            // card off the Deck — the agent may still be blocked waiting. The
            // person did answer it, so the Deck records it and counts it when
            // the computer's confirmation removes it from the queue.
            if result.settlesCard {
                onSettled?()
            } else if case .sentUnconfirmed = result {
                onSent?()
            }
        }
    }

    /// A denial with a reason is one answer: the reason goes to the agent that
    /// asked, through its call's hook. With no reason it is a plain deny.
    private func submitDenyWithReason() {
        let reason = denyReason.trimmingCharacters(in: .whitespacesAndNewlines)
        submit(reason.isEmpty ? .deny : .text(reason), key: "deny-reason")
    }

    /// The app's global haptic table, and nothing outside it.
    private static func report(_ attempt: AnswerAttempt) {
        switch attempt {
        case .applied: CCHaptic.success.fire()
        case .indeterminate, .duplicate, .answeredAtKeyboard, .sentUnconfirmed: CCHaptic.warning.fire()
        case .staleCard, .rejected, .failed: CCHaptic.failure.fire()
        }
    }
}

// MARK: - The read gate

/// The five numbers the read gate is decided from.
///
/// A class, and held in `@State` rather than as `@State` values, for one
/// measured reason: `commandBottom` changes on every frame of a scroll, and
/// routing that through view state re-ran `body`, which re-created the
/// `GeometryReader`s, which re-emitted the preference. The app never reported
/// itself idle for the duration of a drag, so XCUITest's quiescence wait timed
/// out and the runner restarted mid-suite. Geometry is an input to the
/// decision, not part of the view's identity; only the decision is state.
@MainActor
final class ReadGateProbe {
    /// The bottom edge of the block carrying the command, in the scroll view's
    /// own space.
    ///
    /// **`nil` means "not measured yet", stated as `nil`.** A sentinel —
    /// `.infinity`, `.greatestFiniteMagnitude` — puts a value into the program
    /// that arithmetic, formatters and `Int(_:)` cannot all be trusted with,
    /// and it makes "unmeasured" indistinguishable from "very far down the
    /// document" at every call site.
    var commandBottom: CGFloat?
    /// The bottom of the scroll view's own frame.
    var viewportBottom: CGFloat?
    /// The whole card's height, the pinned bar included.
    var cardHeight: CGFloat?
    /// How tall the pinned action bar is. A *height* rather
    /// than an edge: `safeAreaInset` renders its content into the hierarchy
    /// more than once, and the spare instance reports zero — zero height means
    /// "covers nothing" and is harmless, where a zero *edge* would have meant
    /// "the document ends at the top of the screen" and shut the gate forever.
    ///
    /// Optional for the same reason every edge here is: **"not measured yet"
    /// and "measures zero" are different facts.** This defaulted to `0`, and the
    /// five geometry reports arrive as five separate `onPreferenceChange`
    /// callbacks in whatever order SwiftUI delivers them. A frame with the
    /// viewport reported and the bar not yet reported therefore computed the
    /// readable region as the *whole* scroll view — which extends underneath
    /// the bar — so a command hidden behind it measured as visible. The flags
    /// are deliberately sticky, so that one frame opened the gate for good.
    ///
    /// A real device found it and every simulator run missed it: an iPhone Air
    /// at AX5 showed a MEDIUM `Write` with 13 characters of its path on screen
    /// and `Allow` drawn as the enabled white primary.
    var actionBarHeight: CGFloat?

    /// Where the readable part of the document ends, or `nil` when the layout
    /// has not happened yet — which includes "the bar has not said how much of
    /// the viewport it covers" and "the bar reported a size it cannot really
    /// have".
    ///
    /// **That last clause is the bug a real device found.** Measured on an
    /// iPhone Air at AX5, the bar reported `1.0` on an early layout pass:
    /// `cmd=848.0 vis=852.0 vp=853.0 bar=1.0`. The command sat 4pt inside a
    /// readable region that was wrong by 167pt, the flags are deliberately
    /// sticky, and so that single pass opened the gate for good — leaving
    /// `Allow` enabled over a path whose last line was behind the bar.
    ///
    /// The floor is not a tuned constant: the bar always carries at least one
    /// tappable control, and `CC.size.hitTarget` is this product's rule for the
    /// smallest a tappable thing may be. A bar shorter than one control has not
    /// been laid out yet, whatever number it just reported.
    ///
    /// The bar's top is the card's height less the bar's, and the readable
    /// part ends at the higher of that and the scroll view's bottom.
    /// `safeAreaInset` ends the scroll view at the bar once it has laid the bar
    /// out, but on the pass where the bar first reports its height the scroll
    /// view still reaches the card's bottom: measured, `vp=699 bar=231.3` on a
    /// 700pt card. Only sizes are read, because a size is reported again when
    /// it changes and a position is not: the bar's top once stayed at `0` while
    /// the card grew to 700pt under it, and `Allow` never armed.
    ///
    /// The card is never shorter than the scroll view inside it, so a card
    /// height below the viewport is a report that never caught up — measured,
    /// `vp=580 bar=120` with the card's last report still `120` — and the bar's
    /// top is taken from the viewport instead, which can only place it higher.
    var visibleBottom: CGFloat? {
        guard let viewportBottom, viewportBottom.isFinite else { return nil }
        guard let cardHeight, cardHeight.isFinite else { return nil }
        guard let actionBarHeight, actionBarHeight.isFinite else { return nil }
        guard actionBarHeight >= CC.size.hitTarget else { return nil }
        return min(viewportBottom, max(cardHeight, viewportBottom) - actionBarHeight)
    }
}

/// A bottom edge measured for the read gate.
///
/// `nil` is "nobody measured this", and it is `nil` rather than a sentinel so
/// that no arithmetic anywhere can be handed an infinity it did not expect. Two
/// rules, both of which resolve every ambiguity toward a **shut** gate: with no
/// emitter the value stays `nil`; with more than one it takes the *lowest*
/// edge, which is the last of them a reader would reach.
private protocol ReadGateEdgeKey: PreferenceKey where Value == CGFloat? {}

extension ReadGateEdgeKey {
    static var defaultValue: CGFloat? { nil }
    static func reduce(value: inout CGFloat?, nextValue: () -> CGFloat?) {
        guard let next = nextValue(), next.isFinite else { return }
        value = value.map { max($0, next) } ?? next
    }
}

/// How wide the inline patch is drawn. A plain `max`, because the rows are one
/// column: two readers cannot disagree, and zero — which `safeAreaInset`'s spare
/// render reports — must not win.
private struct DiffWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        let next = nextValue()
        if next.isFinite { value = max(value, next) }
    }
}

/// The bottom edge of the block carrying the command.
private struct CommandBottomKey: ReadGateEdgeKey {}

/// The bottom of the scroll view's own frame.
private struct ViewportBottomKey: ReadGateEdgeKey {}

/// The whole card's height, the pinned bar included.
private struct CardHeightKey: ReadGateEdgeKey {}

/// How tall the pinned action bar is — a *height*, not an edge.
///
/// `safeAreaInset` renders its content into the hierarchy more than once, and
/// the spare instance reports zero. Zero height is discarded by `max` and
/// simply means "covers nothing"; zero *edge* would have meant "the document
/// ends at the top of the screen" and shut the gate permanently.
/// `nil` is "the bar has not reported", **not** zero. Defaulting to zero let the
/// gate compute a readable region that included everything behind the bar, on
/// any frame where this key had not arrived yet — see `ReadGateProbe`.
private struct ActionBarHeightKey: PreferenceKey {
    static let defaultValue: CGFloat? = nil
    static func reduce(value: inout CGFloat?, nextValue: () -> CGFloat?) {
        guard let next = nextValue(), next.isFinite else { return }
        value = value.map { max($0, next) } ?? next
    }
}

/// One option of a Codex card, numbered.
///
/// Split into its own view for one reason: it has to read `isEnabled` from the
/// environment. `ccDisabled` on the card above disables every row inside it, and
/// a row that is dead has to *look* dead — the disabled treatment in this app is
/// a `textDisabled` label, never a dimmed control.
private struct OptionRowLabel: View {
    let index: UInt32
    let label: String
    let isBusy: Bool
    /// `nil` means "as many lines as it takes". See the Codex option row.
    var lineLimit: Int? = 2

    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        HStack(alignment: .top, spacing: CC.space.sm) {
            Text("\(index)")
                .ccType(CC.type.mono)
                .foregroundStyle(isEnabled ? CC.text.primary : CC.text.disabled)
                // A fixed 24pt column, so a two-digit option does not shunt its
                // own label out of line with the one above it.
                .frame(width: CC.space.xl, alignment: .leading)
            Text(label)
                .ccType(CC.type.callout)
                .foregroundStyle(isEnabled ? CC.text.primary : CC.text.disabled)
                .ccFade(lines: lineLimit)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: CC.space.xs)
            if isBusy { CCProgressRing(.sm) }
        }
        .padding(.horizontal, CC.space.md)
        .padding(.vertical, CC.space.sm)
        .frame(minHeight: CC.size.controlLg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}

// `ActionBarWidthKey` used to live here — a last-wins `PreferenceKey` emitted
// from a `safeAreaInset` subtree, which is a subtree SwiftUI renders more than
// once, and the spare instance reports zero. It is gone: `CCActionPair` divides
// the width it is handed during layout, so there is no measurement to lose.
