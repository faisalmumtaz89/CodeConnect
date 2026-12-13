import SwiftUI
import UIKit
import Vision
import XCTest

@testable import CodeConnect
@testable import CodeConnectKit

/// The conversation's tool calls as the iPhone draws them (`CallLine`, `GroupLine`, `WindowLine`), measured on a real
/// screen: every line is a 44-point target, VoiceOver reads each once with its state, a group's sentence wraps and
/// keeps every word, a call takes two lines at the accessibility sizes, and a tick of the clock redraws only a timer.
@MainActor
final class ToolCallRowsTests: XCTestCase {
    // MARK: A screen to draw on

    /// What VoiceOver stops on, and what the pixels show.
    private struct Shown {
        struct Stop {
            let label: String
            let value: String
            let identifier: String
            let frame: CGRect
        }
        var stops: [Stop]
        /// Each line of text the pixels hold, top to bottom, with its box as a fraction of the window's height (0 at
        /// the top).
        var lines: [(text: String, top: CGFloat)]
        var drawn: String { lines.map(\.text).joined(separator: " ") }
    }

    private func setAccessibility(_ enabled: Bool) throws {
        typealias Enable = @convention(c) (Int32) -> Void
        let library = try XCTUnwrap(dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW))
        let symbol = try XCTUnwrap(dlsym(library, "_AXSApplicationAccessibilitySetEnabled"))
        unsafeBitCast(symbol, to: Enable.self)(enabled ? 1 : 0)
    }

    private func stops(in object: NSObject) -> [NSObject] {
        if object.accessibilityElementsHidden { return [] }
        if object.isAccessibilityElement { return [object] }
        let count = object.accessibilityElementCount()
        let children: [NSObject]
        if let elements = object.accessibilityElements as? [NSObject], !elements.isEmpty {
            children = elements
        } else if count > 0, count != NSNotFound {
            children = (0..<count).compactMap { object.accessibilityElement(at: $0) as? NSObject }
        } else if let view = object as? UIView {
            children = view.subviews.filter { !$0.isHidden }
        } else {
            children = []
        }
        return children.flatMap { stops(in: $0) }
    }

    private func show(
        _ root: some View, size: DynamicTypeSize = .large, dark: Bool = true, height: CGFloat = 900,
        after: (UIWindow) -> Void = { _ in }
    ) throws -> Shown {
        try setAccessibility(true)
        defer { try? setAccessibility(false) }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let controller = UIHostingController(
            rootView: root.padding(.horizontal, 16).environment(\.dynamicTypeSize, size)
                .environment(\.colorScheme, dark ? .dark : .light).background(dark ? Color.black : Color.white))
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: height)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        controller.view.layoutIfNeeded()
        after(window)
        return Shown(stops: read(window), lines: pixels(of: window))
    }

    private func identifier(of object: NSObject) -> String {
        let key = NSSelectorFromString("accessibilityIdentifier")
        return object.responds(to: key) ? (object.perform(key)?.takeUnretainedValue() as? String) ?? "" : ""
    }

    private func read(_ window: UIWindow) -> [Shown.Stop] {
        stops(in: window).map {
            Shown.Stop(
                label: $0.accessibilityLabel ?? "", value: $0.accessibilityValue ?? "",
                identifier: identifier(of: $0),
                frame: $0.accessibilityFrame)
        }
    }

    private func pixels(of window: UIWindow) -> [(text: String, top: CGFloat)] {
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        if let cg = image.cgImage { try? VNImageRequestHandler(cgImage: cg).perform([request]) }
        return (request.results ?? []).compactMap { observation in
            observation.topCandidates(1).first.map { ($0.string, 1 - observation.boundingBox.maxY) }
        }.sorted { $0.1 < $1.1 }
    }

    private func spokenLikeBoard(_ stop: Shown.Stop) -> String {
        stop.value.isEmpty ? "\(stop.label)." : "\(stop.label). \(stop.value)."
    }

    private func calls(_ tools: [ToolItem], size: DynamicTypeSize = .large, dark: Bool = true) throws -> Shown {
        try show(
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(tools.enumerated()), id: \.offset) { _, tool in
                    CallLine(tool: tool, id: tool.toolUseID ?? "call")
                }
            }, size: size, dark: dark, height: 2400)
    }

    private func group(
        _ items: [TimelineItem], open: Bool = false, live: Bool = false, size: DynamicTypeSize = .large
    ) throws -> (shown: Shown, run: ConversationRows.ToolRun) {
        var folding = ConversationRows.Folding()
        let places = TimelineItem.places(items)
        var folded = folding.fold(items, places: places, turnRunning: live, latest: 5)
        if open, case .run(let run)? = folded.rows.first {
            folding.toggle(run.place)
            folded = folding.fold(items, places: places, turnRunning: live, latest: 5)
        }
        guard case .run(let run)? = folded.rows.first else { throw XCTSkip("no run") }
        let rows = folded.rows
        return (
            try show(
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                        switch row {
                        case .run(let run): GroupLine(group: run) {}
                        case .window(let window): WindowLine(window: window) {}.modifier(GroupGuide(applies: true))
                        case .item(let item, _):
                            if case .tool(let tool) = item.content {
                                CallLine(tool: tool, id: item.id).modifier(GroupGuide(applies: true))
                            }
                        }
                    }
                }, size: size, height: 1600), run
        )
    }

    private func tool(
        _ name: String, _ argument: String, _ category: ToolItem.Category, _ status: ToolStatus = .succeeded,
        ms: Int? = nil, input: JSONValue? = nil, output: String? = nil, started: Date? = nil
    ) -> ToolItem {
        var tool = ToolItem(
            toolUseID: "t-\(name)-\(argument.hashValue)", name: name, argument: argument, status: status, durationMS: ms,
            input: input, output: output, isTruncated: false, category: category)
        tool.startedAt = started
        return tool
    }

    // MARK: Board 1

    func testEveryCallLineOfBoard1IsAtLeast44PointsAndNothingIsCutWithAnEllipsis() throws {
        let now = Date()
        let lines = ToolCallBoards.kinds + ToolCallBoards.states(now: now).map(\.tool)
        let shown = try calls(lines)
        let found = shown.stops.filter { $0.identifier.hasPrefix("session.tool.") }
        XCTAssertEqual(found.count, lines.count, "one control or element for each of the \(lines.count) lines")
        for stop in found {
            XCTAssertGreaterThanOrEqual(stop.frame.height, 44, "\(stop.label) is a 44-point target")
        }
        for stop in shown.stops {
            XCTAssertFalse((stop.label + stop.value).contains("\u{2026}"), "\(stop.label) holds an ellipsis")
        }
        XCTAssertFalse(shown.drawn.contains("\u{2026}"), "no ellipsis is drawn: \(shown.drawn)")
    }

    func testVoiceOverReadsEachBoardLineOnceWithItsState() throws {
        let failed = tool(
            "Bash", "npm test", .command, .failed, ms: 2300, input: .object(["command": .string("npm test")]),
            output: "1 failing")
        // A call at work, with nothing sent or returned yet to open.
        let running = tool("Bash", "swift build", .command, .running, started: Date().addingTimeInterval(-7))
        let shown = try calls([failed, ToolCallBoards.edited, running])
        let spoken = shown.stops.filter { $0.identifier.hasPrefix("session.tool.") }.map(spokenLikeBoard)
        XCTAssertEqual(spoken.count, 3, "each line is read once")
        guard spoken.count == 3 else { return }
        XCTAssertEqual(spoken[0], "Failed, ran npm test, 2.3 seconds. Collapsed.")
        XCTAssertEqual(spoken[1], "Edited SidebarView.swift, 4 lines added, 2 removed. Collapsed.")
        XCTAssertEqual(spoken[2], "Running, swift build, 7 seconds so far.")
        let grouped = try group(ToolCallBoards.nineteen)
        XCTAssertEqual(
            grouped.shown.stops.map(spokenLikeBoard),
            ["Read 9 files, searched 2 times, ran 3 commands, and edited 5 files, 1 failed. Collapsed."])
    }

    func testAFileLineDropsItsFolderAndASearchLineDropsWhereItSearched() throws {
        let shown = try calls([ToolCallBoards.kinds[0], ToolCallBoards.kinds[1]])
        XCTAssertTrue(shown.drawn.contains("SidebarView"), shown.drawn)
        XCTAssertTrue(shown.drawn.contains("Group"), shown.drawn)
        for folder in ["Sources/", "Sidebar/"] {
            XCTAssertFalse(shown.drawn.contains(folder), "\(folder) is in the opened call's footer: \(shown.drawn)")
        }
        XCTAssertFalse(shown.drawn.lowercased().contains(" in "), shown.drawn)
    }

    // MARK: Boards 3 and 4

    func testAGroupWrapsItsWholeSentenceAtEverySize() throws {
        let sentence = "Read 9 files, searched 2 times, ran 3 commands, and edited 5 files, 1 failed"
        var heights: [CGFloat] = []
        for size in [DynamicTypeSize.large, .accessibility2, .accessibility5] {
            let (shown, _) = try group(ToolCallBoards.nineteen, size: size)
            let stop = try XCTUnwrap(shown.stops.first, "\(size)")
            XCTAssertEqual(stop.label, sentence)
            heights.append(stop.frame.height)
            let drawn = shown.drawn.lowercased().filter { $0.isLetter || $0.isNumber }
            XCTAssertEqual(
                drawn, sentence.lowercased().filter { $0.isLetter || $0.isNumber },
                "every word of the sentence is drawn at \(size)")
            XCTAssertFalse(shown.drawn.contains("\u{2026}"), "\(size)")
        }
        XCTAssertLessThan(heights[0], heights[1], "the sentence takes more lines as the type grows")
        XCTAssertLessThan(heights[1], heights[2])
    }

    func testAnOpenGroupIsAGroupAWindowRowAndItsLatestFiveCallsAsSeparateControls() throws {
        let (shown, run) = try group(ToolCallBoards.nineteen, open: true)
        XCTAssertEqual(
            shown.stops.map(\.identifier),
            ["session.group.\(run.place)", "session.group.more.\(run.place)"]
                + ["n-15", "n-16", "n-17", "n-18", "n-19"].map { "session.tool.\($0)" })
        XCTAssertEqual(shown.stops[0].value, "Open")
        XCTAssertEqual(shown.stops[1].label, "Show all 19 calls")
        XCTAssertEqual(shown.stops[1].value, "", "the window row is a button with its own words and no state")
        XCTAssertEqual(shown.stops[4].label, "Failed, ran swift test --filter SidebarTests, 6.1 seconds")
        XCTAssertEqual(shown.stops[4].value, "Collapsed")
        for stop in shown.stops { XCTAssertGreaterThanOrEqual(stop.frame.height, 44, stop.label) }
    }

    func testACallTakesTwoLinesAtTheAccessibilitySizes() throws {
        let one = try calls([ToolCallBoards.edited], size: .large)
        let two = try calls([ToolCallBoards.edited], size: .accessibility2)
        let words = try XCTUnwrap(two.lines.first { $0.text.contains("Edited") || $0.text.contains("SidebarView") })
        let cost = try XCTUnwrap(two.lines.first { $0.text.contains("+4") })
        XCTAssertGreaterThan(cost.top, words.top + 0.01, "the cost is on a line under the verb and target")
        let large = try XCTUnwrap(one.lines.first { $0.text.contains("+4") })
        let verb = try XCTUnwrap(one.lines.first { $0.text.contains("Edited") })
        XCTAssertEqual(large.top, verb.top, accuracy: 0.01, "at the default size the cost shares the verb's line")
    }

    // MARK: The clock

    /// A running call's label is made when the row is drawn, so a label that does not change while the digits do is a
    /// row nothing redrew for the tick.
    func testATickRedrawsOnlyTheTimerOfTheRunningLine() throws {
        let running = tool("Bash", "swift build", .command, .running, started: Date().addingTimeInterval(-4))
        var first = ""
        var later = ""
        let shown = try show(
            CallLine(tool: running, id: "running"),
            after: { window in
                first = self.pixels(of: window).map(\.text).joined(separator: " ")
                RunLoop.main.run(until: Date().addingTimeInterval(2.3))
                later = self.pixels(of: window).map(\.text).joined(separator: " ")
            })
        let label = try XCTUnwrap(shown.stops.first).label
        XCTAssertEqual(label, "Running, swift build, 4 seconds so far", "the row was drawn once")
        func timer(_ text: String) -> String? {
            let squeezed = text.replacingOccurrences(of: " ", with: "")
            return squeezed.range(of: #"\d:\d\d"#, options: .regularExpression).map { String(squeezed[$0]) }
        }
        let before = try XCTUnwrap(timer(first), first)
        let after = try XCTUnwrap(timer(later), later)
        XCTAssertNotEqual(before, after, "the digits kept time: \(before) then \(after)")
    }
}
