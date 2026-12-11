import XCTest

/// **Another agent's model, picked in a conversation, continues it** (minor 89). On the `picker` fleet's `fx-1`, a Claude
/// Code run with a whole turn, the computer offers Codex's models under the words "Continues this conversation"; picking
/// one opens the summary to read, which Continue sends only once its end has been on screen, and Cancel sends nothing.
/// Once the new session has taken it, it opens, and each session carries one line saying where the conversation went.
final class ProviderHandoffUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    private static let largest = "UICTContentSizeCategoryAccessibilityXXXL"

    private func launch(
        _ variant: String, session: String = "fx-1", size: String = "UICTContentSizeCategoryL"
    ) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [
            "-CC_FIXTURE", "picker", "-CC_START_AGENTS_WIRE", "picker", "-CC_FIXTURE_HANDOFF", variant,
            "-CC_DEEPLINK", "codeconnect://session/\(session)",
            "-UIPreferredContentSizeCategoryName", size,
        ]
        app.launch()
        return app
    }

    /// Scrolls the page by the sheet's own drag until `done` holds.
    private func scroll(_ app: XCUIApplication, until done: () -> Bool) {
        for _ in 0..<40 where !done() {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7))
                .press(
                    forDuration: 0.05,
                    thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3)))
        }
    }

    /// Codex's model found by the sheet's search: at the largest text size the provider chips run off the page's edge.
    private func findCodexModel(_ app: XCUIApplication) -> XCUIElement {
        let chip = app.buttons["session.composer.settings"]
        XCTAssertTrue(chip.waitForExistence(timeout: 25), "the model chip")
        chip.tap()
        let search = app.textFields["agent-model-search"]
        XCTAssertTrue(search.waitForExistence(timeout: 10), "the search field")
        search.tap()
        search.typeText("gpt-6-luna")
        if app.keyboards.buttons["search"].exists { app.keyboards.buttons["search"].tap() }
        let luna = app.buttons["agent-model-row-codex-gpt-6-luna"]
        XCTAssertTrue(luna.waitForExistence(timeout: 10), "Codex's model")
        scroll(app) { luna.isHittable }
        return luna
    }

    /// The sheet, then Codex's models.
    private func openCodexModels(_ app: XCUIApplication) -> XCUIElement {
        let chip = app.buttons["session.composer.settings"]
        XCTAssertTrue(chip.waitForExistence(timeout: 25), "the model chip")
        chip.tap()
        let codex = app.buttons["agent-model-provider-codex"]
        XCTAssertTrue(codex.waitForExistence(timeout: 10), "Codex's chip")
        codex.tap()
        let luna = app.buttons["agent-model-row-codex-gpt-6-luna"]
        XCTAssertTrue(luna.waitForExistence(timeout: 10), "Codex's model")
        return luna
    }

    func testThePickerSaysAnotherAgentsModelContinuesTheConversation() {
        let app = launch("short")
        _ = openCodexModels(app)
        XCTAssertTrue(app.staticTexts["Continues this conversation"].exists)
        XCTAssertFalse(app.staticTexts["Starts a new session"].exists)
    }

    func testContinueOpensTheNewSessionAndBothCarryTheirLine() {
        let app = launch("short")
        openCodexModels(app).tap()
        XCTAssertTrue(app.descendants(matching: .any)["handoff.page"].waitForExistence(timeout: 10), "the summary page")
        XCTAssertTrue(app.staticTexts["Continue with Codex"].exists, "the title names the agent")
        XCTAssertTrue(app.descendants(matching: .any)["handoff.brief"].exists, "the summary")
        let go = app.buttons["handoff.continue"]
        XCTAssertTrue(go.waitForExistence(timeout: 10), "Continue")
        XCTAssertTrue(go.isEnabled, "a summary that fits is read")
        go.tap()
        let line = app.buttons["session.continuation"]
        XCTAssertTrue(line.waitForExistence(timeout: 20), "the new session opens with its line")
        XCTAssertEqual(line.label, "Continued from Claude Code")
        line.tap()
        let back = app.buttons["session.continuation"]
        XCTAssertTrue(back.waitForExistence(timeout: 20), "the old session, with its line")
        XCTAssertEqual(back.label, "Continued in Codex")
    }

    func testCancelSendsNothingAndLeavesTheConversationAlone() {
        let app = launch("short")
        openCodexModels(app).tap()
        let cancel = app.buttons["handoff.cancel"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 10), "Cancel")
        cancel.tap()
        XCTAssertTrue(app.textFields["agent-model-search"].waitForExistence(timeout: 10), "back to the models")
        app.buttons["Close"].firstMatch.tap()
        XCTAssertTrue(app.buttons["session.composer.settings"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["session.continuation"].exists, "no line: nothing went anywhere")
    }

    /// Continue waits for the summary's end to have been on screen; a long one has to be scrolled to.
    func testALongSummaryHoldsContinueUntilItsEndIsReached() {
        let app = launch("long")
        openCodexModels(app).tap()
        let go = app.buttons["handoff.continue"]
        XCTAssertTrue(go.waitForExistence(timeout: 10), "Continue")
        XCTAssertFalse(go.isEnabled, "the end of the summary has not been seen")
        XCTAssertTrue(
            app.staticTexts["Scroll to the end of the summary before continuing."].exists, "and the page says why")
        for _ in 0..<14 where !go.isEnabled {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7))
                .press(
                    forDuration: 0.05,
                    thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)))
        }
        XCTAssertTrue(go.isEnabled, "its end has been on screen")
    }

    /// The summary is prose in a monospaced face, in a block on the page's edge: its text is one block padding (12pt) in
    /// from the sentence above it, not hung out into a command's column.
    func testTheSummaryBlockStandsInLineWithTheSentenceAboveIt() {
        let app = launch("short")
        findCodexModel(app).tap()
        let sentence = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'starts in this folder'")).firstMatch
        let brief = app.descendants(matching: .any)["handoff.brief"]
        XCTAssertTrue(sentence.waitForExistence(timeout: 10), "the sentence")
        XCTAssertTrue(brief.waitForExistence(timeout: 10), "the summary")
        XCTAssertLessThanOrEqual(
            brief.frame.minX - sentence.frame.minX, 13, "the summary's text starts one block padding in from the sentence")
    }

    /// At the largest accessibility text size the whole page scrolls: Cancel and Continue come after the summary, not
    /// pinned over it, so the summary is never left a sliver and Continue is pressed once its end has been read.
    func testAtTheLargestTextSizeTheButtonsComeAfterTheSummary() {
        let app = launch("short", size: Self.largest)
        findCodexModel(app).tap()
        let go = app.buttons["handoff.continue"]
        XCTAssertTrue(go.waitForExistence(timeout: 10), "Continue")
        XCTAssertFalse(go.isHittable, "Continue is below the summary, not pinned over it")
        XCTAssertFalse(app.buttons["handoff.cancel"].isHittable, "and so is Cancel")
        let sentence = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'starts in this folder'")).firstMatch
        XCTAssertTrue(sentence.isHittable, "the sentence above the summary is on screen")
    }

    func testAtTheLargestTextSizeContinueWaitsForTheEndAndThenOpensTheNewSession() {
        let app = launch("short", size: Self.largest)
        findCodexModel(app).tap()
        let go = app.buttons["handoff.continue"]
        XCTAssertTrue(go.waitForExistence(timeout: 10), "Continue")
        XCTAssertFalse(go.isEnabled, "the end of the summary has not been seen")
        scroll(app) { go.isHittable }
        XCTAssertTrue(go.isHittable, "Continue is reached")
        XCTAssertTrue(go.isEnabled, "the end of the summary has been on screen")
        go.tap()
        let line = app.buttons["session.continuation"]
        XCTAssertTrue(line.waitForExistence(timeout: 20), "the new session opens with its line")
        XCTAssertEqual(line.label, "Continued from Claude Code")
    }

    func testTheComputersRefusalIsShownInItsWordsWithNothingToContinue() {
        let app = launch("refused")
        openCodexModels(app).tap()
        XCTAssertTrue(app.staticTexts["Available when this reply is finished."].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["handoff.continue"].exists)
    }

    func testTheOldSessionsLineOpensTheSessionItWentOnIn() {
        let app = launch("done")
        let line = app.buttons["session.continuation"]
        XCTAssertTrue(line.waitForExistence(timeout: 25), "the old session's line")
        XCTAssertEqual(line.label, "Continued in Codex")
        line.tap()
        let next = app.buttons["session.continuation"]
        XCTAssertTrue(next.waitForExistence(timeout: 20), "the new session's line")
        XCTAssertEqual(next.label, "Continued from Claude Code")
    }
}
