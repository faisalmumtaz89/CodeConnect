import XCTest

/// The conversation's tool layout and the minimum touch target on each screen.
final class ToolColumnUITests: XCTestCase {

    /// In the conversation each call is one control at least 44 pt tall: one line at L, with its verb and target side
    /// by side, and two at AX5, where the verb and target wrap and the cost takes the line under them. `fx-2` under
    /// `-CC_FIXTURE_READS 3` is a turn of three Reads and two Greps.
    func testTimelineToolCallsReadAsOneLineAtLAndTwoAtAX5() {
        for size in ["UICTContentSizeCategoryL", "UICTContentSizeCategoryAccessibilityXXXL"] {
            let app = XCUIApplication()
            app.launchArguments = [
                "-CC_FIXTURE", "deck", "-CC_FIXTURE_READS", "3", "-CC_OPEN", "fx-2",
                "-CC_DEEPLINK", "codeconnect://session/fx-2", "-UIPreferredContentSizeCategoryName", size,
            ]
            app.launch()
            let group = app.descendants(matching: .any)
                .matching(NSPredicate(format: "identifier BEGINSWITH 'session.group.fold.'")).firstMatch
            XCTAssertTrue(group.waitForExistence(timeout: 25), "the group's row, \(size)")
            group.tap()
            let lines = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'session.tool.'"))
            XCTAssertTrue(lines.firstMatch.waitForExistence(timeout: 10), "its calls, \(size)")
            var checked = 0
            for index in 0..<lines.count {
                let line = lines.element(boundBy: index)
                guard line.exists, !line.frame.isEmpty else { continue }
                checked += 1
                XCTAssertGreaterThanOrEqual(line.frame.height, 44 - 0.5, "\(line.label) is a 44-point target, \(size)")
                if size == "UICTContentSizeCategoryL" {
                    XCTAssertLessThan(line.frame.height, 60, "\(line.label) is one line, \(size)")
                } else {
                    XCTAssertGreaterThan(line.frame.height, 70, "\(line.label) takes two lines, \(size)")
                }
            }
            XCTAssertGreaterThanOrEqual(checked, 1, "the fixture must reach tool rows, \(size)")
            app.terminate()
        }
    }

    /// **Nothing enforced the 44pt floor anywhere**, which is how a row shipped
    /// at 36 against a spec that named both numbers ("36pt tall, 44pt hit
    /// area"). This asserts the rule itself rather than that one row.
    ///
    /// `isHittable` is the filter that matters: a row with nothing to expand is
    /// not a control and correctly stays at its 36pt reading height.
    func testEveryHittableControlMeetsTheTouchFloor() {
        // Every surface that carries controls. The per-screen sweep measured
        // each of these once; this is what keeps them measured.
        for screen in ["fleet", "detail", "link-health", "settings"] {
            let app = XCUIApplication()
            app.launchArguments = [
                "-CC_FIXTURE", "stacked",
                "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryL",
            ]
            app.launch()
            XCTAssertTrue(app.staticTexts.firstMatch.waitForExistence(timeout: 25))
            switch screen {
            case "detail":
                let row = app.buttons.matching(
                    NSPredicate(format: "identifier BEGINSWITH 'session-'")
                ).firstMatch
                XCTAssertTrue(row.waitForExistence(timeout: 25))
                row.tap()
                XCTAssertTrue(app.buttons["session-more"].waitForExistence(timeout: 20))
            case "link-health":
                let row = app.buttons.matching(
                    NSPredicate(format: "identifier BEGINSWITH 'session-'")
                ).firstMatch
                if row.waitForExistence(timeout: 25) { row.tap() }
                let more = app.buttons["session-more"].firstMatch
                if more.waitForExistence(timeout: 20) { more.tap() }
                let link = app.buttons["Link health"].firstMatch
                if link.waitForExistence(timeout: 10) { link.tap() }
            case "settings":
                let settings = app.buttons["Settings"].firstMatch
                if settings.waitForExistence(timeout: 20) { settings.tap() }
            default:
                break
            }
            var undersized: [String] = []
            for index in 0..<app.buttons.count {
                let element = app.buttons.element(boundBy: index)
                guard element.exists, element.isHittable else { continue }
                let frame = element.frame
                guard frame.width > 1, frame.height > 1 else { continue }
                // Half a point of tolerance. Without it this flagged three
                // controls reporting exactly 44.00 — the comparison, not the
                // layout, was wrong, and a guard that cries wolf is a guard
                // people delete.
                if frame.height < 44 - 0.5 {
                    undersized.append(
                        String(format: "%@ h=%.2f", element.label.prefix(34) as CVarArg,
                               frame.height))
                }
            }
            XCTAssertTrue(
                undersized.isEmpty,
                "\(screen): tappable controls under the 44pt floor — \(undersized)")
            app.terminate()
        }
    }
}
