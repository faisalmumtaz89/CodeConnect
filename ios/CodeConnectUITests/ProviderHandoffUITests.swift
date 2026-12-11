import XCTest

/// **Another agent's model, picked in a conversation, continues it** (minor 89). On the `picker` fleet's `fx-1`, a Claude
/// Code run with a whole turn, the computer offers Codex's models under the words "Continues this conversation"; picking
/// one opens the summary to read, which Continue sends only once its end has been on screen, and Cancel sends nothing.
/// Once the new session has taken it, it opens, and each session carries one line saying where the conversation went.
final class ProviderHandoffUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    private func launch(_ variant: String, session: String = "fx-1") -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [
            "-CC_FIXTURE", "picker", "-CC_START_AGENTS_WIRE", "picker", "-CC_FIXTURE_HANDOFF", variant,
            "-CC_DEEPLINK", "codeconnect://session/\(session)",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryL",
        ]
        app.launch()
        return app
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
