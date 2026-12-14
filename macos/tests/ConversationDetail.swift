import AppKit
import SwiftUI
@testable import CodeConnect
@testable import CodeConnectKit

// An opened call's detail, found and pressed as VoiceOver and the keyboard's Space and Return reach it: the call, "Show N
// more lines" and "Raw input" are separate controls with their own identifiers; opening and expanding keep the reader's
// row where it was; a line longer than the column never wraps; the detail is built when a call is opened, once.
@main
struct ConversationDetail {
    @MainActor static func main() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        NSApp.accessibilitySetValue(true, forAttribute: .init(rawValue: "AXEnhancedUserInterface"))
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let model = AppModel(pairing: PairingStore(ephemeral: true), cache: EventCache(root: root),
                             relayEnrollment: RelayEnrollment(installID: "detail-test"))
        let column = ConversationColumn(model: model, key: "session", tail: Tail(), latest: Latest(),
                                        metricsVersion: 0, agentsShown: true, isDark: true, increasedContrast: false)
        defer { column.detach() }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 804, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: true)
        window.contentView = column.scroll
        let table = column.scroll.documentView as! NSTableView
        column.scroll.layoutSubtreeIfNeeded()

        let big = ToolCallBoards.largeDiff
        var wide = ToolCallBoards.opened[2]
        wide.toolUseID = "wide"
        wide.output = String(repeating: "wide output ", count: 80) + "\nsecond line"
        var narrow = ToolCallBoards.opened[2]
        narrow.toolUseID = "narrow"
        var items: [TimelineItem] = []
        func add(_ content: TimelineItem.Content) {
            let seq = UInt64(items.count + 1)
            let id: String
            if case .tool(let tool) = content { id = tool.toolUseID ?? "t\(seq)" } else { id = "m\(seq)" }
            items.append(TimelineItem(id: id, seq: seq, date: Date(timeIntervalSince1970: 1_800_000_000 + Double(seq)), content: content))
        }
        for index in 0..<10 { add(.agentMessage("Reply \(index) " + String(repeating: "words ", count: 40))) }
        add(.tool(big))
        for index in 0..<4 { add(.agentMessage("Between \(index) " + String(repeating: "words ", count: 40))) }
        add(.tool(wide))
        add(.agentMessage("After the wide one."))
        add(.tool(narrow))
        for index in 0..<10 { add(.agentMessage("Reply \(index + 10) " + String(repeating: "words ", count: 40))) }
        column.show(items, drawnThrough: UInt64(items.count + 1), gap: nil, working: nil, model: model,
                    machines: Machines(holding: model), folder: nil, openSession: OpenSession { _ in },
                    rowMenu: RowMenu(), edit: nil)

        func settle() {
            RunLoop.main.run(until: Date().addingTimeInterval(0.5))
            table.layoutSubtreeIfNeeded()
        }
        func element(_ id: String) -> NSObject? { ToolCallMeasure.elements(in: table)[id] }
        func attribute(_ id: String, _ name: String) -> String? {
            element(id).flatMap { ToolCallMeasure.attribute($0, name) as? String }
        }
        func press(_ id: String) {
            guard let target = element(id) else { fail("no control \(id)") }
            _ = target.perform(NSSelectorFromString("accessibilityPerformPress"))
            settle()
        }
        func fail(_ what: String) -> Never {
            print("FAIL \(what)")
            exit(EXIT_FAILURE)
        }
        func expect(_ what: String, _ ok: Bool) {
            print("\(ok ? "ok  " : "FAIL") \(what)")
            if !ok { exit(EXIT_FAILURE) }
        }
        /// The table row whose cell holds the control `id`.
        func row(of id: String) -> Int {
            for row in 0..<table.numberOfRows {
                if let cell = table.view(atColumn: 0, row: row, makeIfNecessary: true),
                    ToolCallMeasure.elements(in: cell)[id] != nil { return row }
            }
            fail("no row holds \(id)")
        }
        func labels() -> [String] {
            var found: [String] = []
            ToolCallMeasure.walk(table) { object in
                for name in ["accessibilityLabel", "accessibilityValue", "accessibilityTitle"] {
                    if let text = ToolCallMeasure.attribute(object, name) as? String { found.append(text) }
                }
            }
            return found
        }
        let clip = column.scroll.contentView
        func place(of id: String) -> CGFloat { table.rect(ofRow: row(of: id)).minY - clip.bounds.origin.y }
        func height(of id: String) -> CGFloat { table.rect(ofRow: row(of: id)).height }
        let scale = Theme.size(1)
        /// The text views a drag can select in below the element `id`: what `.textSelection(.enabled)` puts there.
        func selectable(in id: String) -> Int {
            func count(_ object: NSObject) -> Int {
                let own = String(describing: type(of: object)).contains("TextInteraction") ? 1 : 0
                return own + (ToolCallMeasure.attribute(object, "accessibilityChildren") as? [NSObject] ?? []).reduce(0) { $0 + count($1) }
            }
            return element(id).map(count) ?? 0
        }

        /// The text views a drag selects in, below the table, and the text ⌘C copies from one with all of it selected.
        func selectables() -> [NSTextView] {
            var found: [NSTextView] = []
            func walk(_ view: NSView) {
                if let text = view as? NSTextView, text.isSelectable, !text.isEditable { found.append(text) }
                view.subviews.forEach(walk)
            }
            walk(table)
            return found
        }
        func copied(_ view: NSTextView) -> String {
            view.selectAll(nil)
            return (view.string as NSString).substring(with: view.selectedRange())
        }
        func copies(containing words: String) -> [String] { selectables().map(copied).filter { $0.contains(words) } }

        let call = "session.tool.large-edit", more = "session.tool.more.large-edit", raw = "session.tool.raw.large-edit"
        let detail = "session.tool.detail.large-edit"
        settle()
        expect("a closed call has no detail and no controls beyond itself",
               element(detail) == nil && element(more) == nil && element(raw) == nil)

        // The reader is reading the call: it stands 120 pt below the top of the pane.
        let closed = height(of: call)
        clip.scroll(to: NSPoint(x: 0, y: table.rect(ofRow: row(of: call)).minY - 120))
        column.scroll.reflectScrolledClipView(clip)
        settle()
        let placed = place(of: call)
        press(call)
        let opened = height(of: call)
        let diff = copies(containing: "List(groups) { group in")
        expect("the opened call's lines are selected as text: the diff copies whole, without its numbers or marks (\(diff.count) text views)",
               diff.count == 1 && diff[0].hasPrefix("        List(sessions) { row in\n        List(groups) { group in\n")
                   && !diff[0].contains("\u{2026}") && diff[0].split(separator: "\n").count == 40)
        expect("opening shows the detail, Show 498 more lines and Raw input as three controls",
               (element(call) as? NSAccessibilityProtocol)?.isAccessibilityExpanded() == true && element(detail) != nil
                   && attribute(more, "accessibilityLabel") == "Show 498 more lines"
                   && attribute(raw, "accessibilityLabel") == "Raw input")
        expect("the call opens 40 lines of 17 pt, the footer and its controls (\(opened - closed) pt taller)",
               opened - closed > 40 * 17 * scale && opened - closed < 40 * 17 * scale + 90 * scale)
        expect("the reader's row stays where it was when the call opens (\(placed) before, \(place(of: call)) after)",
               abs(place(of: call) - placed) < 0.5)

        press(more)
        let expanded = height(of: call)
        expect("Show 498 more lines expands in place by exactly 498 lines of 17 pt (\(expanded - opened) pt)",
               abs((expanded - opened) - 498 * 17 * scale) < 24 * scale && element(more) == nil)
        expect("the reader's row stays where it was when the lines expand (\(place(of: call)))",
               abs(place(of: call) - placed) < 0.5)

        press(raw)
        let input = copies(containing: "\"file_path\"")
        expect("the raw input's lines are selected as text too (\(input.count) text views)", input.count == 1 && !input[0].contains("\u{2026}"))
        expect("Raw input shows the call's input in place of its lines, with its own heading",
               element(raw) == nil && element(more) == nil && labels().contains("Raw input")
                   && height(of: call) < opened)
        expect("the reader's row stays where it was when the raw input shows (\(place(of: call)))",
               abs(place(of: call) - placed) < 0.5)

        press(call)
        expect("closing the call closes its detail", element(detail) == nil && height(of: call) == closed)
        press(call)
        expect("opening it again starts at its first 40 lines",
               attribute(more, "accessibilityLabel") == "Show 498 more lines" && abs(height(of: call) - opened) < 0.5)

        // A line longer than the column is cut by a fade, never wrapped.
        for id in ["session.tool.wide", "session.tool.narrow"] {
            for row in 0..<table.numberOfRows where element(id) == nil {
                table.scrollRowToVisible(row)
                RunLoop.main.run(until: Date().addingTimeInterval(0.15))
            }
            press(id)
        }
        let wideCopy = copies(containing: "wide output")
        expect("a line longer than the column copies whole, not cut where it fades (\(wideCopy.first?.count ?? 0) characters)",
               wideCopy.count == 1 && wideCopy[0] == String(repeating: "wide output ", count: 80) + "\nsecond line")
        expect("a line longer than the column takes no more height than a short one (\(height(of: "session.tool.wide")) and \(height(of: "session.tool.narrow")))",
               abs(height(of: "session.tool.wide") - height(of: "session.tool.narrow")) < 0.5)

        // A reader at the foot of the column, which follows its end, opens the last call: the call stays under their
        // eyes and grows below.
        var last = ToolCallBoards.largeDiff
        last.toolUseID = "last-edit"
        items = []
        for index in 0..<8 { add(.agentMessage("Earlier \(index) " + String(repeating: "words ", count: 40))) }
        add(.tool(last))
        column.show(items, drawnThrough: UInt64(items.count + 1), gap: nil, working: nil, model: model,
                    machines: Machines(holding: model), folder: nil, openSession: OpenSession { _ in },
                    rowMenu: RowMenu(), edit: nil)
        settle()
        table.scrollToEndOfDocument(nil)
        settle()
        let foot = "session.tool.last-edit"
        let atFoot = place(of: foot)
        press(foot)
        expect("a call at the foot of a following column stays under the reader's eyes when it opens (\(atFoot) before, \(place(of: foot)) after)",
               abs(place(of: foot) - atFoot) < 0.5 && place(of: foot) < clip.bounds.height)
        press("session.tool.more.last-edit")
        expect("and when its lines expand (\(place(of: foot)))", abs(place(of: foot) - atFoot) < 0.5)

        // A plan opens to its steps, each read with where it stands.
        var plan = ToolCallBoards.openedOthers[3]
        plan.toolUseID = "plan"
        items = []
        add(.tool(plan))
        column.show(items, drawnThrough: UInt64(items.count + 1), gap: nil, working: nil, model: model,
                    machines: Machines(holding: model), folder: nil, openSession: OpenSession { _ in },
                    rowMenu: RowMenu(), edit: nil)
        settle()
        press("session.tool.plan")
        let steps = labels().filter { $0.hasPrefix("Done, ") || $0.hasPrefix("In progress, ") || $0.hasPrefix("Not done, ") }
        expect("an opened plan reads its five steps in order, each with its state (\(steps))",
               steps == ["Done, Read the sidebar and its model", "Done, Group sessions by project", "Done, Keep rows 2pt apart",
                         "In progress, Test the sidebar", "Not done, Update the screenshots"])

        // A subagent's answer wraps and is selected as text, and so is the footer under it.
        var agent = ToolCallBoards.openedOthers[2]
        agent.toolUseID = "agent"
        items = []
        add(.tool(agent))
        column.show(items, drawnThrough: UInt64(items.count + 1), gap: nil, working: nil, model: model,
                    machines: Machines(holding: model), folder: nil, openSession: OpenSession { _ in },
                    rowMenu: RowMenu(), edit: nil)
        settle()
        press("session.tool.agent")
        expect("a subagent's answer and its footer are selectable text (\(selectable(in: "session.tool.detail.agent")) text views)",
               selectable(in: "session.tool.detail.agent") == 2)

        // Show more draws thousands of lines in a moment: a 3,000-line output expands in under half a second.
        for count in [538, 3000] {
            var long = ToolCallBoards.opened[2]
            long.toolUseID = "long\(count)"
            long.output = (1...count).map { "output line \($0)" }.joined(separator: "\n")
            items = []
            add(.tool(long))
            column.show(items, drawnThrough: UInt64(items.count + 1), gap: nil, working: nil, model: model,
                        machines: Machines(holding: model), folder: nil, openSession: OpenSession { _ in },
                        rowMenu: RowMenu(), edit: nil)
            settle()
            press("session.tool.long\(count)")
            let started = Date()
            guard let more = element("session.tool.more.long\(count)") else { fail("no Show more for \(count) lines") }
            _ = more.perform(NSSelectorFromString("accessibilityPerformPress"))
            table.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            table.layoutSubtreeIfNeeded()
            let took = Date().timeIntervalSince(started)
            expect("Show more draws \(count) lines in \(took) s (under 0.5 s)", took < 0.5)
        }

        // The detail is built when a call is opened and held for it.
        let openings = RowOpenings()
        var builds = 0
        func build(_ tool: ToolItem) -> ToolDetail {
            builds += 1
            return ToolDetail(tool)
        }
        let first = openings.detail(for: big, build: build)
        let second = openings.detail(for: big, build: build)
        expect("a call's detail is built once however often it is drawn (\(builds) builds)", builds == 1 && first == second)
        var grown = big
        grown.output = "changed"
        _ = openings.detail(for: grown, build: build)
        expect("a call that changed while open is built again (\(builds) builds)", builds == 2)
        print("Detail controls, reader's place, expansion and one build passed")
    }
}
