import XCTest

@testable import CodeConnect
@testable import CodeConnectKit

/// **At accessibility sizes a card's quieter controls move from the bar to its footer**, for every card answered Allow
/// or Deny, whatever its agent: Claude, Antigravity, and a Codex MCP-tool card. Not Codex's numbered options, whose bar
/// keeps its own `Come back to this` at every size, and not a card with no answer.
@MainActor
final class CardFooterControlsTests: XCTestCase {

    func testACardAnsweredAllowOrDenyKeepsItsQuieterControlsAtAccessibilitySizes() {
        XCTAssertTrue(
            DecisionCardView.footerHoldsSubordinates(
                surface: .allowDeny(allowForSession: false), isAccessibilitySize: true, isActionable: true))
        XCTAssertTrue(
            DecisionCardView.footerHoldsSubordinates(
                surface: .allowDeny(allowForSession: true), isAccessibilitySize: true, isActionable: true))
    }

    func testCodexOptionsKeepTheirOwnAndACardWithNoAnswerHasNone() {
        XCTAssertFalse(
            DecisionCardView.footerHoldsSubordinates(
                surface: .codexOptions([]), isAccessibilitySize: true, isActionable: true))
        XCTAssertFalse(
            DecisionCardView.footerHoldsSubordinates(
                surface: .noneAnswerable, isAccessibilitySize: true, isActionable: true))
    }

    func testTheFooterHoldsNoneAtOtherSizesOrOnACardThatCannotBeAnswered() {
        XCTAssertFalse(
            DecisionCardView.footerHoldsSubordinates(
                surface: .allowDeny(allowForSession: false), isAccessibilitySize: false, isActionable: true))
        XCTAssertFalse(
            DecisionCardView.footerHoldsSubordinates(
                surface: .allowDeny(allowForSession: false), isAccessibilitySize: true, isActionable: false))
    }
}
