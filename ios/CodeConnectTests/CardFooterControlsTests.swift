import XCTest

@testable import CodeConnect
@testable import CodeConnectKit

/// **At accessibility sizes a card's quieter controls move from the bar to its footer**, for every agent whose bar holds
/// them at the other sizes: Claude, Antigravity, an agent the app doesn't know. Not Codex, whose bar keeps its own
/// `Come back to this` at every size.
@MainActor
final class CardFooterControlsTests: XCTestCase {

    func testAnAntigravityCardKeepsItsQuieterControlsAtAccessibilitySizes() {
        XCTAssertTrue(DecisionCardView.footerHoldsSubordinates(agent: .antigravity, surface: .allowDeny(allowForSession: false), isAccessibilitySize: true, isActionable: true))
    }

    func testClaudeKeepsThemAndCodexKeepsItsOwn() {
        XCTAssertTrue(DecisionCardView.footerHoldsSubordinates(agent: .claude, surface: .allowDeny(allowForSession: false), isAccessibilitySize: true, isActionable: true))
        XCTAssertFalse(DecisionCardView.footerHoldsSubordinates(agent: .codex, surface: .codexOptions([]), isAccessibilitySize: true, isActionable: true))
    }

    /// A Codex MCP-tool card is answered Allow or Deny, so its bar is Claude's and its quieter controls move as Claude's
    /// do; any other Codex card keeps its own.
    func testACodexAllowOrDenyCardMovesThemAsClaudesDoes() {
        XCTAssertTrue(DecisionCardView.footerHoldsSubordinates(agent: .codex, surface: .allowDeny(allowForSession: true), isAccessibilitySize: true, isActionable: true))
        XCTAssertFalse(DecisionCardView.footerHoldsSubordinates(agent: .codex, surface: .noneAnswerable, isAccessibilitySize: true, isActionable: true))
    }

    /// A card the phone can't answer still waits in the Deck: at accessibility sizes its footer keeps `Come back to
    /// this`, the reader's only way past it to the cards behind.
    func testAReadOnlyCardKeepsItsWayPastAtAccessibilitySizes() {
        XCTAssertTrue(DecisionCardView.footerHoldsSubordinates(agent: .claude, surface: .noneAnswerable, isAccessibilitySize: true, isActionable: true))
    }

    func testTheFooterHoldsNoneAtOtherSizesOrOnACardThatCannotBeAnswered() {
        XCTAssertFalse(DecisionCardView.footerHoldsSubordinates(agent: .antigravity, surface: .allowDeny(allowForSession: false), isAccessibilitySize: false, isActionable: true))
        XCTAssertFalse(DecisionCardView.footerHoldsSubordinates(agent: .antigravity, surface: .allowDeny(allowForSession: false), isAccessibilitySize: true, isActionable: false))
    }
}
