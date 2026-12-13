import XCTest

extension XCUIApplication {
    /// Opens every folded run of calls the conversation draws on screen (`session.group.fold.*`, collapsed) and lists
    /// every call of each ("Show all"), so a test that reads each call's own row finds it: adjacent calls fold into one
    /// closed row (`ConversationRows`), which opens on its latest five.
    func openToolRuns() {
        let closed = descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH 'session.group.fold.' AND value == 'Collapsed'"))
        for _ in 0..<10 where closed.count > 0 {
            closed.element(boundBy: 0).tap()
            _ = closed.element(boundBy: 0).waitForNonExistence(timeout: 2)
        }
        let more = descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH 'session.group.more.' AND label BEGINSWITH 'Show all'"))
        for _ in 0..<10 where more.count > 0 {
            more.element(boundBy: 0).tap()
            _ = more.element(boundBy: 0).waitForNonExistence(timeout: 2)
        }
    }
}
