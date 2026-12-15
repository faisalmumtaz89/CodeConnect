import CodeConnectKit
import SwiftUI

/// An ask before a change, or a notice after one, as the Mac draws every one of them: a card centred on the window
/// under the app's own dimming, never the system's alert. Its title names what it acts on; one line for each thing the
/// act does; one quieter line that reassures, says until when or, on a notice, says what happened. Esc gives the safe
/// answer; a destructive answer never takes Return; a notice's OK takes both.
struct Confirmation {
    let title: String
    /// What the act does, a line each (`AskWords`); none on a notice.
    var items: [AskWords.Item] = []
    let message: String
    /// The answers left to right: the safe one first, the one that acts last.
    let answers: [Answer]
    /// A name to type, for an ask that makes something: it has the keyboard, Return gives the plain answer, and
    /// while it is blank only the safe answer can be given.
    var field: Field?
    /// Text to read before answering, whole, in a block the card scrolls.
    var block: Block?

    /// What the card draws and answers with: when any of it changes while the card is up, the card is drawn again.
    var shown: [String] {
        [title, message, block?.text ?? ""] + items.map(\.words) + answers.map { "\($0.title)\($0.enabled)" }
    }

    struct Answer {
        enum Kind {
            /// The safe answer: Esc gives it.
            case cancel
            /// An answer that acts and cannot be taken back: the destructive face, no key.
            case destructive
            /// An answer that acts and can be taken back: the plain face, no key.
            case plain
            /// A notice's one answer: Return and Esc give it.
            case ok
        }

        let title: String
        let kind: Kind
        /// What a driver finds it by.
        let id: String
        /// The answer cannot be given yet; the reason is the block's.
        var enabled = true
        /// Return gives this answer, drawn so, though it is no notice's OK and the card has no field.
        var takesReturn = false
        /// The card stays up after this answer, for what it starts to say how it ended.
        var staysUp = false
        var perform: () -> Void = {}
    }

    /// Text the card shows whole, scrolled; `end` is told where its end stands, `viewport` where what is visible ends,
    /// each as it is measured.
    struct Block {
        let text: String
        /// The text has been read and is not what the card asks of the person now: drawn dimmed.
        var dimmed = false
        let end: (_ bottom: CGFloat) -> Void
        let viewport: (_ visibleBottom: CGFloat) -> Void
    }

    struct Field {
        let placeholder: String
        let text: Binding<String>
    }
}

extension Confirmation {
    /// The ask `words` says, its safe answer `cancelID` and the one that acts `confirmID`, which `perform`s.
    init(_ words: AskWords, cancelID: String, confirmID: String, perform: @escaping () -> Void) {
        self.init(
            title: words.title, items: words.items, message: words.note,
            answers: [
                .init(title: words.cancel, kind: .cancel, id: cancelID),
                .init(title: words.confirm, kind: .destructive, id: confirmID, perform: perform),
            ])
    }
}

extension View {
    /// Asks while `item` holds something, in the card `ask` makes of it; any answer lets `item` go. The card holds the
    /// keyboard while it is up; whatever answers it, `returnsKeyboard` gives the keyboard back to what had it, if no
    /// other ask is up by then.
    func confirmation<Item>(
        _ item: Binding<Item?>, returnsKeyboard: (() -> Void)? = nil, _ ask: @escaping (Item) -> Confirmation
    ) -> some View {
        modifier(Confirms(asking: item.wrappedValue.map(ask), returnsKeyboard: returnsKeyboard) {
            item.wrappedValue = nil
        })
    }

    /// The window that draws the asks of every view in it, centred on itself.
    func confirmationHost() -> some View { modifier(ConfirmationHost()) }
}

/// The asks waiting to be drawn in one window, the newest on top.
@Observable final class ConfirmationQueue {
    fileprivate var shown: [Shown] = []

    /// An ask is up: the window's own keys wait until it is answered.
    var isAsking: Bool { !shown.isEmpty }

    fileprivate struct Shown {
        let owner: UUID
        let confirmation: Confirmation
        let returnsKeyboard: (() -> Void)?
        let close: () -> Void
    }
}

private struct Confirms: ViewModifier {
    @Environment(ConfirmationQueue.self) private var queue
    @State private var owner = UUID()
    let asking: Confirmation?
    let returnsKeyboard: (() -> Void)?
    let close: () -> Void

    func body(content: Content) -> some View {
        content
            .onChange(of: asking == nil, initial: true) { _, idle in
                queue.shown.removeAll { $0.owner == owner }
                if let asking, !idle {
                    queue.shown.append(
                        .init(owner: owner, confirmation: asking, returnsKeyboard: returnsKeyboard, close: close))
                }
            }
            // Its lines changed while it is up (what an End reports, read live): drawn again in its place.
            .onChange(of: asking?.shown) {
                guard let asking, let at = queue.shown.firstIndex(where: { $0.owner == owner }) else { return }
                queue.shown[at] = .init(
                    owner: owner, confirmation: asking, returnsKeyboard: returnsKeyboard, close: close)
            }
            .onDisappear { queue.shown.removeAll { $0.owner == owner } }
    }
}

private struct ConfirmationHost: ViewModifier {
    @State private var queue = ConfirmationQueue()

    func body(content: Content) -> some View {
        content
            .environment(queue)
            .overlay {
                if let shown = queue.shown.last {
                    ZStack {
                        // The window under the ask takes no clicks while it is up, and is dimmed so no control in
                        // it reads as live.
                        Theme.palette.scrim.contentShape(Rectangle()).onTapGesture {}
                        ConfirmationCard(
                            confirmation: shown.confirmation, typed: shown.confirmation.field?.text ?? .constant("")
                        ) { answer in
                            if answer.staysUp {
                                answer.perform()
                                return
                            }
                            queue.shown.removeAll { $0.owner == shown.owner }
                            shown.close()
                            answer.perform()
                            // A turn later, once AppKit has settled the keyboard after the card is gone; an ask the
                            // answer raised holds it instead, and returns it when it is answered in turn.
                            if let returnsKeyboard = shown.returnsKeyboard {
                                DispatchQueue.main.async { if !queue.isAsking { returnsKeyboard() } }
                            }
                        }
                    }
                    .ignoresSafeArea()
                }
            }
    }
}

/// The card: its title, its lines, its quieter line, its answers at the bottom right.
struct ConfirmationCard: View {
    let confirmation: Confirmation
    /// The field's text, held so a blank one keeps the acting answers off as it is typed.
    @Binding var typed: String
    let answer: (Confirmation.Answer) -> Void
    /// The card holds the keyboard while it is up, so nothing typed reaches the window under it; a card with a field
    /// gives it to the field.
    @FocusState private var holdsKeyboard: Bool
    @FocusState private var fieldFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(confirmation.title).font(Theme.ui(15, .semibold)).foregroundStyle(Theme.text)
                .lineHeight(.exact(points: Theme.size(18)))
                .fixedSize(horizontal: false, vertical: true)
            if confirmation.items.isEmpty {
                Spacer().frame(height: Theme.size(8))
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(confirmation.items, id: \.self) { item in
                        HStack(spacing: Theme.size(10)) {
                            itemMark(item.mark)
                                .offset(y: -Theme.size(1.5))
                                .foregroundStyle(Theme.text3)
                                .frame(width: Theme.size(14), height: Theme.size(14)).accessibilityHidden(true)
                            Text(item.words).font(Theme.ui(13)).foregroundStyle(Theme.text2)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        // One line, 30 pt; wrapped, apart from the next by the same air.
                        .padding(.vertical, Theme.size(6))
                        .frame(minHeight: Theme.size(30))
                    }
                }
                .padding(.top, Theme.size(12))
                .padding(.bottom, Theme.size(4))
            }
            Text(unwidowed(confirmation.message)).font(Theme.ui(12)).foregroundStyle(Theme.text3)
                .lineHeight(.exact(points: Theme.size(14.5)))
                .fixedSize(horizontal: false, vertical: true)
            if let block = confirmation.block { BlockView(block: block).padding(.top, Theme.size(12)) }
            if let field = confirmation.field {
                TextField("", text: field.text, prompt: Text(field.placeholder).foregroundStyle(Theme.text3))
                    .accessibilityLabel(field.placeholder)
                    .accessibilityIdentifier("confirmation.field")
                    .focused($fieldFocused)
                    // Esc while typing reaches the field first; unanswered here it climbs to the sheet the card sits in,
                    // which it would close. The field gives the safe answer instead, as Esc does on every card.
                    .onExitCommand {
                        if let safe = confirmation.answers.first(where: { $0.kind == .cancel }) { answer(safe) }
                    }
                    .textFieldStyle(.plain)
                    .font(Theme.ui(12.5))
                    .padding(.horizontal, Theme.size(10))
                    .frame(height: Theme.size(28))
                    .background(Theme.code, in: RoundedRectangle(cornerRadius: Theme.size(7)))
                    .overlay(RoundedRectangle(cornerRadius: Theme.size(7)).strokeBorder(Theme.hairline))
                    .padding(.top, Theme.size(12))
            }
            HStack(spacing: Theme.size(8)) {
                Spacer()
                ForEach(Array(confirmation.answers.enumerated()), id: \.offset) { _, each in
                    button(each)
                }
            }
            .padding(.top, Theme.size(18))
        }
        .padding(Theme.size(21))
        .frame(width: Theme.size(400), alignment: .leading)
        .background {
            let shape = RoundedRectangle(cornerRadius: Theme.size(12))
            shape.fill(Theme.sheet)
                .overlay(alignment: .top) {
                    Rectangle().fill(Theme.hover).frame(height: Theme.size(1)).padding(.top, Theme.size(1))
                }
                .clipShape(shape)
        }
        .overlay(RoundedRectangle(cornerRadius: Theme.size(12)).strokeBorder(Theme.cardBorder))
        .shadow(color: Theme.palette.confirmShadowDeep, radius: Theme.palette.isDark ? Theme.size(32) : Theme.size(28), y: Theme.palette.isDark ? Theme.size(24) : Theme.size(16))
        .shadow(color: Theme.palette.confirmShadowClose, radius: Theme.size(4), y: Theme.size(2))
        .focusable(confirmation.field == nil)
        .focusEffectDisabled()
        .focused($holdsKeyboard)
        .onAppear {
            if confirmation.field == nil { holdsKeyboard = true } else { fieldFocused = true }
        }
        // A notice's OK is its safe answer too.
        .onKeyPress(.escape) {
            guard let safe = confirmation.answers.first(where: { $0.kind == .cancel || $0.kind == .ok }) else { return .ignored }
            answer(safe)
            return .handled
        }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
    }

    @ViewBuilder private func itemMark(_ mark: String) -> some View {
        switch mark {
        case "stop": Image("session-stop").resizable()
        case "arrow.right": Image("session-move").resizable()
        case "envelope": Image("session-envelope").resizable()
        case "server.rack": ComputerMark(os: "linux", size: 14)
        case "desktopcomputer": ComputerMark(os: "macos", size: 14)
        case "folder": Image(.archiveFolder).resizable().frame(width: Theme.size(14), height: Theme.size(14))
        case "arrow.triangle.branch": Image(.gitBranch).resizable().frame(width: Theme.size(14), height: Theme.size(14))
        case "terminal": Image(.archiveTerminal).resizable().frame(width: Theme.size(14), height: Theme.size(14))
        default: Image(systemName: mark).font(.system(size: Theme.size(12)))
        }
    }

    /// The sentence with its last two words held together, so its last line never holds one word alone.
    private func unwidowed(_ sentence: String) -> String {
        guard let last = sentence.lastIndex(of: " ") else { return sentence }
        return sentence.replacingCharacters(in: last...last, with: "\u{00A0}")
    }

    @ViewBuilder private func button(_ each: Confirmation.Answer) -> some View {
        // With a field, the plain answer is the one Return gives, and is drawn so.
        let takesReturn = each.kind == .ok || each.takesReturn || (each.kind == .plain && confirmation.field != nil)
        let blank = confirmation.field != nil && typed.trimmingCharacters(in: .whitespaces).isEmpty
        // Each key the card answers to is drawn on its answer: Esc on the safe one, Return on the one that takes it.
        let key: String? = each.kind == .cancel ? "Esc" : takesReturn ? "↩" : nil
        let face = ActionButton(
            title: each.title, key: key, prominent: takesReturn, destructive: each.kind == .destructive,
            id: each.id
        ) { answer(each) }
        .disabled((blank && each.kind != .cancel) || !each.enabled)
        if each.kind == .cancel {
            face.keyboardShortcut(.cancelAction)
        } else if takesReturn {
            face.keyboardShortcut(.defaultAction)
        } else {
            face
        }
    }
}

/// A card's text to read, whole and in code type, in a block that scrolls; where its end stands and where the block's
/// visible part ends are reported as each is measured, so an answer can wait for the end to have been on screen.
private struct BlockView: View {
    let block: Confirmation.Block
    private nonisolated static let space = "confirmation.block"

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text(block.text).font(Theme.code(12)).foregroundStyle(Theme.text)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Color.clear.frame(height: 1)
                    .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(Self.space)).maxY } action: {
                        block.end($0)
                    }
            }
            .padding(Theme.size(10))
        }
        .coordinateSpace(.named(Self.space))
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { block.viewport($0) }
        .frame(maxHeight: Theme.size(240))
        .background(Theme.code, in: RoundedRectangle(cornerRadius: Theme.size(6)))
        .opacity(block.dimmed ? Theme.disabledOpacity : 1)
        .accessibilityIdentifier("confirmation.block")
    }
}
