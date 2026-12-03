import CodeConnectKit
import SwiftUI

/// **The messages a Stop kept from the agent**, as cards above what waits on you and the reply box
/// (`AppModel.stoppedCards`), in the order they were sent: each with Send, Edit and Delete as quiet icons always
/// shown (the reply box keeps the one prominent button), and Send all
/// once there are two. A card's words are never put in the reply box; Edit opens them in the card's own field. Sent
/// or deleted, a card is settled for every device and goes when the computer says so.
struct StoppedCardsStrip: View {
    let model: AppModel
    let key: String
    /// The cards shown before the list scrolls; the heading stays. Fewer while a request waits under the strip, so the
    /// request keeps the room its own answer needs.
    var shownRows = 4
    /// The card whose words are open to edit, by request id; it counts only while that card shows (`openEdit`).
    @State private var editing: String?
    @State private var words = ""
    @State private var caret: TextSelection?
    @FocusState private var fieldFocused: Bool
    /// Cards whose send or delete is on its way: their controls wait for it.
    @State private var busy: Set<String> = []
    /// Why a card's send did not go, by request id, in the reply box's own words.
    @State private var notes: [String: String] = [:]

    private static var rowHeight: CGFloat { Theme.size(32) }

    /// The edit open on a card still shown: one another device sent or deleted is gone, and its edit with it.
    private var openEdit: String? {
        editing.flatMap { id in model.stoppedCards(for: key).contains { $0.requestID == id } ? id : nil }
    }

    private func rows(_ cards: [StoppedCards.Card]) -> some View {
        VStack(spacing: 0) {
            ForEach(cards, id: \.requestID) { card in
                Rectangle().fill(Theme.hairline).frame(height: Theme.size(1))
                row(card)
            }
        }
    }

    var body: some View {
        let cards = model.stoppedCards(for: key)
        if !cards.isEmpty {
            VStack(spacing: 0) {
                heading(cards)
                if cards.count <= shownRows {
                    rows(cards)
                } else {
                    ScrollView { rows(cards) }.frame(height: CGFloat(shownRows) * (Self.rowHeight + Theme.size(1)))
                }
            }
            // While catching up, a card may be one another device already settled: nothing on it acts until then.
            .disabled(model.isCatchingUp)
            .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.size(8)))
            .overlay(RoundedRectangle(cornerRadius: Theme.size(8)).strokeBorder(Theme.cardBorder, lineWidth: 1))
            .padding(.horizontal, Theme.size(28))
            .padding(.bottom, Theme.panelGap)
            .onConversationColumn()
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("session.stopped")
        }
    }

    private func heading(_ cards: [StoppedCards.Card]) -> some View {
        let title = cards.count > 1 ? "Not sent: stopped · \(cards.count)" : "Not sent: stopped"
        return HStack(spacing: Theme.size(7)) {
            Image(systemName: "exclamationmark.circle").font(.system(size: Theme.size(11))).foregroundStyle(Theme.amber)
                .frame(width: Theme.size(14)).accessibilityHidden(true)
            Text(title).font(Theme.ui(12, .medium)).foregroundStyle(Theme.text2)
            Spacer(minLength: Theme.size(8))
            if cards.count > 1 {
                ActionButton(title: "Send all", key: nil, prominent: false, small: true, id: "session.stopped.sendAll") {
                    sendAll(cards)
                }
                .disabled(!busy.isEmpty || openEdit != nil)
            }
        }
        .padding(.horizontal, Theme.rowInset)
        .frame(height: Theme.size(28))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
        .accessibilityIdentifier("session.stopped.heading")
    }

    @ViewBuilder private func row(_ card: StoppedCards.Card) -> some View {
        let id = card.requestID
        if editing == id {
            editor(card)
        } else {
            VStack(alignment: .leading, spacing: Theme.size(2)) {
                HStack(spacing: Theme.size(6)) {
                    Text(card.text).font(Theme.reading(13)).foregroundStyle(Theme.text)
                        .lineLimit(1).truncationMode(.tail).help(card.text)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("session.stopped.words.\(id)")
                    icon("arrow.up", help: "Send", id: "session.stopped.send.\(id)") { send(card, words: nil) }
                    icon("pencil", help: "Edit", id: "session.stopped.edit.\(id)") {
                        words = card.text
                        editing = id
                        notes[id] = nil
                        giveKeyboard($fieldFocused, caret: $caret, endOf: card.text)
                    }
                    .disabled(openEdit != nil)
                    icon("xmark", help: "Delete", id: "session.stopped.delete.\(id)") { delete(card) }
                }
                .disabled(busy.contains(id) || model.isSettling(card))
                .opacity(busy.contains(id) || model.isSettling(card) ? Theme.disabledOpacity : 1)
                if let note = notes[id] {
                    Text(note).font(Theme.ui(11.5)).foregroundStyle(Theme.amber)
                }
            }
            .padding(.leading, Theme.rowInset + Theme.size(21))
            .padding(.trailing, Theme.rowInset)
            .frame(minHeight: Self.rowHeight)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(card.text)
            .accessibilityIdentifier("session.stopped.card.\(id)")
        }
    }

    /// The card's words in a field of its own, the caret at their end: Return sends them (⇧ or ⌥ Return adds a line,
    /// as the reply box), Esc puts the card back as it was.
    private func editor(_ card: StoppedCards.Card) -> some View {
        let id = card.requestID
        return VStack(alignment: .trailing, spacing: Theme.size(6)) {
            TextField("", text: $words, selection: $caret, axis: .vertical)
                .textFieldStyle(.plain)
                .font(Theme.reading(13))
                .lineLimit(1...6)
                .focused($fieldFocused)
                .sendsOnReturn { send(card, words: words) }
                .onExitCommand { editing = nil }
                .padding(Theme.size(6))
                .background(Theme.boxFill, in: RoundedRectangle(cornerRadius: Theme.size(6)))
                .overlay(RoundedRectangle(cornerRadius: Theme.size(6)).strokeBorder(Theme.cardBorder, lineWidth: 1))
                .accessibilityLabel("Edit message")
                .accessibilityIdentifier("session.stopped.field.\(id)")
            HStack(spacing: Theme.size(6)) {
                ActionButton(title: "Cancel", key: nil, prominent: false, small: true, id: "session.stopped.cancel.\(id)") {
                    editing = nil
                }
                ActionButton(title: "Send", key: nil, prominent: true, small: true, id: "session.stopped.editSend.\(id)") {
                    send(card, words: words)
                }
                .disabled(words.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if let note = notes[id] {
                Text(note).font(Theme.ui(11.5)).foregroundStyle(Theme.amber)
            }
        }
        .disabled(busy.contains(id))
        .padding(.horizontal, Theme.rowInset)
        .padding(.vertical, Theme.size(8))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("session.stopped.card.\(id)")
    }

    private func icon(_ name: String, help: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name).font(.system(size: Theme.size(11))).foregroundStyle(Theme.text3).frame(width: Theme.size(22), height: Theme.size(22))
        }
        .buttonStyle(.hover(id: id))
        .help(help)
        .accessibilityLabel(help)
        .accessibilityIdentifier(id)
    }

    // MARK: Acting

    private func send(_ card: StoppedCards.Card, words edited: String?) {
        let id = card.requestID
        busy.insert(id)
        Task {
            let attempt = await model.sendStopped(card, text: edited, to: key)
            busy.remove(id)
            if attempt.landed {
                if editing == id { editing = nil }
                notes[id] = nil
            } else {
                notes[id] = ComposeProse.note(attempt)?.text
            }
        }
    }

    private func sendAll(_ cards: [StoppedCards.Card]) {
        let ids = Set(cards.map(\.requestID))
        busy.formUnion(ids)
        Task {
            let attempt = await model.sendAllStopped(to: key)
            busy.subtract(ids)
            if let attempt, !attempt.landed, let first = cards.first {
                notes[first.requestID] = ComposeProse.note(attempt)?.text
            }
        }
    }

    private func delete(_ card: StoppedCards.Card) {
        let id = card.requestID
        busy.insert(id)
        if editing == id { editing = nil }
        Task {
            await model.deleteStopped(card, from: key)
            busy.remove(id)
        }
    }
}
