import AppKit
import CodeConnectKit
import SwiftUI

/// A sent message opened to edit: its words in the reply box's place and the conversation from it on dimmed, until the
/// edit is sent (the run goes back to before the message, and the edited words go as the next one) or cancelled.
@Observable @MainActor final class MessageEdit {
    /// The message being edited.
    private(set) var item: TimelineItem?
    var text = ""
    /// A send on its way.
    private(set) var sending = false
    /// Why the last send did not go, in the panel's one line.
    private(set) var note: String?
    /// The run went back, but the edited words did not go: Send now sends them as an ordinary message.
    private(set) var rewound = false

    func open(_ item: TimelineItem, text: String) {
        guard !sending else { return }
        self.item = item
        self.text = text
        note = nil
        rewound = false
    }

    /// Whether sending the edit removes the row at `seq`: it is the message or after it, and the run has not gone back yet.
    func removes(_ seq: UInt64?) -> Bool {
        guard let item, !rewound, let seq else { return false }
        return seq >= item.seq
    }

    func close() {
        item = nil
        note = nil
        rewound = false
    }

    /// Sends the edit: the run goes back to before the message with the edited words as the next one, or, once it has
    /// gone back and the words did not go, the words alone.
    func send(model: AppModel, key: String) {
        guard let item, !sending, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let words = text
        sending = true
        note = nil
        Task {
            defer { sending = false }
            if rewound {
                if await model.sendEdit(sessionKey: key, promptSeq: item.seq, text: words) { close() } else { note = RewindWords.notSent }
                return
            }
            switch await model.rewind(sessionKey: key, promptSeq: item.seq, editedPrompt: words) {
            case .applied(let sent):
                if sent {
                    close()
                } else {
                    rewound = true
                    note = RewindWords.notSent
                }
            case .refused(let reason), .failed(let reason):
                note = reason
            }
        }
    }
}

extension EnvironmentValues {
    /// The session's message edit, which a sent message's "…" opens.
    @Entry var messageEdit: MessageEdit?
}

/// A sent message's "…": on the message's trailing edge while the pointer is over the message or its menu is open; the
/// menu edits the message (only while the run can go back) or copies it.
struct MessageMore: ViewModifier {
    let item: TimelineItem
    let text: String
    let model: AppModel
    let key: String
    @Environment(\.messageEdit) private var edit
    @Environment(RowMenu.self) private var menu
    @State private var hovering = false
    @State private var anchor = MenuAnchor.Position()

    private var id: String { "session.message.\(item.id).more" }
    private var open: Bool { menu.shown?.owner == id }
    private var editable: Bool { edit.map { !$0.sending } == true && model.canRewind(sessionKey: key) }

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .trailing) {
                if hovering || open {
                    Button(action: showMenu) {
                        PanelGlyph("ellipsis", size: 11)
                            .foregroundStyle(Theme.text2)
                            .frame(width: Theme.size(26), height: Theme.size(18))
                            .background(Theme.selected, in: RoundedRectangle(cornerRadius: Theme.size(5)))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.hover(radius: Theme.size(5), id: id))
                    .help("More")
                    .background(MenuAnchor(position: anchor).allowsHitTesting(false).accessibilityHidden(true))
                    .padding(.trailing, Theme.size(6) + 1)
                    .accessibilityLabel("Message actions")
                    .accessibilityIdentifier(id)
                    .accessibilityValue(open ? "open" : "closed")
                }
            }
            .onHover { hovering = $0 }
            .accessibilityAction(named: RewindWords.copyAction) { copy() }
            .modifier(EditAction(offered: editable) { start() })
    }

    private func showMenu() {
        if let rect = anchor.rect {
            menu.toggle(rect, owner: id, items: items, trailing: true, minimumWidth: Theme.size(180))
        }
    }

    private var items: [RowMenu.Item] {
        var items: [RowMenu.Item] = []
        if editable {
            items.append(
                .init(id: "\(id).edit", title: RewindWords.editAction, symbol: "pencil", destructive: false) {
                    start()
                })
        }
        items.append(
            .init(id: "\(id).copy", title: RewindWords.copyAction, symbol: PanelSymbol.copy, destructive: false) {
                copy()
            })
        return items
    }

    private var words: String { AttachedFiles.split(text).words }

    private func start() { edit?.open(item, text: words) }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(words, forType: .string)
    }
}

/// What the open edit would remove, dimmed: the message and everything after it, until the run has gone back.
struct EditDim: ViewModifier {
    let seq: UInt64?
    @Environment(\.messageEdit) private var edit

    func body(content: Content) -> some View {
        content.opacity(edit?.removes(seq) == true ? 0.45 : 1)
    }
}

/// The edit as an accessibility action, while the run can go back.
private struct EditAction: ViewModifier {
    let offered: Bool
    let perform: () -> Void

    func body(content: Content) -> some View {
        if offered { content.accessibilityAction(named: RewindWords.editAction, perform) } else { content }
    }
}

/// The edit in the reply box's place: what sending it does, over the box holding the words, with Cancel and Send.
struct MessageEditPanel: View {
    let model: AppModel
    let key: String
    let edit: MessageEdit
    @FocusState private var focused: Bool
    @State private var placed = false

    var body: some View {
        let agent = model.shownSummary(for: key)?.agent ?? .claude
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: Theme.size(6)) {
                HStack(spacing: Theme.size(8)) {
                    PanelGlyph("pencil", size: 13).foregroundStyle(Theme.text2)
                        .accessibilityHidden(true)
                    Text(RewindWords.editTitle).font(Theme.ui(12.5, .medium)).foregroundStyle(Theme.text)
                }
                Text(RewindWords.goesBack(agent: agent)).font(Theme.ui(12.5)).foregroundStyle(Theme.text2)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: Theme.size(10)) {
                    Circle().strokeBorder(Theme.text2)
                        .overlay(Circle().fill(Theme.text).frame(width: Theme.size(6), height: Theme.size(6)))
                        .frame(width: Theme.size(13), height: Theme.size(13))
                        .accessibilityHidden(true)
                    Text("Conversation only").font(Theme.ui(12.5)).foregroundStyle(Theme.text)
                    Text("Files stay as they are").font(Theme.ui(12)).foregroundStyle(Theme.text3)
                }
                .padding(.horizontal, Theme.size(8))
                .padding(.vertical, Theme.size(6))
                .padding(.top, Theme.size(4))
                .accessibilityElement(children: .combine)
            }
            .padding(.horizontal, Theme.size(28))
            .padding(.top, Theme.size(16))
            .padding(.bottom, Theme.size(34))
            InputBox(barHeight: 46) {
                TextField(
                    "", text: Binding(get: { edit.text }, set: { edit.text = $0 }), axis: .vertical
                )
                .textFieldStyle(.plain)
                .font(Theme.ui(15))
                .lineSpacing(InputBoxLayout.lineSpacing)
                .frame(minHeight: Theme.size(22), alignment: .leading)
                .foregroundStyle(Theme.text)
                .lineLimit(1...5)
                .focused($focused)
                .focusedValue(\.composerHoldsEscape, focused ? true : nil)
                .sendsOnReturn { edit.send(model: model, key: key) }
                .onExitCommand { if !edit.sending { edit.close() } }
                .disabled(edit.sending)
                .accessibilityLabel(RewindWords.editTitle)
                .accessibilityIdentifier("session.edit.field")
            } leading: {
                if let note = edit.note {
                    Text(note).font(Theme.ui(12)).foregroundStyle(Theme.amber).fadingLines(2)
                        .accessibilityIdentifier("session.edit.note").yields(0)
                }
            } trailing: {
                ActionButton(title: RewindWords.cancel, key: "Esc", prominent: false, id: "session.edit.cancel") { edit.close() }
                    .disabled(edit.sending)
                ActionButton(
                    title: RewindWords.send, key: "⌘↩", prominent: true, id: "session.edit.send"
                ) { edit.send(model: model, key: key) }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(edit.sending || edit.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.horizontal, Theme.size(28))
            .padding(.bottom, Theme.size(20))
        }
        .overlay(alignment: .top) { Rectangle().fill(Theme.hairline).frame(height: 1).padding(.horizontal, Theme.size(4)) }
        .onConversationColumn()
        .onAppear { DispatchQueue.main.async { giveKeyboard($focused) } }
        // AppKit selects a field's words when it takes the keyboard, which can come after the caret was placed (a window
        // made key late): the first time it holds the keyboard, the caret goes to the end again.
        .onChange(of: focused) { _, holds in
            guard holds, !placed else { return }
            placed = true
            DispatchQueue.main.async { caretToEnd() }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("session.edit")
    }
}
