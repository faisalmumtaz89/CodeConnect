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

    /// A command longer than the screen fades out at the line's end, so the run's sentence, spinner and time stay on it.
    func testARunAtWorkOnALongCommandIsNoWiderThanTheScreen() throws {
        var items = ToolCallBoards.eightCalls(now: Date(), live: true)
        let last = items.removeLast()
        guard case .tool(var build) = last.content else { return XCTFail("the eighth call is a tool's") }
        build.argument = String(repeating: "swift build ", count: 40)
        items.append(TimelineItem(id: last.id, seq: last.seq, date: last.date, content: .tool(build)))
        var folding = ConversationRows.Folding()
        let folded = folding.fold(items, places: TimelineItem.places(items), turnRunning: true, latest: 5)
        guard case .run(let run)? = folded.rows.first else { return XCTFail("eight calls make a run") }
        let line = UIHostingController(rootView: GroupLine(group: run) {})
        XCTAssertLessThanOrEqual(line.sizeThatFits(in: CGSize(width: 402, height: 200)).width, 402)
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

    // MARK: The boards' own scenes

    func testNoSceneTextOrProseRowOfBoardsThreeAndFourIsCutWithAnEllipsis() throws {
        for board in [ToolCallBoardScreen.Board.groups, .settled] {
            let shown = try show(ToolCallBoardScreen(board: board, dark: true), height: 874)
            XCTAssertFalse(shown.drawn.contains("\u{2026}"), "\(board): \(shown.drawn)")
        }
        let settled = try show(ToolCallBoardScreen(board: .settled, dark: true), height: 874)
        XCTAssertTrue(settled.drawn.contains("test the sidebar when you"), settled.drawn)
    }

    // MARK: A waiting approval

    private func waitingApproval(command: String = "rm -rf .build/sidebar-cache", suggestions: [Any] = []) throws -> ApprovalItem {
        var fields: [String: Any] = [
            "request_id": "wait", "payload_hash": "hash", "tool_name": "Bash",
            "tool_input": ["command": command], "display_text": command,
        ]
        if !suggestions.isEmpty { fields["permission_suggestions"] = suggestions }
        let card = try JSONDecoder().decode(ApprovalCard.self, from: JSONSerialization.data(withJSONObject: fields))
        return ApprovalItem(
            card: card, requestedAt: .now, sessionKey: "board", outcome: nil, codexResolution: nil, risk: nil)
    }

    func testAWaitingApprovalIsThePlainCardWithNoBadgeOrWaitingWord() throws {
        let card = try show(ApprovalRow(approval: try waitingApproval(), risk: .high, agent: .claude, onOpen: {}))
        XCTAssertTrue(card.drawn.contains("Claude asks to use Bash"), card.drawn)
        XCTAssertTrue(card.drawn.contains("rm -rf .build/sidebar-cache"), card.drawn)
        for old in ["WAITING FOR YOU", "HIGH", "waiting"] {
            XCTAssertFalse(card.drawn.contains(old), "\(old) is on the old card: \(card.drawn)")
        }
        XCTAssertEqual(card.stops.map(\.label).filter { $0 == "Review" }.count, 1, "a card nothing answers opens its screen")
    }

    func testAWaitingCallTheCardAnswersOffersDenyAndAllowAs44PointTargets() throws {
        let answering = ApprovalRow.Answering(blockedReason: nil, failure: nil, allowForSession: false, send: { _ in })
        let card = try show(
            ApprovalRow(approval: try waitingApproval(), risk: .high, agent: .claude, answering: answering, onOpen: {}))
        let buttons = card.stops.filter { $0.identifier.hasPrefix("approval-card-") }
        XCTAssertEqual(buttons.map(\.label), ["Deny", "Allow"])
        for button in buttons { XCTAssertGreaterThanOrEqual(button.frame.height, 44, button.label) }
        XCTAssertFalse(card.drawn.contains("Review"), card.drawn)
    }

    /// The board's card: Allow for This Session across the card's width, then Deny and Allow side by side under it.
    func testASessionGrantTheCardOffersIsAWideButtonAboveDenyAndAllow() throws {
        let answering = ApprovalRow.Answering(blockedReason: nil, failure: nil, allowForSession: true, send: { _ in })
        let card = try show(
            ApprovalRow(approval: try waitingApproval(), risk: .high, agent: .claude, answering: answering, onOpen: {}))
        let buttons = card.stops.filter { $0.identifier.hasPrefix("approval-card-") }
        XCTAssertEqual(buttons.map(\.label), ["Allow for This Session", "Deny", "Allow"])
        let (session, deny, allow) = (buttons[0], buttons[1], buttons[2])
        XCTAssertLessThan(session.frame.maxY, deny.frame.minY, "the grant is the row above")
        XCTAssertEqual(deny.frame.minY, allow.frame.minY, accuracy: 0.5, "Deny and Allow share a row")
        XCTAssertEqual(session.frame.minX, deny.frame.minX, accuracy: 0.5)
        XCTAssertEqual(session.frame.maxX, allow.frame.maxX, accuracy: 0.5, "it spans both")
        for button in buttons { XCTAssertGreaterThanOrEqual(button.frame.height, 44, button.label) }
    }

    /// The rule the grant covers is read above Allow for This Session, as on the dock and the decision screen.
    func testASessionGrantTheCardOffersSaysWhatItGrantsAboveItsButton() throws {
        let answering = ApprovalRow.Answering(blockedReason: nil, failure: nil, allowForSession: true, send: { _ in })
        let rule: [String: Any] = [
            "type": "addRules", "behavior": "allow", "destination": "session",
            "rules": [["toolName": "Bash", "ruleContent": "rm -rf:*"]],
        ]
        let card = try show(
            ApprovalRow(
                approval: try waitingApproval(suggestions: [rule]), risk: .high, agent: .claude, answering: answering, onOpen: {}))
        let caption = try XCTUnwrap(
            card.stops.first { $0.label == "Allowing for this session grants Bash(rm -rf:*)" }, "\(card.stops.map(\.label))")
        let session = try XCTUnwrap(card.stops.first { $0.identifier == "approval-card-allow for this session" })
        XCTAssertLessThanOrEqual(caption.frame.maxY, session.frame.minY, "the caption is read before the button")
        XCTAssertTrue(card.drawn.contains("Allowing for this session grants"), card.drawn)
    }

    func testAllowWaitsForAWholeCallItOffersAndReviewTakesItsPlace() throws {
        let answering = ApprovalRow.Answering(blockedReason: nil, failure: nil, allowForSession: false, send: { _ in })
        let long = "echo " + String(repeating: "a", count: 500)
        let card = try show(
            ApprovalRow(approval: try waitingApproval(command: long), risk: .high, agent: .claude, answering: answering, onOpen: {}),
            height: 1200)
        XCTAssertEqual(card.stops.filter { $0.identifier.hasPrefix("approval-card-") }.map(\.label), ["Deny", "Review"])
        let grant = ApprovalRow.Answering(blockedReason: nil, failure: nil, allowForSession: true, send: { _ in })
        let withGrant = try show(
            ApprovalRow(approval: try waitingApproval(command: long), risk: .high, agent: .claude, answering: grant, onOpen: {}),
            height: 1200)
        XCTAssertEqual(
            withGrant.stops.filter { $0.identifier.hasPrefix("approval-card-") }.map(\.label), ["Deny", "Review"],
            "a grant waits for the call to be read as Allow does")
    }

    // MARK: An answered approval

    func testAnAnsweredApprovalIsOneCallLineWithItsVerdictAndNoRowOfItsOwn() throws {
        var folding = ConversationRows.Folding()
        let folded = folding.fold(ToolCallBoards.settled, places: TimelineItem.places(ToolCallBoards.settled), latest: 5)
        var approved: ToolItem?
        for case .item(let item, _) in folded.rows {
            if case .approval = item.content { XCTFail("an answered approval drew a card row") }
            if case .tool(let tool) = item.content, tool.toolUseID == "settled-approved" { approved = tool }
        }
        let allowed = try XCTUnwrap(approved, "the approved call stands between the runs as its own line")
        let shown = try calls([allowed])
        XCTAssertEqual(try XCTUnwrap(shown.stops.first).label, ToolLine(allowed).spoken(now: .now))
        XCTAssertTrue(shown.drawn.contains("Allowed"), shown.drawn)
        XCTAssertTrue(shown.stops[0].label.contains("0.2 seconds"), shown.stops[0].label)
        let denied = try calls([ToolCallBoards.states(now: Date())[4].tool])
        XCTAssertTrue(denied.drawn.replacingOccurrences(of: " ", with: "").contains("Wantedtorun"), denied.drawn)
        XCTAssertTrue(denied.drawn.contains("Denied"), denied.drawn)
    }

    // MARK: Opened calls

    private func opened(_ tools: [ToolItem], height: CGFloat = 3000) throws -> Shown {
        try show(
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(tools.enumerated()), id: \.offset) { _, tool in
                    CallLine(tool: tool, id: tool.toolUseID ?? "call").environment(\.callOpening, CallOpening(isOpen: true))
                }
            }, height: height)
    }

    func testAnOpenedEditDrawsTheBoardsDiffWithNewLineNumbersAndAFooter() throws {
        let shown = try opened([ToolCallBoards.edited], height: 1000)
        let labels = shown.stops.map(\.label)
        XCTAssertEqual(
            labels.filter { $0.hasPrefix("Added, ") || $0.hasPrefix("Removed, ") }.count, 6, "four added, two removed")
        XCTAssertTrue(labels.contains("Added, \(String(repeating: " ", count: 8))List(groups) { group in"), "\(labels)")
        XCTAssertTrue(labels.contains("Sources/Sidebar/"), "the footer carries the folder the line leaves out")
        for number in ["41", "42", "46"] { XCTAssertTrue(shown.drawn.contains(number), "line \(number): \(shown.drawn)") }
        XCTAssertFalse(shown.drawn.contains("\u{2026}"), "nothing is cut with an ellipsis: \(shown.drawn)")
        XCTAssertEqual(shown.stops.last?.identifier, "session.detail.raw.interactive-edit", "Raw input is last")
        XCTAssertEqual(shown.stops.last?.label, "Raw input")
    }

    func testAnOpenedLargeDiffDrawsFortyLinesThenShowMoreAndRawInputAsTwoSeparateControls() throws {
        let shown = try opened([ToolCallBoards.largeDiff], height: 4000)
        let lines = shown.stops.filter {
            $0.label.hasPrefix("Added, ") || $0.label.hasPrefix("Removed, ") || $0.identifier.isEmpty && !$0.label.isEmpty
                && !$0.label.hasPrefix("Edited")
        }
        let more = try XCTUnwrap(shown.stops.first { $0.identifier == "session.detail.more.large-edit" })
        let raw = try XCTUnwrap(shown.stops.first { $0.identifier == "session.detail.raw.large-edit" })
        XCTAssertEqual(more.label, "Show 498 more lines")
        XCTAssertEqual(raw.label, "Raw input")
        XCTAssertGreaterThanOrEqual(more.frame.height, 44)
        XCTAssertGreaterThanOrEqual(raw.frame.height, 44)
        XCTAssertLessThan(more.frame.minY, raw.frame.minY, "Raw input stands after Show more lines")
        XCTAssertEqual(shown.stops.last?.identifier, "session.detail.raw.large-edit")
        let drawn = shown.stops.filter { $0.label.hasPrefix("Added, ") || $0.label.hasPrefix("Removed, ") }.count
            + shown.stops.filter { $0.identifier.isEmpty && $0.label.hasPrefix("    ") }.count
        XCTAssertEqual(drawn, 40, "40 lines inline (\(lines.count) stops)")
    }

    func testRawInputDrawsFortyLinesThenShowMoreLinesAsItsOwnControl() throws {
        let keys = (0..<50).map { String(format: "key%02d", $0) }
        let tool = ToolItem(
            toolUseID: "wide", name: "mcp__wide__call", argument: "", status: .succeeded, durationMS: nil,
            input: .object(Dictionary(uniqueKeysWithValues: keys.map { ($0, JSONValue.string("value")) })),
            output: nil, isTruncated: false, category: .other, details: nil)
        let raw = try XCTUnwrap(ToolDetail(tool).rawInput)
        XCTAssertEqual(raw.split(separator: "\n", omittingEmptySubsequences: false).count, 52)
        var opened = 0
        let shown = try show(RawInput(text: raw, id: "wide") { opened += 1 }, height: 1200)
        let text = try XCTUnwrap(shown.stops.first { $0.identifier == "session.detail.rawText.wide" })
        XCTAssertEqual(text.label.split(separator: "\n", omittingEmptySubsequences: false).count, 40)
        XCTAssertFalse(text.label.contains(keys[49]), "the lines past the 40th are not drawn inline")
        let more = try XCTUnwrap(shown.stops.first { $0.identifier == "session.detail.more.wide" })
        XCTAssertEqual(more.label, "Show 12 more lines")
        XCTAssertGreaterThanOrEqual(more.frame.height, 44)
        let sheet = try show(CallSheet(line: ToolLine(tool), detail: ToolDetail(tool), id: "wide", showsRaw: true), height: 1200)
        let all = try XCTUnwrap(sheet.stops.first { $0.identifier == "session.detail.rawText.wide" })
        XCTAssertTrue(all.label.contains(keys[49]), "the sheet holds every line of the input")
    }

    func testTheSheetDrawsEveryLineOfTheCall() throws {
        let tool = ToolCallBoards.largeDiff
        let detail = ToolDetail(tool)
        XCTAssertEqual(detail.all.count, 538)
        let shown = try show(CallSheet(line: ToolLine(tool), detail: detail, id: "large-edit"), height: 800)
        XCTAssertTrue(
            shown.stops.contains { $0.identifier == "session.detail.sheet.done" && $0.label == "Done" },
            "\(shown.stops.prefix(6).map { "\($0.identifier)|\($0.label)" })")
        let lines = shown.stops.filter { $0.label.hasPrefix("Added, ") || $0.label.hasPrefix("Removed, ") }
        let context = shown.stops.filter { $0.identifier.isEmpty && $0.label.hasPrefix("    ") }
        XCTAssertEqual(lines.count + context.count, 538, "the sheet holds all of them")
    }

    func testAnOpenedSearchsFooterNamesTheFolderItsLineLeavesOut() throws {
        let shown = try opened([ToolCallBoards.opened[4]])
        XCTAssertTrue(shown.stops.map(\.label).contains("in Sources/"), "\(shown.stops.map(\.label))")
    }

    func testAPlanOpensToItsStepsEachReadWithWhereItStands() throws {
        let shown = try opened([ToolCallBoards.openedOthers[3]])
        let steps = shown.stops.map(\.label).filter {
            $0.hasPrefix("Done, ") || $0.hasPrefix("In progress, ") || $0.hasPrefix("Not done, ")
        }
        XCTAssertEqual(
            steps,
            [
                "Done, Read the sidebar and its model", "Done, Group sessions by project", "Done, Keep rows 2pt apart",
                "In progress, Test the sidebar", "Not done, Update the screenshots",
            ])
    }

    /// The brightest red value anywhere in the window, 0...255.
    private func brightestRed(in window: UIWindow) -> Int {
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        guard let cg = image.cgImage else { return -1 }
        let width = cg.width, height = cg.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        bytes.withUnsafeMutableBytes { buffer in
            let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            context?.draw(cg, in: CGRect(x: 0, y: height - cg.height, width: cg.width, height: cg.height))
        }
        return stride(from: 0, to: bytes.count, by: 4).map { Int(bytes[$0]) }.max() ?? -1
    }

    func testADoneStepsWordsAreInTheSecondTextColourAndTheOthersInTheFirst() throws {
        func brightest(_ step: ToolDetail.Line.Step) throws -> Int {
            var red = 0
            _ = try show(PlanStep(step: step, text: "Write the notes"), dark: true, height: 300) { red = brightestRed(in: $0) }
            return red
        }
        let second = Int((ToolCallTokens.iphoneText2.ink(isDark: true).hex >> 16) & 0xFF)
        let first = Int((ToolCallTokens.iphoneText1.ink(isDark: true).hex >> 16) & 0xFF)
        XCTAssertEqual(try brightest(.done), second, accuracy: 6, "a done step reads in t2 (\(second)), not t1 (\(first))")
        XCTAssertEqual(try brightest(.open), first, accuracy: 6, "a step not done reads in t1")
    }

    func testAFailedCommandOpensToItsErrorWithoutACommandLine() throws {
        let shown = try opened([ToolCallBoards.openedOthers[4]])
        let labels = shown.stops.map(\.label)
        XCTAssertTrue(labels.contains("FAIL  src/sidebar.test.ts"), "\(labels)")
        XCTAssertFalse(labels.contains { $0.hasPrefix("$") }, "the command is on the line above")
        XCTAssertTrue(labels.contains("exit 1"), "the footer carries the exit code")
        XCTAssertEqual(shown.stops.last?.label, "Raw input")
    }

    func testAnMCPCallOpensToItsRequestThenItsResultThenRawInputLast() throws {
        let shown = try opened([ToolCallBoards.openedOthers[1]])
        let labels = shown.stops.map(\.label)
        let request = try XCTUnwrap(labels.firstIndex(of: "Request"))
        let result = try XCTUnwrap(labels.firstIndex(of: "Result"))
        XCTAssertLessThan(request, result)
        XCTAssertTrue(labels.contains("Created MAC-412 \u{00B7} Sidebar groups jump on reorder"))
        XCTAssertEqual(
            labels[request + 1], "{ \"team\": \"MAC\", \"title\": \"Sidebar groups jump on reorder\" }",
            "the request is one line of compact JSON")
        XCTAssertEqual(result, request + 2, "and nothing else stands between the request and the result")
        XCTAssertEqual(shown.stops.last?.identifier, "session.detail.raw.opened-mcp")
    }

    // MARK: The clock

    /// A running call's digits keep time, and so does what VoiceOver reads for it: read after the 2.3 s wait, the line
    /// started 4 s before it is shown names at least 6 seconds so far.
    func testATickMovesTheTimerAndTheTimeVoiceOverReads() throws {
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
        let seconds = label.firstMatch(of: #/^Running, swift build, (\d+) seconds so far$/#).flatMap { Int($0.1) }
        XCTAssertGreaterThanOrEqual(seconds ?? 0, 6, "VoiceOver reads the time it is read at: \(label)")
        func timer(_ text: String) -> String? {
            let squeezed = text.replacingOccurrences(of: " ", with: "")
            return squeezed.range(of: #"\d:\d\d"#, options: .regularExpression).map { String(squeezed[$0]) }
        }
        let before = try XCTUnwrap(timer(first), first)
        let after = try XCTUnwrap(timer(later), later)
        XCTAssertNotEqual(before, after, "the digits kept time: \(before) then \(after)")
    }
}
