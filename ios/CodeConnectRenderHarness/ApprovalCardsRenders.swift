import XCTest

/// `fx-2`'s chat on the deck with `-CC_FIXTURE_APPROVALS`: three answered approvals (a Write from a Mac, a command from
/// a Mac, a read from an iPhone) and a pending Edit, whose path is short or long, drawn as today's card and as each
/// `-CC_APPROVAL_OPTION`.
extension RenderCatalog {
    private static func approvalCards(option: Int?, longPath: Bool) -> RenderScenario {
        let path = longPath ? "long" : "short"
        return RenderScenario(
            name: "cards-\(option.map { "option-\($0)" } ?? "before")-\(path)",
            purpose: "the chat's approvals, \(option.map { "option \($0)" } ?? "as they are today"), a \(path) path",
            arguments: [
                "-CC_FIXTURE", "deck", "-CC_FIXTURE_APPROVALS", longPath ? "LONG" : "YES",
                "-CC_DEEPLINK", "codeconnect://session/fx-2",
            ] + (option.map { ["-CC_APPROVAL_OPTION", String($0)] } ?? [])
        ) { app, driver in
            try driver.require(driver.element(containing: "Router.swift", in: app), "the pending Edit's path")
            Thread.sleep(forTimeInterval: 3)
        }
    }

    static let approvalCards: [RenderScenario] =
        [nil, 4, 5, 6, 7, 8].flatMap { option in [true, false].map { approvalCards(option: option, longPath: $0) } }
}
