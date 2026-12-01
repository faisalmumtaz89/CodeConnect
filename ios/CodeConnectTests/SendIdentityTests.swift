import XCTest

@testable import CodeConnect
@testable import CodeConnectKit

/// The Swift half of `protocol/src/hash.rs::send_text_hash`. One pinned
/// literal on each side is what proves the two implementations are the same
/// function rather than two functions that agree on easy inputs.
final class SendTextIdentityTests: XCTestCase {

    func testTheCrossLanguageVectorMatchesTheDaemon() {
        XCTAssertEqual(
            SendTextIdentity.payloadHash(session: "cc-1", text: "hi", submit: true),
            "832d56d28203c01645209f9b61d192de468301d1c2bdb6090a607b15ab8026a9",
            "the same literal is asserted in hash.rs; a drift on either side fails one of them")
    }

    func testEveryPartOfTheMutationMoves() {
        let base = SendTextIdentity.payloadHash(session: "cc-1", text: "hi", submit: true)
        XCTAssertNotEqual(
            base, SendTextIdentity.payloadHash(session: "cc-2", text: "hi", submit: true))
        XCTAssertNotEqual(
            base, SendTextIdentity.payloadHash(session: "cc-1", text: "ho", submit: true))
        XCTAssertNotEqual(
            base, SendTextIdentity.payloadHash(session: "cc-1", text: "hi", submit: false))
    }

    /// The length prefixes are load-bearing: with plain separators these two
    /// mutations would hash identically, and one could answer for the other.
    func testAMovedNewlineIsADifferentMutation() {
        XCTAssertNotEqual(
            SendTextIdentity.payloadHash(session: "cc-1", text: "true\nx", submit: true),
            SendTextIdentity.payloadHash(session: "cc-1\ntrue", text: "x", submit: true))
    }
}

/// The retry ledger's client half: an identity travels with every send, and
/// after "nobody knows" the *same* identity travels again — that is what lets
/// the daemon recognise a retry instead of typing twice.
@MainActor
final class SendIdempotencyTests: XCTestCase {

    private func connectedModel(
        listing keys: [String] = ["u-1"],
        answering result: @escaping @Sendable (String, String) async throws -> SendTextResult
    ) -> AppModel {
        let model = AppModel(cache: EventCache())
        model.connection.simulateConnectedForTesting()
        model.connection.sendTextStub = result
        list(keys, in: model)
        return model
    }

    /// Unsettled identities are retained only for sessions the daemon still
    /// lists — so every retention test needs its sessions on the fleet, the
    /// way a real session always is while its screen is open.
    private func list(_ keys: [String], in model: AppModel) {
        let rows = keys.map { key in
            #"{"session_uid":"\#(key)","session_id":"cc-1","cwd":"/tmp","lifecycle":"live","link":"attached","last_seq":0,"created_at":"2026-08-04T20:00:00.000Z","updated_at":"2026-08-04T20:00:00.000Z"}"#
        }
        let frame = #"{"type":"sessions","sessions":[\#(rows.joined(separator: ","))]}"#
        model.connection.injectForTesting(
            try! JSONDecoder().decode(ServerMessage.self, from: Data(frame.utf8)))
    }

    private func identities(_ model: AppModel) -> [(requestID: String?, payloadHash: String?)] {
        model.connection.sendTextIdentities
    }

    func testEverySendCarriesAFullIdentity() async {
        let model = connectedModel { _, _ in .sent(matched: "foragents") }
        _ = await model.send(text: "deploy", to: "u-1")
        let sent = identities(model)
        XCTAssertEqual(sent.count, 1)
        XCTAssertNotNil(sent[0].requestID)
        XCTAssertEqual(
            sent[0].payloadHash,
            SendTextIdentity.payloadHash(session: "u-1", text: "deploy", submit: true),
            "the hash is the mutation the daemon will verify")
    }

    func testAnIndeterminateOutcomeKeepsTheIdentityForTheRetry() async {
        let model = connectedModel { _, _ in .indeterminate(reason: "supervisor vanished") }
        let first = await model.send(text: "deploy", to: "u-1")
        guard case .indeterminate = first else { return XCTFail("\(first)") }
        _ = await model.send(text: "deploy", to: "u-1")
        let sent = identities(model)
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(
            sent[0].requestID, sent[1].requestID,
            "the retry must be recognisable as a retry")
    }

    func testASettledRetryReleasesTheIdentity() async {
        var outcomes: [SendTextResult] = [
            .indeterminate(reason: "unanswered"),
            .sent(matched: "foragents"),
            .sent(matched: "foragents"),
        ]
        let model = connectedModel { @MainActor _, _ in outcomes.removeFirst() }

        _ = await model.send(text: "deploy", to: "u-1")
        _ = await model.send(text: "deploy", to: "u-1")
        _ = await model.send(text: "deploy", to: "u-1")
        let sent = model.connection.sendTextIdentities
        XCTAssertEqual(sent[0].requestID, sent[1].requestID, "the retry reused the id")
        XCTAssertNotEqual(
            sent[1].requestID, sent[2].requestID,
            "after the retry settled, the same text is a new mutation")
    }

    func testDifferentTextAfterIndeterminateIsAFreshMutation() async {
        let model = connectedModel { _, _ in .indeterminate(reason: "unanswered") }
        _ = await model.send(text: "deploy", to: "u-1")
        _ = await model.send(text: "roll back", to: "u-1")
        let sent = identities(model)
        XCTAssertNotEqual(
            sent[0].requestID, sent[1].requestID,
            "only the same text is a retry; new text is a new mutation")
    }

    func testARefusalReleasesTheIdentity() async {
        let model = connectedModel { _, _ in .refused(reason: "composer not on screen") }
        _ = await model.send(text: "deploy", to: "u-1")
        _ = await model.send(text: "deploy", to: "u-1")
        let sent = identities(model)
        XCTAssertNotEqual(
            sent[0].requestID, sent[1].requestID,
            "a refusal promises nothing was typed; the next attempt is fresh")
    }

    /// The single-slot regression: an indeterminate mutation in one session
    /// must survive settled sends in another, or the promised retry
    /// recognition silently stops holding exactly when two sessions are busy.
    func testAnUnsettledMutationSurvivesOtherSessionsSettling() async {
        let model = connectedModel(listing: ["u-a", "u-b"]) { session, _ in
            session == "u-a" ? .indeterminate(reason: "unanswered") : .sent(matched: "foragents")
        }
        _ = await model.send(text: "deploy", to: "u-a")
        _ = await model.send(text: "unrelated", to: "u-b")
        _ = await model.send(text: "deploy", to: "u-a")
        let sent = model.connection.sendTextIdentities
        XCTAssertEqual(sent.count, 3)
        XCTAssertEqual(
            sent[0].requestID, sent[2].requestID,
            "session B settling must not evict session A's unsettled identity")
        XCTAssertNotEqual(sent[0].requestID, sent[1].requestID)
    }

    /// The side-door guard: every caller of `send` — including a denial
    /// reason — answers to the policy, and a blocked command never reaches
    /// the wire at all.
    func testABlockedCommandNeverTouchesTheWireFromAnyCaller() async {
        let model = connectedModel { _, _ in .sent(matched: "foragents") }
        let attempt = await model.send(text: "/clear everything", to: "u-1")
        guard case .refused(let reason) = attempt else { return XCTFail("\(attempt)") }
        XCTAssertTrue(reason.contains("without arguments"), reason)
        XCTAssertTrue(
            model.connection.sendTextIdentities.isEmpty,
            "a policy refusal is client-side; nothing may reach the wire")

        let modelAttempt = await model.send(text: "/model sonnet", to: "u-1")
        guard case .refused = modelAttempt else { return XCTFail("\(modelAttempt)") }
        XCTAssertTrue(model.connection.sendTextIdentities.isEmpty)
    }

    /// The counterpart: a session the daemon no longer lists retains
    /// nothing — a late indeterminate must not park a dead identity under a
    /// name the next run may reuse.
    func testADepartedSessionRetainsNoIdentity() async {
        let model = connectedModel(listing: []) { _, _ in
            .indeterminate(reason: "unanswered")
        }
        _ = await model.send(text: "deploy", to: "u-gone")
        _ = await model.send(text: "deploy", to: "u-gone")
        let sent = identities(model)
        XCTAssertEqual(sent.count, 2)
        XCTAssertNotEqual(
            sent[0].requestID, sent[1].requestID,
            "an unlisted session's identity dies with the attempt")
    }


    func testADuplicateReadsAsAlreadyApplied() async {
        let model = connectedModel { _, _ in
            .duplicate(matched: "foragents", appliedAt: "2026-08-04T20:00:00Z")
        }
        let attempt = await model.send(text: "deploy", to: "u-1")
        XCTAssertEqual(attempt, .alreadyApplied(appliedAt: "2026-08-04T20:00:00Z"))
    }

    /// **A send that left and was never answered is unknown, not failed** (B18):
    /// the computer may well have typed it, so the note says "not confirmed" and the
    /// identity is held for the retry the composer makes once the link is back.
    /// One that never left stays a failure.
    func testAnUnansweredSendIsIndeterminateAndHoldsItsIdentity() async {
        var outcomes: [Result<SendTextResult, ConnectionError>] = [
            .failure(.sentButUnanswered), .success(.sent(matched: "foragents")),
        ]
        let model = connectedModel { @MainActor _, _ in try outcomes.removeFirst().get() }
        let first = await model.send(text: "deploy", to: "u-1")
        guard case .indeterminate = first else { return XCTFail("\(first)") }
        XCTAssertTrue(model.holdsSendIdentity(text: "deploy", to: "u-1"))
        XCTAssertFalse(model.holdsSendIdentity(text: "roll back", to: "u-1"))
        _ = await model.send(text: "deploy", to: "u-1")
        let sent = identities(model)
        XCTAssertEqual(sent[0].requestID, sent[1].requestID, "the retry is recognisable")
        XCTAssertFalse(model.holdsSendIdentity(text: "deploy", to: "u-1"), "settled")

        let offline = connectedModel { _, _ in throw ConnectionError.notConnected }
        guard case .failed = await offline.send(text: "deploy", to: "u-1") else {
            return XCTFail("a send that never left is a failure")
        }
    }

    /// The unanswered send is asked once more only while every condition holds:
    /// the link is back, nothing else is sending, the draft is still exactly
    /// that text, a minute has not passed, and the computer still holds its
    /// identity for that run.
    func testAnUnansweredSendIsAskedAgainOnlyWhileEveryConditionHolds() async {
        let model = connectedModel { _, _ in throw ConnectionError.sentButUnanswered }
        let sentAt = Date()
        guard case .indeterminate = await model.send(text: "deploy", to: "u-1") else {
            return XCTFail("an unanswered send is indeterminate")
        }
        let unanswered = UnansweredSend(text: "deploy", sentAt: sentAt)
        let soon = sentAt.addingTimeInterval(30)
        XCTAssertTrue(model.asksAgain(unanswered, to: "u-1", draft: "deploy", sending: false, now: soon))
        XCTAssertFalse(
            model.asksAgain(unanswered, to: "u-1", draft: "deploy", sending: true, now: soon), "already sending")
        XCTAssertFalse(
            model.asksAgain(unanswered, to: "u-1", draft: "deploy now", sending: false, now: soon), "edited")
        XCTAssertFalse(
            model.asksAgain(
                unanswered, to: "u-1", draft: "deploy", sending: false, now: sentAt.addingTimeInterval(60)),
            "a minute has passed")
        XCTAssertFalse(
            model.asksAgain(unanswered, to: "u-2", draft: "deploy", sending: false, now: soon),
            "no identity is held for another run")
        model.connection.setPhaseForTesting(.connecting)
        XCTAssertFalse(
            model.asksAgain(unanswered, to: "u-1", draft: "deploy", sending: false, now: soon), "the link is not back")
    }

    /// R2T3-F2 / L7b: the draft leaves the held send's words (it is cleared), so that send is
    /// abandoned and the same words typed later are a new send — not the stale identity the
    /// daemon would replay as "already applied".
    func testClearingAHeldSendMakesTheNextSameTextFresh() async {
        let model = connectedModel { _, _ in .indeterminate(reason: "unanswered") }
        _ = await model.send(text: "deploy", to: "u-1")
        XCTAssertTrue(model.holdsSendIdentity(text: "deploy", to: "u-1"))
        model.abandonHeldSend(whenDraftChangesFrom: "deploy", to: "", in: "u-1")
        XCTAssertFalse(
            model.holdsSendIdentity(text: "deploy", to: "u-1"),
            "the draft left the words, so the held send is abandoned")
        _ = await model.send(text: "deploy", to: "u-1")
        let sent = identities(model)
        XCTAssertNotEqual(
            sent[0].requestID, sent[1].requestID,
            "once the draft left the words, the same text is a new send")
    }

    /// R2T3-F2 / L7c: editing to a different message abandons the held send, so the original
    /// words typed again later are a new send.
    func testEditingToADifferentMessageMakesTheOriginalFresh() async {
        let model = connectedModel { _, _ in .indeterminate(reason: "unanswered") }
        _ = await model.send(text: "deploy", to: "u-1")
        model.abandonHeldSend(whenDraftChangesFrom: "deploy", to: "roll back", in: "u-1")
        XCTAssertFalse(model.holdsSendIdentity(text: "deploy", to: "u-1"))
        _ = await model.send(text: "deploy", to: "u-1")
        let sent = identities(model)
        XCTAssertNotEqual(
            sent[0].requestID, sent[1].requestID,
            "a substantive edit (different normalised message) abandons the retry")
    }

    /// R2T3-F2 normalisation, one way: a whitespace-only edit is the same normalised message —
    /// the same function the send's mutation key uses — so the held send stays the retry;
    /// dropping it would make the retry a second typing.
    func testAWhitespaceOnlyEditKeepsTheHeldSendRetry() async {
        let model = connectedModel { _, _ in .indeterminate(reason: "unanswered") }
        _ = await model.send(text: "deploy ", to: "u-1")
        XCTAssertTrue(model.holdsSendIdentity(text: "deploy", to: "u-1"))
        model.abandonHeldSend(whenDraftChangesFrom: "deploy ", to: "deploy", in: "u-1")
        XCTAssertTrue(
            model.holdsSendIdentity(text: "deploy", to: "u-1"),
            "normalised text is unchanged, so the retry is kept")
        _ = await model.send(text: "deploy", to: "u-1")
        let sent = identities(model)
        XCTAssertEqual(
            sent[0].requestID, sent[1].requestID,
            "the whitespace-tidied retry reused the id, not a second typing")
    }

    /// R2T3-F2: the drop is scoped to the words the draft left; a sibling send of different
    /// words on the same run (a diff comment) keeps its own retry.
    func testEditingTheComposerLeavesASiblingOfDifferentWordsIntact() async {
        let model = connectedModel { _, _ in .indeterminate(reason: "unanswered") }
        _ = await model.send(text: "deploy", to: "u-1")
        _ = await model.send(text: "line 9: wrong", to: "u-1")
        model.abandonHeldSend(whenDraftChangesFrom: "deploy", to: "something else", in: "u-1")
        XCTAssertFalse(model.holdsSendIdentity(text: "deploy", to: "u-1"))
        XCTAssertTrue(
            model.holdsSendIdentity(text: "line 9: wrong", to: "u-1"),
            "only the words the draft left are abandoned")
    }

    /// R2T3-F2 r2-f1 (fixed): a whitespace edit then a clear still abandons the held send —
    /// the drop keys on the real draft transition, not a marker a whitespace edit strands.
    func testAWhitespaceEditThenAClearIsFresh() async {
        let model = connectedModel { _, _ in .indeterminate(reason: "unanswered") }
        _ = await model.send(text: "deploy ", to: "u-1")
        model.abandonHeldSend(whenDraftChangesFrom: "deploy ", to: "deploy", in: "u-1")
        model.abandonHeldSend(whenDraftChangesFrom: "deploy", to: "", in: "u-1")
        XCTAssertFalse(model.holdsSendIdentity(text: "deploy", to: "u-1"))
        _ = await model.send(text: "deploy", to: "u-1")
        let sent = identities(model)
        XCTAssertNotEqual(
            sent[0].requestID, sent[1].requestID,
            "the clear abandons the held send regardless of the earlier whitespace edit")
    }

    /// R2T3-F2 r2-f2 (fixed): after the link-recovery auto-retry reuses the identity, clearing
    /// the draft still abandons it — again because the drop keys on the draft transition.
    func testAnAutoRetryThenAClearIsFresh() async {
        let model = connectedModel { _, _ in .indeterminate(reason: "unanswered") }
        _ = await model.send(text: "deploy", to: "u-1")
        _ = await model.send(text: "deploy", to: "u-1")
        model.abandonHeldSend(whenDraftChangesFrom: "deploy", to: "", in: "u-1")
        _ = await model.send(text: "deploy", to: "u-1")
        let sent = identities(model)
        XCTAssertNotEqual(
            sent[1].requestID, sent[2].requestID,
            "the clear abandons the retried identity, so the re-send is new")
    }

    /// **A stopped card sent from two devices is one message** (attack-codex-r2, 2): device A sends the card, its answer
    /// lost; device B, caught up, sends the same card before A's settle. Both carry the card's own identity, so the
    /// computer recognises B's as A's retry, not a second message. Another card with the same words is its own message.
    func testTheSameCardSentFromTwoDevicesCarriesOneIdentity() async {
        let a = connectedModel { _, _ in .sent(matched: "foragents") }
        let b = connectedModel { _, _ in .sent(matched: "foragents") }
        let card = StoppedCards.Card(requestID: "send-1", text: "and the docs")
        _ = await a.sendStopped(card, to: "u-1")
        _ = await b.sendStopped(card, to: "u-1")
        let ids = (a.connection.sendTextIdentities + b.connection.sendTextIdentities).map(\.requestID)
        XCTAssertEqual(ids.count, 2)
        guard ids.count == 2 else { return }
        XCTAssertEqual(ids[0], ids[1], "one card, one message, whichever device sends it")
        let other = StoppedCards.Card(requestID: "send-2", text: "and the docs")
        _ = await a.sendStopped(other, to: "u-1")
        XCTAssertNotEqual(a.connection.sendTextIdentities.last?.requestID, ids[0], "another card is another message")
    }

}
