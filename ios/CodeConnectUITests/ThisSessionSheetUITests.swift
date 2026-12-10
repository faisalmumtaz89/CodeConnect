import XCTest

/// **This session's sheet is the start flow's "Agent and model" sheet, with Permission under Effort at its foot.** On `fx-1`, a
/// hosted Claude session, the computer also lists Codex with one model: its chip takes the list to it, and choosing
/// it closes the sheet and opens the Start sheet on Ready, on this computer and folder, with Codex and that model, for
/// the person to send. A search finds a model of any agent.
final class ThisSessionSheetUITests: XCTestCase {

    private let agents = #"[{"agent":"claude","available":true,"models":[{"value":"default","label":"Default (recommended)"},{"value":"sonnet","label":"Sonnet"}],"signed_in":true},{"agent":"codex","available":true,"models":[{"value":"gpt-6.1-sol","label":"GPT-6.1-Sol","detail":"Strong all-round coding model"}],"signed_in":true}]"#

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    /// The sheet opens tall, its models in view as the board draws it, and the choices in force are drawn live: a
    /// disabled button is faded by iOS, which drew the current mode and model as the dimmest rows.
    func testTheSheetOpensTallWithTheCurrentChoicesLive() {
        let app = XCUIApplication()
        app.launchArguments = [
            "-CC_FIXTURE", "hostedSettings", "-CC_DEEPLINK", "codeconnect://session/fx-1",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryL",
        ]
        app.launch()
        let chip = app.buttons["session.composer.settings"]
        XCTAssertTrue(chip.waitForExistence(timeout: 25), "the model chip")
        chip.tap()
        let sonnet = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Sonnet")).firstMatch
        XCTAssertTrue(sonnet.waitForExistence(timeout: 10), "the model rows")
        XCTAssertTrue(sonnet.isHittable, "the models in view without a drag")
        XCTAssertTrue(app.staticTexts["Agent and model"].exists, "the title the start flow's sheet has")
        let current = app.buttons.matching(NSPredicate(format: "isSelected == true")).allElementsBoundByIndex
        XCTAssertGreaterThanOrEqual(current.count, 1, "the model in force")
        for choice in current { XCTAssertTrue(choice.isEnabled, "\(choice.label) is drawn live") }
        let effort = app.buttons["agent-model-effort"]
        let permission = app.buttons["agent-model-permission"]
        XCTAssertTrue(effort.isEnabled, "the Effort row at the foot")
        XCTAssertTrue(permission.isEnabled, "the Permission row at the foot")
        XCTAssertEqual(permission.value as? String, "Plan", "the mode in force")
        XCTAssertLessThan(effort.frame.minY, permission.frame.minY, "Permission under Effort")
        XCTAssertGreaterThan(effort.frame.minY, sonnet.frame.maxY, "both rows under the list")
        XCTAssertEqual(permission.frame.width, effort.frame.width, accuracy: 1, "one width, edge to edge")
    }

    /// Permission opens a menu of the agent's modes, the mode in force marked.
    func testPermissionOpensTheMenuOfModes() {
        let app = XCUIApplication()
        app.launchArguments = [
            "-CC_FIXTURE", "hostedSettings", "-CC_DEEPLINK", "codeconnect://session/fx-1",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryL",
        ]
        app.launch()
        let chip = app.buttons["session.composer.settings"]
        XCTAssertTrue(chip.waitForExistence(timeout: 25), "the model chip")
        chip.tap()
        let permission = app.buttons["agent-model-permission"]
        XCTAssertTrue(permission.waitForExistence(timeout: 10), "the Permission row")
        permission.tap()
        for mode in ["default", "acceptEdits", "plan", "bypassPermissions"] {
            XCTAssertTrue(app.buttons["agent-model-mode-\(mode)"].waitForExistence(timeout: 5), mode)
        }
    }

    /// Every ACP agent's Permission menu ends with Full Access: a run of Oh My Pi (`fx-9`) lists its own modes and it, and
    /// a run of Grok Build (`fx-7`), which lists none of its own, lists Ask and it.
    func testAnAcpAgentsPermissionMenuEndsWithFullAccess() {
        for (session, modes) in [("fx-9", ["default", "plan", "full-access"]), ("fx-7", ["ask-first", "full-access"])] {
            let app = XCUIApplication()
            app.launchArguments = [
                "-CC_FIXTURE", "picker", "-CC_DEEPLINK", "codeconnect://session/\(session)",
                "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryL",
            ]
            app.launch()
            let chip = app.buttons["session.composer.settings"]
            XCTAssertTrue(chip.waitForExistence(timeout: 25), "the model chip")
            chip.tap()
            XCTAssertTrue(app.textFields["agent-model-search"].waitForExistence(timeout: 10), "the sheet")
            app.buttons["agent-model-permission"].tap()
            for mode in modes {
                XCTAssertTrue(app.buttons["agent-model-mode-\(mode)"].waitForExistence(timeout: 5), "\(session) lists \(mode)")
            }
            app.terminate()
        }
    }

    /// A running Claude Code run goes back to its own default effort from a computer at minor 87 (the `picker` fleet's),
    /// and not from an older one (`hostedSettings`'s), where Default is drawn out of reach.
    func testDefaultLeadsTheEffortMenuAndIsOfferedOnlyWhereTheComputerTakesIt() {
        for (fixture, takes) in [("picker", true), ("hostedSettings", false)] {
            let app = XCUIApplication()
            app.launchArguments = [
                "-CC_FIXTURE", fixture, "-CC_DEEPLINK", "codeconnect://session/fx-1",
                "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryL",
            ]
            app.launch()
            let chip = app.buttons["session.composer.settings"]
            XCTAssertTrue(chip.waitForExistence(timeout: 25), "the model chip")
            chip.tap()
            let effort = app.buttons["agent-model-effort"]
            XCTAssertTrue(effort.waitForExistence(timeout: 10), "the Effort row")
            XCTAssertEqual(effort.value as? String, "High", "the run's effort")
            effort.tap()
            let order = ["default", "low", "medium", "high", "xhigh", "max"]
            let levels = order.map { app.buttons["agent-model-level-\($0)"] }
            for level in levels { XCTAssertTrue(level.waitForExistence(timeout: 5), level.identifier) }
            let drawn = levels.map(\.frame.minY)
            XCTAssertEqual(drawn, drawn.sorted(), "Default first, then the weakest to the strongest: \(drawn)")
            XCTAssertEqual(levels[0].isEnabled, takes, "Default on \(fixture)")
            app.terminate()
        }
    }

    /// A Codex run that states no effort is at its model's default, and its Default names the level, as a start's does.
    func testARunAtItsModelsDefaultNamesTheLevelInItsDefault() {
        let app = XCUIApplication()
        app.launchArguments = [
            "-CC_FIXTURE", "picker", "-CC_PICKER_NO_EFFORT", "YES", "-CC_DEEPLINK", "codeconnect://session/fx-2",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryL",
        ]
        app.launch()
        let chip = app.buttons["session.composer.settings"]
        XCTAssertTrue(chip.waitForExistence(timeout: 25), "the model chip")
        chip.tap()
        let effort = app.buttons["agent-model-effort"]
        XCTAssertTrue(effort.waitForExistence(timeout: 10), "the Effort row")
        XCTAssertEqual(effort.value as? String, "Default · Medium")
    }

    func testAnotherAgentsModelOpensTheStartSheetOnIt() {
        let app = XCUIApplication()
        app.launchArguments = [
            "-CC_FIXTURE", "hostedSettings", "-CC_DEEPLINK", "codeconnect://session/fx-1",
            "-CC_START_AGENTS_WIRE", agents,
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryL",
        ]
        app.launch()
        let chip = app.buttons["session.composer.settings"]
        XCTAssertTrue(chip.waitForExistence(timeout: 25), "the model chip")
        chip.tap()
        let codexChip = app.buttons["agent-model-provider-codex"]
        XCTAssertTrue(codexChip.waitForExistence(timeout: 10), "Codex's chip")
        XCTAssertEqual(codexChip.label, "Codex", "its name is its label")
        codexChip.tap()
        let codex = app.buttons["agent-model-row-codex-gpt-6.1-sol"]
        XCTAssertTrue(codex.waitForExistence(timeout: 10), "Codex's model, in the sheet")
        codex.tap()
        let both = app.buttons["start-summary-Agent and model"]
        XCTAssertTrue(both.waitForExistence(timeout: 10), "the Start sheet, on Ready")
        XCTAssertTrue(both.label.contains("Codex"), both.label)
        XCTAssertTrue(both.label.contains("GPT-6.1-Sol"), both.label)
    }

    /// Words typed search every agent: Codex's model is found, Claude's are gone, and the chip of the agent with no
    /// match cannot be chosen.
    func testASearchFindsAModelOfAnyAgentAndTurnsAwayTheAgentsThatHaveNone() {
        let app = XCUIApplication()
        app.launchArguments = [
            "-CC_FIXTURE", "hostedSettings", "-CC_DEEPLINK", "codeconnect://session/fx-1",
            "-CC_START_AGENTS_WIRE", agents,
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryL",
        ]
        app.launch()
        let chip = app.buttons["session.composer.settings"]
        XCTAssertTrue(chip.waitForExistence(timeout: 25), "the model chip")
        chip.tap()
        let field = app.textFields["agent-model-search"]
        XCTAssertTrue(field.waitForExistence(timeout: 10), "the search, on top")
        field.tap()
        field.typeText("sol")
        let codex = app.buttons["agent-model-row-codex-gpt-6.1-sol"]
        XCTAssertTrue(codex.waitForExistence(timeout: 10), "Codex's model, found")
        let claudeDefault = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Use the default model")).firstMatch
        XCTAssertTrue(claudeDefault.waitForNonExistence(timeout: 5), "Claude Code's models, which have no \"sol\", are gone")
        XCTAssertTrue(app.buttons["agent-model-provider-codex"].isEnabled, "Codex has a match")
        XCTAssertFalse(app.buttons["agent-model-provider-claude"].isEnabled, "Claude Code has none")
        field.typeText("zzz")
        XCTAssertTrue(app.staticTexts["No model matches “solzzz”."].waitForExistence(timeout: 5), "the list says so")
    }
}
