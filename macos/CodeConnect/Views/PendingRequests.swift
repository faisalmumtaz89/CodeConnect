import CodeConnectKit
import SwiftUI

/// What in this run waits on you, at the foot of the pane where you write to it: the oldest request still pending.
/// What it asks is read in its own scroll above (`session.pending`, the space its read gate measures), in what its
/// answers leave of `maxHeight`, so at every window size the answers stay inside the window; the answers take the reply
/// box's place, which stands aside mounted (`HoldsReplyBox`). The requests behind it wait their turn, counted on its
/// title line, and the next takes the box when it is answered. While the reply field holds the keyboard (`held`), the
/// box stays the writer's: the request waits above it with its answers, until the field lets go. Once answered or
/// resolved, a request is a row of the conversation again.
struct PendingRequests: View {
    let model: AppModel
    let key: String
    /// The most of the pane a request takes, its answers included.
    let maxHeight: CGFloat
    /// The reply field holds the keyboard.
    let held: Bool
    /// Its keys are elsewhere: a sheet or a confirmation covers the window, or a field of the run's changes has the
    /// keyboard.
    let keysElsewhere: Bool

    var body: some View {
        let pending = model.shown(for: key)?.pendingApprovals ?? []
        if let first = pending.first {
            // On the conversation's column, as the card under it. An ask to start sessions is read in the conversation,
            // and its box stands where the reply box does, with no rule over it.
            if !RequestBlock.asksToStart(first) {
                Rectangle().fill(Theme.hairline).frame(height: 1)
                    .padding(.horizontal, Theme.size(4)).onConversationColumn()
            }
            RequestBlock(approval: first, model: model)
                // A request of its own: the next one starts with its own read gate and an empty reason.
                .id(first.id)
                .onConversationColumn()
                .environment(
                    \.pendingSlot,
                    PendingSlot(maxHeight: maxHeight, held: held, keysElsewhere: keysElsewhere, more: pending.count - 1))
        }
    }
}

/// A request in the pane's foot rather than a row of the conversation: the most height it may take, answers included,
/// whether the reply field holds the keyboard, whether the keys are elsewhere (a sheet over the window, a field of the
/// run's changes: its answers then take no keys), and how many requests wait behind it.
struct PendingSlot: Equatable {
    let maxHeight: CGFloat
    let held: Bool
    let keysElsewhere: Bool
    let more: Int
}

extension EnvironmentValues {
    @Entry var pendingSlot: PendingSlot?
}

/// A request holds the reply box's place: the reply box stands aside, mounted, while one does.
struct HoldsReplyBox: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

/// The reply box itself (`InputBox`, lit as it is), holding a request's answers in its place: in its field, what the
/// card writes or reads before answering (nothing: the bar alone); on its bar, the card's note, then at the bar's
/// trailing end its answers and, last, the Stop the reply box has while the run's turn runs (`StopTurnButton`).
struct ReplyBoxFrame<Field: View, Note: View, Answers: View>: View {
    let model: AppModel
    let key: String
    @ViewBuilder let field: Field
    @ViewBuilder let note: Note
    @ViewBuilder let answers: Answers

    var body: some View {
        InputBox(barHeight: 46) {
            field
        } leading: {
            note.yields(0)
        } trailing: {
            answers
            // Stop, last: it ends the turn without answering.
            StopTurnButton(model: model, key: key)
        }
        // Where the reply box it stands in for stands: on the pane's content column, 20 pt above the pane's foot, and
        // 30 pt from the card's last line to its rim (what the card asks ends 14 pt above this).
        .padding(.horizontal, Theme.size(28))
        .padding(.top, InputBoxLayout.above - Theme.size(14))
        .padding(.bottom, Theme.size(20))
    }
}

/// How many requests wait behind the one in the box, in its words; nothing when none do.
struct MoreWaiting: View {
    let count: Int

    var body: some View {
        if count > 0 {
            Text("\(count) more waiting")
                .font(Theme.ui(11.5))
                .foregroundStyle(Theme.text3)
                .accessibilityIdentifier("session.pending.more")
        }
    }
}

extension View {
    /// The key an answer answers to, only while the box holds its request.
    @ViewBuilder func answerKey(_ key: KeyEquivalent, _ modifiers: EventModifiers, when on: Bool) -> some View {
        if on { keyboardShortcut(key, modifiers: modifiers) } else { self }
    }
}

/// A request as the agent asked it: an ask to start sessions as its sessions, a question (Claude's or Codex's) as its
/// questions, anything else as a decision.
struct RequestBlock: View {
    let approval: ApprovalItem
    let model: AppModel

    /// An ask to start sessions, as ccd raised it and its words were hashed: read in the conversation while it waits.
    static func asksToStart(_ approval: ApprovalItem) -> Bool {
        approval.card.verification.hashMatchesDisplayText && StartAsk(card: approval.card) != nil
    }

    var body: some View {
        if approval.card.verification.hashMatchesDisplayText, let ask = StartAsk(card: approval.card) {
            StartAskBlock(approval: approval, raised: ask, model: model)
        } else if let questions = DecisionCard.questionCard(
            card: approval.card, agent: model.shownSummary(for: approval.sessionKey)?.agent)
        {
            QuestionBlock(approval: approval, questions: questions, model: model)
        } else {
            DecisionBlock(approval: approval, model: model)
        }
    }
}

/// Stops the turn the run is running, a Codex run's over Codex's own link and a Claude run's through the host it was
/// started on: one white button with the stop square, where the send button would be. It shows whenever Kit says the
/// turn can be stopped, in the reply box in Send's place and at the trailing end of a card that has taken the box's
/// place, after the card's answers. Greyed while the stop is on its way, and for a moment after a turn changes, as Kit
/// rules; the note above the box says what became of it.
struct StopTurnButton: View {
    let model: AppModel
    let key: String
    /// Beside a Send that holds the box's one prominent face: a plain circle, its square in the text's colour.
    var quiet = false
    static var size: CGFloat { Theme.size(24) }

    var body: some View {
        if model.stopUnavailable(for: key) == nil {
            let stopping = model.codexStop(for: key) == .inFlight
            let greyed = model.codexControls(for: key).isStopGreyed(now: model.now)
            Button {
                // A double click's second press lands here when the first sent and the box emptied: it must not stop
                // the turn it just started.
                guard !NSApp.isSecondClick else { return }
                Task { await model.stopCodexTurn(sessionKey: key) }
            } label: {
                RoundedRectangle(cornerRadius: Theme.size(2))
                    .fill(quiet ? Theme.text : Theme.onProminent)
                    .frame(width: Theme.size(8), height: Theme.size(8))
                    .frame(width: Self.size, height: Self.size)
                    .background(Circle().fill(quiet ? Theme.buttonFill : Theme.prominentFill))
                    .overlay(Circle().strokeBorder(quiet ? Theme.buttonBorder : .clear, lineWidth: 1))
            }
            .buttonStyle(.hover(radius: Theme.size(12), over: !quiet, id: "session.stop"))
            .disabled(stopping || greyed)
            .help(stopping ? SessionWords.stopping : greyed ? SessionWords.tryAgainInAMoment : SessionWords.stopHelp)
            .accessibilityLabel("Stop")
            .accessibilityIdentifier("session.stop")
        }
    }
}
