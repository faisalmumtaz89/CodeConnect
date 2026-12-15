import XCTest

/// Start in a sandbox: where the session runs (the destination step), the steps of the start with the sign-in step of
/// each agent and its failures, and the ask that starts sessions in sandboxes. A pass of these alone is
/// `testRendersSandboxStartAtLarge`.
extension RenderCatalog {
    static let sandboxStart: [RenderScenario] = [
        RenderScenario(
            name: "sandbox-start-destination-old-home", purpose: "Start: the rows dimmed with the reason a home from before sandboxes gives (VG2)",
            arguments: args() + ["-CC_FIXTURE_SANDBOXES", "YES"]
        ) { app, driver in
            try toReady(app, driver)
            try tap(app, "start-summary-Place", driver)
            try driver.requireExists(app.buttons["start-destination-e2b"], "E2B in the destination list")
        },
        RenderScenario(
            name: "sandbox-start-destination", purpose: "Start: where it runs, E2B the Default and Daytona under Sandboxes",
            arguments: args() + ["-CC_FIXTURE_SANDBOXES", "YES", "-CC_FIXTURE_SANDBOX_HOME", "YES"]
        ) { app, driver in
            try toReady(app, driver)
            try tap(app, "start-summary-Place", driver)
            try driver.requireExists(app.buttons["start-destination-e2b"], "E2B in the destination list")
        },
        RenderScenario(
            name: "sandbox-start-ready", purpose: "Start: Ready with E2B chosen, no account row",
            arguments: args() + ["-CC_FIXTURE_SANDBOXES", "YES", "-CC_FIXTURE_SANDBOX_HOME", "YES"]
        ) { app, driver in
            try toReady(app, driver)
            try tap(app, "start-summary-Place", driver)
            try tap(app, "start-destination-e2b", driver)
            try driver.requireExists(app.buttons["start-go"], "Start")
        },
        RenderScenario(
            name: "sandbox-start-none-added", purpose: "Start: where it runs with no provider added, Set Up Sandboxes",
            arguments: args()
        ) { app, driver in
            try toReady(app, driver)
            try tap(app, "start-summary-Place", driver)
            try driver.requireExists(app.buttons["start-destination-settings"], "Set Up Sandboxes")
        },
        RenderScenario(
            name: "sandbox-start-claude", purpose: "A start in a sandbox at Claude's sign-in, a code pasted",
            arguments: ["-CC_FIXTURE", "deck", "-CC_SANDBOX_START", "claude"]
        ) { app, driver in
            let field = try driver.requireExists(app.descendants(matching: .any)["sandbox-start-code"].firstMatch, "the code field")
            field.tap()
            field.typeText("q7N2xR8fLm4k93TwZp6Hc2#c41e9a")
            try driver.requireExists(app.buttons["sandbox-start-sign-in"], "Sign In")
        },
        RenderScenario(
            name: "sandbox-start-codex", purpose: "A start in a sandbox at Codex's sign-in: the page, the code and the time left",
            arguments: ["-CC_FIXTURE", "deck", "-CC_SANDBOX_START", "codex"]
        ) { app, driver in
            try driver.requireExists(driver.text(containing: "AB12-CD34", in: app), "Codex's code")
        },
        RenderScenario(
            name: "sandbox-start-refused", purpose: "A start in a sandbox whose sign-in code was refused: the agent's words and Try Again",
            arguments: ["-CC_FIXTURE", "deck", "-CC_SANDBOX_START", "refused"]
        ) { app, driver in
            try driver.requireExists(app.buttons["sandbox-start-try-again"], "Try Again")
        },
        RenderScenario(
            name: "sandbox-start-failed", purpose: "A start in a sandbox the provider refused: its words and a way back",
            arguments: ["-CC_FIXTURE", "deck", "-CC_SANDBOX_START", "failed"]
        ) { app, driver in
            try driver.requireExists(driver.text(containing: "refused its key", in: app), "the provider's words")
        },
        RenderScenario(
            name: "sandbox-start-ask", purpose: "The ask to start sessions with E2B's sandbox on each row, on a device with no E2B key",
            arguments: ["-CC_FIXTURE", "startAsk", "-CC_DEEPLINK", "codeconnect://session/01M8MJ3MDP3NKB2YANVZCE93SF",
                        "-CC_START_ASK_PLACE", "e2b"]
        ) { app, driver in
            let review = try driver.requireExists(app.buttons["Review"].firstMatch, "Review")
            review.tap()
            try driver.requireExists(app.buttons["Start 2 Sessions"], "Start")
            try driver.requireExists(driver.text(containing: "E2B’s key isn’t on this iPhone", in: app), "the key note")
        },
    ]
}
