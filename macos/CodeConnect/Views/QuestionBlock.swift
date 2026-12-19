import CodeConnectKit
import SwiftUI

/// The agent's question (Claude's or Codex's) where it was asked: each question with its choices, picked here and sent
/// as the agent reads them, or declined. Kit decides whether this Mac may answer (`QuestionCardStatus`), what the picks
/// mean (`QuestionDraft`). At the pane's foot the questions are read in their own scroll and Decline and Submit take the
/// reply box's place, with their keys (⌘D, ⌘↩); in the conversation it is what was asked and what became of it.
struct QuestionBlock: View {
    let approval: ApprovalItem
    let questions: QuestionCard
    let model: AppModel
    @State private var sending: String?
    /// How tall the questions are, for their own scroll at the foot.
    @State private var askedHeight: CGFloat = 0
    /// How tall Decline and Submit are with their box: the questions scroll in what they leave of the foot.
    @State private var answersHeight: CGFloat = 0
    @Environment(\.pendingSlot) private var slot

    /// The picks and words so far: the run's (`RunDrafts`), so they outlive this view.
    private var draft: QuestionDraft {
        get { model.drafts(for: approval.sessionKey)?.answers[approval.id] ?? QuestionDraft(card: questions) }
        nonmutating set { model.drafts(for: approval.sessionKey)?.answers[approval.id] = newValue }
    }

    private var live: ApprovalItem? { model.shownApproval(sessionKey: approval.sessionKey, id: approval.id) }
    private var attempt: AnswerAttempt? { model.lastAttempt(for: approval) }
    private var inFlight: Bool { sending != nil || model.isAnswering(approval) }
    private var blocked: String? { model.answerBlockedReason(for: approval, inFlight: inFlight) }
    private var id: String { "question.\(approval.card.requestID)" }
    /// The run's agent: a Codex question is answered under its own rule, and the card names who asks.
    private var agent: AgentKind? { model.shownSummary(for: approval.sessionKey)?.agent }

    private var status: QuestionCardStatus {
        QuestionCardStatus.resolve(
            outcome: DecisionCard.effectiveOutcome(live: live?.outcome, snapshot: approval.outcome),
            attempt: attempt, isBacked: live != nil, hold: (live ?? approval).questionHold,
            answersQuestions: model.daemonProfile.knownAnswersQuestions, linkReason: model.actionsBlockedReason,
            codex: (live ?? approval).codexResolution, resolvesCodexCards: model.daemonProfile.resolvesCodexCards,
            agent: agent)
    }

    /// Where its paused or waking sandbox stands ("E2B · Paused"), when that is why the card cannot be answered: said
    /// once, with the place's mark, as a card's read-only line says it (`DecisionBlock`), never "Not connected".
    private var pausedPlace: String? {
        guard model.sandboxPaused, case .unreachable(let place) = status else { return nil }
        return place
    }

    /// Picks may change only while the card can be answered and no answer is on its way.
    private var editable: Bool { status.isAnswerable && !inFlight }

    /// The reply field holds the keyboard: the box stays the writer's, and Decline and Submit wait above it, keyless.
    private var held: Bool { slot?.held == true }

    var body: some View {
        Group {
            if let slot {
                VStack(spacing: 0) {
                    ScrollView {
                        asked
                            .padding(.horizontal, Theme.size(28))
                            .padding(.top, Theme.size(14))
                            .padding(.bottom, Theme.size(7))
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { askedHeight = $0 }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(height: min(askedHeight, max(0, slot.maxHeight - (status.isAnswerable ? answersHeight : 0))))
                    .accessibilityIdentifier("session.pending")
                    if status.isAnswerable {
                        Group {
                            if held {
                                controls(keys: false).padding(.horizontal, Theme.size(28)).padding(.bottom, Theme.size(14))
                            } else {
                                // Its keys answer while they are not elsewhere (`PendingSlot.keysElsewhere`).
                                let keys = !slot.keysElsewhere
                                ReplyBoxFrame(model: model, key: approval.sessionKey) {
                                    if notesInBox { notesField }
                                } note: {
                                    note
                                } answers: {
                                    answers(keys: keys)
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

    /// What the agent asks: each question with its choices while it can be answered here; once it can't, what was
    /// asked and, when known, what was answered. Then what became of it.
    private var asked: some View {
        VStack(alignment: .leading, spacing: Theme.size(10)) {
            HStack(spacing: Theme.size(8)) {
                if status.isAnswerable { StateIcon(status: .blocked) }
                Text(QuestionCard.heading(agent: agent, count: questions.questions.count))
                    .font(Theme.ui(12.5, .medium))
                    .foregroundStyle(status.isAnswerable ? Theme.text : Theme.text2)
                Spacer(minLength: Theme.size(8))
                MoreWaiting(count: slot?.more ?? 0)
            }
            if status.isAnswerable {
                ForEach(Array(questions.questions.enumerated()), id: \.offset) { index, question in
                    questionView(question, at: index)
                }
            } else {
                ForEach(Array(questions.questions.enumerated()), id: \.offset) { _, question in
                    Text(question.text).font(Theme.ui(13)).foregroundStyle(Theme.text2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let summary = status.summary(of: questions) {
                    HStack(spacing: Theme.size(4)) {
                        if pausedPlace != nil { ComputerMark(os: "sandbox", size: 9).foregroundStyle(Theme.text2) }
                        Text(summary.displaySafe).font(Theme.ui(pausedPlace != nil ? 12 : 12.5))
                            .foregroundStyle(pausedPlace != nil ? Theme.text2 : Theme.text)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("\(id).summary")
                    }
                }
            }
            if pausedPlace == nil, let banner = status.banner(on: .current, agent: agent) {
                BannerLine(title: banner.title, message: banner.message, tone: banner.tone)
                    .accessibilityIdentifier("\(id).banner")
            } else if let attempt, !attempt.isTerminal {
                BannerLine(DecisionCard.resultBanner(for: attempt)).accessibilityIdentifier("\(id).banner")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func questionView(_ question: QuestionCard.Question, at index: Int) -> some View {
        let entry = draft.entries[index]
        return VStack(alignment: .leading, spacing: Theme.size(6)) {
            if let header = question.header {
                Text(header.uppercased()).font(Theme.ui(10.5, .semibold)).foregroundStyle(Theme.text3)
            }
            Text(question.text).font(Theme.ui(13)).foregroundStyle(Theme.text).fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: Theme.size(2)) {
                ForEach(Array(question.options.enumerated()), id: \.offset) { option, choice in
                    let order = entry.selected.firstIndex(of: option)
                    Button { draft.tap(option: option, of: index, in: questions) } label: {
                        ChoiceLabel(
                            chosen: order != nil, multi: question.multiSelect, label: choice.label,
                            detail: choice.description, order: question.multiSelect ? order.map { $0 + 1 } : nil)
                    }
                    .buttonStyle(.hover(choosable: question.multiSelect || order == nil, id: "\(id).q\(index).option.\(option)"))
                    .disabled(!editable)
                    .accessibilityIdentifier("\(id).q\(index).option.\(option)")
                    .accessibilityAddTraits(order != nil ? .isSelected : [])
                    if order != nil, let preview = choice.preview {
                        Text(preview).font(Theme.mono(11.5)).foregroundStyle(Theme.text2).textSelection(.enabled)
                            .padding(Theme.size(10))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Theme.code, in: RoundedRectangle(cornerRadius: Theme.size(6)))
                    }
                }
                if question.takesOther {
                    Button { draft.tapOther(of: index, in: questions) } label: {
                        ChoiceLabel(chosen: entry.otherChosen, multi: question.multiSelect, label: QuestionWords.other, detail: nil, order: nil)
                    }
                    .buttonStyle(.hover(choosable: question.multiSelect || !entry.otherChosen, id: "\(id).q\(index).other"))
                    .disabled(!editable)
                    .accessibilityIdentifier("\(id).q\(index).other")
                    .accessibilityAddTraits(entry.otherChosen ? .isSelected : [])
                    if entry.otherChosen {
                        field(
                            QuestionWords.typeYourAnswer,
                            text: Binding { draft.entries[index].otherText } set: { draft.entries[index].otherText = $0 },
                            id: "\(id).q\(index).other.text")
                    }
                }
            }
            if question.takesNotes, !notesInBox {
                field(
                    QuestionWords.notesPrompt(agent?.displayName ?? "the agent"),
                    text: Binding { draft.entries[index].notes } set: { draft.entries[index].notes = $0 },
                    id: "\(id).q\(index).notes")
            }
        }
    }

    private func field(_ prompt: String, text: Binding<String>, id: String) -> some View {
        TextField("", text: text, prompt: Text(prompt).foregroundStyle(Theme.text3))
            .textFieldStyle(.plain)
            .font(Theme.ui(12.5))
            .foregroundStyle(Theme.text)
            .padding(.horizontal, Theme.size(8))
            .frame(height: Theme.size(26))
            .background(Theme.code, in: RoundedRectangle(cornerRadius: Theme.size(6)))
            .overlay(RoundedRectangle(cornerRadius: Theme.size(6)).strokeBorder(Theme.hairline))
            .disabled(!editable)
            .accessibilityLabel(prompt)
            .accessibilityIdentifier(id)
    }

    /// Decline and Submit, with how many questions are answered (or why the card can't be) beside them, above the reply
    /// box while its field holds the keyboard (no keys).
    private func controls(keys: Bool) -> some View {
        HStack(spacing: Theme.size(8)) {
            note
            Spacer(minLength: Theme.size(8))
            answers(keys: keys)
        }
    }

    /// How many questions are answered, or why the card can't be.
    private var note: some View {
        Text(blocked ?? QuestionWords.answered(draft.answered(in: questions), of: questions.questions.count))
            .font(Theme.ui(12)).foregroundStyle(Theme.text3).fadingLine().accessibilityIdentifier("\(id).blocked")
    }

    /// Decline and Submit; `keys`: in the box, where ⌘D declines and ⌘↩ submits.
    @ViewBuilder private func answers(keys: Bool) -> some View {
        let answers = draft.answers(in: questions)
        ActionButton(title: QuestionWords.decline, key: keys ? "⌘D" : nil, prominent: false, id: "\(id).decline") {
            send(.decline, from: "decline")
        }
        .disabled(blocked != nil)
        .answerKey("d", .command, when: keys)
        ActionButton(title: QuestionWords.submit, key: keys ? "⌘↩" : nil, prominent: true, id: "\(id).submit") {
            if let answers { send(.answers(answers), from: "submit") }
        }
        .disabled(blocked != nil || answers == nil)
        .answerKey(.return, .command, when: keys)
    }

    /// A one-question card in the reply box's place writes its note in the box's field; with more questions, each
    /// keeps its own under it.
    private var notesInBox: Bool {
        slot != nil && status.isAnswerable && !held && questions.questions.count == 1
            && questions.questions[0].takesNotes
    }

    /// The box's field, for a one-question card's note, in the reply field's type.
    private var notesField: some View {
        let prompt = "Add a note for \(agent?.displayName ?? "the agent") (optional)"
        return TextField(
            "", text: Binding { draft.entries[0].notes } set: { draft.entries[0].notes = $0 },
            prompt: Text(prompt).foregroundStyle(Theme.text3), axis: .vertical
        )
            .textFieldStyle(.plain)
            .font(Theme.ui(15))
            .lineSpacing(InputBoxLayout.lineSpacing)
            .frame(minHeight: Theme.size(22), alignment: .leading)
            .foregroundStyle(Theme.text)
            .lineLimit(1...5)
            .disabled(!editable)
            .accessibilityLabel(prompt)
            .accessibilityIdentifier("\(id).q0.notes")
    }

    /// One answer, as the decision card sends one: never while the card cannot be answered or one is on its way.
    private func send(_ decision: AnswerDecision, from control: String) {
        guard status.isAnswerable, !inFlight, blocked == nil else { return }
        sending = control
        Task {
            _ = await model.answer(item: approval, decision: decision)
            sending = nil
        }
    }
}

/// One choice: its mark (a ring or a box, filled when chosen), its label and description, and on a question that
/// takes several, the order it was picked in, which is the order it is sent.
private struct ChoiceLabel: View {
    let chosen: Bool
    let multi: Bool
    let label: String
    let detail: String?
    let order: Int?

    var body: some View {
        HStack(spacing: Theme.size(10)) {
            Group {
                if multi {
                    Image(systemName: chosen ? "checkmark.square.fill" : "square")
                        .font(.system(size: Theme.size(13)))
                } else {
                    Circle().strokeBorder(lineWidth: Theme.size(1.5))
                        .overlay { if chosen { Circle().frame(width: Theme.size(6), height: Theme.size(6)) } }
                }
            }
            .frame(width: Theme.size(13), height: Theme.size(13))
            .foregroundStyle(chosen ? Theme.text : Theme.text3)
            .accessibilityHidden(true)
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: Theme.size(10)) { words }
                    .fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: Theme.size(2)) { words }
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            if let order { Text(verbatim: "\(order)").font(Theme.mono(11)).foregroundStyle(Theme.text3) }
        }
        .padding(.horizontal, Theme.size(8))
        .padding(.vertical, Theme.size(7))
    }

    @ViewBuilder private var words: some View {
        Text(label).font(Theme.ui(12.5)).foregroundStyle(Theme.text)
        if let detail { Text(detail).font(Theme.ui(12)).foregroundStyle(Theme.text3) }
    }
}
