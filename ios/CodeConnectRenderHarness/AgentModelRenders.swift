import XCTest

/// The start flow's "Agent and model" step and Ready's merged row on the `picker` fleet (nine agents and their 172 models,
/// seven signed in), each launched from the fleet and driven through the real flow, and the same sheet in a session.
extension RenderCatalog {
    /// One account for each of the seven agents the `picker` fixture signs in (Grok Build and Qwen Code are out).
    private static let agentModelAccounts: String = {
        let agents = ["claude", "codex", "antigravity", "opencode", "hermes", "omp", "copilot"]
        let rows = agents.map { #"{"agent":"\#($0)","id":"main","label":"Main","signed_in":true}"# }
        let active = agents.map { #"{"agent":"\#($0)","account_id":"main"}"# }
        return #"{"type":"accounts","accounts":[\#(rows.joined(separator: ","))],"active":[\#(active.joined(separator: ","))]}"#
    }()

    private static func agentModelArguments(session: Bool = false) -> [String] {
        ["-CC_FIXTURE", "picker", "-CC_START_AGENTS_WIRE", "picker", "-CC_ACCOUNTS_WIRE", agentModelAccounts,
            "-CC_FIXTURE_REAL_NAMES", "YES"]
            + (session ? ["-CC_DEEPLINK", "codeconnect://session/fx-1"] : [])
    }

    private static func element(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    private static func press(_ app: XCUIApplication, _ driver: RenderDriver, _ id: String) throws {
        try driver.requireExists(element(app, id), id).tap()
    }

    /// Past the launch loader, which the fleet's own controls exist under.
    private static func pastLoader() { Thread.sleep(forTimeInterval: 20) }

    private static func toComputers(_ app: XCUIApplication, _ driver: RenderDriver) throws {
        pastLoader()
        try press(app, driver, "start-entry")
        try driver.requireExists(
            app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'start-computer-'")).firstMatch, "a computer")
    }

    private static func toSheet(_ app: XCUIApplication, _ driver: RenderDriver) throws {
        try toComputers(app, driver)
        try driver.requireExists(
            app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'start-computer-'")).firstMatch, "a computer"
        ).tap()
        try press(app, driver, "start-project-query-parser")
        try driver.requireExists(app.textFields["agent-model-search"], "the Agent and model step's search")
    }

    /// The Effort row's menu, one level chosen.
    private static func chooseEffort(_ app: XCUIApplication, _ driver: RenderDriver, _ level: String) throws {
        try press(app, driver, "agent-model-effort")
        try press(app, driver, "agent-model-level-\(level)")
    }

    static let agentModel: [RenderScenario] = [
        RenderScenario(name: "agentmodel-1-computer", purpose: "the computer", arguments: agentModelArguments()) { app, driver in
            try toComputers(app, driver)
        },
        RenderScenario(name: "agentmodel-2-folder", purpose: "the folder", arguments: agentModelArguments()) { app, driver in
            try toComputers(app, driver)
            try driver.requireExists(
                app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'start-computer-'")).firstMatch, "a computer"
            ).tap()
            try driver.requireExists(app.buttons["start-project-query-parser"], "the folder step")
        },
        RenderScenario(name: "agentmodel-3-sheet", purpose: "Agent and model: search, chips, the list, Effort", arguments: agentModelArguments()) {
            app, driver in try toSheet(app, driver)
        },
        RenderScenario(name: "agentmodel-4-search", purpose: "Agent and model with opus typed", arguments: agentModelArguments()) {
            app, driver in
            try toSheet(app, driver)
            let field = app.textFields["agent-model-search"]
            field.tap()
            try driver.requireExists(app.keyboards.firstMatch, "the keyboard")
            field.typeText("opus")
            try driver.require(driver.element(containing: "Opus 5", in: app), "a match")
        },
        RenderScenario(name: "agentmodel-5-chip", purpose: "Agent and model with OpenCode's chip chosen", arguments: agentModelArguments()) {
            app, driver in
            try toSheet(app, driver)
            try press(app, driver, "agent-model-provider-opencode")
            try driver.require(driver.element(containing: "OpenAI/GPT-5.4", in: app), "OpenCode's models")
        },
        RenderScenario(name: "agentmodel-6-effort-menu", purpose: "Agent and model with the Effort menu open", arguments: agentModelArguments()) {
            app, driver in
            try toSheet(app, driver)
            try press(app, driver, "agent-model-effort")
            try driver.requireExists(app.buttons["agent-model-level-high"], "the effort menu")
        },
        RenderScenario(name: "agentmodel-7-add-account", purpose: "Agent and model, the Add an account row at the list's end", arguments: agentModelArguments()) {
            app, driver in
            try toSheet(app, driver)
            let row = element(app, "agent-model-add-account")
            for _ in 0..<40 where !(row.exists && row.isHittable) {
                app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6))
                    .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)))
            }
            try driver.requireExists(row, "the Add an account row")
        },
        RenderScenario(name: "agentmodel-8-add-account-menu", purpose: "the Add an account row opened: the agents signed out", arguments: agentModelArguments()) {
            app, driver in
            try toSheet(app, driver)
            let row = element(app, "agent-model-add-account")
            for _ in 0..<40 where !(row.exists && row.isHittable) {
                app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6))
                    .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)))
            }
            try driver.requireExists(row, "the Add an account row").tap()
            try driver.requireExists(app.buttons["agent-model-add-account-grok"], "Grok Build in the menu")
        },
        RenderScenario(name: "agentmodel-9-after-tap", purpose: "the step after a tap on the model in force with High chosen", arguments: agentModelArguments()) {
            app, driver in
            try toSheet(app, driver)
            try chooseEffort(app, driver, "high")
            try press(app, driver, "agent-model-row-claude-default")
            try driver.requireExists(element(app, "start-place-main"), "the branch step")
        },
        RenderScenario(name: "agentmodel-10-ready", purpose: "Ready with the merged Agent and model row", arguments: agentModelArguments()) {
            app, driver in
            try toSheet(app, driver)
            try chooseEffort(app, driver, "high")
            try press(app, driver, "agent-model-row-claude-default")
            try press(app, driver, "start-place-main")
            let row = try driver.requireExists(app.buttons["start-summary-Agent and model"], "the Agent and model row")
            guard row.label.contains("Claude Code"), row.label.contains("High") else {
                throw RenderFailure.unreachable("the row naming Claude Code and High: \(row.label)")
            }
        },
        RenderScenario(name: "agentmodel-12-effort-high", purpose: "Agent and model with High chosen, before another model is", arguments: agentModelArguments()) {
            app, driver in
            try toSheet(app, driver)
            try chooseEffort(app, driver, "high")
            guard element(app, "agent-model-effort").value as? String == "High" else {
                throw RenderFailure.unreachable("the Effort row at High")
            }
        },
        RenderScenario(name: "agentmodel-13-other-model", purpose: "Ready after High, then Opus 5.5, a model other than the one in force: its own default effort", arguments: agentModelArguments()) {
            app, driver in
            try toSheet(app, driver)
            try chooseEffort(app, driver, "high")
            try press(app, driver, "agent-model-row-claude-opus")
            try press(app, driver, "start-place-main")
            let row = try driver.requireExists(app.buttons["start-summary-Agent and model"], "the Agent and model row")
            guard row.label.contains("Opus 5.5"), !row.label.contains("High") else {
                throw RenderFailure.unreachable("the row naming Opus 5.5 and no effort: \(row.label)")
            }
        },
        RenderScenario(name: "agentmodel-15-search-codex", purpose: "Agent and model with codex typed: the agent's name finds its models", arguments: agentModelArguments()) {
            app, driver in
            try toSheet(app, driver)
            let field = app.textFields["agent-model-search"]
            field.tap()
            try driver.requireExists(app.keyboards.firstMatch, "the keyboard")
            field.typeText("codex")
            try driver.requireExists(element(app, "agent-model-row-codex-gpt-6-luna"), "Codex's model")
        },
        RenderScenario(name: "agentmodel-16-default-names-level", purpose: "Agent and model on Codex's GPT-6-Luna: the Effort row reads Default · Medium", arguments: agentModelArguments()) {
            app, driver in
            try toSheet(app, driver)
            try press(app, driver, "agent-model-provider-codex")
            try press(app, driver, "agent-model-row-codex-gpt-6-luna")
            try press(app, driver, "start-place-main")
            try press(app, driver, "start-summary-Agent and model")
            let row = try driver.requireExists(app.buttons["agent-model-effort"], "the Effort row")
            guard row.value as? String == "Default · Medium" else {
                throw RenderFailure.unreachable("the Effort row at Default · Medium: \(String(describing: row.value))")
            }
        },
        RenderScenario(name: "agentmodel-17-default-names-level-menu", purpose: "the same Effort menu open: Default · Medium first", arguments: agentModelArguments()) {
            app, driver in
            try toSheet(app, driver)
            try press(app, driver, "agent-model-provider-codex")
            try press(app, driver, "agent-model-row-codex-gpt-6-luna")
            try press(app, driver, "start-place-main")
            try press(app, driver, "start-summary-Agent and model")
            try press(app, driver, "agent-model-effort")
            try driver.requireExists(app.buttons["agent-model-level-default"], "Default in the menu")
        },
        RenderScenario(name: "agentmodel-14-session-effort-menu", purpose: "the session's Effort menu: Default first, from a computer at minor 87", arguments: agentModelArguments(session: true)) {
            app, driver in
            pastLoader()
            try driver.requireExists(app.buttons["session.composer.settings"], "the reply box's model chip").tap()
            try press(app, driver, "agent-model-effort")
            guard element(app, "agent-model-level-default").isEnabled else {
                throw RenderFailure.unreachable("Default offered")
            }
        },
        RenderScenario(name: "agentmodel-11-session", purpose: "the session’s sheet: the same list, Effort and Permission at its foot", arguments: agentModelArguments(session: true)) {
            app, driver in
            pastLoader()
            try driver.requireExists(app.buttons["session.composer.settings"], "the reply box's model chip").tap()
            try driver.requireExists(app.buttons["agent-model-permission"], "Permission")
            try driver.requireExists(app.textFields["agent-model-search"], "the sheet's search")
        },
    ]

    /// The session run `session` of the picker fleet, with `-CC_PICKER_CODEX_PLAN YES` where `codexPlan` and `-CC_PICKER_FULL_ACCESS YES` where `fullAccess`.
    private static func permsArguments(
        session: String? = nil, codexPlan: Bool = false, fullAccess: Bool = false, idle: Bool = false, answer: String? = nil
    ) -> [String] {
        agentModelArguments() + (codexPlan ? ["-CC_PICKER_CODEX_PLAN", "YES"] : [])
            + (fullAccess ? ["-CC_PICKER_FULL_ACCESS", "YES"] : [])
            + (answer == nil || idle ? [] : ["-CC_PICKER_WORKING", "YES"])
            + (answer.map { ["-CC_FIXTURE_SETTING", $0] } ?? [])
            + (session.map { ["-CC_DEEPLINK", "codeconnect://session/\($0)"] } ?? [])
    }

    /// The start's Agent and model step on `agent`: its Default row is chosen, which closes the step, and Ready's row
    /// opens it again over that agent, then its Permission menu.
    private static func toPermissionMenu(_ app: XCUIApplication, _ driver: RenderDriver, _ agent: String) throws {
        try toSheet(app, driver)
        try press(app, driver, "agent-model-provider-\(agent)")
        try press(app, driver, "agent-model-row-\(agent)-default")
        try press(app, driver, "start-place-main")
        try press(app, driver, "start-summary-Agent and model")
        try press(app, driver, "agent-model-permission")
    }

    /// The session's sheet, its Permission menu, `mode` and, where it asks, the confirmation's Switch Mode: the sheet reads what ccd answered.
    private static func switchTo(_ app: XCUIApplication, _ driver: RenderDriver, _ mode: String, confirming: Bool) throws {
        try toSessionSheet(app, driver)
        try press(app, driver, "agent-model-permission")
        try press(app, driver, "agent-model-mode-\(mode)")
        if confirming { try press(app, driver, "settings.mode.confirm") }
    }

    /// The sheet's Permission row reads `value` within a few seconds: the mode the run is in, as the daemon's report of it said.
    private static func expectPermissionRow(_ app: XCUIApplication, _ value: String) throws {
        let row = app.buttons["agent-model-permission"]
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if (row.value as? String)?.contains(value) == true { return }
            Thread.sleep(forTimeInterval: 0.25)
        }
        throw RenderFailure.unreachable("the Permission row reads \(value): \(String(describing: row.value))")
    }

    private static func toSessionSheet(_ app: XCUIApplication, _ driver: RenderDriver) throws {
        pastLoader()
        try driver.requireExists(app.buttons["session.composer.settings"], "the reply box's model chip").tap()
        try driver.requireExists(app.buttons["agent-model-permission"], "Permission")
    }

    /// Full Access in every ACP agent's menu, and the Plan mark of a Codex run in Full Access.
    static let perms: [RenderScenario] = [
        RenderScenario(name: "perms-1-opencode-start-menu", purpose: "a start's Permission menu for OpenCode: build, plan and Full Access in red", arguments: permsArguments()) {
            app, driver in
            try toPermissionMenu(app, driver, "opencode")
            try driver.requireExists(app.buttons["agent-model-mode-full-access"], "OpenCode's no-asking mode")
        },
        RenderScenario(name: "perms-2-opencode-start-confirm", purpose: "choosing Full Access at a start: the confirmation", arguments: permsArguments()) {
            app, driver in
            try toPermissionMenu(app, driver, "opencode")
            try press(app, driver, "agent-model-mode-full-access")
            try driver.requireExists(app.buttons["start.mode.confirm"], "the confirmation")
        },
        RenderScenario(name: "perms-3-omp-start-menu", purpose: "a start's Permission menu for Oh My Pi: default, plan and Full Access in red", arguments: permsArguments()) {
            app, driver in
            try toPermissionMenu(app, driver, "omp")
            try driver.requireExists(app.buttons["agent-model-mode-full-access"], "Oh My Pi's Full Access")
        },
        RenderScenario(name: "perms-4-grok-session-menu", purpose: "a Grok Build run, which lists no mode of its own: its Permission menu lists Ask and Full Access", arguments: permsArguments(session: "fx-7")) {
            app, driver in
            try toSessionSheet(app, driver)
            try press(app, driver, "agent-model-permission")
            try driver.requireExists(app.buttons["agent-model-mode-ask-first"], "the mode in force")
        },
        RenderScenario(name: "perms-5-opencode-session-menu", purpose: "an OpenCode run: its menu lists build, plan and Full Access", arguments: permsArguments(session: "fx-4")) {
            app, driver in
            try toSessionSheet(app, driver)
            try press(app, driver, "agent-model-permission")
            try driver.requireExists(app.buttons["agent-model-mode-full-access"], "a mode of the menu")
        },
        RenderScenario(name: "perms-6-opencode-full-access-session-sheet", purpose: "an OpenCode run switched to Full Access: the Permission row reads Full Access", arguments: permsArguments(session: "fx-4", fullAccess: true)) {
            app, driver in
            try toSessionSheet(app, driver)
        },
        RenderScenario(name: "perms-7-opencode-full-access-session-menu", purpose: "that run's Permission menu: Full Access marked, the others there to go back to", arguments: permsArguments(session: "fx-4", fullAccess: true)) {
            app, driver in
            try toSessionSheet(app, driver)
            try press(app, driver, "agent-model-permission")
            try driver.requireExists(app.buttons["agent-model-mode-build"], "a mode to go back to")
        },
        RenderScenario(name: "perms-10-opencode-switch-between-turns", purpose: "an idle OpenCode run switched to Full Access: ccd answers `now` and the Permission row reads Full Access", arguments: permsArguments(session: "fx-4", idle: true, answer: "now")) {
            app, driver in
            try switchTo(app, driver, "full-access", confirming: true)
            try expectPermissionRow(app, "Full Access")
        },
        RenderScenario(name: "perms-11-opencode-switch-mid-turn-to-full-access", purpose: "an OpenCode run in the middle of a turn switched to Full Access: ccd answers `now`, the host answers from then, and the Permission row reads Full Access", arguments: permsArguments(session: "fx-4", answer: "now")) {
            app, driver in
            try switchTo(app, driver, "full-access", confirming: true)
            try expectPermissionRow(app, "Full Access")
        },
        RenderScenario(name: "perms-12-opencode-switch-mid-turn-back", purpose: "an OpenCode run in Full Access, in the middle of a turn, switched back to build: ccd answers `now` (the host stops answering at once) and the Permission row reads build", arguments: permsArguments(session: "fx-4", fullAccess: true, answer: "now")) {
            app, driver in
            try switchTo(app, driver, "build", confirming: false)
            try expectPermissionRow(app, "build")
        },
        RenderScenario(name: "perms-13-opencode-model-mid-turn", purpose: "an OpenCode run in the middle of a turn given another model: ccd answers `next_turn` and the note says the model changes no later than the next message", arguments: permsArguments(session: "fx-4", answer: "next_turn")) {
            app, driver in
            try toSessionSheet(app, driver)
            try press(app, driver, "agent-model-row-opencode-openai/gpt-5.4")
            let note = try driver.requireExists(element(app, "session.composer.note"), "the note under the reply box")
            guard note.label.contains("no later than your next message") else {
                throw RenderFailure.unreachable("the note saying the model changes no later than the next message: \(note.label)")
            }
        },
        RenderScenario(name: "perms-8-codex-plan-mark-sheet", purpose: "a Codex run in Full Access put in Plan: the Permission row reads Full Access with a Plan mark", arguments: permsArguments(session: "fx-2", codexPlan: true)) {
            app, driver in
            try toSessionSheet(app, driver)
        },
        RenderScenario(name: "perms-9-codex-no-mark-sheet", purpose: "the same Codex run in Default: no mark", arguments: permsArguments(session: "fx-2")) {
            app, driver in
            try toSessionSheet(app, driver)
        },
    ]

    /// A start's Permission row and the session's, as the person meets them: the row, its menu, the confirmation a mode
    /// that works without asking asks first, and Ready's one row once a mode is chosen.
    static let startMode: [RenderScenario] = [
        RenderScenario(name: "startmode-1-sheet", purpose: "a start's Agent and model step: Effort and Permission at its foot", arguments: agentModelArguments()) {
            app, driver in
            try toSheet(app, driver)
            try driver.requireExists(app.buttons["agent-model-permission"], "the Permission row")
        },
        RenderScenario(name: "startmode-2-menu", purpose: "a start's Permission menu: the modes, the one in force marked", arguments: agentModelArguments()) {
            app, driver in
            try toSheet(app, driver)
            try press(app, driver, "agent-model-permission")
            try driver.requireExists(app.buttons["agent-model-mode-bypassPermissions"], "a mode of the menu")
        },
        RenderScenario(name: "startmode-3-confirm", purpose: "a start's confirmation of a mode that works without asking", arguments: agentModelArguments()) {
            app, driver in
            try toSheet(app, driver)
            try press(app, driver, "agent-model-permission")
            try press(app, driver, "agent-model-mode-bypassPermissions")
            try driver.requireExists(app.buttons["start.mode.confirm"], "the confirmation")
        },
        RenderScenario(name: "startmode-4-ready", purpose: "Ready's one row for the agent, model, effort and mode", arguments: agentModelArguments()) {
            app, driver in
            try toSheet(app, driver)
            try chooseEffort(app, driver, "high")
            try press(app, driver, "agent-model-permission")
            try press(app, driver, "agent-model-mode-acceptEdits")
            try press(app, driver, "agent-model-row-claude-default")
            try press(app, driver, "start-place-main")
            let row = try driver.requireExists(app.buttons["start-summary-Agent and model"], "the Agent and model row")
            guard row.label.contains("High"), row.label.contains("Accept edits") else {
                throw RenderFailure.unreachable("the row naming High and Accept edits: \(row.label)")
            }
        },
        RenderScenario(name: "startmode-8-ready-none", purpose: "Ready's one row with no mode chosen: it names the mode the agent starts in", arguments: agentModelArguments()) {
            app, driver in
            try toSheet(app, driver)
            try chooseEffort(app, driver, "high")
            try press(app, driver, "agent-model-row-claude-default")
            try press(app, driver, "start-place-main")
            let row = try driver.requireExists(app.buttons["start-summary-Agent and model"], "the Agent and model row")
            guard row.label.contains("High"), row.label.contains("Ask before edits") else {
                throw RenderFailure.unreachable("the row naming High and Ask before edits: \(row.label)")
            }
        },
        RenderScenario(name: "startmode-5-session-sheet", purpose: "the session's sheet, as the start's is", arguments: agentModelArguments(session: true)) {
            app, driver in
            pastLoader()
            try driver.requireExists(app.buttons["session.composer.settings"], "the reply box's model chip").tap()
            try driver.requireExists(app.buttons["agent-model-permission"], "Permission")
        },
        RenderScenario(name: "startmode-6-session-menu", purpose: "the session's Permission menu", arguments: agentModelArguments(session: true)) {
            app, driver in
            pastLoader()
            try driver.requireExists(app.buttons["session.composer.settings"], "the reply box's model chip").tap()
            try press(app, driver, "agent-model-permission")
            try driver.requireExists(app.buttons["agent-model-mode-bypassPermissions"], "a mode of the menu")
        },
        RenderScenario(name: "startmode-7-session-confirm", purpose: "the session's confirmation of a mode that works without asking", arguments: agentModelArguments(session: true)) {
            app, driver in
            pastLoader()
            try driver.requireExists(app.buttons["session.composer.settings"], "the reply box's model chip").tap()
            try press(app, driver, "agent-model-permission")
            try press(app, driver, "agent-model-mode-bypassPermissions")
            try driver.requireExists(app.buttons["settings.mode.confirm"], "the confirmation")
        },
    ]
}
