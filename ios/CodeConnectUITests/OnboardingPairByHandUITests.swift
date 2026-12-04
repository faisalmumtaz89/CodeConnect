import XCTest

final class OnboardingPairByHandUITests: XCTestCase {
    func testOpeningManualEntryRevealsAddress() {
        checkManualEntry(at: "UICTContentSizeCategoryL")
    }

    func testOpeningManualEntryRevealsAddressAtAccessibilitySize() {
        checkManualEntry(at: "UICTContentSizeCategoryAccessibilityXXXL")
    }

    private func checkManualEntry(at size: String) {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = [
            "-CC_RENDER_PROBE", "YES", "-UIPreferredContentSizeCategoryName", size,
        ]
        app.launch()
        let probe = app.otherElements["cc-render-probe"]
        XCTAssertTrue(probe.waitForExistence(timeout: 10))
        XCTAssertEqual(probe.label, size)

        let button = app.buttons["Pair by hand"]
        XCTAssertTrue(button.waitForExistence(timeout: 10))
        let address = app.textFields["Address"]
        XCTAssertFalse(address.exists)
        let buttonFrame = button.frame
        if app.frame.contains(buttonFrame), button.isHittable {
            app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: buttonFrame.midX, dy: buttonFrame.midY)).tap()
        } else {
            button.tap()
        }
        XCTAssertTrue(address.waitForExistence(timeout: 5))
        let viewport = app.scrollViews.firstMatch.frame.intersection(app.frame)
        let field = address.frame
        XCTAssertFalse(field.isEmpty)
        XCTAssertTrue(viewport.contains(field), "Address \(field) is outside the viewport \(viewport)")
        XCTAssertFalse(app.keyboards.firstMatch.exists)
        XCTAssertTrue(address.isHittable)
    }
}
