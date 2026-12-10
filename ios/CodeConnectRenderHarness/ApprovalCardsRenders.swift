import XCTest

/// `fx-2`'s chat on the deck with `-CC_FIXTURE_APPROVALS`: three answered approvals (a Write from a Mac, a command from
/// a Mac, a read from an iPhone) and a waiting Edit whose path is short or long, or with a second waiting approval
/// behind it.
extension RenderCatalog {
    private static func approvals(_ variant: String, _ name: String, _ purpose: String) -> RenderScenario {
        RenderScenario(
            name: "approvals-\(name)", purpose: purpose,
            arguments: [
                "-CC_FIXTURE", "deck", "-CC_FIXTURE_APPROVALS", variant, "-CC_DEEPLINK", "codeconnect://session/fx-2",
            ]
        ) { app, driver in
            try driver.require(driver.element(containing: "Pending approval", in: app), "the conversation's line")
            Thread.sleep(forTimeInterval: 3)
        }
    }

    private static let approvalWithStop = RenderScenario(
        name: "approvals-stop", purpose: "the dock of a card that waits on a running turn, with the turn's Stop",
        arguments: ["-CC_CODEX", "stop-offered", "-CC_DEEPLINK", "codeconnect://session/cx-1"]
    ) { app, driver in
        try driver.require(app.buttons["stop-cx-1"], "the turn's Stop in the dock")
        Thread.sleep(forTimeInterval: 3)
    }

    static let approvals: [RenderScenario] = [
        approvals("YES", "short", "the chat's approvals, a short path in the dock"),
        approvals("LONG", "long", "the chat's approvals, a path of ninety characters in the dock"),
        approvals("TWO", "two", "the chat's approvals with a second request waiting behind the first"),
        approvals("LONGCMD", "longcommand", "the chat's approvals, an answered call whose name is a long command line"),
        approvalWithStop,
    ]
}
