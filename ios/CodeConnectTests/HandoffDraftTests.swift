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
        XCTAssertEqual(draft.freshBrief, "source")
        XCTAssertTrue(draft.omitted)
        draft.begin(.confirm, offers: ["second"])
        XCTAssertNil(draft.request, "identical source text with a new model or omission state is not renewed consent")
        let fresh = try XCTUnwrap(draft.approval)
        draft.choose(.savedEdits, for: fresh, offers: ["second"])
        XCTAssertNil(draft.request, "choosing edits is not a confirmation")
        XCTAssertEqual(Array(draft.brief.utf8), Array(edits.utf8))
        XCTAssertEqual(draft.confirmationToken(for: "second"), "new")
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
        draft.choose(.freshPreview, for: try XCTUnwrap(draft.approval), offers: ["new"])
        XCTAssertNil(draft.request)
        XCTAssertEqual(draft.brief, "changed source")
        draft.begin(.confirm, offers: ["new"])
        XCTAssertEqual(draft.request?.model, "new")
    }

    func testSameModelRepreviewAlwaysAsksAboutEditsEvenWhenTextAndOmissionsMatch() throws {
        var draft = HandoffDraft(brief: "saved local edits", approval: .init(model: "m", token: "before"),
                                 omitted: true, chosen: "m", originalBrief: "projected")
        draft.begin(.confirm, offers: ["m"])
        XCTAssertEqual(draft.request?.action, .confirm)
        draft.invalidateApproval()
        for (token, projected) in [("after-refusal", "projected"), ("after-reconnect", "saved local edits"), ("after-checkout", "latest")] {
            draft.begin(.preview, offers: ["m"])
            let job = try XCTUnwrap(draft.request)
            XCTAssertTrue(draft.receivePreview(job, offers: ["m"], token: token, text: projected, omitted: true))
            XCTAssertEqual(draft.freshBrief, projected)
            XCTAssertEqual(draft.brief, "saved local edits")
            draft.begin(.confirm, offers: ["m"])
            XCTAssertNil(draft.request)
            let approval = try XCTUnwrap(draft.approval)
            draft.choose(.savedEdits, for: approval, offers: ["m"])
            XCTAssertEqual(draft.confirmationToken(for: "m"), token)
            XCTAssertNil(draft.request)
            draft.invalidateApproval()
            XCTAssertNil(draft.confirmationToken(for: "m"))
        }
    }

    func testAnOldChoiceCannotSelectAStillNewerPreviewOrDropTheSavedText() throws {
        var draft = HandoffDraft(brief: "my edits", chosen: "m", originalBrief: "source")
        draft.begin(.preview, offers: ["m"])
        let first = try XCTUnwrap(draft.request)
        XCTAssertTrue(draft.receivePreview(first, offers: ["m"], token: "1", text: "first fresh", omitted: false))
        let stale = try XCTUnwrap(draft.approval)
        draft.invalidateApproval()
        draft.begin(.preview, offers: ["m"])
        let second = try XCTUnwrap(draft.request)
        XCTAssertTrue(draft.receivePreview(second, offers: ["m"], token: "2", text: "second fresh", omitted: true))
        draft.choose(.freshPreview, for: stale, offers: ["m"])
        draft.choose(.savedEdits, for: try XCTUnwrap(draft.approval), offers: [])
        XCTAssertEqual(draft.brief, "my edits")
        XCTAssertEqual(draft.freshBrief, "second fresh")
        XCTAssertNil(draft.confirmationToken(for: "m"))
        draft.choose(.freshPreview, for: try XCTUnwrap(draft.approval), offers: ["m"])
        XCTAssertEqual(draft.brief, "second fresh")
        XCTAssertNil(draft.request)
        draft.invalidateApproval()
        draft.begin(.preview, offers: ["m"])
        let third = try XCTUnwrap(draft.request)
        XCTAssertTrue(draft.receivePreview(third, offers: ["m"], token: "3", text: "unedited replacement", omitted: true))
        XCTAssertEqual(draft.brief, "unedited replacement")
        XCTAssertNil(draft.freshBrief)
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
