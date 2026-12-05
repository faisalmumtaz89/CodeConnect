import AppKit
import CodeConnectKit
import SwiftUI

/// A sent message opened to edit: its words in the reply box's place and the conversation from it on dimmed, until the
/// edit is sent (the run goes back to before the message, and the edited words go as the next one) or cancelled.
@Observable @MainActor final class MessageEdit {
    /// The message being edited.
    private(set) var item: TimelineItem?
    var text = ""
    var attachments: [String] = []
    var scope = RewindSelection()
    /// A send on its way.
    private(set) var sending = false
    /// Why the last send did not go, in the panel's one line.
    private(set) var note: String?
    /// The run went back, but the edited words did not go: Send now sends them as an ordinary message.
    private(set) var rewound = false

    func open(_ item: TimelineItem, text: String) {
        guard !sending else { return }
        self.item = item
        let contents = AttachedFiles.split(text)
        self.text = contents.words
        attachments = contents.paths
        scope = RewindSelection()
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
        guard let item, scope.ready, !sending, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty else { return }
        let words = text
        sending = true
        note = nil
        Task {
            defer { sending = false }
            if rewound {
                if await model.sendEdit(sessionKey: key, promptSeq: item.seq, text: words, attachments: attachments) { close() } else { note = RewindWords.notSent }
                return
            }
            switch await model.rewind(sessionKey: key, promptSeq: item.seq, editedPrompt: words, restoreFiles: scope.selectedFiles, epoch: scope.epoch, attachments: attachments) {
            case .applied(let sent):
                if sent {
                    close()
                } else {
                    rewound = true
                    note = RewindWords.notSent
                }
            case .refused(let reason), .failed(let reason):
                note = RewindWords.failed(reason)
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
    private var editable: Bool { edit.map { !$0.sending } == true && model.canRewind(sessionKey: key, promptSeq: item.seq) }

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

    private func start() { edit?.open(item, text: text) }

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
            if edit.scope.expanded && edit.scope.restore {
                RewindFilesScroll { choices(agent: agent) }
                    .frame(height: Theme.size(300))
                    .background(Theme.window)
                    .zIndex(1)
                    .padding(.bottom, Theme.size(14))
            } else {
                choices(agent: agent).padding(.bottom, Theme.size(34))
            }
            InputBox(barHeight: 46) {
                if !edit.attachments.isEmpty {
                    SentFiles(paths: edit.attachments) { path in edit.attachments.removeAll { $0 == path } }
                        .disabled(edit.sending)
                }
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
                if let note = edit.note ?? edit.scope.error {
                    let detail = Text(verbatim: note).font(Theme.ui(12)).foregroundStyle(Theme.amber)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    ViewThatFits(in: .vertical) {
                        detail
                        ScrollView { detail.frame(maxWidth: .infinity, alignment: .leading) }
                    }
                    .frame(maxHeight: Theme.size(100), alignment: .leading)
                    .accessibilityIdentifier("session.edit.note")
                }
            } leading: {
                EmptyView()
            } trailing: {
                ActionButton(title: RewindWords.cancel, key: "Esc", prominent: false, id: "session.edit.cancel") { edit.close() }
                    .disabled(edit.sending)
                ActionButton(
                    title: RewindWords.send, key: "⌘↩", prominent: true, id: "session.edit.send"
                ) { edit.send(model: model, key: key) }
                .fixedSize()
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(edit.sending || !edit.scope.ready || (edit.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && edit.attachments.isEmpty))
            }
            .padding(.horizontal, Theme.size(28))
            .padding(.bottom, Theme.size(20))
        }
        .overlay(alignment: .top) { Rectangle().fill(Theme.hairline).frame(height: 1).padding(.horizontal, Theme.size(4)) }
        .onConversationColumn()
        .task(id: edit.item?.seq) {
            if let item = edit.item { await edit.scope.load(model: model, key: key, seq: item.seq) }
        }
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

    private func choices(agent: AgentKind) -> some View {
        VStack(alignment: .leading, spacing: Theme.size(6)) {
            HStack(spacing: Theme.size(8)) {
                PanelGlyph("pencil", size: 13).foregroundStyle(Theme.text2)
                    .accessibilityHidden(true)
                Text(RewindWords.editTitle).font(Theme.ui(12.5, .medium)).foregroundStyle(Theme.text)
            }
            Text(edit.scope.explanation(agent: agent)).font(Theme.ui(12.5)).foregroundStyle(Theme.text2)
                .fixedSize(horizontal: false, vertical: true)
            if let files = edit.scope.files {
                VStack(alignment: .leading, spacing: 0) {
                    scopeRow(true, files: files)
                    if edit.scope.restore {
                        fileList(files)
                            .padding(.leading, Theme.size(31))
                            .padding(.top, Theme.size(-3))
                            .padding(.bottom, Theme.size(6))
                    }
                    scopeRow(false, files: files)
                        .padding(.top, Theme.size(2))
                }
                .padding(.top, Theme.size(4))
                .disabled(edit.sending || edit.rewound)
            }
        }
        .padding(.horizontal, Theme.size(28))
        .padding(.top, Theme.size(17))
    }

    private func scopeRow(_ code: Bool, files: RewindFiles) -> some View {
        let selected = edit.scope.restore == code
        return Button { edit.scope.restore = code } label: {
            HStack(spacing: Theme.size(10)) {
                Circle().strokeBorder(selected ? Theme.text : Theme.text3, lineWidth: Theme.size(1.5))
                    .overlay { if selected { Circle().fill(Theme.text).frame(width: Theme.size(6), height: Theme.size(6)) } }
                    .frame(width: Theme.size(13), height: Theme.size(13))
                Text(code ? RewindWords.codeScope : RewindWords.chatScope).font(Theme.ui(12.5)).foregroundStyle(Theme.text)
                Text(code ? files.scopeLabel : RewindWords.filesStay).font(Theme.ui(12)).foregroundStyle(Theme.text3)
                if code { LineDelta(added: files.insertions, removed: files.deletions) }
            }
            .frame(maxWidth: .infinity, minHeight: Theme.size(27), alignment: .leading)
            .padding(.horizontal, Theme.size(8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.hover(radius: Theme.size(6), choosable: !selected, id: code ? "session.edit.code" : "session.edit.conversation"))
        .accessibilityIdentifier(code ? "session.edit.code" : "session.edit.conversation")
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    private func fileList(_ files: RewindFiles) -> some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(edit.scope.expanded ? files.paths[...] : files.paths.prefix(4), id: \.self) { path in
                let display = files.displayPath(path, in: model.shownSummary(for: key)?.cwd ?? "")
                ChangedPath(path: display).frame(height: Theme.size(24))
            }
            if files.paths.count > 4 {
                Button(edit.scope.expanded ? "Show fewer files" : files.showMore) { edit.scope.expanded.toggle() }
                    .font(Theme.ui(12)).foregroundStyle(Theme.text2)
                    .buttonStyle(.hover(bare: true, id: "session.edit.moreFiles"))
                    .accessibilityIdentifier("session.edit.moreFiles")
                    .padding(.leading, Theme.size(19)).frame(height: Theme.size(24))
            }
        }
    }
}

/// The expanded preview keeps its scroll thumb visible while the person reads the files.
private struct RewindFilesScroll<Content: View>: View {
    @ViewBuilder let content: Content
    @State private var position = ScrollPosition(edge: .top)
    @State private var geometry: ScrollGeometry?
    @State private var grab: CGFloat?

    var body: some View {
        ScrollView { content }
            .scrollIndicators(.never)
            .scrollPosition($position)
            .onScrollGeometryChange(for: ScrollGeometry.self) { $0 } action: { _, current in
                geometry = current
            }
            .overlay(alignment: .topTrailing) {
                if let geometry, geometry.contentSize.height > geometry.containerSize.height {
                    indicator(geometry)
                        .padding(.trailing, Theme.size(4))
                }
            }
    }

    private func indicator(_ geometry: ScrollGeometry) -> some View {
        let height = geometry.containerSize.height
        let extent = geometry.contentSize.height - height
        let thumb = min(height, max(Theme.size(16), (height * height / geometry.contentSize.height).rounded(.down)))
        let travel = height - thumb
        let y = min(extent, max(0, geometry.visibleRect.minY))
        let top = travel * y / extent
        return Capsule()
            .fill(Color(white: Theme.palette.isDark ? 1 : 0).opacity(0.28))
            .frame(width: Theme.size(5), height: thumb)
            .offset(y: top)
            .frame(width: Theme.size(17), height: height, alignment: .top)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                if grab == nil {
                    let start = value.startLocation.y - top
                    grab = (0...thumb).contains(start) ? start : thumb / 2
                }
                if let grab, travel > 0 {
                    let fraction = min(1, max(0, (value.location.y - grab) / travel))
                    position.scrollTo(y: fraction * extent)
                }
            }.onEnded { _ in grab = nil })
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("File list position")
            .accessibilityValue(Double(y / extent).formatted(.percent.precision(.fractionLength(0))))
            .accessibilityAdjustableAction { direction in
                position.scrollTo(y: min(extent, max(0, y + (direction == .increment ? height : -height))))
            }
            .accessibilityIdentifier("session.edit.fileScroll")
    }
}
