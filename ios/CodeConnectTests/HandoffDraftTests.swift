import XCTest

@testable import CodeConnectKit

final class HandoffDraftTests: XCTestCase {
    func testSwitchRequiresAnExplicitTargetModelNotAFloatingDefault() {
        XCTAssertFalse(HandoffDraft.isConcreteModel(nil))
        XCTAssertFalse(HandoffDraft.isConcreteModel(""))
        XCTAssertFalse(HandoffDraft.isConcreteModel("default"))
        XCTAssertTrue(HandoffDraft.isConcreteModel("example-model"))
    }

    func testByteBudgetNeverTruncatesOrNormalizesAnEdit() {
        let atLimit = String(repeating: "é", count: 4096)
        var draft = HandoffDraft(brief: atLimit)
        XCTAssertTrue(draft.validBrief)
        draft.brief.append(" ")
        XCTAssertFalse(draft.validBrief)
        XCTAssertEqual(draft.brief.utf8.count, 8193)
        XCTAssertEqual(draft.brief, atLimit + " ")
        XCTAssertFalse(HandoffDraft(brief: " \n").validBrief)
    }

    func testAppendingEvidencePreservesExactWhitespaceAndAccountsForSeparator() {
        let original = String(repeating: "x", count: 8187)
        let draft = HandoffDraft(brief: original)
        XCTAssertEqual(draft.enriched(with: " é"), original + "\n\n é")
        XCTAssertNil(draft.enriched(with: " é "))
        XCTAssertEqual(draft.brief, original)
        XCTAssertEqual(HandoffDraft().enriched(with: "  cited text  "), "  cited text  ")
    }

    func testLookupLimitCountsUTF8NotGraphemes() {
        let query = String(repeating: "📎", count: 64)
        XCTAssertTrue(HandoffDraft.fits(query, limit: HandoffDraft.queryLimit))
        XCTAssertFalse(HandoffDraft.fits(query + "a", limit: HandoffDraft.queryLimit))
        XCTAssertFalse(HandoffDraft.fits("\t", limit: HandoffDraft.queryLimit))
    }
}
