import XCTest

/// The "Agent and model" sheet as drawn (option 0) and the five proposals (1…5), over the New Session screen on the
/// `picker` fleet (`-CC_AGENT_MODEL_OPTION`): at rest, with "opus" typed, narrowed to one provider, and with the effort
/// control in use, on Claude Code's Default (five efforts), on a Hermes model (nine) and on an OpenCode model (none).
extension RenderCatalog {
    private static func agentModelArguments(_ option: Int, pick: String? = nil) -> [String] {
        ["-CC_FIXTURE", "picker", "-CC_START_AGENTS_WIRE", "picker", "-CC_AGENT_MODEL_OPTION", "\(option)"]
            + (pick.map { ["-CC_AGENT_MODEL_PICK", $0] } ?? [])
    }

    private static let hermes = "hermes:nous:anthropic/claude-fable-5.2"
    private static let opencode = "opencode:openai/gpt-5.4"

    private static func control(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    private static func opened(_ app: XCUIApplication, _ driver: RenderDriver) throws {
        try driver.requireExists(app.staticTexts["Agent and model"], "the Agent and model sheet")
    }

    private static func tap(_ app: XCUIApplication, _ driver: RenderDriver, _ id: String) throws {
        try driver.requireExists(control(app, id), id).tap()
    }

    private static func search(_ app: XCUIApplication, _ driver: RenderDriver, _ text: String) throws {
        let field = try driver.requireExists(app.textFields["agent-model-search"], "the search field")
        field.tap()
        try driver.requireExists(app.keyboards.firstMatch, "the keyboard")
        field.typeText(text)
    }

    /// One provider chosen, by the control the option draws for it.
    private static func narrow(_ app: XCUIApplication, _ driver: RenderDriver, _ option: Int, _ agent: String, _ menu: String) throws {
        if option == 4 {
            try tap(app, driver, "agent-model-filter")
            try driver.requireExists(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", menu)).firstMatch, "the filter's \(menu)").tap()
        } else {
            try tap(app, driver, "agent-model-provider-\(agent)")
        }
    }

    /// The effort control in use: opened, or a level chosen.
    private static func changeEffort(_ app: XCUIApplication, _ driver: RenderDriver, _ option: Int) throws {
        switch option {
        case 1:
            try tap(app, driver, "agent-model-effort")
            try tap(app, driver, "agent-model-level-high")
        case 2:
            try tap(app, driver, "agent-model-effort-plus")
            try tap(app, driver, "agent-model-effort-plus")
        case 3:
            let slider = try driver.requireExists(control(app, "agent-model-effort"), "the effort slider")
            slider.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.5))
                .press(forDuration: 0.1, thenDragTo: slider.coordinate(withNormalizedOffset: CGVector(dx: 0.62, dy: 0.5)))
        case 4:
            try tap(app, driver, "agent-model-effort")
            try driver.requireExists(control(app, "agent-model-level-high"), "the levels sheet")
        case 5:
            try tap(app, driver, "agent-model-level-high")
        default:
            try tap(app, driver, "agent-model-effort")
            try driver.requireExists(app.buttons["High"], "the effort menu")
        }
    }

    private static func scenario(
        _ option: Int, _ state: String, _ purpose: String, pick: String? = nil,
        reach: @escaping (XCUIApplication, RenderDriver) throws -> Void
    ) -> RenderScenario {
        RenderScenario(
            name: "iphone-m\(option)-\(state)", purpose: purpose, arguments: agentModelArguments(option, pick: pick)
        ) { app, driver in
            try opened(app, driver)
            try reach(app, driver)
        }
    }

    static let agentModel: [RenderScenario] = (0...5).flatMap { option -> [RenderScenario] in
        var all: [RenderScenario] = [
            scenario(option, "open", "option \(option) at rest") { _, _ in },
            scenario(option, "effort", "option \(option), the effort control in use, Claude Code's Default") { app, driver in
                try changeEffort(app, driver, option)
            },
            scenario(option, "effort9", "option \(option), the effort control on a Hermes model of nine levels", pick: hermes) {
                app, driver in
                if option != 0 && option != 5 { try narrow(app, driver, option, "hermes", "Hermes") }
                try changeEffort(app, driver, option)
            },
            scenario(option, "effort0", "option \(option) on an OpenCode model, which offers no effort", pick: opencode) {
                app, driver in
                if option != 0 && option != 5 { try narrow(app, driver, option, "opencode", "OpenCode") }
            },
        ]
        if option > 0 {
            all += [
                scenario(option, "query", "option \(option) with opus typed") { app, driver in
                    try search(app, driver, "opus")
                    try driver.require(driver.element(containing: "Opus 5", in: app), "a match")
                },
                scenario(option, "provider", "option \(option) narrowed to OpenCode") { app, driver in
                    try narrow(app, driver, option, "opencode", "OpenCode")
                    try driver.require(driver.element(containing: "OpenAI/GPT-5.4", in: app), "OpenCode's models")
                },
            ]
        }
        return all
    }
}
