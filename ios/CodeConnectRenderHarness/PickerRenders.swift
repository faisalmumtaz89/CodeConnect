import XCTest

/// The model picker as it ships and the five proposed ones (`-CC_PICKER_OPTION 1…5`), in the This session sheet over
/// `fx-1`'s finished turn on the `picker` fleet: nine agents and their 172 models. Each option at rest, with "opus"
/// typed into its field, and narrowed to OpenCode, its longest list.
extension RenderCatalog {
    private static func pickerArgs(_ option: Int) -> [String] {
        [
            "-CC_FIXTURE", "picker", "-CC_START_AGENTS_WIRE", "picker", "-CC_DEEPLINK", "codeconnect://session/fx-1",
            "-CC_PICKER_OPTION", "\(option)",
        ]
    }

    /// The reply box's model chip, then the sheet it opens.
    private static func openSheet(_ app: XCUIApplication, _ driver: RenderDriver) throws {
        try driver.requireExists(app.buttons["session.composer.settings"], "the reply box's model chip").tap()
        try driver.requireExists(driver.text(containing: "This session", in: app), "the This session sheet")
    }

    private static func search(_ app: XCUIApplication, _ driver: RenderDriver, _ text: String) throws {
        let field = try driver.requireExists(app.textFields["picker-search"], "the picker's field")
        if !app.keyboards.firstMatch.exists { field.tap() }
        try driver.requireExists(app.keyboards.firstMatch, "the keyboard")
        field.typeText(text)
    }

    /// A provider's control, dragged into view along its row when it starts past the screen's edge.
    private static func tapProvider(_ app: XCUIApplication, _ driver: RenderDriver, _ agent: String) throws {
        try driver.requireExists(app.textFields["picker-search"], "the picker's field")
        let control = app.descendants(matching: .any)["picker-provider-\(agent)"].firstMatch
        for _ in 0..<8 where !control.exists || !control.isHittable || control.frame.maxX > app.frame.maxX - 16
            || control.frame.maxY > app.frame.maxY - 60
        {
            // Down the list for a provider's row (a lazy list has not drawn it yet), along the row of chips or tabs
            // for one past the edge.
            let below = !control.exists || control.frame.maxY > app.frame.maxY - 60
            let start = app.coordinate(withNormalizedOffset: .zero).withOffset(
                below
                    ? CGVector(dx: app.frame.midX, dy: app.frame.maxY * 0.8)
                    : CGVector(dx: app.frame.width * 0.8, dy: control.frame.midY))
            let travel = below ? CGVector(dx: 0, dy: -app.frame.height * 0.3) : CGVector(dx: -app.frame.width * 0.4, dy: 0)
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(travel), withVelocity: .slow, thenHoldForDuration: 0.3)
        }
        try driver.requireExists(control, "the \(agent) control").tap()
    }

    private static func scenario(
        _ option: Int, _ state: String, _ purpose: String,
        reach: @escaping (XCUIApplication, RenderDriver) throws -> Void
    ) -> RenderScenario {
        RenderScenario(
            name: "\(option == 0 ? "current" : "o\(option)")-iphone-\(state)", purpose: purpose,
            arguments: pickerArgs(option)
        ) { app, driver in
            try openSheet(app, driver)
            try reach(app, driver)
        }
    }

    static let picker: [RenderScenario] =
        [
            scenario(0, "open", "today's sheet: effort, permission, then this session's models") { app, driver in
                try driver.requireExists(driver.text(containing: "Permission", in: app), "the sheet's sections")
            },
            scenario(0, "provider", "today's sheet scrolled to OpenCode's group, its heading pinned") { app, driver in
                let heading = app.descendants(matching: .any)
                    .matching(NSPredicate(format: "label CONTAINS 'OPENCODE'")).firstMatch
                // Until OpenCode's heading is the one pinned under the sheet's title.
                let sheetTop = try driver.requireExists(driver.text(containing: "This session", in: app), "the title")
                    .frame.maxY + 60
                for _ in 0..<60 {
                    if heading.exists, heading.frame.minY < sheetTop { break }
                    let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75))
                    start.press(
                        forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -160)),
                        withVelocity: .slow, thenHoldForDuration: 0.3)
                }
                try driver.require(heading, "OpenCode's heading")
                try driver.require(driver.element(containing: "OpenAI/GPT-5.4", in: app), "OpenCode's models")
            },
        ]
        + (1...5).flatMap { option -> [RenderScenario] in
            [
                scenario(option, "open", "option \(option) at rest") { app, driver in
                    try driver.requireExists(app.textFields["picker-search"], "the picker's field")
                },
                scenario(option, "query", "option \(option) with opus typed") { app, driver in
                    try search(app, driver, "opus")
                    try driver.require(driver.element(containing: "Opus 5", in: app), "a match")
                },
                scenario(option, "provider", "option \(option) narrowed to OpenCode") { app, driver in
                    if option == 3 {
                        try search(app, driver, "@open")
                    } else {
                        try tapProvider(app, driver, "opencode")
                    }
                    try driver.require(driver.element(containing: "OpenAI/GPT-5.4", in: app), "OpenCode's models")
                },
            ]
        }
}
