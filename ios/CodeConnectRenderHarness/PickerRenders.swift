import XCTest

/// The "Agent and model" sheet of a session over `fx-1`'s finished turn on the `picker` fleet (nine agents
/// and their 172 models): at rest, with "opus" typed into its field, with OpenCode, the longest list, chosen on its chip,
/// and with the Effort menu open.
extension RenderCatalog {
    private static let pickerArguments = [
        "-CC_FIXTURE", "picker", "-CC_START_AGENTS_WIRE", "picker", "-CC_DEEPLINK", "codeconnect://session/fx-1",
    ]

    /// The reply box's model chip, then the sheet it opens.
    private static func openSheet(_ app: XCUIApplication, _ driver: RenderDriver) throws {
        try driver.requireExists(app.buttons["session.composer.settings"], "the reply box's model chip").tap()
        try driver.requireExists(app.textFields["agent-model-search"], "the sheet's field")
    }

    /// The Antigravity run (`fx-3`), whose menus give a mode and its own models.
    private static let antigravityArguments = [
        "-CC_FIXTURE", "picker", "-CC_START_AGENTS_WIRE", "picker", "-CC_DEEPLINK", "codeconnect://session/fx-3",
    ]

    static let picker: [RenderScenario] = [
        RenderScenario(
            name: "iphone-antigravity", purpose: "the sheet over an Antigravity run: its models, the effort and its mode",
            arguments: antigravityArguments
        ) { app, driver in
            try openSheet(app, driver)
        },
        RenderScenario(
            name: "iphone-open", purpose: "the sheet at rest: search, chips, Claude Code’s models, the effort and the permission",
            arguments: pickerArguments
        ) { app, driver in
            try openSheet(app, driver)
            try driver.requireExists(app.textFields["agent-model-search"], "the sheet's field")
        },
        RenderScenario(
            name: "iphone-query", purpose: "the sheet with opus typed: every agent's matches",
            arguments: pickerArguments
        ) { app, driver in
            try openSheet(app, driver)
            let field = try driver.requireExists(app.textFields["agent-model-search"], "the sheet's field")
            field.tap()
            try driver.requireExists(app.keyboards.firstMatch, "the keyboard")
            field.typeText("opus")
            try driver.require(driver.element(containing: "Opus 5", in: app), "a match")
        },
        RenderScenario(
            name: "iphone-provider", purpose: "the sheet with OpenCode chosen on its chip: its models",
            arguments: pickerArguments
        ) { app, driver in
            try openSheet(app, driver)
            try driver.requireExists(app.buttons["agent-model-provider-opencode"], "OpenCode's chip").tap()
            try driver.require(driver.element(containing: "OpenAI/GPT-5.4", in: app), "OpenCode's models")
        },
        RenderScenario(
            name: "iphone-effort", purpose: "the sheet with the Effort menu open: its levels from the weakest to the strongest",
            arguments: pickerArguments
        ) { app, driver in
            try openSheet(app, driver)
            try driver.requireExists(app.buttons["agent-model-effort"], "the Effort row").tap()
            try driver.requireExists(app.buttons["agent-model-level-high"], "a level of the menu")
        },
        RenderScenario(
            name: "iphone-permission", purpose: "the sheet with the Permission menu open: the agent's modes, the one in force marked",
            arguments: pickerArguments
        ) { app, driver in
            try openSheet(app, driver)
            try driver.requireExists(app.buttons["agent-model-permission"], "the Permission row").tap()
            try driver.requireExists(app.buttons["agent-model-mode-bypassPermissions"], "a mode of the menu")
        },
    ]
}
