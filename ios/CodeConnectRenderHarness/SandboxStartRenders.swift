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

extension RenderCatalog {
    /// A session in a sandbox: its row, and a computer that cannot be removed while sessions of it are there.
    static let sandboxSession: [RenderScenario] = [
        RenderScenario(
            name: "sandbox-session-list", purpose: "The list: a session in E2B names it where a computer's name goes",
            arguments: ["-CC_FIXTURE", "deck", "-CC_FIXTURE_IN_SANDBOX", "first"]
        ) { app, driver in
            try driver.fleet(app)
            try driver.requireExists(
                app.buttons.matching(NSPredicate(format: "label CONTAINS 'on E2B'")).firstMatch, "a row that runs on E2B")
        },
        RenderScenario(
            name: "sandbox-session-remove-computer", purpose: "Remove this computer dimmed while its sessions are in sandboxes",
            arguments: secondMachineArguments + ["-CC_FIXTURE_SECOND_LIVE", "YES", "-CC_FIXTURE_IN_SANDBOX", "second"]
        ) { app, driver in
            try driver.openSettings(app)
            try driver.require(secondMachineRow(app), "the second computer's row").tap()
            try driver.require(app.buttons["Remove this computer"], "Remove this computer")
            try driver.requireExists(driver.text(containing: "1 session is in a sandbox", in: app), "the reason")
        },
    ]
}

extension RenderCatalog {
    /// A session moving between a computer and a sandbox: the Move card and the steps above the reply box. A pass of these
    /// alone is `testRendersSandboxMoveAtLarge`.
    static let sandboxMove: [RenderScenario] = [
        RenderScenario(
            name: "sandbox-move-card-out", purpose: "The Move card of a session on a computer: what moving it to E2B does",
            arguments: ["-CC_FIXTURE", "deck", "-CC_MOVE_ASK", "out"]
        ) { app, driver in
            try driver.requireExists(app.buttons["move.confirm"], "Move")
        },
        RenderScenario(
            name: "sandbox-move-card-home-stash", purpose: "The Move card of a session in a sandbox, a stash left in it named",
            arguments: ["-CC_FIXTURE", "deck", "-CC_MOVE_ASK", "stash"]
        ) { app, driver in
            try driver.requireExists(app.buttons["move.confirm"], "Move")
        },
        RenderScenario(
            name: "sandbox-move-sign-in", purpose: "A move at Claude's sign-in in the session itself, the code pasted",
            arguments: ["-CC_FIXTURE", "deck", "-CC_DEEPLINK", "codeconnect://session/fx-1", "-CC_SANDBOX_MOVE", "claude",
                        "-CC_SANDBOX_MOVE_SESSION", "fx-1"]
        ) { app, driver in
            let field = try driver.requireExists(app.descendants(matching: .any)["sandbox-start-code"].firstMatch, "the code field")
            field.tap()
            field.typeText("q7N2xR8fLm4k93TwZp6Hc2#c41e9a")
            try driver.requireExists(app.buttons["sandbox-start-sign-in"], "Sign In")
        },
        RenderScenario(
            name: "sandbox-start-in-session", purpose: "A start this device makes, at Claude's sign-in, on its session's own page",
            arguments: ["-CC_FIXTURE", "timeline", "-CC_DEEPLINK", "codeconnect://session/fx-1", "-CC_SANDBOX_MOVE", "start",
                        "-CC_SANDBOX_MOVE_SESSION", "fx-1"]
        ) { app, driver in
            try driver.requireExists(app.descendants(matching: .any)["sandbox-start-code"].firstMatch, "the code field")
            try driver.requireExists(driver.text(containing: "Starting in E2B", in: app), "the header")
            try driver.requireExists(driver.text(containing: "Starting in E2B. You can reply", in: app), "the reply box")
            XCTAssertFalse(driver.text(containing: "Nothing recorded", in: app).exists, "no empty state beside the step")
            XCTAssertFalse(driver.text(containing: "Working", in: app).exists, "not Working while it waits on the person")
        },
        RenderScenario(
            name: "sandbox-move-sending", purpose: "A move once the agent is signed in: the steps done, the code on its way",
            arguments: ["-CC_FIXTURE", "timeline", "-CC_DEEPLINK", "codeconnect://session/fx-6", "-CC_SANDBOX_MOVE", "sending",
                        "-CC_SANDBOX_MOVE_SESSION", "fx-6"]
        ) { app, driver in
            try driver.requireExists(driver.text(containing: "Sending the code", in: app), "the step under way")
            // The header stands as the timeline's notices do: its mark in the gutter, its words on the content column,
            // 52 pt from the screen's edge (`TimelineSpine`), where the steps' words are.
            let header = try driver.requireExists(driver.text(containing: "Moving to E2B", in: app), "the header")
            XCTAssertEqual(header.frame.minX, 52, accuracy: 1, "the header's words on the steps' column")
        },
        RenderScenario(
            name: "sandbox-move-folded", purpose: "A move once the session is there: its steps folded into one line",
            arguments: ["-CC_FIXTURE", "deck", "-CC_DEEPLINK", "codeconnect://session/fx-1", "-CC_SANDBOX_MOVE", "folded",
                        "-CC_SANDBOX_MOVE_SESSION", "fx-1"]
        ) { app, driver in
            let folded = try driver.requireExists(driver.text(containing: "Moved to E2B", in: app), "the folded line")
            XCTAssertEqual(folded.frame.minX, 52, accuracy: 1, "its words on the steps' column, its mark in the gutter")
        },
        RenderScenario(
            name: "sandbox-move-home", purpose: "A session coming home: one step, then the sandbox is gone",
            arguments: ["-CC_FIXTURE", "timeline", "-CC_DEEPLINK", "codeconnect://session/fx-6", "-CC_SANDBOX_MOVE", "home",
                        "-CC_SANDBOX_MOVE_SESSION", "fx-6"]
        ) { app, driver in
            try driver.requireExists(driver.text(containing: "Bringing back the code", in: app), "the step under way")
        },
        RenderScenario(
            name: "sandbox-move-failed", purpose: "A move that failed: the step's words and where the session stays",
            arguments: ["-CC_FIXTURE", "deck", "-CC_DEEPLINK", "codeconnect://session/fx-1", "-CC_SANDBOX_MOVE", "failed",
                        "-CC_SANDBOX_MOVE_SESSION", "fx-1"]
        ) { app, driver in
            let notice = try driver.requireExists(driver.text(containing: "nothing was lost", in: app), "the notice")
            XCTAssertEqual(notice.frame.minX, 52, accuracy: 1, "its words on the steps' column, its mark in the gutter")
        },
    ]
}
