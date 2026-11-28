import CodeConnectKit
import SwiftUI

/// A session's ask to start sessions (Release 3, 49), in the reply box's place: what Start does first, the sessions as
/// they will sit in the list, faint under this session on its guide line, each with its title, model, mode and brief,
/// the title and brief editable; then the box, where typed words answer instead, Keep in This Session, Start and Stop.
/// The edits are the run's (`RunDrafts.starts`), so they outlive this view. Start, which says yes, waits until the last
/// session has been on screen, as Allow waits for its command. With words typed, Keep becomes Send Instead, which sends
/// them, and Start keeps no key. In the conversation, an ask that started nothing is its title, greyed, with why where
/// the trail was; one that started its sessions draws no row (`TimelineBuilder.drawn`).
struct StartAskBlock: View {
    let approval: ApprovalItem
    /// The ask as ccd raised it.
    let raised: StartAsk
    let model: AppModel
    @Environment(Machines.self) private var machines
    @Environment(\.pendingSlot) private var slot
    @State private var sending = false
    @State private var gate = DecisionCard.ReadGate()
    @FocusState private var wordsFocused: Bool
    /// A row's title or brief being edited: Esc leaves it before it closes the run.
    @FocusState private var editing: String?
    @State private var askedHeight: CGFloat = 0
    @State private var answersHeight: CGFloat = 0

    private var key: String { approval.sessionKey }
    private var id: String { "startAsk.\(approval.card.requestID)" }
    private var live: ApprovalItem? { model.shownApproval(sessionKey: key, id: approval.id) }
    private var outcome: AnswerOutcome? { DecisionCard.effectiveOutcome(live: live?.outcome, snapshot: approval.outcome) }
    private var session: SessionSummary? { model.shownSummary(for: key) }
    private var inFlight: Bool { sending || model.isAnswering(approval) }
    private var answerable: Bool {
        DecisionCard.actionBarAvailable(
            outcome: outcome, codex: nil, attempt: model.lastAttempt(for: approval), isBacked: live != nil)
    }
    private var blocked: String? { model.answerBlockedReason(for: approval, inFlight: inFlight) }
    /// Start says yes: it also waits for every session to have been on screen.
    private var startBlocked: String? { blocked ?? (gate.isOpen ? nil : StartAskWords.scrollThrough) }
    /// Waiting and not yet resolved: the ask holds the box, answerable or not, so what became of an answer shows here.
    private var open: Bool { live != nil && outcome == nil }
    /// The row fields take edits only while an answer can still carry them.
    private var editable: Bool { answerable && !inFlight && !held }
    private var held: Bool { slot?.held == true }
    private var keyed: Bool { slot != nil && answerable && !held && slot?.keysElsewhere != true }

    /// The ask as edited.
    private var ask: StartAsk {
        get { model.drafts(for: key)?.starts[approval.id] ?? raised }
        nonmutating set { model.drafts(for: key)?.starts[approval.id] = newValue }
    }
    /// Words typed instead: the run's, as a Deny's reason is.
    private var words: String {
        get { model.drafts(for: key)?.reasons[approval.id] ?? "" }
        nonmutating set { model.drafts(for: key)?.reasons[approval.id] = newValue }
    }
    private var typed: String { words.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        Group {
            if let slot, open {
                VStack(spacing: 0) {
                    ScrollView {
                        asked
                            .padding(.horizontal, 28)
                            .padding(.vertical, 14)
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { askedHeight = $0 }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(height: min(askedHeight, max(0, slot.maxHeight - answersHeight)))
                    .accessibilityIdentifier("session.pending")
                    Group {
                        if held {
                            HStack(spacing: 8) {
                                if answerable, let reason = startBlocked {
                                    Text(reason).font(Theme.ui(11.5)).foregroundStyle(Theme.text3)
                                        .accessibilityIdentifier("\(id).blocked")
                                }
                                Spacer(minLength: 0)
                                if answerable { answers }
                            }
                            .padding(.horizontal, 28).padding(.bottom, 14)
                        } else {
                            box.preference(key: HoldsReplyBox.self, value: true)
                        }
                    }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { answersHeight = $0 }
                }
            } else if let line = outcome.flatMap(StartAsk.closedLine) {
                closed(line)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(id)
    }

    // MARK: The ask

    private var asked: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                StateIcon(status: .blocked)
                Text(StartAskWords.heading(ask.rows.count)).font(Theme.ui(12.5, .medium)).foregroundStyle(Theme.text)
                Spacer(minLength: 8)
                Text(StartAskWords.trail(ask.trail)).font(Theme.ui(11.5)).foregroundStyle(Theme.text3).lineLimit(1)
                    .accessibilityIdentifier("\(id).trail")
                MoreWaiting(count: slot?.more ?? 0)
            }
            .padding(.horizontal, 4)
            .padding(.bottom, 6)
            HStack(spacing: 9) {
                StateIcon(status: thisSession?.status ?? .running)
                Text(thisSession?.title ?? "").font(Theme.ui(12.5)).foregroundStyle(Theme.text2).lineLimit(1)
                Text(StartAskWords.thisSession).font(Theme.ui(11.5)).foregroundStyle(Theme.text3)
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(ask.rows.indices), id: \.self) { index in
                    row(index, last: index == ask.rows.count - 1)
                }
            }
            // The last session's bottom edge: on screen once, and every session has been.
            Color.clear.frame(height: 1)
                .onScrollVisibilityChange(threshold: 1) { if $0 { gate.hasSeenCommand = true } }
        }
        .focusedValue(\.composerHoldsEscape, editing != nil ? true : nil)
    }

    private var thisSession: FleetRow? { machines.fleet.first { $0.id == key } }

    /// What became of an answer sent and not yet resolved: Kit's words, as a decision card shows them.
    private var banner: BannerLine? {
        guard case .attempt(let attempt) = DecisionCard.resolvedBanner(
            attempt: model.lastAttempt(for: approval), persisted: outcome, isBacked: live != nil)
        else { return nil }
        return BannerLine(DecisionCard.resultBanner(for: attempt, agent: session?.agent ?? .claude))
    }

    /// One session to start: faint until started, on this session's guide line; its title, model and mode, and under
    /// them its brief, whole, exactly as it will be sent.
    private func row(_ index: Int, last: Bool) -> some View {
        let row = ask.rows[index]
        let chips = session.map { StartAsk.chips(row, session: $0) }
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 9) {
                StateIcon(status: .idle).opacity(0.6)
                TextField("", text: Binding { ask.rows[index].title } set: { ask.rows[index].title = $0 })
                    .textFieldStyle(.plain)
                    .font(Theme.ui(12.5, .medium))
                    .foregroundStyle(Theme.text)
                    .onSubmit {}
                    .disabled(!editable)
                    .focused($editing, equals: "\(index).title")
                    .onExitCommand { editing = nil }
                    .accessibilityLabel(StartAskWords.title)
                    .accessibilityIdentifier("\(id).row.\(index).title")
                if let chips {
                    chip(
                        agent: row.agent, chips.model, after: chips.effort, changed: chips.modelChanged,
                        afterChanged: chips.effortChanged, danger: false, id: "\(id).row.\(index).model")
                    if let mode = chips.mode {
                        chip(
                            agent: nil, mode, after: nil, changed: chips.modeChanged, afterChanged: false,
                            danger: chips.danger, id: "\(id).row.\(index).mode")
                    }
                }
            }
            .frame(height: 30)
            TextField("", text: Binding { ask.rows[index].brief } set: { ask.rows[index].brief = $0 }, axis: .vertical)
                .textFieldStyle(.plain)
                .font(Theme.ui(12))
                .lineSpacing(3)
                .foregroundStyle(Theme.text3)
                .disabled(!editable)
                .focused($editing, equals: "\(index).brief")
                .onExitCommand { editing = nil }
                .padding(.leading, 23)
                .padding(.bottom, 8)
                .accessibilityLabel(StartAskWords.brief)
                .accessibilityIdentifier("\(id).row.\(index).brief")
        }
        .padding(.leading, 28)
        .padding(.trailing, 10)
        .overlay(alignment: .topLeading) {
            // This session's guide line, as the list draws it: on to the next row, or ending at this one's tick.
            GeometryReader { frame in
                Path { path in
                    path.move(to: CGPoint(x: 17.5, y: 0))
                    path.addLine(to: CGPoint(x: 17.5, y: last ? 15 : frame.size.height))
                    path.move(to: CGPoint(x: 17.5, y: 14.5))
                    path.addLine(to: CGPoint(x: 25, y: 14.5))
                }
                .stroke(Color.white.opacity(0.12), lineWidth: 1)
            }
        }
    }

    /// A row's model (with its effort) or mode: grey while it is this session's, white once changed, red for a mode
    /// that asks for confirmation.
    private func chip(
        agent: AgentKind?, _ text: String?, after: String?, changed: Bool, afterChanged: Bool, danger: Bool, id: String
    ) -> some View {
        HStack(spacing: 5) {
            if let agent { AgentMark(agent: agent) }
            if let text { Text(text).font(Theme.ui(12, .medium)) }
            if let after {
                Text("· \(after)").font(Theme.ui(12)).foregroundStyle(afterChanged ? Theme.text : Theme.text3)
            }
        }
        .foregroundStyle(danger ? Theme.red : changed ? Theme.text : Theme.text2)
        .lineLimit(1)
        .fixedSize()
        .padding(.horizontal, 6)
        .frame(height: 24)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(id)
    }

    /// What became of an answer, and of the run's last stop or message: in the box, where the answers are read.
    @ViewBuilder private var outcomes: some View {
        if let banner { banner.accessibilityIdentifier("\(id).banner") }
        if let note = model.outcomeNote(for: key, lastSend: nil) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if let symbol = note.tone.symbol {
                    Image(systemName: symbol).foregroundStyle(note.tone.color).accessibilityHidden(true)
                }
                Text(note.text).foregroundStyle(Theme.text2).fixedSize(horizontal: false, vertical: true)
            }
            .font(Theme.ui(12))
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("\(id).outcome")
        }
    }

    // MARK: The box

    private var box: some View {
        InputBox(barHeight: 46) {
            VStack(alignment: .leading, spacing: 10) {
                outcomes
                TextField(
                    "", text: Binding { words } set: { words = $0 },
                    prompt: Text(StartAskWords.sayInstead).foregroundStyle(Theme.text3), axis: .vertical
                )
                .textFieldStyle(.plain)
                .font(Theme.ui(15))
                .lineSpacing(InputBoxLayout.lineSpacing)
                .foregroundStyle(Theme.text)
                .lineLimit(1...4)
                .focused($wordsFocused)
                .sendsOnReturn { if !typed.isEmpty { send(.text(typed)) } }
                .onExitCommand { wordsFocused = false }
                .focusedValue(\.composerHoldsEscape, wordsFocused ? true : nil)
                .disabled(blocked != nil || !answerable)
                .accessibilityLabel(StartAskWords.sayInstead)
                .accessibilityIdentifier("\(id).words")
            }
        } leading: {
            if let reason = startBlocked, answerable {
                Text(reason).font(Theme.ui(11.5)).foregroundStyle(Theme.text3).yields(0)
                    .accessibilityIdentifier("\(id).blocked")
            }
        } trailing: {
            if answerable { answers }
            // Stop, last: it ends the turn without answering.
            StopTurnButton(model: model, key: key)
        }
        .padding(.horizontal, 28)
        .padding(.top, InputBoxLayout.above - 14)
        .padding(.bottom, 20)
    }

    /// Keep in This Session (⌘D), or with words typed Send Instead (↩); Start (⌘↩ while no words are typed).
    @ViewBuilder private var answers: some View {
        if typed.isEmpty {
            ActionButton(title: StartAskWords.keep, key: keyed ? "⌘D" : nil, prominent: false, id: "\(id).keep") {
                send(.deny)
            }
            .disabled(blocked != nil)
            .answerKey("d", .command, when: keyed)
        } else {
            // ↩ is Send Instead's only while no row's title or brief is being edited.
            ActionButton(
                title: StartAskWords.sendInstead, key: keyed && editing == nil ? "↩" : nil, prominent: false,
                id: "\(id).sendInstead"
            ) {
                send(.text(typed))
            }
            .disabled(blocked != nil)
            .answerKey(.return, [], when: keyed && editing == nil)
        }
        ActionButton(
            title: StartAskWords.start(ask.rows.count), key: keyed && typed.isEmpty ? "⌘↩" : nil, prominent: true,
            id: "\(id).start"
        ) {
            send(.start(ask.rows))
        }
        .disabled(startBlocked != nil)
        .answerKey(.return, .command, when: keyed && typed.isEmpty)
    }

    private func send(_ decision: AnswerDecision) {
        guard answerable, !inFlight else { return }
        if case .start = decision, startBlocked != nil { return }
        sending = true
        Task {
            _ = await model.answer(item: approval, decision: decision)
            sending = false
        }
    }

    // MARK: Closed

    /// An ask that started nothing, in the conversation: its title, greyed, and why where its trail was.
    private func closed(_ line: String) -> some View {
        HStack(spacing: 8) {
            Text(StartAskWords.heading(raised.rows.count)).font(Theme.ui(12.5, .medium)).foregroundStyle(Theme.text2)
            Spacer(minLength: 8)
            Text(line).font(Theme.ui(11.5)).foregroundStyle(Theme.text3).lineLimit(2).multilineTextAlignment(.trailing)
                .accessibilityIdentifier("\(id).closed")
        }
        .padding(.horizontal, 4)
    }
}
