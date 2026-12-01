import CodeConnectKit
import SwiftUI

/// **The messages a Stop kept from the agent**, as cards directly above the reply box (`AppModel.stoppedCards`), in the
/// order they were sent: each its words, with Send, Edit and Delete; Send all when there are two or more. Never in the
/// reply box itself. A card goes, on every device, once its words reached the run or it was deleted; a send that did
/// not land keeps it, its reason under its words. Up to three show, then the cards scroll.
struct StoppedCardsStrip: View {
    let model: AppModel
    let key: String

    /// The card opened to edit, by request id, and its words as edited. An edit counts only while its card is shown
    /// (`editing`): one settled from another device leaves none open, whatever comes next.
    @State private var editingID: String?
    @State private var draft = ""
    /// Cards whose send is on its way, and why one that went did not land. One sent or deleted and not yet settled is
    /// the Kit's to say (`AppModel.isSettling`).
    @State private var busy: Set<String> = []
    @State private var reasons: [String: String] = [:]
    @FocusState private var fieldFocused: Bool
    @Environment(\.dynamicTypeSize) private var typeSize

    private static let rowHeight: CGFloat = 52

    var body: some View {
        let cards = model.stoppedCards(for: key)
        if !cards.isEmpty {
            VStack(spacing: 0) {
                heading(cards)
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(cards, id: \.requestID) { card in
                            Divider().overlay(CC.color.border)
                            row(card)
                        }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxHeight: cards.count > 3 ? Self.rowHeight * 3 : nil)
                .fixedSize(horizontal: false, vertical: cards.count <= 3)
            }
            .background { CCBoxSurface() }
            // While the phone catches up its cards may be ones another device already settled: they wait.
            .disabled(model.isCatchingUp)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("session.stopped")
        }
    }

    private func heading(_ cards: [StoppedCards.Card]) -> some View {
        HStack(spacing: CC.space.xs) {
            HStack(spacing: CC.space.xxs) {
                CCIcon("warning", size: 11, weight: .semibold, relativeTo: .caption2)
                    .ccMark(beside: CC.type.micro)
                Text(cards.count > 1 ? "Not sent: stopped · \(cards.count)" : "Not sent: stopped")
                    .ccType(CC.type.micro)
            }
            .foregroundStyle(CC.color.warning)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(cards.count > 1 ? "Not sent: stopped, \(cards.count) messages" : "Not sent: stopped")
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("session.stopped.heading")
            Spacer(minLength: 0)
            if cards.count > 1 {
                Button("Send all") { sendAll() }
                    .ccType(CC.type.footnote)
                    .foregroundStyle(CC.text.primary)
                    .frame(minHeight: CC.size.hitTarget)
                    .contentShape(Rectangle())
                    .buttonStyle(.plain)
                    // An open edit would be lost: Send all sends every card's words as they were.
                    .disabled(!busy.isEmpty || editing != nil)
                    .accessibilityIdentifier("session.stopped.sendAll")
            }
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 36)
    }

    @ViewBuilder
    private func row(_ card: StoppedCards.Card) -> some View {
        let id = card.requestID
        if editing == id {
            VStack(alignment: .leading, spacing: CC.space.xs) {
                // Return adds a line; Send sends, as in the reply box. A field of its own, so it reads as one.
                TextField("", text: $draft, axis: .vertical)
                    .lineLimit(1...5)
                    .ccType(CC.type.reading)
                    .foregroundStyle(CC.text.primary)
                    .focused($fieldFocused)
                    .padding(.horizontal, CC.space.sm)
                    .padding(.vertical, CC.space.xs)
                    .background(CC.color.bg, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(CC.color.border, lineWidth: CC.stroke.hairline)
                    }
                    .onAppear { fieldFocused = true }
                    .accessibilityLabel("Edit the stopped message")
                    .accessibilityIdentifier("session.stopped.field.\(id)")
                HStack(spacing: CC.space.md) {
                    Spacer(minLength: 0)
                    Button("Cancel") { editingID = nil }
                        .accessibilityIdentifier("session.stopped.cancel.\(id)")
                    Button("Send") { send(card, text: draft) }
                        .fontWeight(.semibold)
                        .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || busy.contains(id))
                        .accessibilityIdentifier("session.stopped.editSend.\(id)")
                }
                .ccType(CC.type.footnote)
                .buttonStyle(.plain)
                .frame(minHeight: CC.size.hitTarget)
                // An edit the reply box refuses says why here, under the editor still open.
                if let reason = reasons[id] {
                    Text(reason)
                        .ccType(CC.type.footnote)
                        .foregroundStyle(CC.color.warning)
                        .accessibilityIdentifier("session.stopped.reason.\(id)")
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, CC.space.sm)
        } else {
            // At accessibility sizes the words take their own lines above the buttons, so two cards still read apart.
            CCAdaptiveStack(horizontalSpacing: CC.space.xxs, verticalSpacing: 0) {
                VStack(alignment: .leading, spacing: CC.space.xxs) {
                    Text(card.text)
                        .ccType(CC.type.reading)
                        .foregroundStyle(CC.text.primary)
                        .lineLimit(typeSize.isAccessibilitySize ? 3 : 1)
                        .truncationMode(.tail)
                        .accessibilityIdentifier("session.stopped.words.\(id)")
                    if let reason = reasons[id] {
                        Text(reason)
                            .ccType(CC.type.footnote)
                            .foregroundStyle(CC.color.warning)
                            .accessibilityIdentifier("session.stopped.reason.\(id)")
                    }
                }
                CCAdaptiveSpacer(minLength: CC.space.xs)
                HStack(spacing: CC.space.xxs) {
                    iconButton("arrow-up", label: "Send", id: "session.stopped.send.\(id)") { send(card, text: nil) }
                    // One card is edited at a time.
                    iconButton("pencil-simple", label: "Edit", id: "session.stopped.edit.\(id)") {
                        draft = card.text
                        editingID = id
                    }
                    .disabled(editing != nil)
                    iconButton("x", label: "Delete", id: "session.stopped.delete.\(id)") {
                        Task { await model.deleteStopped(card, from: key) }
                    }
                }
                // A card being sent, or sent or deleted and not yet settled, waits, every button of it.
                .disabled(waits(card))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, typeSize.isAccessibilitySize ? CC.space.sm : 0)
            .padding(.leading, 14)
            .padding(.trailing, CC.space.xxs)
            .frame(minHeight: Self.rowHeight)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("session.stopped.card.\(id)")
            .accessibilityAction(named: "Send") { if !waits(card) { send(card, text: nil) } }
            .accessibilityAction(named: "Edit") {
                guard editing == nil, !waits(card) else { return }
                draft = card.text
                editingID = id
            }
            .accessibilityAction(named: "Delete") {
                guard !waits(card) else { return }
                Task { await model.deleteStopped(card, from: key) }
            }
        }
    }

    private var editing: String? {
        editingID.flatMap { id in model.stoppedCards(for: key).contains { $0.requestID == id } ? id : nil }
    }

    private func waits(_ card: StoppedCards.Card) -> Bool {
        busy.contains(card.requestID) || model.isSettling(card)
    }

    private func iconButton(_ icon: String, label: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            CCIcon(icon, size: 16, weight: .medium)
                .foregroundStyle(CC.text.secondary)
                .frame(width: CC.size.hitTarget, height: CC.size.hitTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityIdentifier(id)
    }

    private func send(_ card: StoppedCards.Card, text: String?) {
        let id = card.requestID
        busy.insert(id)
        reasons[id] = nil
        Task {
            let attempt = await model.sendStopped(card, text: text, to: key)
            busy.remove(id)
            if attempt.landed {
                if editingID == id { editingID = nil }
            } else {
                reasons[id] = ComposeProse.note(attempt)?.text
            }
        }
    }

    private func sendAll() {
        let ids = model.stoppedCards(for: key).map(\.requestID)
        busy.formUnion(ids)
        Task {
            let attempt = await model.sendAllStopped(to: key)
            busy.subtract(ids)
            // One message for them all: its reason goes under the first.
            if let attempt, !attempt.landed, let first = ids.first {
                reasons[first] = ComposeProse.note(attempt)?.text
            }
        }
    }
}
