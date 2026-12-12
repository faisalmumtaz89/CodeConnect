import XCTest

/// Continuing `fx-1`'s conversation with another agent on the `picker` fleet (`-CC_FIXTURE_HANDOFF`): the picker's
/// Codex models and the words under them, the summary to read (short, and long with its end reached), the computer's
/// refusal, the wait for the new agent and the answer that is not known, the same while the conversation's reply
/// runs, and each session's line once it has gone on.
extension RenderCatalog {
    private static func arguments(_ variant: String, session: String = "fx-1") -> [String] {
        [
            "-CC_FIXTURE", "picker", "-CC_START_AGENTS_WIRE", "picker", "-CC_FIXTURE_HANDOFF", variant,
            "-CC_DEEPLINK", "codeconnect://session/\(session)",
        ]
    }

    /// The sheet over `fx-1`, then Codex's models.
    private static func codexModels(_ app: XCUIApplication, _ driver: RenderDriver) throws {
        try driver.requireExists(app.buttons["session.composer.settings"], "the reply box's model chip").tap()
        try driver.requireExists(app.buttons["agent-model-provider-codex"], "Codex's chip").tap()
        try driver.requireExists(app.buttons["agent-model-row-codex-gpt-6-luna"], "Codex's model")
    }

    /// Then the model, and the page that asks.
    private static func summaryPage(_ app: XCUIApplication, _ driver: RenderDriver) throws {
        try codexModels(app, driver)
        app.buttons["agent-model-row-codex-gpt-6-luna"].tap()
        try driver.requireExists(app.descendants(matching: .any)["handoff.page"], "the summary page")
    }

    /// Continue, where the page puts it: pinned below the summary, and at the accessibility sizes after it, where the
    /// summary has to be scrolled through first.
    private static func pressContinue(_ app: XCUIApplication, _ driver: RenderDriver) throws {
        let go = try driver.requireExists(app.buttons["handoff.continue"], "Continue")
        try driver.scrollUntil(app, "Continue", attempts: 150) { go.isEnabled && go.isHittable }
        go.tap()
    }

    static let providerHandoff: [RenderScenario] = [
        RenderScenario(
            name: "handoff-picker", purpose: "Codex's models in a conversation that goes on with them: the words under the agent",
            arguments: arguments("short")
        ) { app, driver in try codexModels(app, driver) },
        RenderScenario(
            name: "handoff-summary", purpose: "the short summary to read, with Continue ready",
            arguments: arguments("short")
        ) { app, driver in
            try summaryPage(app, driver)
            try driver.requireExists(app.buttons["handoff.continue"], "Continue")
        },
        RenderScenario(
            name: "handoff-long", purpose: "a summary of eight kilobytes at its top: Continue waits for its end",
            arguments: arguments("long")
        ) { app, driver in
            try summaryPage(app, driver)
            try driver.requireExists(app.buttons["handoff.continue"], "Continue")
        },
        RenderScenario(
            name: "handoff-long-read", purpose: "the same summary at its end: Continue is ready",
            arguments: arguments("long")
        ) { app, driver in
            try summaryPage(app, driver)
            try driver.scrollUntil(app, "the summary's end", attempts: 150) { app.buttons["handoff.continue"].isEnabled }
        },
        RenderScenario(
            name: "handoff-refused", purpose: "the computer's refusal, in its words, while a card waits",
            arguments: arguments("refused")
        ) { app, driver in
            try codexModels(app, driver)
            app.buttons["agent-model-row-codex-gpt-6-luna"].tap()
            try driver.require(driver.element(containing: "Answer the card that is waiting first", in: app), "the refusal")
        },
        RenderScenario(
            name: "handoff-waiting", purpose: "the summary sent, the new agent not yet answered",
            arguments: arguments("slow"), signals: FixtureSignals()
        ) { app, driver in
            try summaryPage(app, driver)
            try pressContinue(app, driver)
            try driver.require(driver.element(containing: "Waiting for Codex", in: app), "the wait")
        },
        RenderScenario(
            name: "handoff-running", purpose: "the summary while the conversation's reply runs: the sentence above it",
            arguments: arguments("running"), signals: FixtureSignals()
        ) { app, driver in
            try summaryPage(app, driver)
            try driver.require(
                driver.element(containing: "This summary includes what the running reply has said so far", in: app), "the sentence")
        },
        RenderScenario(
            name: "handoff-running-waiting", purpose: "the summary sent while the reply runs: the wait, with Cancel",
            arguments: arguments("running"), signals: FixtureSignals()
        ) { app, driver in
            try summaryPage(app, driver)
            try pressContinue(app, driver)
            try driver.require(driver.element(containing: "Waiting for Codex", in: app), "the wait")
            try driver.requireExists(app.buttons["handoff.cancel"], "Cancel")
        },
        RenderScenario(
            name: "handoff-uncertain", purpose: "the new session may or may not have the summary",
            arguments: arguments("uncertain")
        ) { app, driver in
            try summaryPage(app, driver)
            try pressContinue(app, driver)
            try driver.requireExists(app.buttons["handoff.open"], "Open the new session")
        },
        RenderScenario(
            name: "handoff-after-old", purpose: "the old conversation, ending in its line",
            arguments: arguments("done")
        ) { app, driver in
            try driver.requireExists(app.buttons["session.continuation"], "the line")
        },
        RenderScenario(
            name: "handoff-after-new", purpose: "the new conversation: the summary as its first message, and its line",
            arguments: arguments("done", session: "fx-10")
        ) { app, driver in
            try driver.requireExists(app.buttons["session.continuation"], "the line")
        },
    ]
}
