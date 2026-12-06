import Vision
import XCTest

final class FirstRunUITests: XCTestCase {
    func testSettingsExplainsAnUnreadableScanAndKeepsAddAComputerAvailable() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-CC_SCANNED_CODE", "https://example.invalid"]
        app.launch()
        app.buttons["tab-settings"].tap()
        let add = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Add a computer")).firstMatch
        XCTAssertTrue(add.waitForExistence(timeout: 5))
        add.tap()
        XCTAssertTrue(app.staticTexts["COULD NOT READ THAT CODE"].waitForExistence(timeout: 8))
        XCTAssertTrue(add.exists)
    }

    func testTheFirstHomeOffersScanningAndManualEntryAboveTheTabs() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.staticTexts["Connect your computer"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Settings › Computers › Add")).firstMatch.exists)
        XCTAssertFalse(app.buttons["fleet-filter-menu"].exists)
        XCTAssertFalse(app.buttons["tab-search"].isEnabled)
        XCTAssertFalse(app.buttons["start-entry"].isEnabled)
        let scan = app.buttons["Scan Code"]
        let enter = app.buttons["Enter Code"]
        XCTAssertTrue(scan.isHittable && enter.isHittable)
        XCTAssertLessThan(scan.frame.maxY, enter.frame.midY)
        XCTAssertLessThan(enter.frame.maxY, app.buttons["tab-sessions"].frame.midY)
        scan.tap()
        XCTAssertTrue(app.staticTexts["No scanner on this device"].waitForExistence(timeout: 5))
        app.buttons["Cancel"].tap()
        enter.tap()
        XCTAssertTrue(app.textFields.firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Connect"].exists)
    }
}

extension FirstRunUITests {
    func testFirstRunTabsSpanTheScreen() {
        let app = XCUIApplication()
        app.launch()
        let first = app.buttons["tab-sessions"]
        let last = app.buttons["tab-settings"]
        XCTAssertTrue(first.waitForExistence(timeout: 15))
        XCTAssertEqual(first.frame.minX, app.windows.firstMatch.frame.maxX - last.frame.maxX, accuracy: 2)
    }

    func testPairingActionsFitAboveTabsAtLargestSize() {
        let app = XCUIApplication()
        app.launchArguments = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()
        let scan = app.buttons["Scan Code"]
        let enter = app.buttons["Enter Code"]
        XCTAssertTrue(scan.waitForExistence(timeout: 15))
        XCTAssertTrue(scan.isHittable && enter.isHittable)
        XCTAssertLessThanOrEqual(enter.frame.maxY, app.buttons["tab-sessions"].frame.minY)
    }
}

extension FirstRunUITests {
    func testSettingsDrawsTheWholeDoneLabelAtLargestSize() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-CC_FIXTURE", "deck", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()
        app.buttons["tab-settings"].tap()
        let done = app.navigationBars.buttons["Done"]
        XCTAssertTrue(done.waitForExistence(timeout: 10))
        let image = try XCTUnwrap(done.screenshot().image.cgImage)
        let request = VNRecognizeTextRequest()
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: image).perform([request])
        XCTAssertEqual(request.results?.first?.topCandidates(1).first?.string, "Done")
    }
}
