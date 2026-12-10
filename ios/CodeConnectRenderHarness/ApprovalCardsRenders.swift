import XCTest

/// `fx-2`'s chat on the deck with `-CC_FIXTURE_APPROVALS`: two answered approvals (a Write from a Mac, a command from an
/// iPhone) and a pending Edit, drawn as today's card and as each `-CC_APPROVAL_OPTION`.
extension RenderCatalog {
    private static func approvalCards(option: Int?) -> RenderScenario {
        RenderScenario(
            name: option.map { "cards-option-\($0)" } ?? "cards-before",
            purpose: option.map { "the chat's approvals, option \($0)" } ?? "the chat's approvals as they are today",
            arguments: ["-CC_FIXTURE", "deck", "-CC_FIXTURE_APPROVALS", "YES", "-CC_DEEPLINK", "codeconnect://session/fx-2"]
                + (option.map { ["-CC_APPROVAL_OPTION", String($0)] } ?? [])
        ) { app, driver in
            try driver.require(driver.element(containing: "Router.swift", in: app), "the pending Edit's path")
            Thread.sleep(forTimeInterval: 3)
        }
    }

    static let approvalCards: [RenderScenario] = [nil, 1, 2, 3].map(approvalCards(option:))
}
