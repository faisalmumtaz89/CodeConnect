import XCTest

extension RenderCatalog {
    /// A session in a sandbox that is paused, at its provider's cap or whose agent's sign-in ran out, and its Remove card. A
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
                try driver.requireExists(app.buttons["session-standing-resume"], "Resume")
            },
            RenderScenario(
                name: "sandbox-state-paused-reopened",
                purpose: "A paused session opened with its sandbox's link down and its conversation from the cache: as last seen",
                // A session that paused 5 quiet minutes after its turn, at 5:02 PM, with nothing waiting on the person:
                // `timeline`'s first conversation, drawn as the Mac's renders draw the session, its turn ending at 4:57 PM.
                arguments: ["-CC_FIXTURE", "timeline", "-CC_FIXTURE_NOW", "2026-12-15T16:58:08+03:00",
                            "-CC_SANDBOX_STANDING", "paused", "-CC_SANDBOX_STANDING_SESSION", "fx-6",
                            "-CC_DEEPLINK", "codeconnect://session/fx-6", "-CC_FIXTURE_LINK", "offline", "-CC_FIXTURE_CACHED", "300"]
            ) { app, driver in
                try driver.requireExists(driver.text(containing: "Paused after 5 quiet minutes", in: app), "when it paused")
                try driver.requireExists(driver.text(containing: "The router held 200 concurrent requests", in: app), "its conversation")
                XCTAssertFalse(app.buttons["Try again"].exists, "no banner of the link's")
                XCTAssertFalse(driver.text(containing: "From the cache", in: app).exists, "no banner of the cache's")
                XCTAssertFalse(driver.text(containing: "Can’t reach", in: app).exists, "nothing says a computer is out of reach")
            },
            RenderScenario(
                name: "sandbox-state-cap", purpose: "A session at E2B's monthly cap: Move home, and Raise Cap dimmed on the iPhone",
                arguments: standing("cap")
            ) { app, driver in
                try driver.requireExists(driver.text(containing: "E2B monthly cap reached", in: app), "the cap")
                try driver.requireExists(app.buttons["session-standing-raise-cap"], "Raise Cap")
                XCTAssertFalse(app.buttons["session-standing-resume"].isEnabled, "nothing wakes at the cap")
            },
            RenderScenario(
                name: "sandbox-state-sign-in", purpose: "A session whose agent's sign-in ran out with its computer off: what to do",
                arguments: standing("home-off")
            ) { app, driver in
                try driver.requireExists(driver.text(containing: "sign-in ran out", in: app), "what happened")
                try driver.requireExists(driver.text(containing: "Turn on lumen5090", in: app), "what to do")
            },
            RenderScenario(
                name: "sandbox-state-allow", purpose: "A session whose Claude account must be allowed in sandboxes again: Allow Again",
                arguments: standing("allow")
            ) { app, driver in
                try driver.requireExists(driver.text(containing: "needs your approval again", in: app), "what happened")
                try driver.requireExists(app.buttons["session-standing-allow"], "Allow Again")
                XCTAssertFalse(app.buttons["session-standing-move"].exists)
            },
            RenderScenario(
                name: "sandbox-state-waking", purpose: "A sandbox being woken: Resuming, off", arguments: standing("waking")
            ) { app, driver in
                let resume = try driver.requireExists(app.buttons["session-standing-resume"], "Resume")
                XCTAssertFalse(resume.isEnabled, "Resuming cannot be pressed")
            },
            RenderScenario(
                name: "sandbox-state-changes", purpose: "Changes of a paused session: Resume, and what it costs",
                arguments: standing("paused")
            ) { app, driver in
                try driver.openChanges(app)
                try driver.requireExists(driver.text(containing: "Resume the sandbox to see its changes", in: app), "what to do")
                try driver.requireExists(app.buttons["session-standing-resume"].firstMatch, "Resume")
            },
            RenderScenario(
                name: "sandbox-state-remove-card", purpose: "The Remove card of a session in a sandbox: what is lost, and how to keep it",
                arguments: standing("paused", deepLink: false) + ["-CC_REMOVE_ASK", "YES"]
            ) { app, driver in
                try driver.requireExists(app.buttons["remove.confirm"], "Remove")
                try driver.requireExists(driver.text(containing: "Work that hasn’t come home is lost", in: app), "what is lost")
            },
        ]
    }()
}
