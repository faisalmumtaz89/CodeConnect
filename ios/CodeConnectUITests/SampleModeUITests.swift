import XCTest

/// The sample fleet, driven the way somebody who has no Mac will drive it.
///
/// **No launch arguments at all.** `-CC_FIXTURE` is the test seam and is debug
/// only; a suite that used it would prove nothing about the build that ships.
/// The app is launched exactly as it arrives, and everything below happens by
/// tapping.
final class SampleModeUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    /// The banner's title, however the design system chooses to case it.
    private func sampleBanner(_ app: XCUIApplication) -> XCUIElement {
        app.staticTexts.containing(
            NSPredicate(format: "label CONTAINS[c] %@", "sample fleet")
        ).firstMatch
    }

    private func launchUnpaired() -> XCUIApplication {
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 30))
        app.buttons["tab-settings"].tap()
        return app
    }

    /// The sample is the whole fleet already, so it shows at once: no loader
    /// waiting on a Mac that does not exist.
    func testTheSampleFleetIsNotHeldBehindTheLoader() {
        let app = launchUnpaired()
        let enter = app.buttons["pairing-sample-mode"]
        XCTAssertTrue(enter.waitForExistence(timeout: 15))
        enter.tap()
        XCTAssertTrue(sampleBanner(app).waitForExistence(timeout: 2))
    }

    func testAReviewerWithNoMacCanReachTheFleetAndGetBack() {
        let app = launchUnpaired()

        let enter = app.buttons["pairing-sample-mode"]
        XCTAssertTrue(
            enter.waitForExistence(timeout: 15),
            "an unpaired launch must offer a way in for somebody with no Mac")
        enter.tap()

        // The fleet, with agents on it. Matched case-insensitively because the
        // banner style uppercases its title.
        XCTAssertTrue(
            sampleBanner(app).waitForExistence(timeout: 15),
            "the sample fleet must say what it is, on the fleet itself")

        // And the way back out, because a reader who cannot leave has been shown
        // something they are trapped in.
        let leave = app.buttons["Leave"]
        XCTAssertTrue(leave.waitForExistence(timeout: 10), "the sample fleet must be escapable")
        leave.tap()

        XCTAssertTrue(
            app.buttons["Enter Code"].waitForExistence(timeout: 15),
            "leaving returns to the first home")
    }

    /// The claim on the way in is that nothing is connected. This checks the app
    /// never presents itself as linked to a Mac while showing sample data — the
    /// one way this feature could actually mislead somebody.
    func testSampleModeNeverClaimsToBePaired() {
        let app = launchUnpaired()
        let enter = app.buttons["pairing-sample-mode"]
        XCTAssertTrue(enter.waitForExistence(timeout: 15))
        enter.tap()
        XCTAssertTrue(sampleBanner(app).waitForExistence(timeout: 15))

        // A live link is reported as `Live`; the sample fleet must not borrow
        // that word anywhere on the screen.
        XCTAssertFalse(
            app.staticTexts["Live"].exists,
            "sample data must never be presented as a live link to a Mac")

        // Nor does Settings name a computer: the sample fleet is none, so it
        // says no computer is there yet.
        app.buttons["Settings"].tap()
        XCTAssertTrue(
            app.descendants(matching: .any).matching(
                NSPredicate(format: "label BEGINSWITH 'No computers yet'")
            ).firstMatch.waitForExistence(timeout: 10),
            "Settings must say no computer is paired")
    }

    /// A card's banner sits above its action bar, readable, never under it: here the sample fleet's own, which says
    /// what an Allow would have sent. It shares the card's one banner slot with the hash-mismatch, resolution and
    /// already-answered banners.
    func testACardsBannerSitsAboveItsActionBar() {
        let app = launchUnpaired()
        let enter = app.buttons["pairing-sample-mode"]
        XCTAssertTrue(enter.waitForExistence(timeout: 15))
        enter.tap()
        XCTAssertTrue(sampleBanner(app).waitForExistence(timeout: 15))
        XCUIDevice.shared.system.open(URL(string: "codeconnect://deck")!)

        let allow = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Allow this '")).firstMatch
        XCTAssertTrue(allow.waitForExistence(timeout: 20), "the top card's Allow")
        XCTAssertTrue(app.staticTexts["Matches the sample data."].exists)
        XCTAssertFalse(app.staticTexts["Matches what your computer sent."].exists)
        allow.tap()

        let notice = app.staticTexts.matching(
            NSPredicate(format: "label BEGINSWITH 'In a live session this would send'")
        ).firstMatch
        XCTAssertTrue(notice.waitForExistence(timeout: 10), "the sample fleet says what the tap would have sent")
        let deny = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Deny this '")).firstMatch
        XCTAssertTrue(deny.exists)
        XCTAssertTrue(
            notice.frame.maxY <= deny.frame.minY,
            "the banner's sentence clears the action bar: ends \(notice.frame.maxY), bar starts \(deny.frame.minY)")
        XCTAssertTrue(notice.isHittable, "and is on screen, not merely in the tree")
    }
}
