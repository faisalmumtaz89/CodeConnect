import XCTest

extension RenderCatalog {
    /// A session in a sandbox that is paused, at its provider's cap or has its agent's sign-in refused, and its End card. A
    /// pass of these alone is `testRendersSandboxStatesAtLarge`.
    static let sandboxStates: [RenderScenario] = {
        // Each session titled, as one in a sandbox always is: it began with a message.
        func standing(_ state: String, deepLink: Bool = true) -> [String] {
            ["-CC_FIXTURE", "deck", "-CC_FIXTURE_TITLES", "YES", "-CC_FIXTURE_IN_SANDBOX", "first", "-CC_SANDBOX_STANDING", state,
             "-CC_SANDBOX_STANDING_SESSION", "fx-1"] + (deepLink ? ["-CC_DEEPLINK", "codeconnect://session/fx-1"] : [])
        }
        return [
            RenderScenario(
                name: "sandbox-state-list-paused", purpose: "The list: a paused session in E2B says so where a computer's name goes",
                arguments: standing("paused", deepLink: false)
            ) { app, driver in
                try driver.fleet(app)
                try driver.requireExists(
                    app.buttons.matching(NSPredicate(format: "label CONTAINS 'E2B · Paused'")).firstMatch, "a row that is paused on E2B")
            },
            RenderScenario(
                name: "sandbox-state-paused", purpose: "A paused session: its header, when it paused, and the box that wakes it",
                arguments: standing("paused")
            ) { app, driver in
                try driver.requireExists(driver.text(containing: "Paused after 5 quiet minutes", in: app), "when it paused")
            },
            RenderScenario(
                name: "sandbox-state-paused-reopened",
                purpose: "A paused session opened with its sandbox's link down and its conversation from the cache: as last seen",
                arguments: standing("paused") + ["-CC_FIXTURE_LINK", "offline", "-CC_FIXTURE_CACHED", "300"]
            ) { app, driver in
                try driver.requireExists(driver.text(containing: "Paused after 5 quiet minutes", in: app), "when it paused")
                XCTAssertFalse(app.buttons["Try again"].exists, "no banner of the link's")
                XCTAssertFalse(driver.text(containing: "From the cache", in: app).exists, "no banner of the cache's")
            },
            RenderScenario(
                name: "sandbox-state-cap", purpose: "A session at E2B's monthly cap: Move home, and Raise Cap dimmed on the iPhone",
                arguments: standing("cap")
            ) { app, driver in
                try driver.requireExists(driver.text(containing: "E2B monthly cap reached", in: app), "the cap")
                try driver.requireExists(app.buttons["session-standing-raise-cap"], "Raise Cap")
            },
            RenderScenario(
                name: "sandbox-state-sign-in", purpose: "A session whose agent's sandbox sign-in was refused: Sign In Again",
                arguments: standing("sign-in")
            ) { app, driver in
                try driver.requireExists(app.buttons["session-standing-sign-in"], "Sign In Again")
            },
            RenderScenario(
                name: "sandbox-state-sign-in-again", purpose: "Sign In Again under way in the session: Claude's link and a code box",
                arguments: standing("sign-in") + ["-CC_SANDBOX_MOVE", "again", "-CC_SANDBOX_MOVE_SESSION", "fx-1"]
            ) { app, driver in
                try driver.requireExists(app.descendants(matching: .any)["sandbox-start-code"].firstMatch, "the code field")
            },
            RenderScenario(
                name: "sandbox-state-start-sign-in",
                purpose: "A session another device is starting in E2B, at its agent's sign-in: the step here, Claude's link and a code box",
                arguments: standing("start-sign-in")
            ) { app, driver in
                try driver.requireExists(driver.text(containing: "Signing in to Claude", in: app), "the step")
                try driver.requireExists(app.descendants(matching: .any)["sandbox-start-code"].firstMatch, "the code field")
            },
            RenderScenario(
                name: "sandbox-state-end-card", purpose: "The End card of a session in a sandbox: its work comes home first",
                arguments: ["-CC_FIXTURE", "deck", "-CC_END_ASK", "plain"]
            ) { app, driver in
                try driver.requireExists(app.buttons["endRun.confirm"], "End Session")
            },
            RenderScenario(
                name: "sandbox-state-end-card-stash", purpose: "The End card with a stash left in the sandbox named",
                arguments: ["-CC_FIXTURE", "deck", "-CC_END_ASK", "stash"]
            ) { app, driver in
                try driver.requireExists(app.buttons["endRun.confirm"], "End Session")
            },
            RenderScenario(
                name: "sandbox-state-end-card-lost", purpose: "The End card of a session whose work cannot come home: one more row",
                arguments: ["-CC_FIXTURE", "deck", "-CC_END_ASK", "lost"]
            ) { app, driver in
                try driver.requireExists(app.buttons["endRun.confirm"], "End Session")
            },
            RenderScenario(
                name: "sandbox-state-ending", purpose: "A session being ended: the work comes home, then the sandbox is deleted",
                arguments: ["-CC_FIXTURE", "deck", "-CC_DEEPLINK", "codeconnect://session/fx-1", "-CC_SANDBOX_MOVE", "end",
                            "-CC_SANDBOX_MOVE_SESSION", "fx-1"]
            ) { app, driver in
                try driver.requireExists(driver.text(containing: "Bringing back the code", in: app), "the step under way")
            },
        ]
    }()
}
