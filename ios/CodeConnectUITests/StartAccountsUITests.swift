import XCTest

final class StartAccountsUITests: XCTestCase {
    override func setUpWithError() throws { continueAfterFailure = false }

    private func agents(_ book: String, installed: String? = nil, more: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-CC_FIXTURE", "deck", "-CC_FIXTURE_REAL_NAMES", "YES", "-CC_ACCOUNTS_WIRE", book]
        if let installed { app.launchArguments += ["-CC_START_AGENTS_WIRE", installed] }
        app.launchArguments += more
        app.launch()
        tap(app.buttons["start-entry"])
        tap(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'start-computer-'")).firstMatch)
        tap(app.buttons["start-project-query-parser"])
        return app
    }

    private func tap(_ button: XCUIElement) {
        XCTAssertTrue(button.waitForExistence(timeout: 15) && button.isEnabled, button.identifier)
        button.tap()
    }

    private func capture(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testAModelOfAnEmptyProviderOpensAddAccount() {
        let app = agents(#"{"type":"accounts","accounts":[],"active":[]}"#)
        let claude = app.buttons["agent-model-row-claude-default"]
        XCTAssertTrue(claude.waitForExistence(timeout: 15))
        capture("iphone-zero")
        tap(claude)
        XCTAssertFalse(app.textFields["accounts.add.name"].exists)
        let problem = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Update CodeConnect'")).firstMatch
        XCTAssertTrue(problem.waitForExistence(timeout: 10))
        XCTAssertEqual(problem.label.split(whereSeparator: \.isWhitespace).joined(separator: " "), "Update CodeConnect to add accounts.")
        XCTAssertFalse(app.buttons["start-go"].exists)
        tap(app.buttons["accounts.login.ok"])
        XCTAssertTrue(claude.waitForExistence(timeout: 10))
    }

    func testCopilotOnAnOlderComputerExplainsTheUpdate() {
        let app = agents(#"{"type":"accounts","accounts":[],"active":[]}"#,
                         installed: #"[{"agent":"copilot","available":true,"models":[]}]"#)
        tap(app.buttons["agent-model-row-copilot-default"])
        XCTAssertTrue(app.staticTexts["GitHub Copilot sign-in failed"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.secureTextFields.firstMatch.exists)
        tap(app.buttons["accounts.login.ok"])
    }

    func testOpenCodeStartsWithoutAnExtraChoice() {
        let app = agents(#"{"type":"accounts","accounts":[],"active":[]}"#,
                         installed: #"[{"agent":"opencode","available":true,"models":[]}]"#)
        tap(app.buttons["agent-model-row-opencode-default"])
        let choice = app.buttons["accounts.opencode.openai-codex"]
        XCTAssertTrue(app.staticTexts["OpenCode sign-in failed"].waitForExistence(timeout: 10))
        XCTAssertFalse(choice.exists)
        tap(app.buttons["accounts.login.ok"])
    }

    func testASingleAccountNeedingSignInKeepsStartClosed() {
        let app = agents(#"{"type":"accounts","accounts":[{"id":"old","agent":"claude","label":"Personal","signed_in":false}],"active":[{"agent":"claude","account_id":"old"}]}"#)
        tap(app.buttons["agent-model-row-claude-default"])
        let row = app.buttons["start-account-old"]
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        XCTAssertTrue(row.label.contains("Sign in again"))
        XCTAssertFalse(row.label.contains("Active"))
        XCTAssertFalse(app.buttons["start-go"].exists)
        capture("iphone-reconnect")
        tap(row)
        tap(app.buttons["accounts.login.ok"])
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.press(forDuration: 0.8)
        tap(app.buttons["Remove account"])
        let message = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'This removes Personal'")).firstMatch
        XCTAssertTrue(message.waitForExistence(timeout: 10))
        XCTAssertEqual(message.label.split(whereSeparator: \.isWhitespace).joined(separator: " "), "This removes Personal from CodeConnect.")
        tap(app.buttons["accounts.remove.cancel"])
        XCTAssertTrue(row.exists)
    }

    /// A Claude account's menu allows it in sandboxes, over Remove; the window is the sign-in's, in this use's words, which
    /// a refusal says too.
    func testAClaudeAccountsMenuAllowsItInSandboxes() {
        let app = agents(#"{"type":"accounts","accounts":[{"id":"one","agent":"claude","label":"Studio","signed_in":true}],"active":[{"agent":"claude","account_id":"one"}]}"#,
                         more: ["-CC_FIXTURE_SANDBOX_HOME", "YES"])
        tap(app.buttons["agent-model-row-claude-default"])
        tap(app.buttons["start-place-main"])
        tap(app.buttons["start-summary-Account"])
        let row = app.buttons["start-account-one"]
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.press(forDuration: 0.9)
        XCTAssertTrue(app.buttons["Remove account"].waitForExistence(timeout: 10))
        capture("iphone-allow-menu")
        tap(app.buttons["Allow in sandboxes"])
        XCTAssertTrue(app.staticTexts["Couldn’t allow Claude in sandboxes"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["accounts.login.retry"].exists)
        tap(app.buttons["accounts.add.cancel"])
        XCTAssertTrue(row.waitForExistence(timeout: 10))
    }

    func testOneNamedAccountWearsActive() {
        let app = agents(#"{"type":"accounts","accounts":[{"id":"one","agent":"claude","label":"Studio","signed_in":true}],"active":[{"agent":"claude","account_id":"one"}]}"#)
        tap(app.buttons["agent-model-row-claude-default"])
        tap(app.buttons["start-place-main"])
        tap(app.buttons["start-summary-Account"])
        let row = app.buttons["start-account-one"]
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        XCTAssertEqual(row.label, "Studio, Active")
        capture("iphone-one")
    }

    func testThePickerShowsOnlyAddedAccounts() {
        let app = agents(#"{"type":"accounts","accounts":[{"id":"work","agent":"claude","label":"Work","email":"studio@example.test","signed_in":true,"facts":{"read_at":"2026-12-06T12:00:00Z","plan":"Team","windows":[{"used_percent":32,"window_minutes":10080,"resets_at":0}]}},{"id":"lab","agent":"claude","label":"Lab","signed_in":true},{"id":"old","agent":"claude","label":"Personal","signed_in":false}],"active":[{"agent":"claude","account_id":"work"}]}"#)
        tap(app.buttons["agent-model-row-claude-default"])
        tap(app.buttons["start-place-main"])
        tap(app.buttons["start-summary-Account"])
        let work = app.buttons["start-account-work"]
        XCTAssertTrue(work.waitForExistence(timeout: 10))
        XCTAssertTrue(work.label.contains("studio@example.test"))
        XCTAssertTrue(work.label.contains("studio@example.test, Active"))
        XCTAssertTrue(work.label.contains("Team"))
        XCTAssertTrue(work.label.contains("32% of weekly limit used"))
        XCTAssertTrue(app.buttons["start-account-old"].label.contains("Sign in again"))
        XCTAssertFalse(app.staticTexts["Default"].exists)
        capture("iphone-picker")
        tap(work)
        XCTAssertTrue(app.buttons["start-go"].waitForExistence(timeout: 10))
    }
}
