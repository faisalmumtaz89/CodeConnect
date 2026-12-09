import XCTest

/// **This session's sheet offers every agent's models, and another agent's starts a new session.** On `fx-1`, a hosted
/// Claude session, the computer also lists Codex with one model: its mark on the rail takes the list to it, and choosing
/// it closes the sheet and opens the Start sheet on Ready, on this computer and folder, with Codex and that model, for
/// the person to send. A search finds a model of any agent.
final class ThisSessionSheetUITests: XCTestCase {

    private let agents = #"[{"agent":"claude","available":true,"models":[{"value":"default","label":"Default (recommended)"},{"value":"sonnet","label":"Sonnet"}],"signed_in":true},{"agent":"codex","available":true,"models":[{"value":"gpt-6.1-sol","label":"GPT-6.1-Sol","detail":"Strong all-round coding model"}],"signed_in":true}]"#

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    /// The sheet opens tall, its models in view as the board draws it, and the choices in force are drawn live: a
    /// disabled button is faded by iOS, which drew the current effort, mode and model as the dimmest rows.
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
        let current = app.buttons.matching(NSPredicate(format: "isSelected == true")).allElementsBoundByIndex
        XCTAssertGreaterThanOrEqual(current.count, 3, "the effort, the mode and the model in force")
        for choice in current { XCTAssertTrue(choice.isEnabled, "\(choice.label) is drawn live") }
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
        let rail = app.buttons["picker-provider-codex"]
        XCTAssertTrue(rail.waitForExistence(timeout: 10), "Codex's mark on the rail")
        XCTAssertEqual(rail.label, "Codex", "its name is its label")
        rail.tap()
        let codex = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "GPT-6.1-Sol")).firstMatch
        XCTAssertTrue(codex.waitForExistence(timeout: 10), "Codex's model, in the sheet")
        codex.tap()
        let model = app.buttons["start-summary-Model"]
        XCTAssertTrue(model.waitForExistence(timeout: 10), "the Start sheet, on Ready")
        XCTAssertTrue(model.label.contains("GPT-6.1-Sol"), model.label)
        XCTAssertTrue(app.buttons["start-summary-Agent"].label.contains("Codex"), app.buttons["start-summary-Agent"].label)
    }

    /// Words typed search every agent: Codex's model is found while Claude's rail mark is on, the agents without a match
    /// are dimmed, and the list says what it found.
    func testASearchFindsAModelOfAnyAgentAndMarksTheAgentsThatHaveOne() {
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
        let field = app.textFields["picker-search"]
        XCTAssertTrue(field.waitForExistence(timeout: 10), "the search, on top")
        field.tap()
        field.typeText("sol")
        let codex = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "GPT-6.1-Sol")).firstMatch
        XCTAssertTrue(codex.waitForExistence(timeout: 10), "Codex's model, found")
        let claudeDefault = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Use the default model")).firstMatch
        XCTAssertTrue(claudeDefault.waitForNonExistence(timeout: 5), "Claude Code's models, which have no \"sol\", are gone")
        XCTAssertTrue(app.buttons["picker-provider-codex"].isEnabled, "Codex has a match")
        XCTAssertFalse(app.buttons["picker-provider-claude"].isEnabled, "Claude Code has none")
        field.typeText("zzz")
        XCTAssertTrue(app.staticTexts["No model matches “solzzz”."].waitForExistence(timeout: 5), "the list says so")
    }
}
