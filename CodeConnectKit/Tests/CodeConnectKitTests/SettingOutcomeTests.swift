import XCTest

@testable import CodeConnectKit

final class SettingOutcomeTests: XCTestCase {
    /// A change that applies from the next turn promises no more than the next message: some agents take it inside the
    /// running turn and some at the next one, and the sentence is true for both.
    func testAChangeThatAppliesFromTheNextTurnSaysItHoldsNoLaterThanTheNextMessage() {
        for (kind, noun) in [(SettingKind.model, "Model"), (.effort, "Effort"), (.mode, "Mode")] {
            XCTAssertEqual(
                SettingOutcome.of(setting: kind, label: "Sonnet", result: .applied(applies: .nextTurn)),
                SettingOutcome(text: "\(noun) changes to Sonnet no later than your next message.", tone: .neutral))
        }
        XCTAssertEqual(
            SettingOutcome.of(setting: .model, label: "Sonnet", result: .applied(applies: .now)),
            SettingOutcome(text: "Model set to Sonnet.", tone: .success))
    }
}
