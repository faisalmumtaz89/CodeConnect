import XCTest

@testable import CodeConnect
@testable import CodeConnectKit

/// **At accessibility sizes a card's quieter controls move from the bar to its footer**, for every card but one answered
/// by Codex's numbered options, whose bar keeps its own `Come back to this` at every size.
@MainActor
final class CardFooterControlsTests: XCTestCase {

    func testAnAntigravityCardKeepsItsQuieterControlsAtAccessibilitySizes() {
        XCTAssertTrue(DecisionCardView.footerHoldsSubordinates(surface: .allowDeny(allowForSession: false), isAccessibilitySize: true, isActionable: true))
    }

    func testClaudeKeepsThemAndCodexKeepsItsOwn() {
        XCTAssertTrue(DecisionCardView.footerHoldsSubordinates(surface: .allowDeny(allowForSession: false), isAccessibilitySize: true, isActionable: true))
        XCTAssertFalse(DecisionCardView.footerHoldsSubordinates(surface: .codexOptions([]), isAccessibilitySize: true, isActionable: true))
    }

    /// A Codex MCP-tool card is answered Allow or Deny, so its quieter controls move as Claude's do; a Codex card the
    /// phone can't answer (its link down, say) keeps its way past the same way.
    func testACodexAllowOrDenyCardMovesThemAsClaudesDoes() {
        XCTAssertTrue(DecisionCardView.footerHoldsSubordinates(surface: .allowDeny(allowForSession: true), isAccessibilitySize: true, isActionable: true))
        XCTAssertTrue(DecisionCardView.footerHoldsSubordinates(surface: .noneAnswerable, isAccessibilitySize: true, isActionable: true))
    }

    /// A card the phone can't answer still waits in the Deck: at accessibility sizes its footer keeps `Come back to
    /// this`, the reader's only way past it to the cards behind.
    func testAReadOnlyCardKeepsItsWayPastAtAccessibilitySizes() {
        XCTAssertTrue(DecisionCardView.footerHoldsSubordinates(surface: .noneAnswerable, isAccessibilitySize: true, isActionable: true))
    }

    func testTheFooterHoldsNoneAtOtherSizesOrOnACardThatCannotBeAnswered() {
        XCTAssertFalse(DecisionCardView.footerHoldsSubordinates(surface: .allowDeny(allowForSession: false), isAccessibilitySize: false, isActionable: true))
        XCTAssertFalse(DecisionCardView.footerHoldsSubordinates(surface: .allowDeny(allowForSession: false), isAccessibilitySize: true, isActionable: false))
    }
}
