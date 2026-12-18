import CodeConnectKit
import SwiftUI

/// The pending start request. Its editable sessions scroll above the answer box, which shares
/// the run's draft and stays within reach even when a brief takes several screens.
struct StartAskBlock: View {
    let approval: ApprovalItem
    /// The ask as ccd raised it.
    let raised: StartAsk
    let model: AppModel
    @Environment(Machines.self) private var machines
    @Environment(\.pendingSlot) private var slot
    @Environment(RowMenu.self) private var rowMenu
    @State private var askHeight: CGFloat = 0
    @State private var footHeight: CGFloat = 0
    @State private var sending = false
    @FocusState private var wordsFocused: Bool
    /// A row's title or brief being edited: Esc leaves it before it closes the run.
    @FocusState private var editing: String?
    /// Each row's chips that open a menu, in the window: where its menu opens.
    @State private var chipFrames: [Chip: CGRect] = [:]

    /// A row's chip that opens a menu: its model's or its mode's.
    private enum Chip: Hashable {
        case model(Int), mode(Int)
    }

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

    /// The provider a row runs on, when this Mac holds no key for it: the sandbox is made by the device that answers.
    private func keyless(_ row: StartAsk.Row) -> SandboxProvider? {
        row.place.flatMap(SandboxProvider.init(rawValue:)).flatMap { SandboxRecords.key(for: $0) == nil ? $0 : nil }
    }

    /// Why Start waits for a key, naming the first row that has none.
    private var keyMissing: String? { ask.rows.lazy.compactMap(keyless).first.map { StartAskWords.keyMissing($0) } }
    /// Waiting and not yet resolved: the ask holds the box, answerable or not, so what became of an answer shows here.
    private var open: Bool { live != nil && outcome == nil }
    /// The row fields take edits only while an answer can still carry them.
    private var editable: Bool { answerable && !inFlight }
    private var held: Bool { slot?.held == true }
    /// The Start pane's models on this session's computer, asked for as the ask appears.
    private var context: StartContext { StartContext(model: model) }
    private var checking: Bool { context.startAgents.contains { context.models($0) == .checking } }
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
                            .padding(.horizontal, Theme.size(28))
                            .padding(.top, Theme.size(14))
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { askHeight = $0 }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(height: min(askHeight, max(0, slot.maxHeight - footHeight)))
                    .accessibilityIdentifier("session.pending")
                    foot.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { footHeight = $0 }
                }
            } else if let line = outcome.flatMap(StartAsk.closedLine) {
                closed(line)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(slot == nil ? id : "\(id).box")
    }

    /// In the reply box's place: the box; while the reply field holds the keyboard, the answers alone above it.
    private var foot: some View {
        Group {
            if held {
                HStack(spacing: Theme.size(8)) {
                    if answerable, let reason = blocked ?? keyMissing {
                        Text(reason).font(Theme.ui(11.5)).foregroundStyle(Theme.text3)
                            .accessibilityIdentifier("\(id).blocked")
                    }
                    Spacer(minLength: 0)
                    if answerable { answers }
                }
                .padding(.horizontal, Theme.size(28)).padding(.vertical, Theme.size(14))
            } else {
                box.preference(key: HoldsReplyBox.self, value: true)
            }
        }
        // Asked again once the computer can say: an ask shown before its link is up asks it then. Here, where the ask
        // is mounted while it waits, wherever the conversation stands.
        .task(id: model.connection.capabilities?.startsSessions == true) { context.load() }
    }

    // MARK: The ask

    private var asked: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Theme.size(8)) {
                StateIcon(status: .blocked)
                Text(StartAskWords.heading(ask.rows.count)).font(Theme.ui(12.5, .medium)).foregroundStyle(Theme.text)
                Spacer(minLength: Theme.size(8))
                Text(StartAskWords.trail(ask.trail)).font(Theme.ui(11.5)).foregroundStyle(Theme.text3).fadingLine()
                    .accessibilityIdentifier("\(id).trail")
                MoreWaiting(count: slot?.more ?? 0)
            }
            .padding(.horizontal, Theme.size(4))
            .padding(.bottom, Theme.size(10))
            HStack(spacing: Theme.size(9)) {
                StateIcon(status: thisSession.flatMap { $0.status == .blocked ? nil : $0.status } ?? .running,
                    offline: model.linkHealth.level == .offline)
                Text(thisSession?.title ?? "").font(Theme.ui(12.5)).foregroundStyle(Theme.text2).fadingLine()
                Text(StartAskWords.thisSession).font(Theme.ui(11.5)).foregroundStyle(Theme.text3)
            }
            .padding(.horizontal, Theme.size(10))
            .frame(height: Theme.size(30))
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(ask.rows.indices), id: \.self) { index in
                    row(index, last: index == ask.rows.count - 1)
                }
            }
        }
        // Esc is the field's while one is edited: the window's Esc would close the run.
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
        let briefField = "\(index).brief"
        let chips = session.map {
            StartAsk.chips(
                row, session: $0, offered: context.modelChoices(inSandbox: StartAsk.provider(of: row) != nil),
                raised: raised.rows[index])
        }
        let modes = row.agent == session?.agent ? session?.menus?.modes ?? [] : []
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Theme.size(9)) {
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
                        afterChanged: chips.effortChanged, danger: false, opens: .model(index),
                        disabled: checking || context.modelChoices.isEmpty, id: "\(id).row.\(index).model")
                    if let mode = chips.mode {
                        // Another agent's row starts in its plain mode: changed in that session's own reply box.
                        chip(
                            agent: nil, mode, after: nil, changed: chips.modeChanged, afterChanged: false,
                            danger: chips.danger, opens: modes.isEmpty ? nil : .mode(index), disabled: false,
                            id: "\(id).row.\(index).mode")
                    }
                    // Where it runs: the provider's name, white as any changed setting, else this session's computer.
                    chip(
                        agent: nil, chips.place ?? context.machineName, after: nil, changed: chips.place != nil,
                        afterChanged: false, danger: false, opens: nil, disabled: false, id: "\(id).row.\(index).place")
                    if let provider = keyless(row) {
                        Text(StartAskWords.keyMissing(provider)).font(Theme.ui(11.5)).foregroundStyle(Theme.text3)
                            .accessibilityIdentifier("\(id).row.\(index).keyMissing")
                    }
                }
            }
            .frame(height: Theme.size(30))
            .opacity(keyless(row) == nil ? 1 : Theme.disabledOpacity)
            // Keep the brief's reading measure while its native field takes the keyboard.
            Text(verbatim: row.brief.isEmpty ? " " : row.brief)
                .font(Theme.ui(12))
                .lineHeight(.exact(points: Theme.size(17.4)))
                .foregroundStyle(Theme.text3)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .opacity(editing == briefField ? 0 : 1)
                .accessibilityHidden(true)
                .overlay(alignment: .topLeading) {
                    TextField("", text: Binding { ask.rows[index].brief } set: { ask.rows[index].brief = $0 }, axis: .vertical)
                        .textFieldStyle(.plain)
                        .font(Theme.ui(12))
                        .foregroundStyle(editing == briefField ? Theme.text3 : .clear)
                        .disabled(!editable)
                        .focused($editing, equals: briefField)
                        .onExitCommand { editing = nil }
                        .accessibilityLabel(StartAskWords.brief)
                        .accessibilityIdentifier("\(id).row.\(index).brief")
                }
                .padding(.leading, Theme.size(23))
                .padding(.bottom, Theme.size(8))
        }
        .padding(.leading, Theme.size(28))
        .padding(.trailing, Theme.size(10))
        .overlay(alignment: .topLeading) {
            // This session's guide line, as the list draws it: on to the next row, or ending at this one's tick.
            GeometryReader { frame in
                Path { path in
                    let x = Theme.size(17.5), tick = Theme.size(14.5)
                    path.move(to: CGPoint(x: x, y: 0))
                    path.addLine(to: CGPoint(x: x, y: last ? Theme.size(15) : frame.size.height))
                    path.move(to: CGPoint(x: x, y: tick))
                    path.addLine(to: CGPoint(x: Theme.size(25), y: tick))
                }
                .stroke(Theme.palette.guideLine, lineWidth: 1)
            }
        }
    }

    /// A row's model (with its effort) or mode: grey while it is this session's, white once changed, red for a mode
    /// that asks for confirmation, which Start confirms. One that `opens` a menu is its button.
    @ViewBuilder private func chip(
        agent: AgentKind?, _ text: String?, after: String?, changed: Bool, afterChanged: Bool, danger: Bool,
        opens: Chip?, disabled: Bool, id: String
    ) -> some View {
        let label = HStack(spacing: Theme.size(5)) {
            if let agent { AgentMark(agent: agent) }
            if let text { Text(text).font(Theme.ui(12, .medium)) }
            if let after {
                Text(text == nil ? after : "· \(after)").font(Theme.ui(12))
                    .foregroundStyle(afterChanged ? Theme.text : Theme.text3)
            }
            if opens != nil {
                Image(systemName: "chevron.down").resizable().scaledToFit()
                    .frame(width: Theme.size(8), height: Theme.size(8)).accessibilityHidden(true)
            }
        }
        .foregroundStyle(danger ? Theme.red : changed ? Theme.text : Theme.text2)
        .lineLimit(1)
        .fixedSize()
        .padding(.leading, Theme.size(6))
        .padding(.trailing, Theme.size(5.5))
        .frame(height: Theme.size(24))
        if let opens {
            let words = [text, after].compactMap { $0 }.joined(separator: " · ")
            Button {
                guard let session else { return }
                let chip = chipFrames[opens] ?? .zero
                rowMenu.toggle(chip, owner: id) { room in AnyView(panel(opens, session: session, room: room)) }
            } label: {
                label
            }
            .buttonStyle(.hover(radius: Theme.size(6), id: id))
            .disabled(!editable || disabled)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { chipFrames[opens] = $0 }
            .accessibilityLabel(words)
            .accessibilityIdentifier(id)
            .accessibilityValue(rowMenu.shown?.owner == id ? "open" : "closed")
        } else {
            label
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier(id)
        }
    }

    // MARK: A row's menus

    /// `which`'s menu, by its chip in the window's row menu: the model's as tall as its
    /// entries up to the `room` the window has beside the chip; longer, it scrolls.
    private func panel(_ which: Chip, session: SessionSummary, room: CGFloat) -> some View {
        let width: CGFloat =
            switch which {
            case .model: Theme.size(280)
            case .mode: Theme.size(240)
            }
        return Group {
            switch which {
            case .model(let index): modelMenu(index, session: session, room: room)
            case .mode(let index): PanelScroll { modeMenu(index, session: session) }.frame(maxHeight: room)
            }
        }
        // Another row's menu is another panel: its rows, and the keys' light, are its own.
        .id(which)
        .frame(width: width - 2 * MenuMetrics.inset)
        .fixedSize(horizontal: false, vertical: true)
    }

    /// The Start pane's models, this session's labelled so, the row's checked; then its model's efforts, as the reply
    /// bar offers them.
    private func modelMenu(_ index: Int, session: SessionSummary, room: CGFloat) -> some View {
        let row = ask.rows[index]
        let asRaised = raised.rows[index]
        let sections = StartModelSections(
            context: context, inSandbox: StartAsk.provider(of: row) != nil,
            chosen: { StartAsk.chosen($0, row: row, raised: asRaised, session: session) },
            detail: { StartAsk.sessions($0, session: session) ? StartAskWords.thisSessionsModel : $0.rowDetail },
            isStartAsk: true,
            id: { "\(id).row.\(index).model.\($0.agent.rawValue).\($0.model ?? "default")" }
        ) { choice in
            ask.rows[index] = StartAsk.choose(choice, row: ask.rows[index], raised: asRaised, session: session)
            rowMenu.close()
        }
        return PanelScroll {
            VStack(alignment: .leading, spacing: 0) {
                sections
                if let efforts = StartAsk.efforts(row, raised: asRaised, session: session) {
                    MenuDivider().padding(.vertical, Theme.size(5))
                    MenuHeader(text: "Effort")
                    SegmentedTrack(
                        options: efforts.efforts, chosen: efforts.inForce, fill: Theme.window.opacity(0.6),
                        firstPanelRow: sections.rows.count, id: { "\(id).row.\(index).effort.\($0.value)" },
                        choose: { effort in
                            ask.rows[index].effort = effort.value
                            rowMenu.close()
                        }
                    ) { effort, chosen in
                        Text(effort.label).font(Theme.ui(11.5)).fixedSize()
                            .foregroundStyle(chosen ? Theme.text : Theme.text2)
                            .padding(.horizontal, Theme.size(4))
                            .frame(minHeight: Theme.size(22))
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("Effort")
                    .padding(.horizontal, Theme.size(4))
                    .padding(.bottom, Theme.size(5))
                }
            }
        }
        .frame(maxHeight: room)
    }

    /// This session's modes, the row's checked; one that asks for confirmation red, as the reply bar draws it, and
    /// chosen at once: Start is its confirmation.
    private func modeMenu(_ index: Int, session: SessionSummary) -> some View {
        let shown = ask.rows[index].mode ?? session.permissionMode?.value
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(Array((session.menus?.modes ?? []).enumerated()), id: \.element.value) { offset, mode in
                let marked = mode.value == shown
                let rowID = "\(id).row.\(index).mode.\(mode.value)"
                let act = {
                    if !marked { ask.rows[index].mode = mode.value }
                    rowMenu.close()
                }
                Button(action: act) {
                    MenuRow(chosen: marked) {
                        Text(mode.label).font(Theme.ui(12.5)).foregroundStyle(mode.confirm ? Theme.red : Theme.text)
                            .fadingLine()
                    }
                }
                .buttonStyle(.panelRow)
                .panelRow(offset, id: rowID, choosable: !marked, choose: act)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier(rowID)
                .accessibilityAddTraits(marked ? .isSelected : [])
            }
        }
    }

    /// What became of an answer, and of the run's last stop or message: in the box, where the answers are read.
    @ViewBuilder private var outcomes: some View {
        if let banner { banner.accessibilityIdentifier("\(id).banner") }
        if let note = model.outcomeNote(for: key, lastSend: nil) {
            HStack(alignment: .firstTextBaseline, spacing: Theme.size(6)) {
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
            VStack(alignment: .leading, spacing: Theme.size(10)) {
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
                .frame(minHeight: Theme.size(22), alignment: .leading)
                .focused($wordsFocused)
                .sendsOnReturn { if !typed.isEmpty { send(.text(typed)) } }
                .onExitCommand { wordsFocused = false }
                .focusedValue(\.composerHoldsEscape, wordsFocused ? true : nil)
                .disabled(blocked != nil || !answerable)
                .accessibilityLabel(StartAskWords.sayInstead)
                .accessibilityIdentifier("\(id).words")
            }
        } leading: {
            if let reason = blocked ?? keyMissing, answerable {
                Text(reason).font(Theme.ui(11.5)).foregroundStyle(Theme.text3).yields(0)
                    .accessibilityIdentifier("\(id).blocked")
            }
        } trailing: {
            if answerable { answers }
            // Stop, last: it ends the turn without answering.
            StopTurnButton(model: model, key: key, besideAnswers: true)
        }
        .padding(.horizontal, Theme.size(28))
        // Where the reply box it stands in for stands.
        .padding(.top, Theme.size(18))
        .padding(.bottom, Theme.size(20))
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
            // ↩ is the words field's own: shown here while that field has the keyboard.
            ActionButton(
                title: StartAskWords.sendInstead, key: keyed && wordsFocused ? "↩" : nil, prominent: false,
                id: "\(id).sendInstead"
            ) {
                send(.text(typed))
            }
            .disabled(blocked != nil)
        }
        ActionButton(
            title: StartAskWords.start(ask.rows.count), key: keyed && typed.isEmpty ? "⌘↩" : nil, prominent: true,
            id: "\(id).start"
        ) {
            send(.start(ask.rows))
        }
        .disabled(blocked != nil || keyMissing != nil)
        .answerKey(.return, .command, when: keyed && typed.isEmpty)
    }

    private func send(_ decision: AnswerDecision) {
        guard answerable, !inFlight else { return }
        if case .start = decision, blocked != nil || keyMissing != nil { return }
        // An answer goes with the rows as they are: no row's menu stays open over it.
        rowMenu.close()
        sending = true
        Task {
            _ = await model.answer(item: approval, decision: decision)
            sending = false
        }
    }

    // MARK: Closed

    /// An ask that started nothing, in the conversation: its title, greyed, and why where its trail was.
    private func closed(_ line: String) -> some View {
        HStack(spacing: Theme.size(8)) {
            Text(StartAskWords.heading(raised.rows.count)).font(Theme.ui(12.5, .medium)).foregroundStyle(Theme.text2)
            Spacer(minLength: Theme.size(8))
            // Whole: with no call row beside it, a refusal's reason (git's, a hook's) is read here alone.
            Text(line).font(Theme.ui(11.5)).foregroundStyle(Theme.text3).multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("\(id).closed")
        }
        .padding(.horizontal, Theme.size(4))
    }
}
