import XCTest

final class HomeWidthUITests: SwipeToRemoveUITestsBase {
    func testClosedArchiveRowFillsTheHome() {
        let app = XCUIApplication()
        app.launchArguments = ["-CC_FIXTURE", "single", "-CC_FIXTURE_ARCHIVE", "live"]
        app.launch()
        let cell = row(app, "session-fx-4")
        XCTAssertTrue(cell.waitForExistence(timeout: 20))
        let shot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = "Home before swiping"
        attachment.lifetime = .keepAlways
        add(attachment)

        let window = app.windows.firstMatch.frame
        let sessions = app.buttons["tab-sessions"].frame
        let settings = app.buttons["tab-settings"].frame
        // Archive is hidden from accessibility even when revealed. Sample its red fill.
        let edge = CGPoint(x: window.maxX - 3, y: cell.frame.midY)
        let (red, green, _) = pixel(shot.image, at: edge)
        XCTAssertLessThanOrEqual(red, green, "Archive is painted before a swipe")
        XCTAssertEqual(cell.frame.minX, window.minX, accuracy: 1)
        XCTAssertEqual(cell.frame.maxX, window.maxX, accuracy: 1)
        XCTAssertEqual(window.maxX - settings.maxX, sessions.minX - window.minX, accuracy: 1)

        cell.swipeLeft()
        let (openRed, openGreen, _) = pixel(XCUIScreen.main.screenshot().image, at: edge)
        XCTAssertGreaterThan(openRed, openGreen, "the swipe reveals Archive at the row’s edge")
    }
}
