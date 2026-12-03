import XCTest

@testable import CodeConnectKit

final class HandoffDraftTests: XCTestCase {
    func testReplacingWithdrawnModelKeepsExactEditsButNeedsANewTokenAndConfirmation() throws {
        var draft = HandoffDraft()
        draft.begin(.preview, offers: ["first", "second"])
        let first = try XCTUnwrap(draft.request)
        XCTAssertTrue(draft.receivePreview(first, offers: ["first", "second"], token: "old", text: "source", omitted: false))
        XCTAssertNil(draft.request)
        let edits = "  keep e\u{0301} exactly\n"
        draft.brief = edits
        draft.begin(.confirm, offers: ["second"])
        XCTAssertNil(draft.request)
        XCTAssertTrue(draft.removeUnavailableModel(in: []))
        XCTAssertNil(draft.approval)
        XCTAssertEqual(draft.brief, edits)
        XCTAssertTrue(draft.replacingModel)
        draft.begin(.confirm, offers: ["second", "first"])
        XCTAssertNil(draft.request, "a model reappearing must not revive its token")
        draft.chosen = "second"
        draft.begin(.preview, offers: ["other", "second", "first"])
        let next = try XCTUnwrap(draft.request)
        XCTAssertEqual(next.model, "second")
        XCTAssertTrue(draft.receivePreview(next, offers: ["second"], token: "new", text: "source", omitted: true))
        XCTAssertNil(draft.request)
        XCTAssertEqual(Array(draft.brief.utf8), Array(edits.utf8))
        XCTAssertEqual(draft.approval?.token, "new")
        XCTAssertEqual(draft.approval?.model, "second")
        XCTAssertNil(draft.confirmationToken(for: "first"))
        XCTAssertFalse(draft.replacingModel)
        draft.begin(.confirm, offers: ["second"])
        XCTAssertEqual(draft.request?.action, .confirm)
        XCTAssertFalse(draft.removeUnavailableModel(in: []), "an already submitted confirm still needs its receipt")
    }

    func testPreviewResultCannotReturnAfterItsOfferOrRequestWasReplaced() throws {
        var draft = HandoffDraft()
        draft.begin(.preview, offers: ["first"])
        let late = try XCTUnwrap(draft.request)
        XCTAssertFalse(draft.receivePreview(late, offers: ["other"], token: "old", text: "old", omitted: false))
        XCTAssertTrue(draft.removeUnavailableModel(in: ["other"]))
        draft.begin(.preview, offers: ["first", "other"])
        let next = try XCTUnwrap(draft.request)
        XCTAssertNotEqual(late.id, next.id)
        XCTAssertFalse(draft.receivePreview(late, offers: ["first"], token: "old", text: "old", omitted: false))
        XCTAssertNil(draft.approval)
        XCTAssertTrue(draft.receivePreview(next, offers: ["first"], token: "current", text: "current", omitted: false))
        XCTAssertEqual(draft.brief, "current")
    }

    func testChangedSourceRequiresExplicitlyReplacingOldEditsBeforeSending() throws {
        var draft = HandoffDraft(brief: "my edits", approval: .init(model: "old", token: "old-token"),
                                 chosen: "old", originalBrief: "old source")
        XCTAssertTrue(draft.removeUnavailableModel(in: ["new"]))
        draft.begin(.preview, offers: ["new"])
        let next = try XCTUnwrap(draft.request)
        XCTAssertTrue(draft.receivePreview(next, offers: ["new"], token: "fresh", text: "changed source", omitted: true))
        XCTAssertNil(draft.request)
        XCTAssertEqual(draft.brief, "my edits")
        XCTAssertEqual(draft.freshBrief, "changed source")
        draft.begin(.confirm, offers: ["new"])
        XCTAssertNil(draft.request)
        draft.useFreshBrief()
        XCTAssertNil(draft.request)
        XCTAssertEqual(draft.brief, "changed source")
        draft.begin(.confirm, offers: ["new"])
        XCTAssertEqual(draft.request?.model, "new")
    }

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
