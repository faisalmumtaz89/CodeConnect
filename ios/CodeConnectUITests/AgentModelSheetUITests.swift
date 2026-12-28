import XCTest

/// **The start flow asks the agent and the model once, in one sheet.** On the `picker` fleet (nine agents, seven signed
/// in), after the computer and the folder: the sheet lists every model by its agent, its Effort row lists the model in
/// force's levels, the effort chosen goes on to Ready with the model, and a signed-out agent has a row to add an account.
final class AgentModelSheetUITests: XCTestCase {
    override func setUpWithError() throws { continueAfterFailure = false }

    private static let book: String = {
        let agents = ["claude", "codex", "hermes"]
        let rows = agents.map { #"{"agent":"\#($0)","id":"main","label":"Main","signed_in":true}"# }
        let active = agents.map { #"{"agent":"\#($0)","account_id":"main"}"# }
        return #"{"type":"accounts","accounts":[\#(rows.joined(separator: ","))],"active":[\#(active.joined(separator: ","))]}"#
    }()

    private func tap(_ button: XCUIElement) {
        XCTAssertTrue(button.waitForExistence(timeout: 15) && button.isEnabled, button.identifier)
        button.tap()
    }

    /// The sheet, after the computer and the folder `query-parser`; `sandboxes`: the computer is a home that takes
    /// them, with E2B added; `agents`: what the computer says of its agents.
    private func sheet(sandboxes: Bool = false, agents: String = "picker") -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [
            "-CC_FIXTURE", "picker", "-CC_START_AGENTS_WIRE", agents, "-CC_ACCOUNTS_WIRE", Self.book,
            "-CC_FIXTURE_REAL_NAMES", "YES",
        ] + (sandboxes ? ["-CC_FIXTURE_SANDBOXES", "YES", "-CC_FIXTURE_SANDBOX_HOME", "YES"] : [])
        app.launch()
        tap(app.buttons["start-entry"])
        tap(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'start-computer-'")).firstMatch)
        tap(app.buttons["start-project-query-parser"])
        XCTAssertTrue(app.textFields["agent-model-search"].waitForExistence(timeout: 15), "the sheet's search")
        return app
    }

    private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    func testOneStepAsksTheAgentAndTheModelAndReadyHasOneRowForBoth() {
        let app = sheet()
        XCTAssertTrue(app.staticTexts["Agent and model"].exists, "the step's title")
        XCTAssertFalse(app.staticTexts["Which agent?"].exists || app.staticTexts["Which model?"].exists)
        XCTAssertTrue(app.buttons["agent-model-provider-all"].exists, "the All chip")
        XCTAssertTrue(app.buttons["agent-model-provider-claude"].exists, "a signed-in agent's chip")
        XCTAssertFalse(app.buttons["agent-model-provider-grok"].exists, "no chip for a signed-out agent")
        tap(app.buttons["agent-model-row-claude-opus"])
        tap(app.buttons["start-place-main"])
        let row = app.buttons["start-summary-Agent and model"]
        XCTAssertTrue(row.waitForExistence(timeout: 10), "Ready's one row for both")
        XCTAssertTrue(row.label.contains("Claude Code"), row.label)
        XCTAssertTrue(row.label.contains("Opus 5.5"), row.label)
        XCTAssertTrue(row.label.contains("Ask before edits"), "the mode it starts in, though none was chosen: \(row.label)")
        XCTAssertFalse(app.buttons["start-summary-Agent"].exists || app.buttons["start-summary-Model"].exists)
        tap(row)
        XCTAssertTrue(app.textFields["agent-model-search"].waitForExistence(timeout: 10), "the row opens the same sheet")
    }

    /// An agent with an account that is too old to start says so under the models, whether or not another can start.
    func testAnAgentTooOldToStartSaysSo() {
        func old(_ agent: String, _ name: String, _ has: String, _ needs: String) -> (wire: String, words: String) {
            let words = "\(name) \(has) on studio is too old. CodeConnect needs \(needs) or later. "
                + "Update it, or try again in a few minutes if you just installed CodeConnect."
            return (#"{"agent":"\#(agent)","available":false,"detail":"\#(words)"}"#, words)
        }
        let claude = old("claude", "Claude Code", "2.1.223", "2.1.268")
        let codex = old("codex", "Codex", "0.146.0", "0.167.0")
        let works = #"{"agent":"codex","available":true,"signed_in":true,"models":[{"value":"gpt-6.1-sol","label":"GPT-6.1-Sol"}]}"#
        for (name, agents, said) in [
            ("one", [claude.wire, works], [claude.words]), ("none", [claude.wire, codex.wire], [claude.words, codex.words]),
        ] {
            let app = sheet(agents: "[\(agents.joined(separator: ","))]")
            for words in said {
                let line = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", words)).firstMatch
                XCTAssertTrue(line.waitForExistence(timeout: 10), "\(name): \(words)")
            }
            XCTAssertEqual(app.buttons["agent-model-row-codex-default"].exists, name == "one")
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = "agent-too-old-\(name)"
            shot.lifetime = .keepAlways
            add(shot)
        }
    }

    /// With a sandbox chosen, the sheet opened again from Ready says nothing of this computer's model for Default: the
    /// sandbox's agent picks its own, so the row reads as that agent's own choice, where at home it names home's.
    func testWithASandboxChosenDefaultNamesNoModelOfHomes() {
        let app = sheet(sandboxes: true)
        let atHome = app.buttons["agent-model-row-claude-default"]
        XCTAssertTrue(atHome.waitForExistence(timeout: 15) && atHome.label.contains("Opus 5.5"), "at home: \(atHome.label)")
        XCTAssertTrue(element(app, "agent-model-permission").exists, "at home, the Permission row")
        tap(atHome)
        tap(app.buttons["start-place-main"])
        tap(app.buttons["start-summary-Place"])
        tap(app.buttons["start-destination-e2b"])
        tap(app.buttons["start-summary-Agent and model"])
        let inSandbox = app.buttons["agent-model-row-claude-default"]
        XCTAssertTrue(inSandbox.waitForExistence(timeout: 15), "the sheet again, E2B chosen")
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "agent-model-sheet-e2b"
        shot.lifetime = .keepAlways
        add(shot)
        XCTAssertFalse(inSandbox.label.contains("Opus 5.5"), "E2B chosen: \(inSandbox.label)")
        XCTAssertTrue(inSandbox.label.contains("Claude Code’s own choice"), inSandbox.label)
        XCTAssertFalse(element(app, "agent-model-permission").exists, "E2B chosen: a start in a sandbox works without asking")
    }

    /// The place step marks its rows and its choice as the Mac's place menu does: the computer with its mark, and with
    /// a sandbox chosen both the computer, the session's home, and the sandbox, its place.
    func testThePlaceStepChecksTheHomeAndTheSandboxChosen() {
        let app = sheet(sandboxes: true)
        tap(app.buttons["agent-model-row-claude-default"])
        tap(app.buttons["start-place-main"])
        tap(app.buttons["start-summary-Place"])
        let home = app.buttons["start-destination-home"]
        XCTAssertTrue(home.waitForExistence(timeout: 10), "the place step")
        let chosenAtHome = home.isSelected
        XCTAssertFalse(app.buttons["start-destination-e2b"].isSelected, "at home, no sandbox is chosen")
        tap(app.buttons["start-destination-e2b"])
        tap(app.buttons["start-summary-Place"])
        let sandbox = app.buttons["start-destination-e2b"]
        XCTAssertTrue(sandbox.waitForExistence(timeout: 10), "the place step again, E2B chosen")
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "start-place-step-e2b"
        shot.lifetime = .keepAlways
        add(shot)
        XCTAssertTrue(chosenAtHome, "at home, the computer is chosen")
        XCTAssertTrue(sandbox.isSelected, "E2B, the session's place")
        XCTAssertTrue(app.buttons["start-destination-home"].isSelected, "and the computer, its home")
    }

    func testTheEffortLevelsStandDefaultFirstThenFromTheWeakestToTheStrongest() {
        let app = sheet()
        tap(app.buttons["agent-model-effort"])
        let order = ["default", "low", "medium", "high", "xhigh", "max"]
        for level in order { XCTAssertTrue(element(app, "agent-model-level-\(level)").waitForExistence(timeout: 5), level) }
        let drawn = order.map { element(app, "agent-model-level-\($0)").frame.minY }
        XCTAssertEqual(drawn, drawn.sorted(), "Default first, then the weakest to the strongest: \(drawn)")
        XCTAssertEqual(Set(drawn).count, order.count, "each level on a row of its own")
    }

    /// High chosen on the sheet, then `row` tapped: Ready's one row for the agent and the model.
    private func ready(afterHighThen row: String) -> (app: XCUIApplication, summary: XCUIElement) {
        let app = sheet()
        tap(app.buttons["agent-model-effort"])
        tap(app.buttons["agent-model-level-high"])
        XCTAssertEqual(app.buttons["agent-model-effort"].value as? String, "High")
        tap(app.buttons[row])
        tap(app.buttons["start-place-main"])
        let summary = app.buttons["start-summary-Agent and model"]
        XCTAssertTrue(summary.waitForExistence(timeout: 10), "Ready")
        return (app, summary)
    }

    func testTheEffortChosenGoesOnWithTheModelInForce() {
        let (_, summary) = ready(afterHighThen: "agent-model-row-claude-default")
        XCTAssertTrue(summary.label.contains("High"), summary.label)
    }

    /// As the Mac's Start and the references take it: a model other than the one in force starts at its own default.
    func testAnotherModelStartsAtItsOwnDefaultEffort() {
        var (app, summary) = ready(afterHighThen: "agent-model-row-claude-opus")
        XCTAssertTrue(summary.label.contains("Opus 5.5"), summary.label)
        XCTAssertFalse(summary.label.contains("High"), summary.label)
        app.terminate()

        (app, summary) = ready(afterHighThen: "agent-model-row-codex-default")
        XCTAssertFalse(summary.label.contains("High"), summary.label)
        tap(summary)
        let none = element(app, "agent-model-effort")
        XCTAssertTrue(none.waitForExistence(timeout: 10))
        XCTAssertTrue(none.label.contains("No effort levels"), "Codex's Default lists no effort: \(none.label)")
    }

    func testDefaultTakesTheEffortBackToTheAgentsOwn() {
        let app = sheet()
        tap(app.buttons["agent-model-effort"])
        tap(app.buttons["agent-model-level-high"])
        XCTAssertEqual(app.buttons["agent-model-effort"].value as? String, "High")
        tap(app.buttons["agent-model-effort"])
        tap(app.buttons["agent-model-level-default"])
        XCTAssertEqual(app.buttons["agent-model-effort"].value as? String, "Default")
        tap(app.buttons["agent-model-row-claude-default"])
        tap(app.buttons["start-place-main"])
        let summary = app.buttons["start-summary-Agent and model"]
        XCTAssertTrue(summary.waitForExistence(timeout: 10), "Ready")
        XCTAssertFalse(summary.label.contains("High"), summary.label)
    }

    func testProviderChipsHaveTheStandardTapTarget() {
        let app = sheet()
        let chip = app.buttons["agent-model-provider-claude"]
        // The sheet scales both controls together. Close has the standard 44-point target.
        XCTAssertEqual(chip.frame.height, app.buttons["Close"].firstMatch.frame.height, accuracy: 0.5)
    }

    func testSearchFallsBackToAllWhenTheChosenAgentHasNoMatches() {
        let app = sheet()
        tap(app.buttons["agent-model-provider-claude"])
        let field = app.textFields["agent-model-search"]
        field.tap()
        field.typeText("codex")
        XCTAssertTrue(app.buttons["agent-model-row-codex-gpt-6-luna"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["agent-model-provider-all"].isSelected)
    }

    func testHermesWarnsUnderItsHeadingBeforeTheModels() {
        let app = sheet()
        let field = app.textFields["agent-model-search"]
        field.tap()
        field.typeText("hermes")
        let model = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'agent-model-row-hermes-'")).firstMatch
        XCTAssertTrue(model.waitForExistence(timeout: 10))
        let heading = app.staticTexts["Hermes"].firstMatch
        let warning = app.staticTexts["Runs commands without asking"].firstMatch
        XCTAssertTrue(heading.exists)
        XCTAssertTrue(warning.exists)
        XCTAssertGreaterThanOrEqual(warning.frame.minY, heading.frame.maxY)
        XCTAssertLessThanOrEqual(warning.frame.maxY, model.frame.minY)
    }

    func testTheAgentsNameFindsItsModels() {
        let app = sheet()
        let field = app.textFields["agent-model-search"]
        field.tap()
        field.typeText("codex")
        let codex = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'agent-model-row-codex-'")).firstMatch
        XCTAssertTrue(codex.waitForExistence(timeout: 10), "Codex's models, found by the agent's name")
        let claude = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'agent-model-row-claude-'")).firstMatch
        XCTAssertTrue(claude.waitForNonExistence(timeout: 5), "Claude Code's models, which do not match")
    }

    /// Codex names the level its model starts at, so its Default does; Claude Code names none, so its Default is plain.
    func testDefaultNamesTheLevelTheModelStartsAtWhereTheAgentNamesOne() {
        let app = sheet()
        XCTAssertEqual(app.buttons["agent-model-effort"].value as? String, "Default", "Claude Code names no level")
        tap(app.buttons["agent-model-provider-codex"])
        tap(app.buttons["agent-model-row-codex-gpt-6-luna"])
        tap(app.buttons["start-place-main"])
        tap(app.buttons["start-summary-Agent and model"])
        let row = app.buttons["agent-model-effort"]
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        XCTAssertEqual(row.value as? String, "Default · Medium")
        row.tap()
        XCTAssertEqual(app.buttons["agent-model-level-default"].label, "Default · Medium")
    }

    /// A mode that asks first is chosen under Effort, goes on to Ready's one row, and is the mode the session starts in.
    func testTheModeChosenGoesOnToReadyAndTheSessionStartsInIt() {
        let app = sheet()
        let permission = app.buttons["agent-model-permission"]
        XCTAssertTrue(permission.waitForExistence(timeout: 10), "the Permission row")
        XCTAssertEqual(permission.value as? String, "Ask before edits", "none chosen: the mode a start runs in")
        XCTAssertLessThan(app.buttons["agent-model-effort"].frame.minY, permission.frame.minY, "Permission under Effort")
        tap(permission)
        tap(app.buttons["agent-model-mode-plan"])
        XCTAssertEqual(permission.value as? String, "Plan")
        tap(app.buttons["agent-model-row-claude-opus"])
        tap(app.buttons["start-place-main"])
        let summary = app.buttons["start-summary-Agent and model"]
        XCTAssertTrue(summary.waitForExistence(timeout: 10), "Ready")
        XCTAssertTrue(summary.label.contains("Plan"), summary.label)
        tap(app.buttons["start-go"])
        let chip = app.buttons["session.composer.settings"]
        XCTAssertTrue(chip.waitForExistence(timeout: 25), "the session the start opened")
        XCTAssertTrue(chip.label.contains("Plan"), "it started in the mode the request named: \(chip.label)")
    }

    /// A mode the list marks `confirm` asks the session's question first; cancelling chooses nothing.
    func testAModeThatWorksWithoutAskingIsChosenOnlyOnceConfirmed() {
        let app = sheet()
        let permission = app.buttons["agent-model-permission"]
        tap(permission)
        tap(app.buttons["agent-model-mode-bypassPermissions"])
        tap(app.buttons["start.mode.cancel"])
        XCTAssertEqual(permission.value as? String, "Ask before edits", "cancelled")
        tap(permission)
        tap(app.buttons["agent-model-mode-bypassPermissions"])
        tap(app.buttons["start.mode.confirm"])
        XCTAssertEqual(permission.value as? String, "Full Access")
        tap(app.buttons["agent-model-row-claude-opus"])
        tap(app.buttons["start-place-main"])
        let summary = app.buttons["start-summary-Agent and model"]
        XCTAssertTrue(summary.waitForExistence(timeout: 10), "Ready")
        XCTAssertTrue(summary.label.contains("Full Access"), summary.label)
    }

    /// Full Access on an Antigravity run is asked for in the words every agent's is: Auto's words ("still asks before risky
    /// or irreversible actions") are not true of it.
    func testFullAccessOnAnAntigravityRunIsAskedForInTheCommonWords() {
        let app = XCUIApplication()
        app.launchArguments = [
            "-CC_FIXTURE", "picker", "-CC_START_AGENTS_WIRE", "picker", "-CC_DEEPLINK", "codeconnect://session/fx-3",
        ]
        app.launch()
        tap(app.buttons["session.composer.settings"])
        tap(app.buttons["agent-model-permission"])
        tap(app.buttons["agent-model-mode-full-access"])
        XCTAssertTrue(
            app.staticTexts["Let Antigravity work without asking?"].waitForExistence(timeout: 10),
            "the common words")
        XCTAssertFalse(app.staticTexts["Still asks before risky or irreversible actions"].exists, "not Auto's")
        tap(app.buttons["settings.mode.cancel"])
    }

    /// A mode is the agent's own: another agent's model starts in that agent's default.
    func testAnotherAgentStartsInItsOwnMode() {
        let app = sheet()
        tap(app.buttons["agent-model-permission"])
        tap(app.buttons["agent-model-mode-plan"])
        tap(app.buttons["agent-model-row-codex-default"])
        tap(app.buttons["start-place-main"])
        let summary = app.buttons["start-summary-Agent and model"]
        XCTAssertTrue(summary.waitForExistence(timeout: 10), "Ready")
        XCTAssertFalse(summary.label.contains("Plan"), summary.label)
        tap(summary)
        XCTAssertTrue(app.buttons["agent-model-permission"].waitForExistence(timeout: 10), "Codex's own modes")
        XCTAssertEqual(app.buttons["agent-model-permission"].value as? String, "Default", "Codex's first mode, which it names so")
    }

    /// A computer below minor 88 would ignore the mode, so a start offers none.
    func testAComputerBelowMinor88OffersNoPermissionRow() {
        let app = XCUIApplication()
        app.launchArguments = [
            "-CC_FIXTURE", "hostedSettings", "-CC_START_AGENTS_WIRE", "picker", "-CC_ACCOUNTS_WIRE", Self.book,
        ]
        app.launch()
        tap(app.buttons["start-entry"])
        tap(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'start-computer-'")).firstMatch)
        tap(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'start-project-'")).firstMatch)
        XCTAssertTrue(app.buttons["agent-model-effort"].waitForExistence(timeout: 15), "the sheet")
        XCTAssertFalse(app.buttons["agent-model-permission"].exists)
    }

    func testASignedOutAgentHasARowToAddAnAccountAtTheListsEnd() {
        let app = sheet()
        let add = element(app, "agent-model-add-account")
        for _ in 0..<60 where !(add.exists && add.isHittable) { app.swipeUp() }
        XCTAssertTrue(add.isHittable, "the row at the end of the list")
        add.tap()
        tap(app.buttons["agent-model-add-account-grok"])
        XCTAssertTrue(app.staticTexts["Add account"].waitForExistence(timeout: 10), "the add-account flow")
    }
}
