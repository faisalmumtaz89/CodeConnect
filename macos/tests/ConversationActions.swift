import AppKit
import CoreText
import SwiftUI
@testable import CodeConnect
@testable import CodeConnectKit

@main
struct ConversationActions {
    @MainActor static func main() throws {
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
        NSApp.accessibilitySetValue(true, forAttribute: .init(rawValue: "AXEnhancedUserInterface"))
        let table = column.scroll.documentView as! NSTableView
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 804, height: 800), styleMask: .borderless, backing: .buffered,
            defer: true)
        window.contentView = column.scroll
        column.scroll.layoutSubtreeIfNeeded()
        try checkFolding(column: column, table: table, model: model)

        let earlier = MacColumnLayout.Row(place: "earlier", height: 1, isTimeline: false)
        let row = MacColumnLayout.Row(place: "read", height: 40)
        var layout = MacColumnLayout(rows: [earlier, row], origin: 0, pane: 200)
        layout.left()
        let more = MacColumnLayout.Row(place: "reply", height: 190)
        layout.apply(.init(rows: [earlier, row, more]))
        let screenY = (layout.minY(of: row.place) ?? 0) - layout.origin
        print("Original row at \(screenY) after activity, expected 160")
        guard screenY == 160, !layout.following else { exit(EXIT_FAILURE) }

        checkCommentAcknowledgement(model: model)
        try checkOpeningNotices()
        checkReplyWrapping()
        checkReplySpacing()
        checkMessageSpacing(model: model)
        let messages = [
            TimelineItem(id: "prompt", seq: 7, date: .now, content: .userMessage("Hello")),
            TimelineItem(id: "reply", seq: 8, date: .now, content: .agentMessage("Hello")),
        ]
        column.show(
            messages, drawnThrough: 8, gap: nil, working: nil, model: model, machines: Machines(holding: model),
            folder: nil, openSession: OpenSession { _ in }, rowMenu: RowMenu(), edit: nil)
        let prompt = table.rect(ofRow: 1).height - 14
        let reply = table.rect(ofRow: 2).height - 14
        print("User bubble and one-line reply heights: \(prompt), \(reply)")
        guard abs(prompt - 41) < 0.01, abs(reply - 21) < 0.01 else { exit(EXIT_FAILURE) }
    }

    @MainActor private static func checkCommentAcknowledgement(model: AppModel) {
        let file = UnifiedDiff.parse("""
            diff --git a/file b/file
            --- a/file
            +++ b/file
            @@ -1 +1 @@
            -old
            +new
            @@ -20 +20 @@
            -one
            +two
            """).files[0]
        let actions = HunkActions(model: model, key: "comment")
        let ids = file.hunks.map { HunkActions.id(file: file, hunk: $0) }
        model.connection.simulateConnectedForTesting()
        model.connection.simulateCapabilitiesForTesting(Capabilities(canApproveReliably: true, sendText: true), minor: 89)
        var answer: CheckedContinuation<SendTextResult, Never>?
        model.connection.sendTextStub = { _, _ in await withCheckedContinuation { answer = $0 } }
        actions.commenting = ids[0]
        let view = FileDiffView(file: file).environment(actions).environment(RowMenu()).frame(width: 640, height: 560)
        let host = NSHostingView(rootView: ThemeRoot(content: view))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 640, height: 560),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        func settle() {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.25))
        }
        func editor(_ view: NSView) -> NSTextView? {
            if let field = view as? NSTextView, field.isEditable { return field }
            return view.subviews.lazy.compactMap { editor($0) }.first
        }
        settle()
        let field = editor(host)!
        window.makeFirstResponder(field)
        field.insertText("First", replacementRange: NSRange(location: 0, length: 0))
        settle()
        let enter = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                    windowNumber: window.windowNumber, context: nil, characters: "\r",
                                    charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)!
        window.sendEvent(enter)
        settle()
        precondition(answer != nil)
        actions.commenting = ids[1]
        settle()
        editor(host)?.insertText("Second", replacementRange: NSRange(location: 0, length: 0))
        settle()
        precondition(editor(host)?.string == "Second")
        answer?.resume(returning: .sent(matched: "ok"))
        settle()
        guard actions.sent == ids[0], actions.commenting == ids[1], editor(host)?.string == "Second",
              model.connection.sendTextIdentities.count == 1 else {
            print("FAIL: first comment acknowledged, second field lost")
            exit(EXIT_FAILURE)
        }
        print("PASS: the second comment stays open when the first lands")
    }

    private static func calls(_ count: Int) -> [TimelineItem] {
        (1...count).map { index in
            let path = "file-\(index)"
            let tool = ToolItem(
                toolUseID: "use-\(index)", name: "Read", argument: path, status: .succeeded, durationMS: 100,
                input: .object(["file_path": .string(path)]), output: "contents", isTruncated: false, category: .read)
            return TimelineItem(id: "call-\(index)", seq: UInt64(index), date: .now, content: .tool(tool))
        }
    }

    @MainActor private static func press(_ id: String, in table: NSTableView) {
        guard let element = ToolCallMeasure.elements(in: table)[id] else {
            print("No control \(id)")
            exit(EXIT_FAILURE)
        }
        _ = element.perform(NSSelectorFromString("accessibilityPerformPress"))
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
    }

    /// The rows between the paging row and the tail, and the controls they draw.
    @MainActor private static func state(_ table: NSTableView) -> (rows: Int, ids: Set<String>) {
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        // Opening a run grows the column below the reader, who scrolls down to read it.
        if let scroll = table.enclosingScrollView {
            scroll.contentView.scroll(to: NSPoint(x: 0, y: max(0, table.frame.height - scroll.contentView.bounds.height)))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        table.layoutSubtreeIfNeeded()
        return (table.numberOfRows - 2, Set(ToolCallMeasure.elements(in: table).keys))
    }

    @MainActor private static func expect(_ what: String, _ ok: Bool, _ ids: Set<String> = []) {
        print("\(ok ? "ok  " : "FAIL") \(what)")
        if !ok, !ids.isEmpty { print(ids.sorted()) }
        if !ok { exit(EXIT_FAILURE) }
    }

    @MainActor private static func checkFolding(column: ConversationColumn, table: NSTableView, model: AppModel) throws {
        func show(_ items: [TimelineItem]) {
            column.show(
                items, drawnThrough: UInt64(items.count), gap: nil, working: nil, model: model,
                machines: Machines(holding: model), folder: nil, openSession: OpenSession { _ in }, rowMenu: RowMenu(),
                edit: nil)
        }
        let group = "session.group.fold.tool.use-1", more = "session.group.more.fold.tool.use-1"
        show(calls(6))
        var now = state(table)
        expect("six consecutive Read calls draw one row (\(now.rows))", now.rows == 1 && now.ids.contains(group))
        press(group, in: table)
        now = state(table)
        expect("opened, six calls list their latest five under Show all 6 calls (\(now.rows))",
            now.rows == 7 && now.ids.contains(more) && now.ids.contains("session.tool.call-2")
                && !now.ids.contains("session.tool.call-1"), now.ids)
        press(group, in: table)
        expect("closed again, one row", state(table).rows == 1)

        show(calls(5))
        press(group, in: table)
        now = state(table)
        expect("five calls open to all five and no Show all row (\(now.rows))",
            now.rows == 6 && !now.ids.contains(more) && now.ids.contains("session.tool.call-1"), now.ids)
        press(group, in: table)

        show(calls(19))
        press(group, in: table)
        now = state(table)
        expect("nineteen calls open to a group row, Show all 19 calls and the latest five (\(now.rows))",
            now.rows == 7 && now.ids.contains(more) && now.ids.contains("session.tool.call-15")
                && !now.ids.contains("session.tool.call-14"))
        expect("the window row says Show all 19 calls", label(of: more, in: table) == "Show all 19 calls")
        press(more, in: table)
        now = state(table)
        expect("Show all lists the nineteen (\(now.rows))", now.rows == 21 && now.ids.contains("session.tool.call-1"))
        expect("the window row says Show fewer", label(of: more, in: table) == "Show fewer")
        press(group, in: table)
        press(group, in: table)
        now = state(table)
        expect("closing and opening resets to the latest five (\(now.rows))",
            now.rows == 7 && label(of: more, in: table) == "Show all 19 calls")
        press(group, in: table)
        show([])
    }

    @MainActor private static func label(of id: String, in table: NSTableView) -> String? {
        ToolCallMeasure.elements(in: table)[id].flatMap { ToolCallMeasure.attribute($0, "accessibilityLabel") as? String }
    }

    @MainActor private static func checkOpeningNotices() throws {
        for id in ["terminal-session", "session"] {
            let wire = """
                {"session_uid":"session","session_id":"\(id)","cwd":"/work","lifecycle":"live","link":"attached",
                 "last_seq":1,"created_at":"2026-01-01T00:00:00Z","updated_at":"2026-01-01T00:00:00Z","agent":"claude"}
                """
            let summary = try JSONDecoder().decode(SessionSummary.self, from: Data(wire.utf8))
            let started = id == summary.sessionUID ? "Session started" : "Session started at the computer"
            for (source, expected) in [("startup", started), ("resume", "Session resumed"), ("compact", "Conversation compacted")] {
                let hook = """
                    {"kind":"session_start","source":"hook","seq":1,"session_uid":"session","session_id":"\(id)",
                     "ts":"2026-01-01T00:00:00Z","payload":{"source":"\(source)"}}
                    """
                let event = try JSONDecoder().decode(Event.self, from: Data(hook.utf8))
                guard case .notice(let notice) = TimelineBuilder.opening(in: [event])?.content else { exit(EXIT_FAILURE) }
                let row = NoticeLine(start: notice, summary: summary, firstMessage: true)
                print("\(id) \(source): \(row.title), first-message hint \(row.firstMessage)")
                guard row.title == expected + " · Claude Code", row.firstMessage == (source == "startup")
                else { exit(EXIT_FAILURE) }
            }
        }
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

    @MainActor private static func checkMessageSpacing(model: AppModel) {
        let machines = Machines(holding: model)
        func growth<V: View>(_ content: (String) -> V) -> CGFloat {
            func height(words: Int) -> CGFloat {
                let text = Array(repeating: "**documentation.md**", count: words).joined(separator: " ")
                let view = content(text).environment(machines).frame(width: 200)
                return NSHostingController(rootView: view).sizeThatFits(in: CGSize(width: 200, height: 1000)).height
            }
            return height(words: 9) - height(words: 1)
        }
        let report = growth { text in
            ReportBox(report: .init(fromUID: "child", outcome: "finished", at: .now, text: text))
        }
        let receipt = growth { text in
            SentRow(mail: .init(messageID: "message", toUID: "child", toComputer: "test", toProject: nil,
                                text: text, state: .delivered, at: .now), here: nil, id: "sent")
        }
        print("Eight extra wrapped lines add \(report) pt to a report and \(receipt) pt to a sent message")
        guard [report, receipt].allSatisfy({ abs($0 - 8 * 21) < 0.5 }) else { exit(EXIT_FAILURE) }
    }

    @MainActor private static func checkReplySpacing() {
        let words = "First\n\nSecond\n\n### Heading\n\n- Outer\n  - Inner"
        let storage = NSTextStorage(attributedString: Prose.flow(AgentProse.segments(words), fileLinks: false))
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: 640, height: 1000))
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        var origins: [CGFloat] = []
        layout.enumerateLineFragments(forGlyphRange: layout.glyphRange(for: container)) { _, used, _, _, _ in
            origins.append(used.minY)
        }
        let expected: [CGFloat] = [0, 31, 64, 96, 127]
        print("Paragraph, heading and list origins: \(origins)")
        guard origins.count == expected.count, zip(origins, expected).allSatisfy({ abs($0 - $1) < 0.01 })
        else { exit(EXIT_FAILURE) }
        for (word, indent) in [("Outer", CGFloat(18)), ("Inner", CGFloat(36))] {
            let start = (storage.string as NSString).range(of: word).location
            let x = layout.location(forGlyphAt: layout.glyphIndexForCharacter(at: start)).x
            guard abs(x - indent) < 0.01 else { exit(EXIT_FAILURE) }
        }
        storage.setAttributedString(Prose.flow(AgentProse.segments("9. Nine\n10. Ten\n100. Hundred"), fileLinks: false))
        for (number, word) in [("9.", "Nine"), ("10.", "Ten"), ("100.", "Hundred")] {
            func glyph(_ of: String) -> NSRange {
                layout.glyphRange(
                    forCharacterRange: (storage.string as NSString).range(of: of), actualCharacterRange: nil)
            }
            let marker = layout.boundingRect(forGlyphRange: glyph(number), in: container)
            let words = layout.boundingRect(forGlyphRange: glyph(word), in: container)
            print("\(number) ends at \(marker.maxX), its words start at \(words.minX)")
            guard abs(marker.midY - words.midY) < 1, words.minX - marker.maxX > 4.5 else { exit(EXIT_FAILURE) }
        }
    }
}
