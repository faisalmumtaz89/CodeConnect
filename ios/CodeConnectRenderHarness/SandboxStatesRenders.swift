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
                // Home lists the start with nothing recorded yet: `timeline`'s first session, which holds no card.
                arguments: ["-CC_FIXTURE", "timeline", "-CC_SANDBOX_STANDING", "start-sign-in", "-CC_SANDBOX_STANDING_SESSION", "fx-1",
                            "-CC_DEEPLINK", "codeconnect://session/fx-1"]
            ) { app, driver in
                try driver.requireExists(driver.text(containing: "Signing in to Claude", in: app), "the step")
                let field = try driver.requireExists(app.descendants(matching: .any)["sandbox-start-code"].firstMatch, "the code field")
                try driver.requireExists(driver.text(containing: "Moving to E2B", in: app), "the reply waits for the start")
                XCTAssertFalse(driver.text(containing: "Nothing recorded", in: app).exists, "no empty state beside the step")
                XCTAssertFalse(driver.text(containing: "Working", in: app).exists, "not Working while it waits on the person")
                // Nothing warns before anything is typed: the box's placeholder says what it wants.
                let said = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Paste the code"))
                XCTAssertFalse(
                    said.allElementsBoundByIndex.contains { $0.frame.minY > field.frame.maxY }, "no warning under Sign In")
                // Cancel and Sign In stand as Deny and Allow do: one height, one line, the width shared.
                let cancel = app.buttons["sandbox-start-cancel"], signIn = app.buttons["sandbox-start-sign-in"]
                try driver.requireExists(signIn, "Sign In")
                XCTAssertEqual(cancel.frame.minY, signIn.frame.minY, "Cancel and Sign In on one line")
                XCTAssertEqual(cancel.frame.height, signIn.frame.height, "Cancel and Sign In one height")
                XCTAssertEqual(cancel.frame.width, signIn.frame.width, accuracy: 1, "Cancel and Sign In share the width")
                XCTAssertFalse(signIn.isEnabled, "Sign In waits for a code")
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
                name: "sandbox-state-end-card-start", purpose: "The End card of a start another device began: nothing ran there",
                arguments: ["-CC_FIXTURE", "deck", "-CC_END_ASK", "start"]
            ) { app, driver in
                try driver.requireExists(app.buttons["endRun.confirm"], "End Session")
                try driver.requireExists(driver.text(containing: "Nothing ran there", in: app), "the start's note")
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
