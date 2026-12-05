import XCTest

extension XCUIElement {
    /// Scrolls a target clear of the home tabs before tapping it.
    func scrollClearOfTheBar(in app: XCUIApplication) {
        let tab = app.buttons["tab-sessions"]
        for _ in 0..<8 {
            guard tab.exists, frame.midY > tab.frame.minY - 12 else { break }
            app.swipeUp()
        }
    }
}
