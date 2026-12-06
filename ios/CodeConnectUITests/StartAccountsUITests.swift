import XCTest

final class StartAccountsUITests: XCTestCase {
    override func setUpWithError() throws { continueAfterFailure = false }

    private func agents(_ book: String, installed: String? = nil) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-CC_FIXTURE", "deck", "-CC_FIXTURE_REAL_NAMES", "YES", "-CC_ACCOUNTS_WIRE", book]
        if let installed { app.launchArguments += ["-CC_START_AGENTS_WIRE", installed] }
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

    func testAnEmptyProviderOffersAddAccount() {
        let app = agents(#"{"type":"accounts","accounts":[],"active":[]}"#)
        let claude = app.buttons["start-agent-claude"]
        XCTAssertTrue(claude.waitForExistence(timeout: 15))
        XCTAssertTrue(claude.label.contains("Add Account"))
        capture("iphone-zero")
        tap(claude)
        XCTAssertTrue(app.buttons["accounts.add.cancel"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.textFields["accounts.add.name"].exists)
        let problem = app.staticTexts["accounts.login.problem"]
        XCTAssertTrue(problem.waitForExistence(timeout: 10))
        XCTAssertEqual(problem.label, "Update CodeConnect to add accounts.")
        XCTAssertFalse(app.buttons["start-go"].exists)
        tap(app.buttons["accounts.add.cancel"])
        XCTAssertTrue(claude.waitForExistence(timeout: 10))
    }

    func testCopilotAsksForItsTokenBeforeAddingAnAccount() {
        let app = agents(#"{"type":"accounts","accounts":[],"active":[]}"#,
                         installed: #"[{"agent":"copilot","available":true,"models":[]}]"#)
        tap(app.buttons["start-agent-copilot"])
        XCTAssertTrue(app.secureTextFields.firstMatch.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["accounts.add.submit"].isEnabled)
        capture("iphone-copilot-add")
        let token = app.secureTextFields["accounts.add.token"]
        token.tap()
        token.typeText("example")
        tap(app.buttons["accounts.add.submit"])
        let problem = app.staticTexts["accounts.login.problem"]
        XCTAssertTrue(problem.waitForExistence(timeout: 10))
        XCTAssertEqual(problem.label, "Update CodeConnect to add accounts.")
        XCTAssertTrue(token.exists)
        XCTAssertFalse(app.buttons["accounts.add.submit"].isEnabled)
    }

    func testCopilotReconnectKeepsItsNameAndAsksForAFreshToken() {
        let app = agents(#"{"type":"accounts","accounts":[{"id":"work","agent":"copilot","label":"Work","signed_in":false}],"active":[]}"#,
                         installed: #"[{"agent":"copilot","available":true,"models":[]}]"#)
        tap(app.buttons["start-agent-copilot"])
        tap(app.buttons["start-account-work"])
        XCTAssertTrue(app.secureTextFields.firstMatch.waitForExistence(timeout: 10))
        XCTAssertFalse(app.textFields["accounts.add.name"].exists)
        XCTAssertFalse(app.buttons["accounts.add.submit"].isEnabled)
    }

    func testASingleAccountNeedingSignInKeepsStartClosed() {
        let app = agents(#"{"type":"accounts","accounts":[{"id":"old","agent":"claude","label":"Personal","signed_in":false}],"active":[{"agent":"claude","account_id":"old"}]}"#)
        tap(app.buttons["start-agent-claude"])
        let row = app.buttons["start-account-old"]
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        XCTAssertTrue(row.label.contains("Sign in again"))
        XCTAssertFalse(row.label.contains("Active account"))
        XCTAssertFalse(app.buttons["start-go"].exists)
        capture("iphone-reconnect")
        tap(row)
        tap(app.buttons["accounts.add.cancel"])
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.press(forDuration: 0.8)
        tap(app.buttons["Remove account"])
        let message = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'This removes Personal'")).firstMatch
        XCTAssertTrue(message.waitForExistence(timeout: 10))
        XCTAssertEqual(message.label.split(whereSeparator: \.isWhitespace).joined(separator: " "), "This removes Personal from CodeConnect.")
        tap(app.buttons["accounts.remove.cancel"])
        XCTAssertTrue(row.exists)
    }

    func testOneNamedAccountHasNoActiveMark() {
        let app = agents(#"{"type":"accounts","accounts":[{"id":"one","agent":"claude","label":"Studio","signed_in":true}],"active":[{"agent":"claude","account_id":"one"}]}"#)
        tap(app.buttons["start-agent-claude"])
        tap(app.buttons["start-place-main"])
        tap(app.buttons["start-summary-Account"])
        let row = app.buttons["start-account-one"]
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        XCTAssertEqual(row.label, "Studio")
        capture("iphone-one")
    }

    func testThePickerShowsOnlyAddedAccounts() {
        let app = agents(#"{"type":"accounts","accounts":[{"id":"work","agent":"claude","label":"Work","email":"studio@example.test","signed_in":true,"facts":{"read_at":"2026-12-06T12:00:00Z","plan":"Team","windows":[{"used_percent":32,"window_minutes":10080,"resets_at":0}]}},{"id":"lab","agent":"claude","label":"Lab","signed_in":true},{"id":"old","agent":"claude","label":"Personal","signed_in":false}],"active":[{"agent":"claude","account_id":"work"}]}"#)
        tap(app.buttons["start-agent-claude"])
        tap(app.buttons["start-place-main"])
        tap(app.buttons["start-summary-Account"])
        let work = app.buttons["start-account-work"]
        XCTAssertTrue(work.waitForExistence(timeout: 10))
        XCTAssertTrue(work.label.contains("studio@example.test"))
        XCTAssertTrue(work.label.contains("Active account"))
        XCTAssertTrue(work.label.contains("Team"))
        XCTAssertTrue(work.label.contains("32% of weekly limit used"))
        XCTAssertTrue(app.buttons["start-account-old"].label.contains("Sign in again"))
        XCTAssertFalse(app.staticTexts["Default"].exists)
        capture("iphone-picker")
        tap(work)
        XCTAssertTrue(app.buttons["start-go"].waitForExistence(timeout: 10))
    }
}
