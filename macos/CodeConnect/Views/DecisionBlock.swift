import CodeConnectKit
import SwiftUI

/// A decision where it happened: what the agent asks to do, word for word as it was hashed, the edit a Codex card
/// carries, and the answers this Mac may give, or why it can give none. Every rule is Kit's (`DecisionCard`,
/// `AppModel.answer`); this view draws them and measures that the command was on screen before an answer that says yes.
/// At the pane's foot what is asked is read in its own scroll, and its answers take the reply box's place: the reason a
/// Deny carries, then Deny and Allow, each with the key it answers to. In the conversation it is what was asked and
/// what became of it.
struct DecisionBlock: View {
    let approval: ApprovalItem
    let model: AppModel
    @State private var gate = DecisionCard.ReadGate()
    /// The control whose answer is on its way, so a second click waits for the first.
    @State private var sending: String?
    @State private var sentAt: Date?
    @FocusState private var reasonFocused: Bool
    @State private var ownAllChanges = false
    @State private var ownInput = false
    @State private var ownRecord = false
    /// In the column, what was opened is the row's, kept as the row is made again.
    @Environment(RowOpenings.self) private var openings: RowOpenings?
    /// How tall what is asked is, for its own scroll at the foot.
    @State private var askedHeight: CGFloat = 0
    /// How tall its answers are (the box, or the row held above the reply box): what is asked scrolls in what they
    /// leave of the foot, so the answers never leave the window.
    @State private var answersHeight: CGFloat = 0
    @Environment(\.pendingSlot) private var slot
    @Environment(Machines.self) private var machines
    /// The conversation's follow, for a card drawn in the column; nil at the pane's foot.
    @Environment(\.conversationTail) private var tail

    /// The card as the fleet holds it now; nil once nothing backs it.
    private var live: ApprovalItem? { model.shownApproval(sessionKey: approval.sessionKey, id: approval.id) }
    private var summary: SessionSummary? { model.shownSummary(for: approval.sessionKey) }
    private var attempt: AnswerAttempt? { model.lastAttempt(for: approval) }
    private var outcome: AnswerOutcome? { DecisionCard.effectiveOutcome(live: live?.outcome, snapshot: approval.outcome) }
    private var codexEnding: CodexResolution? { live?.codexResolution ?? approval.codexResolution }
    private var inFlight: Bool { sending != nil || model.isAnswering(approval) }
    private var showInput: Bool { openings?.input ?? ownInput }
    private var showAllChanges: Bool { openings?.allChanges ?? ownAllChanges }
    private var showRecord: Bool { openings?.record ?? ownRecord }
    /// In the conversation, a card settled happily is one line (Kit's `record`); every other card is drawn whole.
    private var record: DecisionCard.Record? {
        guard slot == nil else { return nil }
        return DecisionCard.record(
            card: approval.card, attempt: attempt, persisted: outcome, codex: codexEnding, isBacked: live != nil,
            now: model.now)
    }
    private var id: String { "decision.\(approval.card.requestID)" }
    #if DEBUG
        private var option: Int? { RenderWindow.approvalOption }
    #else
        private var option: Int? { nil }
    #endif

    private var surface: DecisionCard.AnswerSurface {
        DecisionCard.answerSurface(
            card: approval.card, agent: summary?.agent, hold: (live ?? approval).questionHold,
            hookOnlyApprovals: model.daemonProfile.answersApprovalsByHook,
            resolvesCodexCards: model.daemonProfile.resolvesCodexCards, showsReadMail: true)
    }

    private var actionable: Bool {
        DecisionCard.actionBarAvailable(outcome: outcome, codex: codexEnding, attempt: attempt, isBacked: live != nil)
    }

    /// Why no answer can go now, in Kit's order: refusals stop here.
    private var refusalBlocked: String? { model.answerBlockedReason(for: approval, inFlight: inFlight) }
    /// …and an answer that says yes also waits for the command to have been on screen. A message card's Allow works
    /// at once, as the conversation's own answers do: the card shows the whole message. A read card whose messages
    /// can't be shown can only be denied or stopped.
    private var assentBlocked: String? {
        refusalBlocked ?? DecisionCard.assentBlocked(card: approval.card, agent: summary?.agent)
            ?? (step == nil ? gate.blockedReason : nil)
    }
    /// The message step a card is, if it is one: a session sending or reading a message.
    private var step: MessageCard.Step? { MessageCard.step(card: approval.card, agent: summary?.agent) }

    /// This Mac can answer it now, so at the foot its answers take the reply box's place.
    private var answerable: Bool {
        if case .noneAnswerable = surface { return false }
        return actionable
    }

    /// The reply field holds the keyboard: the box stays the writer's, and the answers wait above it, keyless.
    private var held: Bool { slot?.held == true }
    /// The box holds this request…
    private var boxed: Bool { slot != nil && answerable && !held }
    /// …and its keys answer, while the keys are not elsewhere: a key meant for a sheet over the window, or for a comment
    /// being written on the run's changes, never answers here.
    private var keyed: Bool { boxed && slot?.keysElsewhere != true }
    private var agentName: String { summary?.agent.displayName ?? "The agent" }
    private var placeholder: String { CardWords.denyPrompt(agentName) }
    /// The reason a Deny carries, typed in the box: the run's (`RunDrafts`), so it outlives this view.
    private var reason: String {
        get { model.drafts(for: approval.sessionKey)?.reasons[approval.id] ?? "" }
        nonmutating set { model.drafts(for: approval.sessionKey)?.reasons[approval.id] = newValue }
    }
    private var reasonTyped: Bool { !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        Group {
            if let slot, answerable, option == 1 {
                borderedCard(slot)
            } else if let slot, answerable, option == 2, step == nil, case .allowDeny = surface {
                slimBar(slot)
            } else if let slot {
                VStack(spacing: 0) {
                    ScrollView {
                        asked
                            .padding(.horizontal, Theme.size(28))
                            .padding(.vertical, Theme.size(14))
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { askedHeight = $0 }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(height: min(askedHeight, max(0, slot.maxHeight - (answerable ? answersHeight : 0))))
                    .accessibilityIdentifier("session.pending")
                    if answerable {
                        Group {
                            if held {
                                // One block, so the foot measures all of the answers, the session grant's rule too.
                                VStack(alignment: .leading, spacing: Theme.size(10)) { controls }
                                    .padding(.horizontal, Theme.size(28)).padding(.bottom, Theme.size(14))
                            } else {
                                ReplyBoxFrame(model: model, key: approval.sessionKey) {
                                    if hasUpper {
                                        VStack(alignment: .leading, spacing: Theme.size(10)) {
                                            outcomeLine
                                            upper
                                        }
                                    }
                                } note: {
                                    note
                                } answers: {
                                    answers
                                }
                                .preference(key: HoldsReplyBox.self, value: true)
                            }
                        }
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { answersHeight = $0 }
                    }
                }
            } else {
                asked
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(id)
    }

    /// What became of the run's last stop or message, said in the box because the reply box that says it stands aside
    /// while the box is up: Kit's own line (`outcomeNote`, the one the reply box reads), in the reply box's note style;
    /// nothing at all when there is none. A stop refused, or never answered, leaves this request waiting, so the box is
    /// where its outcome must be read.
    @ViewBuilder private var outcomeLine: some View {
        if let note = model.outcomeNote(for: approval.sessionKey, lastSend: nil) {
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

    /// What the agent asks: who and which tool (waiting on you while it can be answered), the command as it was
    /// hashed, what it was given, a Codex edit, then what became of it, or why it can't be answered here.
    /// The command as it was hashed: what the block shows and what its Copy takes.
    private var command: String {
        approval.card.primaryText(verification: approval.card.verification, agent: summary?.agent)
    }

    /// A message this session asks to send, read from what the card's hash covers; nil for any other card.
    private var outgoing: MessageCard.Outgoing? { MessageCard.outgoing(card: approval.card, agent: summary?.agent) }

    /// The message to send in its box: to the session it names, where that session is, the text. One the app doesn't
    /// list is named by its computer, from the address.
    private func sendBox(_ outgoing: MessageCard.Outgoing) -> some View {
        let to = machines.fleet.first { $0.summary.sessionUID == outgoing.toUID }
        return MessageBox(
            header: MessageWords.to(to?.title) + (to == nil ? " · \(computer(outgoing.computer))" : ""), opens: to?.id,
            place: to.map { PlaceLine($0, machines: machines) }, text: outgoing.text, id: "\(id).message", outgoing: true)
    }

    /// The messages a read would hand over, each in its box, oldest first; "No new messages" when none waits.
    @ViewBuilder private func readBoxes(_ mail: [MailFact]) -> some View {
        if mail.isEmpty {
            Text(MessageWords.noNewMessages).font(Theme.ui(12.5)).foregroundStyle(Theme.text2)
                .accessibilityIdentifier("\(id).noMessages")
        } else {
            VStack(spacing: Theme.size(8)) {
                ForEach(Array(mail.enumerated()), id: \.offset) { index, fact in
                    let from = machines.fleet.first { $0.summary.sessionUID == fact.fromUID }
                    // A sender the app doesn't list: its project and computer, from the mail.
                    MessageBox(
                        header: MessageWords.from(from?.title), opens: from?.id,
                        place: from.map { PlaceLine($0, machines: machines) }
                            ?? PlaceLine(
                                project: fact.fromProject.displaySafe, branch: nil,
                                computer: computer(fact.fromComputer), os: nil),
                        text: fact.text, id: "\(id).mail.\(index)")
                }
            }
        }
    }

    /// A computer as an address names it, ccd's "this.computer" being this card's own computer.
    private func computer(_ address: String) -> String { addressComputer(address, here: model.machineName) }

    private var asked: some View {
        VStack(alignment: .leading, spacing: Theme.size(10)) {
            if let record {
                recordLine(record)
            } else {
                HStack(alignment: .center, spacing: Theme.size(8)) {
                    if actionable {
                        if option == 1 {
                            Image(systemName: "shield.lefthalf.filled").font(.system(size: Theme.size(13)))
                                .foregroundStyle(Theme.amber).accessibilityHidden(true)
                        } else {
                            StateIcon(status: .blocked)
                        }
                    }
                    Text(CardWords.asks(agentName, card: approval.card, kind: summary?.agent))
                        .font(Theme.ui(12.5, .medium))
                        .foregroundStyle(actionable ? Theme.text : Theme.text2)
                        .fadingLine()
                    Spacer(minLength: Theme.size(8))
                    if let cwd = CodexCard.cwd(in: approval.card.toolInput) ?? (slot == nil && step == nil ? nil : summary?.shownCwd) {
                        Text(FleetGroup.worktreePath(cwd) ?? FleetGroup.shellPath(cwd)).font(Theme.mono(11)).foregroundStyle(Theme.text3)
                            .fadingLine(start: true).help(cwd)
                    }
                    MoreWaiting(count: slot?.more ?? 0)
                }
            }
            // Opened, the record shows what the card's heading row did: a request's own working folder.
            if record != nil, showRecord, let cwd = CodexCard.cwd(in: approval.card.toolInput) {
                Text(FleetGroup.shellPath(cwd)).font(Theme.mono(11)).foregroundStyle(Theme.text3)
                    .fadingLine(start: true)
            }
            if record == nil || showRecord { what }
            if record == nil {
                if let banner { banner.accessibilityIdentifier("\(id).banner") }
                // The banner says how a Codex question ended; this says what was chosen, as far as the record proves it.
                chosen
                if case .noneAnswerable = surface, actionable || (banner == nil && codexEnding == nil) { readOnly }
                if let sentAt, inFlight, model.now.timeIntervalSince(sentAt) >= 3 {
                    Text(
                        DecisionCard.stillWaiting(
                            after: model.now.timeIntervalSince(sentAt), computer: model.machineName)
                    )
                    .font(Theme.ui(11.5)).foregroundStyle(Theme.amber)
                }
            } else if showRecord {
                chosen
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// An answered card's line: what was decided and where, the call's name (the Run row above already shows its
    /// command), how long ago, and `›` to open what was asked.
    private func recordLine(_ record: DecisionCard.Record) -> some View {
        Button(action: toggleRecord) {
            recordContent(record)
                .contentShape(Rectangle())
        }
        .buttonStyle(.hover(bare: true, flush: [.leading, .trailing], id: "\(id).record"))
        .accessibilityIdentifier("\(id).record")
    }

    @ViewBuilder private func recordContent(_ record: DecisionCard.Record) -> some View {
        let tool = approval.card.shownName(agent: summary?.agent).firstLine
        let chevron = Image(systemName: showRecord ? "chevron.down" : "chevron.right")
            .font(.system(size: Theme.size(9), weight: .semibold))
            .foregroundStyle(Theme.text3).accessibilityHidden(true)
        switch option {
        case 1:
            HStack(alignment: .center, spacing: Theme.size(6)) {
                Image(systemName: record.icon).font(.system(size: Theme.size(12))).foregroundStyle(Theme.text3)
                    .accessibilityHidden(true)
                Text(Self.youWords(record)).font(Theme.ui(12)).foregroundStyle(Theme.text2).layoutPriority(1)
                Text(tool).font(Theme.mono(11)).foregroundStyle(Theme.text2)
                    .padding(.horizontal, Theme.size(5)).padding(.vertical, Theme.size(1))
                    .background(Theme.code, in: RoundedRectangle(cornerRadius: Theme.size(4)))
                    .fadingLine()
                Spacer(minLength: Theme.size(8))
                if let age = record.age { Text(age).font(Theme.ui(11.5)).foregroundStyle(Theme.text3).fixedSize() }
                chevron
            }
        case 2:
            HStack(alignment: .center, spacing: Theme.size(5)) {
                Image(systemName: record.icon).font(.system(size: Theme.size(10))).foregroundStyle(Theme.text3)
                    .accessibilityHidden(true)
                Text(tool).font(Theme.mono(11)).foregroundStyle(Theme.text2).fadingLine()
                Text(record.text.prefix { !$0.isWhitespace }).font(Theme.ui(11)).foregroundStyle(Theme.text3).fixedSize()
                if let age = record.age {
                    Text("·").font(Theme.ui(11)).foregroundStyle(Theme.text3)
                    Text(age).font(Theme.ui(11)).foregroundStyle(Theme.text3).fixedSize()
                }
                Spacer(minLength: 0)
                chevron
            }
        case 3:
            HStack(alignment: .firstTextBaseline, spacing: Theme.size(9)) {
                Image(systemName: record.icon).font(.system(size: Theme.size(11))).foregroundStyle(Theme.text3)
                    .accessibilityHidden(true)
                Text(record.text).font(Theme.ui(12)).foregroundStyle(Theme.text2).layoutPriority(1)
                Text(tool).font(Theme.mono(11.5)).foregroundStyle(Theme.text).fadingLine()
                Spacer(minLength: Theme.size(8))
                if let age = record.age { Text(age).font(Theme.ui(12)).foregroundStyle(Theme.text3).fixedSize() }
                chevron
            }
        default:
            HStack(alignment: .firstTextBaseline, spacing: Theme.size(6)) {
                Image(systemName: record.icon).font(.system(size: Theme.size(11))).foregroundStyle(Theme.text3)
                    .accessibilityHidden(true)
                Text(record.text).font(Theme.ui(12)).foregroundStyle(Theme.text2).layoutPriority(1)
                Text("·").font(Theme.ui(12)).foregroundStyle(Theme.text3)
                Text(tool).font(Theme.ui(12)).foregroundStyle(Theme.text2).fadingLine()
                if let age = record.age {
                    Text("·").font(Theme.ui(12)).foregroundStyle(Theme.text3)
                    Text(age).font(Theme.ui(12)).foregroundStyle(Theme.text3).fixedSize()
                }
                Spacer(minLength: 0)
                chevron
            }
        }
    }

    /// Option 1's words for an answered line: the decision as the person's own, or the record's where it was nobody's.
    private static func youWords(_ record: DecisionCard.Record) -> String {
        switch record.icon {
        case "checkmark.shield": "You allowed"
        case "xmark.shield": "You denied"
        default: record.text
        }
    }

    private func toggleRecord() {
        if !showRecord { tail?.leave() }
        if let openings { openings.record.toggle() } else { ownRecord.toggle() }
    }

    /// The command as a block's text: option 1 holds it to three lines, faded, until Details is open.
    @ViewBuilder private var commandText: some View {
        if option == 1, inputShown != nil, !showInput {
            Text(command).font(Theme.code(12)).foregroundStyle(Theme.text).textSelection(.enabled).fadingLines(3)
        } else {
            Text(command).font(Theme.code(12)).foregroundStyle(Theme.text).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Option 1: what is asked and its answers in one bordered card that takes the reply box's place. Allow is the
    /// filled button and comes first, then Allow for this session, then Deny.
    private func borderedCard(_ slot: PendingSlot) -> some View {
        VStack(spacing: 0) {
            ScrollView {
                asked
                    .padding(.horizontal, Theme.size(14))
                    .padding(.top, Theme.size(12))
                    .padding(.bottom, Theme.size(10))
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { askedHeight = $0 }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: min(askedHeight, max(0, slot.maxHeight - answersHeight - Theme.size(34))))
            .accessibilityIdentifier("session.pending")
            VStack(alignment: .leading, spacing: Theme.size(10)) {
                upper
                if case .allowDeny(let allowForSession) = surface {
                    HStack(spacing: Theme.size(8)) {
                        ActionButton(title: CardWords.allow, key: keyed && !reasonTyped ? "⌘↩" : nil, prominent: true, id: "\(id).allow") {
                            send(.allow, from: "allow")
                        }
                        .disabled(assentBlocked != nil)
                        .answerKey(.return, .command, when: keyed && !reasonTyped)
                        if allowForSession {
                            ActionButton(title: CardWords.allowForSession, key: nil, prominent: false, usesTitleStyle: false, id: "\(id).allowSession") {
                                send(.optionId("acceptForSession"), from: "allowSession")
                            }
                            .disabled(assentBlocked != nil)
                        }
                        ActionButton(title: reasonTyped ? CardWords.denyAndSend : CardWords.deny, key: keyed ? (reasonTyped ? "↩" : "⌘D") : nil, prominent: false, id: "\(id).deny") {
                            send(reasonTyped ? .text(trimmedReason) : .deny, from: reasonTyped ? "reason" : "deny")
                        }
                        .disabled(refusalBlocked != nil)
                        .answerKey(reasonTyped ? .return : "d", reasonTyped ? [] : .command, when: keyed)
                        note
                        Spacer(minLength: Theme.size(8))
                        StopTurnButton(model: model, key: approval.sessionKey, besideAnswers: true)
                    }
                }
            }
            .padding(.horizontal, Theme.size(14))
            .padding(.bottom, Theme.size(12))
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { answersHeight = $0 }
        }
        .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.size(10)))
        .overlay(RoundedRectangle(cornerRadius: Theme.size(10)).strokeBorder(Theme.amber.opacity(0.5)))
        .padding(.horizontal, Theme.size(28))
        .padding(.top, Theme.size(12))
        .padding(.bottom, Theme.size(20))
        .preference(key: HoldsReplyBox.self, value: !held)
    }

    /// Option 2: one line above the reply box, which stays where it is: the call, its command on a line, and Deny and
    /// Allow. A chevron opens the command and the rest of what is asked below it; a command that is one short line is
    /// read already.
    private func slimBar(_ slot: PendingSlot) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: Theme.size(8)) {
                Image(systemName: "shield.lefthalf.filled").font(.system(size: Theme.size(12)))
                    .foregroundStyle(Theme.amber).accessibilityHidden(true)
                Text(approval.card.shownName(agent: summary?.agent).firstLine).font(Theme.ui(12.5, .medium))
                    .foregroundStyle(Theme.text).fixedSize()
                Text(command.oneLine).font(Theme.mono(11.5)).foregroundStyle(Theme.text2).fadingLine()
                Spacer(minLength: Theme.size(8))
                MoreWaiting(count: slot.more)
                Button { toggleInput() } label: {
                    Image(systemName: showInput ? "chevron.down" : "chevron.right")
                        .font(.system(size: Theme.size(9), weight: .semibold)).foregroundStyle(Theme.text3)
                        .frame(width: Theme.size(22), height: Theme.size(22))
                }
                .buttonStyle(.hover(bare: true, id: "\(id).details"))
                .accessibilityLabel("Details")
                .accessibilityIdentifier("\(id).details")
                if case .allowDeny = surface {
                    ActionButton(title: CardWords.deny, key: nil, prominent: false, small: true, id: "\(id).deny") {
                        send(.deny, from: "deny")
                    }
                    .disabled(refusalBlocked != nil)
                    ActionButton(title: CardWords.allow, key: nil, prominent: true, small: true, id: "\(id).allow") {
                        send(.allow, from: "allow")
                    }
                    .disabled(assentBlocked != nil)
                }
            }
            .padding(.horizontal, Theme.size(12))
            .frame(height: Theme.size(40))
            if showInput {
                ScrollView {
                    VStack(alignment: .leading, spacing: Theme.size(8)) { what }
                        .padding(.horizontal, Theme.size(12)).padding(.bottom, Theme.size(10))
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxHeight: min(Theme.size(220), slot.maxHeight))
                .accessibilityIdentifier("session.pending")
            }
        }
        .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.size(10)))
        .overlay(RoundedRectangle(cornerRadius: Theme.size(10)).strokeBorder(Theme.amber.opacity(0.5)))
        .padding(.horizontal, Theme.size(28))
        .padding(.top, Theme.size(10))
        .padding(.bottom, Theme.size(2))
        .onAppear { if !command.contains("\n"), command.count <= 80 { gate.hasSeenCommand = true } }
    }

    /// What was asked: the command or message, the full input, the reason, and a Codex edit.
    @ViewBuilder private var what: some View {
        if let outgoing {
            // A message to send: in its box, whole, as it will reach the other session.
            sendBox(outgoing)
        } else if step == .read, let mail = approval.card.mail {
            readBoxes(mail)
        } else {
            VStack(spacing: 0) {
                commandText
                    .padding(.leading, Theme.size(10))
                    .padding(.trailing, CopyButton.slot)
                    .padding(.vertical, Theme.size(8))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.code, in: RoundedRectangle(cornerRadius: Theme.size(6)))
                // The command block's bottom edge: on screen once, and the command has been.
                Color.clear.frame(height: 1)
                    .onScrollVisibilityChange(threshold: 1) { if $0 { gate.hasSeenCommand = true } }
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("\(id).command")
            // Outside the command's one spoken element, so Copy is a control of its own.
            .overlay(alignment: .trailing) {
                CopyButton(text: command, id: "\(id).command.copy").padding(.bottom, Theme.size(1))
            }
        }
        if inputShown != nil { fullInput }
        if step == nil, let why = CodexCard.reason(in: approval.card.toolInput) {
            Text(why).font(Theme.ui(12)).foregroundStyle(Theme.text2).fixedSize(horizontal: false, vertical: true)
        }
        changes
    }

    /// What a Codex question ended with, as far as the record proves it.
    @ViewBuilder private var chosen: some View {
        if codexEnding == .cleared(cause: .turnAborted) {
            Text("Closed without an answer").font(Theme.ui(12)).foregroundStyle(Theme.text2)
        } else if let codexEnding {
            VStack(alignment: .leading, spacing: Theme.size(3)) {
                Text("What was chosen").font(Theme.ui(12, .semibold)).foregroundStyle(Theme.text)
                Text(CodexProse.whatWasChosen(codexEnding, card: approval.card)).font(Theme.ui(12))
                    .foregroundStyle(Theme.text2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("\(id).chosen")
        }
    }

    // MARK: What the card says

    /// The card's one banner: a text that does not match its hash, then how a Codex question ended, then what became
    /// of an answer (this Mac's, or one recorded).
    private var banner: BannerLine? {
        if !approval.card.verification.hashMatchesDisplayText {
            return BannerLine(title: CardWords.cantBeVerified, message: DecisionCard.hashMismatchSentence, tone: .danger)
        }
        if codexEnding == .cleared(cause: .turnAborted) { return nil }
        if let codexEnding {
            let ending = CodexProse.resolution(codexEnding)
            return BannerLine(title: ending.title, message: ending.message, tone: ending.tone)
        }
        switch DecisionCard.resolvedBanner(attempt: attempt, persisted: outcome, isBacked: live != nil) {
        case .attempt(let attempt):
            return BannerLine(DecisionCard.resultBanner(for: attempt, agent: summary?.agent ?? .claude))
        case .persisted(let outcome): return BannerLine(DecisionCard.alreadyResolvedBanner(for: outcome, now: model.now))
        case .unavailable: return BannerLine(DecisionCard.unavailableBanner())
        case .none: break
        }
        return nil
    }

    /// Opening the input or the rest of the files is choosing to read: in the column, the follow hears first, before
    /// the card grows.
    private func toggleInput() {
        if !showInput { tail?.leave() }
        if let openings { openings.input.toggle() } else { ownInput.toggle() }
    }

    private func openAllChanges() {
        tail?.leave()
        if let openings { openings.allChanges = true } else { ownAllChanges = true }
    }

    /// What the call is given, for the reader to check before Allow: Claude's and ACP providers' tool input, a Codex
    /// MCP-tool call's arguments; nil for any other card.
    private var inputShown: String? {
        summary?.agent.runsInAgentHost == true
            ? approval.card.shownToolInput : CodexCard.callArguments(approval.card)?.displaySafe
    }

    /// What the call is given (`inputShown`), as the iPhone offers it under "Full tool input", and the ids the answer
    /// is checked against. Display-safe: JSON leaves direction marks as they are.
    @ViewBuilder private var fullInput: some View {
        Button { toggleInput() } label: {
            HStack(spacing: Theme.size(6)) {
                Image(systemName: showInput ? "chevron.down" : "chevron.right").font(.system(size: Theme.size(9), weight: .semibold))
                    .accessibilityHidden(true)
                Text(option == 1 ? "Details" : "Full tool input").font(Theme.ui(12))
                    .lineHeight(.exact(points: Theme.size(14.5)))
            }
            .foregroundStyle(Theme.text2)
        }
        .buttonStyle(.hover(bare: true, id: "\(id).input"))
        .accessibilityIdentifier("\(id).input")
        .accessibilityValue(showInput ? "open" : "closed")
        #if DEBUG
            .onAppear { if RenderWindow.opensToolInput, !showInput { toggleInput() } }
        #endif
        if showInput {
            VStack(alignment: .leading, spacing: Theme.size(6)) {
                Text(inputShown ?? "")
                    .font(Theme.code(11.5))
                    .foregroundStyle(Theme.text)
                    .fixedSize(horizontal: false, vertical: true)
                // The ids the answer is checked against, and what the computer said of the call, as the iPhone lists
                // them: one line each, a long value faded at its start; selecting copies it whole.
                Grid(alignment: .leading, horizontalSpacing: Theme.size(10), verticalSpacing: Theme.size(2)) {
                    evidence("request_id", approval.card.requestID)
                    evidence("payload_hash", approval.card.payloadHash)
                    if let mode = approval.card.permissionMode { evidence("permission_mode", mode) }
                    if let declared = approval.card.risk { evidence("risk.class", declared.cls) }
                }
                .font(Theme.mono(10.5))
                .foregroundStyle(Theme.text3)
            }
            .textSelection(.enabled)
            .padding(.leading, Theme.size(10))
            .padding(.trailing, CopyButton.slot)
            .padding(.vertical, Theme.size(10))
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.code, in: RoundedRectangle(cornerRadius: Theme.size(6)))
            .accessibilityIdentifier("\(id).input.text")
            .overlay(alignment: .trailing) {
                CopyButton(text: inputShown ?? "", id: "\(id).input.copy")
            }
        }
    }

    private func evidence(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label)
            Text(value).fadingLine(start: true)
        }
    }

    /// Why this Mac offers nothing to answer with, in Kit's words.
    private var readOnly: some View {
        let words: String
        switch summary?.agent {
        case nil:
            words = DecisionCard.notOnTheFleetReason
        case .codex:
            words = DecisionCard.codexUnanswerableReason(
                isKnown: model.daemonProfile.isConnected,
                isVerified: approval.card.verification.renderMatchesDisplayText,
                linkReason: model.actionsBlockedReason, computer: model.machineName)
        case .unsupported(let raw):
            words = DecisionCard.unsupportedAgentReason(raw, computer: model.machineName)
        // An ACP card is a hosted card, as a Claude one is.
        case .claude, .acp:
            words = DecisionCard.claudeUnanswerableReason(
                isQuestion: QuestionCard.isQuestionToolName(approval.card.toolName),
                hookOnlyApprovals: model.daemonProfile.capabilities?.hookOnlyApprovals,
                linkReason: model.actionsBlockedReason, computer: model.machineName)
        }
        return Text(words).font(Theme.ui(12)).foregroundStyle(Theme.text2).fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("\(id).readOnly")
    }

    // MARK: A Codex card's edit

    /// The files a Codex edit would change, each as a diff, the first few open and the rest a click away; Kit
    /// bounds how many rows the card draws.
    @ViewBuilder private var changes: some View {
        let all = CodexCard.changes(in: approval.card.toolInput)
        if !all.isEmpty {
            let shown = showAllChanges ? all : Array(all.prefix(Self.foldedChanges))
            let plan = CodexCard.diffPlan(for: shown)
            VStack(alignment: .leading, spacing: Theme.size(8)) {
                ForEach(Array(shown.enumerated()), id: \.element.id) { index, change in
                    if index < plan.allowances.count, plan.allowances[index] > 0,
                        let file = CodexCard.parsedDiff(for: change)
                    {
                        FileDiffView(
                            file: file, path: change.path, status: Self.status(of: change.kind),
                            lineLimit: plan.allowances[index])
                    } else {
                        Text(change.path).font(Theme.mono(11.5)).foregroundStyle(Theme.text2)
                    }
                }
                if plan.heldBack > 0 {
                    Text(CardWords.linesNotDrawn(plan.heldBack)).font(Theme.ui(11.5)).foregroundStyle(Theme.text3)
                }
                if all.count > shown.count {
                    Button(CardWords.showMoreFiles(all.count - shown.count)) { openAllChanges() }
                        .buttonStyle(.hover(bare: true, id: "\(id).moreChanges"))
                        .font(Theme.ui(12)).foregroundStyle(Theme.text2)
                        .accessibilityIdentifier("\(id).moreChanges")
                }
                if let omitted = CodexCard.changesOmitted(in: approval.card.toolInput) {
                    Text("\(CardWords.filesNotShown(omitted.count)) \(CardWords.approvesThoseToo)")
                        .font(Theme.ui(11.5)).foregroundStyle(Theme.text3)
                }
            }
        }
    }

    /// A Codex change's kind as a file status: the wire's word, not the header the parser was handed.
    private static func status(of kind: String) -> UnifiedDiff.FileDiff.Status? {
        switch kind {
        case "add": .added
        case "delete": .deleted
        case "rename": .renamed
        case "update": .modified
        default: nil
        }
    }

    /// How many files a Codex card opens before "Show more", as the iPhone folds them.
    private static let foldedChanges = 4

    // MARK: Answering

    /// The answers. In the box (`boxed`): for Allow/Deny the reason a Deny carries in the box's field, then Deny and
    /// Allow on its bar, whose keys (`keyed`) follow the field (empty: ⌘↩ allows, ⌘D denies; a reason typed: Return
    /// denies with it, and Allow keeps no key); where the card offers it, "Allow for this session" between them, waiting
    /// as Allow waits and with no key, and above them the rule it grants; for Codex its options, ⌘1 onwards. Held above
    /// the reply box: the same answers, with no field and no keys.
    @ViewBuilder private var controls: some View {
        upper
        if case .allowDeny = surface {
            HStack(spacing: Theme.size(8)) {
                note
                Spacer(minLength: Theme.size(8))
                answers
            }
        }
    }

    /// What stands above the answers: the reason a Deny carries (in the box, where the run's agent receives one), what
    /// a session grant covers, a Codex card's options.
    @ViewBuilder private var upper: some View {
        switch surface {
        case .allowDeny(let allowForSession):
            if takesReason { reasonField }
            // What the session grant covers, as Claude writes the rule, read before the buttons as the iPhone has it:
            // the rule can be broader than the one command asked.
            if allowForSession, let rule = DecisionCard.sessionRuleCaption(card: approval.card) {
                Text("\(DecisionCard.sessionGrantLead) \(Text(rule).font(Theme.mono(11.5)))")
                    .font(Theme.ui(11.5))
                    .foregroundStyle(Theme.text3)
                    .fadingLines(DecisionCard.sessionCaptionLineLimit)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityLabel("\(DecisionCard.sessionGrantLead) \(rule)")
                    .accessibilityIdentifier("\(id).sessionRule")
            }
        case .codexOptions(let options):
            VStack(alignment: .leading, spacing: Theme.size(4)) {
                Text(CardWords.chooseOne).font(Theme.ui(11.5, .medium)).foregroundStyle(Theme.text2)
                ForEach(Array(options.enumerated()), id: \.element.id) { index, option in
                    let refusal = DecisionCard.isRefusal(.optionId(option.id))
                    let blocked = refusal ? refusalBlocked : assentBlocked
                    let number = keyed && index < 9 ? Character(String(index + 1)) : nil
                    Button { send(.optionId(option.id), from: option.id) } label: {
                        HStack(spacing: Theme.size(8)) {
                            // Numbered as the iPhone numbers them, never marked: a check on a row means the chosen one.
                            Text(verbatim: "\(index + 1)").font(Theme.mono(12)).foregroundStyle(Theme.text)
                                .frame(width: Theme.size(18), alignment: .leading).accessibilityHidden(true)
                            Text(option.label).font(Theme.ui(12.5)).foregroundStyle(Theme.text)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                            if let number { KeyCap("⌘\(number)") }
                        }
                        .padding(.horizontal, Theme.size(8))
                        .padding(.vertical, Theme.size(6))
                    }
                    .buttonStyle(.hover(id: "\(id).option.\(option.id)"))
                    .disabled(blocked != nil)
                    .answerKey(KeyEquivalent(number ?? "0"), .command, when: number != nil)
                    .accessibilityIdentifier("\(id).option.\(option.id)")
                }
                blockedLine(assentBlocked)
            }
        case .noneAnswerable:
            EmptyView()
        }
    }

    /// In the box, the field holds anything to write or read before answering; with nothing, the bar stands alone.
    private var hasUpper: Bool {
        if model.outcomeNote(for: approval.sessionKey, lastSend: nil) != nil { return true }
        switch surface {
        case .allowDeny(let allowForSession):
            return takesReason || allowForSession && DecisionCard.sessionRuleCaption(card: approval.card) != nil
        case .codexOptions: return true
        case .noneAnswerable: return false
        }
    }

    /// The reason field only in the box, where the run's agent receives a Deny's reason (`AgentKind.takesDenyReason`).
    private var takesReason: Bool { boxed && summary?.agent.takesDenyReason == true }

    private var reasonField: some View {
        TextField(
            "", text: Binding { reason } set: { reason = $0 },
            prompt: Text(placeholder).foregroundStyle(Theme.text3), axis: .vertical
        )
            .textFieldStyle(.plain)
            .font(Theme.ui(15))
            .lineSpacing(InputBoxLayout.lineSpacing)
            .foregroundStyle(Theme.text)
            .lineLimit(1...4)
            .frame(minHeight: Theme.size(22), alignment: .leading)
            .focused($reasonFocused)
            // Return sends a Deny only with a reason in it; on an empty field it does nothing.
            .sendsOnReturn { if reasonTyped { send(.text(trimmedReason), from: "reason") } }
            // Esc leaves the field before it closes the run, as in the reply box.
            .onExitCommand { reasonFocused = false }
            .focusedValue(\.composerHoldsEscape, reasonFocused ? true : nil)
            .disabled(refusalBlocked != nil)
            .accessibilityLabel(placeholder)
            .accessibilityIdentifier("\(id).reason.text")
    }

    /// Why Allow can't be pressed yet, beside the answers.
    @ViewBuilder private var note: some View {
        if case .allowDeny = surface { blockedLine(assentBlocked) }
    }

    /// Deny, Allow for this session where offered, Allow.
    @ViewBuilder private var answers: some View {
        if case .allowDeny(let allowForSession) = surface {
            ActionButton(title: reasonTyped ? CardWords.denyAndSend : CardWords.deny, key: keyed ? (reasonTyped ? "↩" : "⌘D") : nil, prominent: false, id: "\(id).deny") {
                send(reasonTyped ? .text(trimmedReason) : .deny, from: reasonTyped ? "reason" : "deny")
            }
            .disabled(refusalBlocked != nil)
            .answerKey(reasonTyped ? .return : "d", reasonTyped ? [] : .command, when: keyed)
            if allowForSession {
                // A grant that outlives this card says yes as Allow does, so it waits as Allow waits; no key.
                ActionButton(title: CardWords.allowForSession, key: nil, prominent: false, usesTitleStyle: false, id: "\(id).allowSession") {
                    send(.optionId("acceptForSession"), from: "allowSession")
                }
                .disabled(assentBlocked != nil)
            }
            ActionButton(title: CardWords.allow, key: keyed && !reasonTyped ? "⌘↩" : nil, prominent: true, id: "\(id).allow") {
                send(.allow, from: "allow")
            }
            .disabled(assentBlocked != nil)
            .answerKey(.return, .command, when: keyed && !reasonTyped)
        }
    }

    private var trimmedReason: String { reason.trimmingCharacters(in: .whitespacesAndNewlines) }

    @ViewBuilder private func blockedLine(_ reason: String?) -> some View {
        if let reason {
            Text(reason).font(Theme.ui(11.5)).foregroundStyle(Theme.text3).accessibilityIdentifier("\(id).blocked")
        }
    }

    /// Sends one answer as Kit's rules have it: never on a card that cannot be answered or while one is on its way.
    private func send(_ decision: AnswerDecision, from control: String) {
        guard actionable, !inFlight else { return }
        sending = control
        sentAt = Date()
        Task {
            _ = await model.answer(item: approval, decision: decision)
            sending = nil
        }
    }
}

/// A banner on the Mac, Kit's or the card's own: the tone's symbol and colour, the title, the sentence, and where
/// it came from.
struct BannerLine: View {
    let title: String
    let message: String
    var provenance: String?
    let tone: CodexProse.CodexTone

    init(title: String, message: String, provenance: String? = nil, tone: CodexProse.CodexTone) {
        self.title = title
        self.message = message
        self.provenance = provenance
        self.tone = tone
    }

    init(_ banner: DecisionCard.Banner) {
        self.init(title: banner.title, message: banner.message, provenance: banner.provenance, tone: banner.tone)
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.size(7)) {
            Image(systemName: tone.symbol).foregroundStyle(tone.color).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Theme.size(3)) {
                Text(title).font(Theme.ui(12, .semibold)).foregroundStyle(Theme.text)
                Text(message).font(Theme.ui(12)).foregroundStyle(Theme.text2)
                    .fixedSize(horizontal: false, vertical: true)
                if let provenance {
                    Text(provenance).font(Theme.ui(11.5)).foregroundStyle(Theme.text3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }
}
