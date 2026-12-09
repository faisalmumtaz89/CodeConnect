import XCTest

/// The model picker of the This session sheet over `fx-1`'s finished turn on the `picker` fleet (nine agents and their
/// 172 models): at rest, with "opus" typed into its field, and with OpenCode, the longest list, chosen on its rail.
extension RenderCatalog {
    private static let pickerArguments = [
        "-CC_FIXTURE", "picker", "-CC_START_AGENTS_WIRE", "picker", "-CC_DEEPLINK", "codeconnect://session/fx-1",
    ]

    /// The reply box's model chip, then the sheet it opens.
    private static func openSheet(_ app: XCUIApplication, _ driver: RenderDriver) throws {
        try driver.requireExists(app.buttons["session.composer.settings"], "the reply box's model chip").tap()
        try driver.requireExists(driver.text(containing: "This session", in: app), "the This session sheet")
    }

    static let picker: [RenderScenario] = [
        RenderScenario(
            name: "iphone-open", purpose: "the model picker at rest: search, effort, permission, the rail and Claude Code's models",
            arguments: pickerArguments
        ) { app, driver in
            try openSheet(app, driver)
            try driver.requireExists(app.textFields["picker-search"], "the picker's field")
        },
        RenderScenario(
            name: "iphone-query", purpose: "the model picker with opus typed: every agent's matches, the rail marking them",
            arguments: pickerArguments
        ) { app, driver in
            try openSheet(app, driver)
            let field = try driver.requireExists(app.textFields["picker-search"], "the picker's field")
            field.tap()
            try driver.requireExists(app.keyboards.firstMatch, "the keyboard")
            field.typeText("opus")
            try driver.require(driver.element(containing: "Opus 5", in: app), "a match")
        },
        RenderScenario(
            name: "iphone-provider", purpose: "the model picker with OpenCode chosen on the rail: its models",
            arguments: pickerArguments
        ) { app, driver in
            try openSheet(app, driver)
            try driver.requireExists(app.buttons["picker-provider-opencode"], "OpenCode's mark on the rail").tap()
            try driver.require(driver.element(containing: "OpenAI/GPT-5.4", in: app), "OpenCode's models")
        },
    ]
}
