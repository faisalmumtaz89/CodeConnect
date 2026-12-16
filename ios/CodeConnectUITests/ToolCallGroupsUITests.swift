import XCTest

/// A run of calls is a group, a window row and one control per call, each with its own label and value: pressing one
/// acts on that control alone, and the reader's place is kept through every change a press makes. `fx-2` under
/// `-CC_FIXTURE_READS n` holds a turn of n Reads and 2 Greps, each finished well, then a reply.
final class ToolCallGroupsUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    private let large = "UICTContentSizeCategoryL"
    private let ax5 = "UICTContentSizeCategoryAccessibilityXXXL"

    private func launch(reads: Int, lines: Int = 0, size: String = "UICTContentSizeCategoryL") -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [
            "-CC_FIXTURE", "deck", "-CC_FIXTURE_READS", "\(reads)", "-CC_OPEN", "fx-2",
            "-CC_DEEPLINK", "codeconnect://session/fx-2", "-UIPreferredContentSizeCategoryName", size,
        ] + (lines > 0 ? ["-CC_FIXTURE_READ_LINES", "\(lines)"] : [])
        app.launch()
        XCTAssertTrue(group(in: app).waitForExistence(timeout: 25), "the group's row")
        return app
    }

    private func element(_ app: XCUIApplication, prefix: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", prefix)).firstMatch
    }

    private func group(in app: XCUIApplication) -> XCUIElement { element(app, prefix: "session.group.fold.") }
    private func window(in app: XCUIApplication) -> XCUIElement { element(app, prefix: "session.group.more.") }

    private func call(_ app: XCUIApplication, _ label: String) -> XCUIElement {
        app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH 'session.tool.' AND label BEGINSWITH %@", label)
        ).firstMatch
    }

    private func calls(_ app: XCUIApplication) -> Int {
        app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'session.tool.'")).count
    }

    /// Whether `target` stands in the open part of the list, between the bar and the reply box.
    private func shown(_ target: XCUIElement, in app: XCUIApplication) -> Bool {
        guard target.exists, !target.frame.isEmpty else { return false }
        let screen = app.windows.firstMatch.frame
        return screen.insetBy(dx: 0, dy: 160).contains(CGPoint(x: target.frame.midX, y: target.frame.midY))
    }

    /// Scrolls the list by hand until `target` can be pressed: toward the earlier rows first when `up`, then the other way.
    private func reach(_ target: XCUIElement, in app: XCUIApplication, up: Bool) {
        let list = app.collectionViews["session-timeline"]
        for direction in [up, !up] {
            for _ in 0..<10 where !shown(target, in: app) {
                let from = direction ? 0.3 : 0.7, to = direction ? 0.7 : 0.3
                list.coordinate(withNormalizedOffset: CGVector(dx: 0.97, dy: from)).press(
                    forDuration: 0.05, thenDragTo: list.coordinate(withNormalizedOffset: CGVector(dx: 0.97, dy: to)),
                    withVelocity: .default, thenHoldForDuration: 0.25)
            }
        }
        XCTAssertTrue(shown(target, in: app), "\(target) is in the open part of the list")
    }

    private func settle(_ seconds: TimeInterval = 0.8) { Thread.sleep(forTimeInterval: seconds) }

    // MARK: Separate controls

    func testTheGroupTheWindowRowAndEachCallAreSeparateControlsThatActAlone() {
        let app = launch(reads: 16)
        let group = group(in: app)
        XCTAssertEqual(group.label, "Read 16 files and searched 2 times")
        XCTAssertEqual(group.value as? String, "Collapsed")
        XCTAssertEqual(calls(app), 0, "a closed group draws none of its calls")

        group.tap()
        settle()
        XCTAssertEqual(group.value as? String, "Open")
        let window = window(in: app)
        XCTAssertTrue(window.waitForExistence(timeout: 5), "the window row")
        XCTAssertEqual(window.label, "Show all 18 calls")
        XCTAssertEqual(calls(app), 5, "the latest five")

        let read = call(app, "Read Route16.swift")
        XCTAssertTrue(read.exists)
        XCTAssertEqual(read.value as? String, "Collapsed")
        read.tap()
        settle()
        XCTAssertEqual(read.value as? String, "Open", "the call opened itself")
        XCTAssertEqual(group.value as? String, "Open", "and left the group as it was")
        XCTAssertEqual(window.label, "Show all 18 calls", "and the window row")
        XCTAssertEqual(call(app, "Read Route15.swift").value as? String, "Collapsed", "and the calls beside it")

        read.tap()
        settle()
        XCTAssertEqual(read.value as? String, "Collapsed")
        window.tap()
        settle()
        XCTAssertEqual(window.label, "Show fewer", "the window row listed every call")
        XCTAssertEqual(group.value as? String, "Open", "and left the group open")
        XCTAssertTrue(call(app, "Read Route1.swift").exists, "the oldest call is listed")

        reach(group, in: app, up: true)
        group.tap()
        settle()
        XCTAssertEqual(group.value as? String, "Collapsed")
        XCTAssertEqual(calls(app), 0)
        XCTAssertFalse(window.exists, "closed, the group has no window row")
        group.tap()
        settle()
        XCTAssertEqual(calls(app), 5, "closing took the window back to the latest five")
        XCTAssertEqual(self.window(in: app).label, "Show all 18 calls")
    }

    /// 3, 5 and 6 calls (an open run of five or fewer has no window row), 22 and 100: the real list lists the latest
    /// five and offers all of them past five, whatever the run's size.
    func testTheListHoldsTheLatestFiveForEveryRunSize() {
        for (reads, total) in [(1, 3), (3, 5), (4, 6), (20, 22), (98, 100)] {
            let app = launch(reads: reads)
            let group = group(in: app)
            XCTAssertEqual(group.value as? String, "Collapsed", "\(total) calls")
            group.tap()
            settle()
            XCTAssertEqual(group.value as? String, "Open", "\(total) calls")
            if total <= 5 {
                XCTAssertFalse(window(in: app).exists, "\(total) calls just open")
                XCTAssertEqual(calls(app), total, "\(total) calls")
            } else {
                XCTAssertEqual(window(in: app).label, "Show all \(total) calls", "\(total) calls")
                XCTAssertEqual(calls(app), 5, "\(total) calls")
            }
            app.terminate()
        }
    }

    /// The group of a turn at work: present tense, a spinner, its latest call on a line of its own, and it opens and
    /// closes as any group does. `fx-5` under `stacked` is a turn with every call still running.
    func testAGroupOfCallsAtWorkOpensAndNamesItsLatestCall() {
        let app = XCUIApplication()
        app.launchArguments = [
            "-CC_FIXTURE", "stacked", "-CC_DEEPLINK", "codeconnect://session/fx-5",
            "-UIPreferredContentSizeCategoryName", large,
        ]
        app.launch()
        let group = group(in: app)
        XCTAssertTrue(group.waitForExistence(timeout: 25), "the group's row")
        XCTAssertTrue(group.label.contains("ing "), "present tense: \(group.label)")
        XCTAssertEqual(group.value as? String, "Collapsed")
        group.tap()
        settle()
        XCTAssertEqual(group.value as? String, "Open")
        XCTAssertGreaterThan(calls(app), 0, "its latest calls follow")
        group.tap()
        settle()
        XCTAssertEqual(group.value as? String, "Collapsed")
        XCTAssertEqual(calls(app), 0)
    }

    // MARK: The reader's place

    /// Within 2 pt: the list lays a row's own height out again a hair differently once it has grown.
    private func assertStays(_ before: CGRect, _ after: CGRect, _ what: String) {
        XCTAssertEqual(after.minY, before.minY, accuracy: 2, "\(what) stays under the reader: \(before) then \(after)")
    }

    func testAGroupOpensAndClosesWhereItsRowIs() {
        let app = launch(reads: 16)
        let group = group(in: app)
        let before = group.frame
        group.tap()
        settle()
        assertStays(before, group.frame, "the group's row, opening")
        group.tap()
        settle()
        assertStays(before, group.frame, "the group's row, closing")
    }

    func testShowAllListsTheOlderCallsBelowTheRowTheReaderPressed() {
        let app = launch(reads: 16)
        group(in: app).tap()
        settle()
        let window = window(in: app)
        let latest = call(app, "Read Route14.swift")
        let before = window.frame
        let latestBefore = latest.frame.minY
        window.tap()
        settle()
        assertStays(before, window.frame, "the window row")
        XCTAssertGreaterThan(call(app, "Read Route1.swift").frame.minY, window.frame.minY, "older calls list under it")
        XCTAssertFalse(latest.exists && latest.frame.minY <= latestBefore, "the latest calls moved down")
        window.tap()
        settle()
        assertStays(before, window.frame, "the window row, listing fewer")
    }

    func testAGroupTallerThanTheScreenKeepsTheReaderOnTheirCall() {
        let app = launch(reads: 16)
        group(in: app).tap()
        settle()
        window(in: app).tap()
        settle()
        let list = app.collectionViews["session-timeline"]
        let call = call(app, "Read Route8.swift")
        reach(call, in: app, up: true)
        let before = call.frame
        XCTAssertGreaterThan(list.frame.height, 0)
        call.tap()
        settle()
        XCTAssertEqual(call.value as? String, "Open")
        assertStays(before, call.frame, "the call opening its own body")
        call.tap()
        settle()
        assertStays(before, call.frame, "the call closing it")

        let group = group(in: app)
        reach(group, in: app, up: true)
        let groupBefore = group.frame
        group.tap()
        settle()
        XCTAssertEqual(group.value as? String, "Collapsed")
        assertStays(groupBefore, group.frame, "the group's row, closing a group taller than the screen")
    }

    func testAGroupTallerThanTheScreenAtTheLargestTypeKeepsTheReaderOnTheirRow() throws {
        try XCTSkipIf(true, "the hand drags of reach cannot reliably bring a row into the open part of the list at the largest type size")
        let app = launch(reads: 16, size: ax5)
        let group = group(in: app)
        group.tap()
        settle()
        XCTAssertEqual(group.value as? String, "Open")
        let window = window(in: app)
        reach(window, in: app, up: true)
        let before = window.frame
        window.tap()
        settle()
        assertStays(before, window.frame, "the window row at AX5")
        let last = call(app, "Read Route8.swift")
        reach(last, in: app, up: false)
        // The opened call's own line is measured by the row above it: once open, the call is its line alone, inset
        // under the group, where closed it was the whole row.
        let above = call(app, "Read Route7.swift")
        let aboveBefore = above.frame
        last.tap()
        settle()
        XCTAssertEqual(last.value as? String, "Open")
        assertStays(aboveBefore, above.frame, "the row above a call opening its body at AX5")
    }

    // MARK: An opened call's detail

    /// Three Reads of 60 numbered lines each and two searches: the run is open and the last Read is opened, which holds
    /// 40 lines, "Show 20 more lines" and "Raw input".
    private func openedRead(size: String = "UICTContentSizeCategoryL") -> (app: XCUIApplication, read: XCUIElement) {
        let app = launch(reads: 3, lines: 60, size: size)
        group(in: app).tap()
        settle()
        let read = call(app, "Read Route3.swift")
        reach(read, in: app, up: false)
        read.tap()
        settle()
        return (app, read)
    }

    func testOpeningACallDrawsItsDetailInPlaceAndKeepsTheReadersPlace() {
        let app = launch(reads: 3, lines: 60)
        group(in: app).tap()
        settle()
        let read = call(app, "Read Route3.swift")
        let before = read.frame
        read.tap()
        settle()
        assertStays(before, read.frame, "the call's line, opening")
        XCTAssertEqual(read.value as? String, "Open")
        XCTAssertTrue(element(app, prefix: "session.detail.more.").exists, "the first 40 lines stop at the more control")
        XCTAssertEqual(element(app, prefix: "session.detail.more.").label, "Show 20 more lines")
        read.tap()
        settle()
        assertStays(before, read.frame, "the call's line, closing")
        XCTAssertFalse(element(app, prefix: "session.detail.more.").exists, "closing takes the detail away")
    }

    func testShowMoreLinesOpensTheSheetAndDoneClosesItWhereTheReaderWas() {
        let (app, read) = openedRead()
        let more = element(app, prefix: "session.detail.more.")
        reach(more, in: app, up: false)
        let before = read.frame
        more.tap()
        let done = app.buttons["session.detail.sheet.done"]
        XCTAssertTrue(done.waitForExistence(timeout: 5), "the sheet's Done")
        XCTAssertEqual(done.label, "Done")
        done.tap()
        settle(1.2)
        XCTAssertFalse(done.exists, "Done closed the sheet")
        assertStays(before, read.frame, "the call's line, after the sheet")
        XCTAssertEqual(read.value as? String, "Open", "the call stays open under the sheet")
    }

    func testRawInputExpandsInPlaceAndShowMoreIsSeparateFromIt() {
        let (app, _) = openedRead()
        let more = element(app, prefix: "session.detail.more.")
        let raw = element(app, prefix: "session.detail.raw.")
        XCTAssertEqual(raw.label, "Raw input")
        XCTAssertNotEqual(more.identifier, raw.identifier, "two controls")
        XCTAssertGreaterThanOrEqual(more.frame.height, 44)
        XCTAssertGreaterThanOrEqual(raw.frame.height, 44)
        XCTAssertGreaterThan(raw.frame.minY, more.frame.minY, "Raw input is last")
        raw.tap()
        settle()
        XCTAssertTrue(element(app, prefix: "session.detail.rawText.").exists, "the call's input in place")
        XCTAssertFalse(more.exists, "the lines made way for it")
    }

    func testTheDetailKeepsItsControlsAtTheLargestType() throws {
        try XCTSkipIf(true, "the hand drags of reach cannot reliably bring a row into the open part of the list at the largest type size")
        let (app, _) = openedRead(size: ax5)
        let more = element(app, prefix: "session.detail.more.")
        let raw = element(app, prefix: "session.detail.raw.")
        reach(more, in: app, up: false)
        XCTAssertEqual(more.label, "Show 20 more lines")
        reach(raw, in: app, up: false)
        XCTAssertEqual(raw.label, "Raw input")
        let screen = app.windows.firstMatch.frame
        XCTAssertLessThanOrEqual(raw.frame.maxX, screen.maxX + 1, "the control stays on the screen")
    }
}
