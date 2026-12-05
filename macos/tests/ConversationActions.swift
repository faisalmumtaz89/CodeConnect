import AppKit
import CoreText
@testable import CodeConnect
@testable import CodeConnectKit

@main
struct ConversationActions {
    @MainActor static func main() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        CTFontManagerRegisterFontsForURL(URL(fileURLWithPath: CommandLine.arguments[2]) as CFURL, .process, nil)
        AppearanceStore.shared.configure(defaults: nil, systemIsDark: true)
        let model = AppModel(
            pairing: PairingStore(ephemeral: true),
            cache: EventCache(root: URL(fileURLWithPath: CommandLine.arguments[1])),
            relayEnrollment: RelayEnrollment(installID: "test"))
        let column = ConversationColumn(
            model: model, key: "session", tail: Tail(), latest: Latest(), metricsVersion: 0,
            agentsShown: true, isDark: true, increasedContrast: false)
        defer { column.detach() }
        let calls = (1...6).map { index in
            let path = "file-\(index)"
            let tool = ToolItem(
                toolUseID: "use-\(index)", name: "Read", argument: path, status: .succeeded, durationMS: 100,
                input: .object(["file_path": .string(path)]), output: "contents", isTruncated: false, category: .read)
            return TimelineItem(id: "call-\(index)", seq: UInt64(index), date: .now, content: .tool(tool))
        }
        column.show(
            calls, drawnThrough: 6, gap: nil, working: nil, model: model, machines: Machines(holding: model),
            folder: nil, openSession: OpenSession { _ in }, rowMenu: RowMenu(), edit: nil)
        let table = column.scroll.documentView as! NSTableView
        let actions = table.numberOfRows - 2 // The paging row and the tail surround the calls.
        print("\(actions) action rows for \(calls.count) calls")
        if actions != calls.count { exit(EXIT_FAILURE) }

        let earlier = MacColumnLayout.Row(place: "earlier", height: 1, isTimeline: false)
        let row = MacColumnLayout.Row(place: "read", height: 40)
        var layout = MacColumnLayout(rows: [earlier, row], origin: 0, pane: 200)
        layout.left()
        let more = MacColumnLayout.Row(place: "reply", height: 190)
        layout.apply(.init(rows: [earlier, row, more]))
        let screenY = (layout.minY(of: row.place) ?? 0) - layout.origin
        print("Original row at \(screenY) after activity, expected 160")
        guard screenY == 160, !layout.following else { exit(EXIT_FAILURE) }

        checkReplyWrapping()
    }

    @MainActor private static func checkReplyWrapping() {
        let text = "Done. Each ring in the reply bar now says when its window resets (`resets in 2h 48m`) from the Kit’s `Format.resetsIn`, the same rule the iPhone uses. 14 tests pass; the iPhone strip only changed its import."
        let storage = NSTextStorage(attributedString: Prose.flow(AgentProse.segments(text), fileLinks: false))
        let container = NSTextContainer(size: CGSize(width: 640, height: 1000))
        container.lineFragmentPadding = 0
        let layout = NSLayoutManager()
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        var lines: [String] = []
        layout.enumerateLineFragments(forGlyphRange: layout.glyphRange(for: container)) { _, _, _, range, _ in
            let characters = layout.characterRange(forGlyphRange: range, actualGlyphRange: nil)
            lines.append((storage.string as NSString).substring(with: characters))
        }
        print("Reply wraps into \(lines.count) lines in the 640 pt column")
        guard lines.count == 3, lines.last == "import.", lines.joined() == text.replacingOccurrences(of: "`", with: "")
        else { exit(EXIT_FAILURE) }
    }
}
