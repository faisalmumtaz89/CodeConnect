import XCTest

/// **Another agent's model, picked in a conversation, continues it** (minor 89). On the `picker` fleet's `fx-1`, a Claude
/// Code run with a whole turn, the computer offers Codex's models under the words "Continues this conversation"; picking
/// one opens the summary to read, which Continue sends only once its end has been on screen, and Cancel sends nothing.
/// Once the new session has taken it, it opens, and each session carries one line saying where the conversation went.
/// While the conversation's reply runs the summary opens all the same, Continue waits for that reply to end, and Cancel
/// gives the wait up.
final class ProviderHandoffUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    private static let largest = "UICTContentSizeCategoryAccessibilityXXXL"

    private func launch(
        _ variant: String, session: String = "fx-1", size: String = "UICTContentSizeCategoryL",
        signals: FixtureSignals? = nil, arguments: [String] = []
    ) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [
            "-CC_FIXTURE", "picker", "-CC_START_AGENTS_WIRE", "picker", "-CC_FIXTURE_HANDOFF", variant,
            "-CC_DEEPLINK", "codeconnect://session/\(session)",
            "-UIPreferredContentSizeCategoryName", size,
        ]
        app.launchArguments += arguments
        signals?.arm(app)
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

    /// A conversation continues only with a model another agent names: its Default row is not offered, since the computer
    /// refuses a hand-off with no model named.
    func testAnotherAgentsDefaultRowIsNotOfferedWhereTheConversationContinues() {
        let app = launch("short")
        _ = openCodexModels(app)
        XCTAssertFalse(app.buttons["agent-model-row-codex-default"].exists, "Codex's Default row")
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
        XCTAssertGreaterThanOrEqual(line.frame.height, 44)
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
        XCTAssertTrue(app.staticTexts["Answer the card that is waiting first."].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["handoff.continue"].exists)
    }

    private static let runningSentence =
        "This summary includes what the running reply has said so far, and is sent when that reply ends."

    /// The summary opens while the reply runs and says it includes the reply so far; Continue is accepted and waits, with Cancel, until
    /// the reply ends (the test's `handoff` signal), and then the new session opens.
    func testWhileTheReplyRunsContinueWaitsForItAndThenOpensTheNewSession() {
        let signals = FixtureSignals()
        let app = launch("running", signals: signals)
        openCodexModels(app).tap()
        XCTAssertTrue(app.descendants(matching: .any)["handoff.page"].waitForExistence(timeout: 10), "the summary page")
        XCTAssertTrue(app.staticTexts[Self.runningSentence].waitForExistence(timeout: 10), "the sentence")
        let go = app.buttons["handoff.continue"]
        XCTAssertTrue(go.waitForExistence(timeout: 10), "Continue")
        XCTAssertTrue(go.isEnabled, "a summary that fits is read")
        go.tap()
        let wait = app.descendants(matching: .any)["handoff.status"]
        XCTAssertTrue(wait.waitForExistence(timeout: 10), "the wait")
        XCTAssertEqual(wait.label, "Waiting for Codex to take the summary")
        XCTAssertTrue(app.staticTexts[Self.runningSentence].exists, "the sentence stays while the reply runs")
        XCTAssertTrue(app.buttons["handoff.cancel"].exists, "Cancel while it waits")
        XCTAssertFalse(app.buttons["session.continuation"].exists, "nothing opens while the reply runs")
        signals.send("handoff")
        let line = app.buttons["session.continuation"]
        XCTAssertTrue(line.waitForExistence(timeout: 20), "the new session opens once the reply has ended")
        XCTAssertEqual(line.label, "Continued from Claude Code")
    }

    /// Cancel in the wait gives it up: the page goes back to the models, and the conversation is as it was.
    func testCancelInTheWaitForTheReplyReturnsAndStartsNothing() {
        let app = launch("running", signals: FixtureSignals())
        openCodexModels(app).tap()
        let go = app.buttons["handoff.continue"]
        XCTAssertTrue(go.waitForExistence(timeout: 10), "Continue")
        go.tap()
        XCTAssertTrue(app.descendants(matching: .any)["handoff.status"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["Close"].firstMatch.exists)
        app.descendants(matching: .any)["handoff.page"].swipeDown()
        let cancel = app.buttons["handoff.cancel"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 10), "Cancel while it waits")
        cancel.tap()
        XCTAssertTrue(app.textFields["agent-model-search"].waitForExistence(timeout: 10), "back to the models")
        XCTAssertFalse(app.staticTexts[Self.runningSentence].exists)
        app.buttons["Close"].firstMatch.tap()
        XCTAssertTrue(app.buttons["session.composer.settings"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["session.continuation"].exists, "no line: nothing went anywhere")
    }

    /// The sentence is plain text above the summary, and at the largest text size the page keeps its layout: Continue
    /// still comes after the summary.
    func testAtTheLargestTextSizeTheRunningSentenceStandsAboveTheSummary() {
        let app = launch("running", size: Self.largest, signals: FixtureSignals())
        findCodexModel(app).tap()
        let sentence = app.staticTexts[Self.runningSentence]
        XCTAssertTrue(sentence.waitForExistence(timeout: 10), "the sentence")
        XCTAssertTrue(sentence.isHittable, "it is on screen")
        let brief = app.descendants(matching: .any)["handoff.brief"]
        XCTAssertTrue(brief.exists, "the summary")
        XCTAssertLessThan(sentence.frame.maxY, brief.frame.minY, "above the summary")
        XCTAssertFalse(app.buttons["handoff.continue"].isHittable, "Continue is below the summary, not pinned over it")
    }

    func testTheOldSessionsLineOpensTheSessionItWentOnIn() {
        let app = launch("done")
        let line = app.buttons["session.continuation"]
        XCTAssertTrue(line.waitForExistence(timeout: 25), "the old session's line")
        XCTAssertEqual(line.label, "Continued in Codex")
        XCTAssertGreaterThanOrEqual(line.frame.height, 44)
        line.tap()
        let next = app.buttons["session.continuation"]
        XCTAssertTrue(next.waitForExistence(timeout: 20), "the new session's line")
        XCTAssertEqual(next.label, "Continued from Claude Code")
    }

    func testTheComposerMarksPlanAlongsideFullAccess() {
        let app = launch("short", session: "fx-2", arguments: ["-CC_PICKER_CODEX_PLAN", "YES"])
        let chip = app.buttons["session.composer.settings"]
        XCTAssertTrue(chip.waitForExistence(timeout: 25))
        XCTAssertTrue(chip.label.contains("Full Access, Plan"), chip.label)
    }

    func testCancelWhileReadingTheConversationReturnsToTheModels() {
        let app = launch("preparing", signals: FixtureSignals())
        openCodexModels(app).tap()
        XCTAssertTrue(app.descendants(matching: .any)["handoff.status"].waitForExistence(timeout: 10))
        let cancel = app.buttons["handoff.cancel"]
        XCTAssertTrue(cancel.isHittable)
        cancel.tap()
        XCTAssertTrue(app.textFields["agent-model-search"].waitForExistence(timeout: 10))
    }
}
