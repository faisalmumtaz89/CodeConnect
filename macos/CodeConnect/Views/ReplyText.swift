import AppKit
import CodeConnectKit
import SwiftUI
import UniformTypeIdentifiers

/// A flow of the agent's words, every heading, paragraph and list between its code blocks and tables, as one read-only
/// AppKit text: a drag selects across all of it and ⌘C copies it, as in any Mac app. Its links open on a click
/// (`ReplyLinks`). TextKit 1, so the height the column is told is the one the text lays out at.
struct ReplyText: NSViewRepresentable {
    /// Built by `Prose` in its body, so a change of theme or reading size builds it again.
    let string: NSAttributedString
    /// The session's folder when it runs on this Mac, where its file links open from; nil leaves only web links.
    let folder: String?
    var recipient: String?
    var idealWidth: CGFloat?

    func makeCoordinator() -> ReplyLinks { ReplyLinks() }

    func makeNSView(context: Context) -> ReplyTextView {
        let view = ReplyTextView(usingTextLayoutManager: false)
        view.textContainer?.replaceLayoutManager(ReplyLayout())
        view.isEditable = false
        view.isSelectable = true
        view.drawsBackground = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = true
        view.isVerticallyResizable = false
        view.isHorizontallyResizable = false
        view.delegate = context.coordinator
        return view
    }

    func updateNSView(_ view: ReplyTextView, context: Context) {
        view.recipient = recipient
        view.openSession = context.environment.openSession
        context.coordinator.folder = folder
        view.linkTextAttributes = [
            .foregroundColor: NSColor(Theme.link), .underlineStyle: NSUnderlineStyle.single.rawValue,
            .cursor: NSCursor.pointingHand,
        ]
        guard view.textStorage?.isEqual(to: string) != true else { return }
        view.textStorage?.setAttributedString(string)
    }

    /// The text laid out at the width offered, held to the reading measure, by a layout manager of its own.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ReplyTextView, context: Context) -> CGSize? {
        let width = min(proposal.width ?? idealWidth ?? Prose.measure, Prose.measure)
        let storage = NSTextStorage(attributedString: string)
        let container = NSTextContainer(size: CGSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        let layout = NSLayoutManager()
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        layout.ensureLayout(for: container)
        return CGSize(width: width, height: layout.usedRect(for: container).height)
    }
}

/// The text view takes pointer events inside a receipt's button. A drag still belongs to text selection,
/// and TextKit keeps its own links. A single click elsewhere follows the receipt.
final class ReplyTextView: NSTextView {
    var recipient: String?

    /// A panel or card drawn over the conversation (the model picker, a mode menu, the hand-off card) is SwiftUI in the
    /// same window, so AppKit still counts the pointer as inside this text view, and TextKit sets its I-beam on every move
    /// over the panel's own pointing hand. The text takes the pointer only where it is what a click would land on.
    override func mouseMoved(with event: NSEvent) { if isUnderPointer(event) { super.mouseMoved(with: event) } }

    override func mouseEntered(with event: NSEvent) { if isUnderPointer(event) { super.mouseEntered(with: event) } }

    private func isUnderPointer(_ event: NSEvent) -> Bool {
        guard let content = window?.contentView, let frame = content.superview else { return true }
        let hit = content.hitTest(frame.convert(event.locationInWindow, from: nil))
        return hit === self || hit?.isDescendant(of: self) == true
    }

    var openSession: OpenSession?
    private var followedLink = false

    override func clicked(onLink link: Any, at charIndex: Int) {
        followedLink = true
        super.clicked(onLink: link, at: charIndex)
    }

    override func mouseDown(with event: NSEvent) {
        guard let recipient else {
            super.mouseDown(with: event)
            return
        }
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(followReceipt), object: recipient)
        followedLink = false
        super.mouseDown(with: event)
        guard !followedLink, event.clickCount == 1, selectedRange().length == 0,
            event.modifierFlags.intersection([.shift, .command, .option, .control]).isEmpty,
            let up = window?.currentEvent, up.type == .leftMouseUp,
            bounds.contains(convert(up.locationInWindow, from: nil))
        else { return }
        // Leave a second click with TextKit so a double-click can select a word.
        perform(#selector(followReceipt), with: recipient, afterDelay: NSEvent.doubleClickInterval)
    }

    @objc private func followReceipt(_ target: String) {
        if window != nil, recipient == target { openSession?(target) }
    }
}

/// The ground of inline code, drawn here because TextKit extends a multiline background through the margins at a wrap:
/// each fragment has its own, round, with the same room before the code as after it, and a little lower than its line
/// where the line is taller than the code (in a table's cell it is not).
final class ReplyLayout: NSLayoutManager {
    static let codeGround = NSAttributedString.Key("CodeConnect.inlineCodeGround")

    override func drawBackground(forGlyphRange glyphs: NSRange, at origin: NSPoint) {
        let characters = characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        textStorage?.enumerateAttribute(Self.codeGround, in: characters) { value, range, _ in
            guard let color = value as? NSColor,
                let face = textStorage?.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont
            else { return }
            let letters = defaultLineHeight(for: face)
            let code = NSIntersectionRange(glyphs, glyphRange(forCharacterRange: range, actualCharacterRange: nil))
            enumerateLineFragments(forGlyphRange: code) { _, _, container, line, _ in
                self.enumerateEnclosingRects(
                    forGlyphRange: NSIntersectionRange(line, code),
                    withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: container
                ) { rect, _ in
                    color.setFill()
                    let left = max(0, rect.minX - Theme.size(3))
                    let ground = NSRect(x: left, y: rect.minY, width: rect.maxX - left, height: rect.height)
                        .insetBy(dx: 0, dy: min(Theme.size(1), max(0, rect.height - letters) / 2))
                        .offsetBy(dx: origin.x, dy: origin.y)
                    NSBezierPath(roundedRect: ground, xRadius: Theme.size(4), yRadius: Theme.size(4)).fill()
                }
            }
        }
        super.drawBackground(forGlyphRange: glyphs, at: origin)
    }
}

extension EnvironmentValues {
    /// The session's folder when it runs on this Mac (`Conversation`), for its replies' file links; nil otherwise.
    @Entry var replyFolder: String?
}

/// A click on a reply's link: a web page in the browser; a file of a session on this Mac, checked as it is clicked
/// (`AgentLink.click`), opened, or shown in Finder, never run; a beep for one that is gone.
@MainActor
final class ReplyLinks: NSObject, NSTextViewDelegate {
    var folder: String?
    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        guard let url = (link as? URL) ?? (link as? String).flatMap(URL.init(string:)) else { return true }
        switch AgentLink.target(url, fileLinks: folder != nil) {
        case .web(let page)?:
            Self.act("open", page) { NSWorkspace.shared.open(page) }
        case .file(let path)?:
            guard let folder else { return true }
            let file = URL(fileURLWithPath: path, relativeTo: URL(fileURLWithPath: folder, isDirectory: true))
                .standardizedFileURL.resolvingSymlinksInPath()
            var isDirectory: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: file.path, isDirectory: &isDirectory)
            let click = AgentLink.click(
                exists: exists, isDirectory: isDirectory.boolValue,
                isPackage: NSWorkspace.shared.isFilePackage(atPath: file.path),
                isExecutable: FileManager.default.isExecutableFile(atPath: file.path),
                type: (try? file.resourceValues(forKeys: [.contentTypeKey]))?.contentType)
            switch click {
            case .open: Self.act("open", file) { NSWorkspace.shared.open(file) }
            case .reveal: Self.act("reveal", file) { NSWorkspace.shared.activateFileViewerSelecting([file]) }
            case .missing: Self.act("beep", file) { NSSound.beep() }
            }
        case nil:
            break
        }
        return true
    }

    /// Does `deed`; in a test launch with `-CC_LINK_LOG <file>`, writes what it would do there instead.
    private static func act(_ word: String, _ url: URL, _ deed: () -> Void) {
        #if DEBUG
            if let log = UserDefaults.standard.string(forKey: "CC_LINK_LOG") {
                let line = Data("\(word) \(url.absoluteString)\n".utf8)
                if let handle = FileHandle(forWritingAtPath: log) {
                    handle.seekToEndOfFile()
                    handle.write(line)
                    try? handle.close()
                } else {
                    FileManager.default.createFile(atPath: log, contents: line)
                }
                return
            }
        #endif
        deed()
    }
}
