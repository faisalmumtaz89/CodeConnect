import AppKit
import SwiftUI
@testable import CodeConnect
@testable import CodeConnectKit

// The folded run's controls, found and pressed as VoiceOver and the keyboard's Space and Return reach them (a press), without
// ordering a window onto the screen: the group row, the Show all row and each call are separate controls, in that order,
// each acting on itself.
@main
struct ConversationCalls {
    @MainActor static func main() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        NSApp.accessibilitySetValue(true, forAttribute: .init(rawValue: "AXEnhancedUserInterface"))
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let model = AppModel(pairing: PairingStore(ephemeral: true), cache: EventCache(root: root),
                             relayEnrollment: RelayEnrollment(installID: "calls-test"))
        let column = ConversationColumn(model: model, key: "session", tail: Tail(), latest: Latest(),
                                        metricsVersion: 0, agentsShown: true, isDark: true, increasedContrast: false)
        defer { column.detach() }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 804, height: 900),
                                 styleMask: [.titled], backing: .buffered, defer: true)
        window.contentView = column.scroll
        let table = column.scroll.documentView as! NSTableView
        column.scroll.layoutSubtreeIfNeeded()
        let items = ToolCallBoards.nineteen
        column.show(items, drawnThrough: 19, gap: nil, working: nil, model: model, machines: Machines(holding: model),
                    folder: nil, openSession: OpenSession { _ in }, rowMenu: RowMenu(), edit: nil)
        let group = "session.group.fold.tool.n-1", more = "session.group.more.fold.tool.n-1"
        let last = "session.tool.n-19", first = "session.tool.n-15"

        func settle() {
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            table.scrollToEndOfDocument(nil)
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            table.layoutSubtreeIfNeeded()
        }
        func element(_ id: String) -> NSObject? { ToolCallMeasure.elements(in: table)[id] }
        func value(_ id: String) -> String? {
            element(id).flatMap { ToolCallMeasure.attribute($0, "accessibilityValue") as? String }
        }
        func label(_ id: String) -> String? {
            element(id).flatMap { ToolCallMeasure.attribute($0, "accessibilityLabel") as? String }
        }
        func expanded(_ id: String) -> Bool? { (element(id) as? NSAccessibilityProtocol)?.isAccessibilityExpanded() }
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
        settle()
        expect("the group is a control named by its sentence, its failure its value, collapsed",
               label(group) == "Read 9 files, searched 2 times, ran 3 commands, and edited 5 files"
                   && value(group) == "1 failed" && expanded(group) == false)
        press(group)
        expect("the open group is expanded", expanded(group) == true)

        // Reading order: the group, then Show all, then the calls, each its own control.
        var order: [String] = []
        for row in 0..<table.numberOfRows {
            guard let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) else { continue }
            let ids = ToolCallMeasure.elements(in: cell).keys.filter { $0.hasPrefix("session.group.") || $0.hasPrefix("session.tool.") }
            order += ids.sorted()
        }
        expect("controls stand in order: group, Show all, then the latest five calls (\(order))",
               order == [group, more] + (15...19).map { "session.tool.n-\($0)" })
        expect("the window row is named by its words", label(more) == "Show all 19 calls")
        expect("a call is named by its words, collapsed",
               label(last)?.hasPrefix("Ran swift test") == true && expanded(last) == false)

        // Each control acts on itself.
        press(more)
        expect("Show all changes the list, not the group", label(more) == "Show fewer" && expanded(group) == true)
        press(last)
        expect("a call opens itself, and leaves the group and the window as they were",
               expanded(last) == true && expanded(group) == true && label(more) == "Show fewer")
        press(last)
        press(group)
        expect("the group closes alone, to one row", table.numberOfRows - 2 == 1 && expanded(group) == false)
        press(group)
        expect("and opens again where it was, its list back to the latest five",
               expanded(group) == true && label(more) == "Show all 19 calls" && element(first) != nil)

        // A call the reader keeps open outside the latest five: closing the group takes the window back to five, and
        // the call stays open for Show all.
        let oldest = "session.tool.n-1"
        press(more)
        press(oldest)
        expect("the oldest call opens while every call is listed", expanded(oldest) == true)
        press(group)
        press(group)
        expect("a reopened group lists the latest five with Show all, though the oldest call is still open",
               expanded(group) == true && label(more) == "Show all 19 calls" && element(oldest) == nil
                   && table.numberOfRows - 2 == 7)
        press(more)
        expect("Show all brings the open call back open", expanded(oldest) == true && label(more) == "Show fewer")
        print("Group, Show all and call controls passed")
        measureLiveWorkload(column: column, table: table, window: window, model: model)
    }

    /// 3,000 mixed items ending in one live group: what a second of the live clock costs the column, against what a
    /// fold of the whole timeline costs.
    @MainActor private static func measureLiveWorkload(
        column: ConversationColumn, table: NSTableView, window: NSWindow, model: AppModel
    ) {
        let now = Date.now
        var items: [TimelineItem] = []
        var seq: UInt64 = 1
        func add(_ content: TimelineItem.Content) {
            items.append(TimelineItem(id: "w-\(seq)", seq: seq, date: now.addingTimeInterval(-10_000 + Double(seq)), content: content))
            seq += 1
        }
        while items.count < 2_900 {
            add(.userMessage("Request \(seq)"))
            add(.agentMessage("Reply \(seq)"))
            for call in ToolCallBoards.nineteen.prefix(6) {
                guard case .tool(var tool) = call.content else { continue }
                tool.toolUseID = "w-\(seq)"
                add(.tool(tool))
            }
            add(.agentMessage("Done \(seq)"))
        }
        for call in ToolCallBoards.eightCalls(now: now, live: true) {
            guard case .tool(var tool) = call.content else { continue }
            tool.toolUseID = "w-\(seq)"
            add(.tool(tool))
        }
        func show() {
            column.show(
                items, drawnThrough: seq, gap: nil, working: WorkingLine(since: now), model: model,
                machines: Machines(holding: model), folder: nil, openSession: OpenSession { _ in }, rowMenu: RowMenu(),
                edit: nil)
        }
        func millis(_ work: () -> Void) -> Double {
            let start = ContinuousClock.now
            work()
            return Double((ContinuousClock.now - start).components.attoseconds) / 1e15
                + Double((ContinuousClock.now - start).components.seconds) * 1000
        }
        func cpu() -> Double {
            var usage = rusage()
            getrusage(RUSAGE_SELF, &usage)
            let time = { (t: timeval) in Double(t.tv_sec) * 1000 + Double(t.tv_usec) / 1000 }
            return time(usage.ru_utime) + time(usage.ru_stime)
        }
        let first = millis { show() }
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        table.scrollToEndOfDocument(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        table.layoutSubtreeIfNeeded()
        let again = millis { show() }
        func cells() -> [ObjectIdentifier] {
            (0..<table.numberOfRows).compactMap { table.view(atColumn: 0, row: $0, makeIfNecessary: false).map(ObjectIdentifier.init) }
        }
        let liveRow = table.numberOfRows - 2
        func picture() -> Data {
            guard let cell = table.view(atColumn: 0, row: liveRow, makeIfNecessary: false) else { return Data() }
            return ToolCallMeasure.snapshot(cell).representation(using: .png, properties: [:])!
        }
        let before = cells(), pictureBefore = picture(), cpuBefore = cpu()
        RunLoop.main.run(until: Date().addingTimeInterval(4.2))
        let spent = cpu() - cpuBefore
        let replaced = Set(before).symmetricDifference(Set(cells())).count
        print("3,000 items (\(items.count) rows, \(table.numberOfRows) table rows), one live group")
        print(String(format: "  first show (fold + measure near rows): %.1f ms; the same items shown again: %.1f ms", first, again))
        print(String(format: "  4.2 s of live clock: %.1f ms of CPU (%.1f ms a second), cells replaced: %d, timer drawn again: %@",
                     spent, spent / 4.2, replaced, picture() != pictureBefore ? "yes" : "no"))
        if replaced != 0 || picture() == pictureBefore || spent / 4.2 > again { exit(EXIT_FAILURE) }
    }
}
