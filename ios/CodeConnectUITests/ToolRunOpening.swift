import XCTest

extension XCUIApplication {
    /// Opens every folded run of calls the conversation draws on screen (`session.run.*`, closed), so a test that reads
    /// each call's own row finds it: adjacent calls fold into one closed row (`ConversationRows`).
    func openToolRuns() {
        let closed = descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH 'session.run.' AND value == 'closed'"))
        for _ in 0..<10 where closed.count > 0 {
            closed.element(boundBy: 0).tap()
            _ = closed.element(boundBy: 0).waitForNonExistence(timeout: 2)
        }
    }
}
