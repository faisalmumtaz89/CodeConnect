import XCTest

@testable import CodeConnectKit

/// What a rewind does to a session's timeline on the phone and the Mac (minor 77): the rows a cut hides, the ones it
/// never hides, and how an edit learns whether its words went.
@MainActor
final class RewindTimelineTests: XCTestCase {
    private let uid = "01K1B3XQ8ZC0DE5FGH7JKMNPQR"

    private func event(_ seq: UInt64, _ kind: String, _ payload: String) throws -> Event {
        let raw = """
            {"seq":\(seq),"session_uid":"\(uid)","session_id":"\(uid)",\
            "ts":"2026-12-02T10:00:\(String(format: "%02d", Int(seq % 60)))Z","kind":"\(kind)",\
            "payload":\(payload),"source":"daemon"}
            """
        return try JSONDecoder().decode(Event.self, from: Data(raw.utf8))
    }

    private func rewound(_ seq: UInt64, from: UInt64, through: UInt64) throws -> Event {
        try event(
            seq, "notification",
            #"{"notification_type":"rewound","op_id":"op-1","target_prompt_seq":\#(from),"rewind_epoch":1,"#
                + #""cut":{"from_seq":\#(from),"through_seq":\#(through)}}"#)
    }

    /// A card settled after a later message stays settled when a rewind cuts from that message: the cut never hides a
    /// `send_not_sent_settled`, so the card can't come back and send its words twice.
    func testACutNeverBringsBackACardItsSettleTookAway() throws {
        let state = SessionState(sessionKey: uid, recordsReviewMarks: false)
        state.ingest(try event(1, "user_message", #"{"type":"user","request_id":"r-1","message":{"role":"user","content":"and the docs"}}"#))
        state.ingest(try event(2, "notification",
            #"{"notification_type":"send_not_sent","request_id":"r-1","reason":"stopped","message":"Not sent: stopped"}"#))
        state.ingest(try event(3, "user_message", #"{"text":"now the tests"}"#))
        state.ingest(try event(4, "send_not_sent_settled", #"{"request_id":"r-1","how":"sent"}"#))
        state.rebuildNow()
        XCTAssertEqual(StoppedCards.of(state.events).count, 0, "settled before the rewind")

        state.ingest(try rewound(5, from: 3, through: 4))
        state.rebuildNow()
        XCTAssertEqual(state.activeCuts, [try XCTUnwrap(RewindCut(fromSeq: 3, throughSeq: 4))])
        XCTAssertFalse(state.events.contains { $0.seq == 3 }, "the message the rewind went back to before is gone")
        XCTAssertEqual(StoppedCards.of(state.events).count, 0, "the settle stays, so the card does not come back")
    }

    /// A retried edit answered as a duplicate says whether its words went by the timeline: ccd sends them as
    /// `rewind-prompt:<op_id>` and files their row before it answers. With the row the edit closes; without it the edit
    /// keeps the words without claiming to know whether they went.
    func testADuplicateAnswerReadsWhetherTheWordsWentFromTheTimeline() async throws {
        for went in [true, false] {
            let model = AppModel(
                cache: EventCache(),
                codexSpentLedger: CodexSpentLedger(defaults: UserDefaults(suiteName: "cc.tests.\(UUID().uuidString)")!))
            model.connection.simulateConnectedForTesting()
            model.connection.simulateCapabilitiesForTesting(
                Capabilities(canApproveReliably: true, sendText: true, extra: ["rewind": .bool(true)]), minor: 77)
            model.connection.injectForTesting(.event(try event(1, "user_message", #"{"text":"turn 1"}"#)))
            model.connection.injectForTesting(.event(try event(2, "user_message", #"{"text":"turn 2"}"#)))
            model.connection.injectForTesting(.event(try rewound(3, from: 2, through: 2)))
            if went {
                model.connection.injectForTesting(.event(try event(
                    4, "user_message",
                    #"{"type":"user","request_id":"rewind-prompt:op-1","message":{"role":"user","content":"turn 2 again"}}"#)))
            }
            model.connection.sendStub = { [weak connection = model.connection] message in
                guard case .rewind(let session, let requestID, _, _, _) = message else { return }
                connection?.injectForTesting(
                    .rewindResult(
                        sessionID: session, requestID: requestID,
                        result: .duplicate(opID: "op-1", rewindEpoch: 1, cut: RewindCut(fromSeq: 2, throughSeq: 2)!)))
            }
            let outcome = await model.rewind(sessionKey: uid, promptSeq: 2, editedPrompt: "turn 2 again")
            XCTAssertEqual(outcome, .applied(went ? .sent : .unknown), went ? "its row is there" : "no evidence of delivery")
            if !went {
                model.connection.sendStub = { frame in
                    switch frame {
                    case .compose, .sendText, .rewind: XCTFail("Unknown delivery must not send another mutation")
                    default: break
                    }
                }
                for _ in 0..<2 {
                    let retry = await model.sendEdit(sessionKey: uid, promptSeq: 2, text: "turn 2 again")
                    XCTAssertEqual(retry, .unknown)
                }
            }
        }
    }

    func testAnUnansweredEditRetryDoesNotClaimAnOrdinaryMessageWithTheSameWords() async throws {
        let model = AppModel(cache: EventCache())
        model.connection.simulateConnectedForTesting()
        model.connection.simulateCapabilitiesForTesting(
            Capabilities(canApproveReliably: true, sendText: true, extra: ["rewind": .bool(true)]), minor: 78)
        let summary = #"{"session_uid":"\#(uid)","session_id":"cc-1","cwd":"/tmp","lifecycle":"live","link":"attached","last_seq":0,"created_at":"2026-12-02T10:00:00Z","updated_at":"2026-12-02T10:00:00Z"}"#
        model.connection.injectForTesting(.sessions([try JSONDecoder().decode(SessionSummary.self, from: Data(summary.utf8))]))
        let pending = expectation(description: "another message is waiting for its reply")
        var ids: [String] = []
        model.connection.sendStub = { [weak c = model.connection] frame in
            switch frame {
            case .rewind(let session, let request, _, _, _):
                c?.injectForTesting(.rewindResult(sessionID: session, requestID: request,
                    result: .applied(opID: "op-1", sessionUID: session, rewindEpoch: 1,
                        cut: RewindCut(fromSeq: 2, throughSeq: 2)!, delivery: .notSent)))
            case .sendText(_, "another", _, _, _, _):
                pending.fulfill()
            case .sendText(let session, _, _, let id, _, _):
                ids.append(try XCTUnwrap(id))
                c?.injectForTesting(.sendTextResult(sessionID: session, result: .indeterminate(reason: "Lost reply")))
            default: break
            }
        }
        _ = await model.rewind(sessionKey: uid, promptSeq: 2, editedPrompt: "again")
        let another = Task { await model.send(text: "another", to: uid) }
        await fulfillment(of: [pending], timeout: 5)
        let busy = await model.sendEdit(sessionKey: uid, promptSeq: 2, text: "again")
        XCTAssertEqual(busy, .notSent)
        model.connection.injectForTesting(.sendTextResult(sessionID: uid, result: .sent(matched: "")))
        _ = await another.value
        let empty = await model.sendEdit(sessionKey: uid, promptSeq: 2, text: " ")
        XCTAssertEqual(empty, .notSent)
        let retry = await model.sendEdit(sessionKey: uid, promptSeq: 2, text: "again")
        XCTAssertEqual(retry, .unknown)
        _ = await model.sendEdit(sessionKey: uid, promptSeq: 2, text: "again")
        XCTAssertEqual(ids.count, 1)
        _ = await model.send(text: "again", to: uid)
        XCTAssertEqual(Set(ids).count, 2)
    }


    /// Words the computer sends late (its recovery after a crash, under `rewind-prompt:<op_id>`) are not sent again by
    /// the edit's Send: it reads the timeline first, and a row that has arrived closes the edit with nothing sent.
    func testSendingAnEditAgainSendsNothingOnceItsWordsHaveArrived() async throws {
        let model = AppModel(
            cache: EventCache(),
            codexSpentLedger: CodexSpentLedger(defaults: UserDefaults(suiteName: "cc.tests.\(UUID().uuidString)")!))
        model.connection.simulateConnectedForTesting()
        model.connection.simulateCapabilitiesForTesting(
            Capabilities(canApproveReliably: true, sendText: true, extra: ["rewind": .bool(true)]), minor: 77)
        model.connection.injectForTesting(.event(try event(1, "user_message", #"{"text":"turn 1"}"#)))
        model.connection.injectForTesting(.event(try event(2, "user_message", #"{"text":"turn 2"}"#)))
        var sends = 0
        model.connection.sendStub = { [weak connection = model.connection] message in
            switch message {
            case .rewind(let session, let requestID, _, _, _):
                connection?.injectForTesting(
                    .rewindResult(
                        sessionID: session, requestID: requestID,
                        result: .applied(
                            opID: "op-1", sessionUID: session, rewindEpoch: 1,
                            cut: RewindCut(fromSeq: 2, throughSeq: 2)!, delivery: .notSent)))
            case .sendText:
                sends += 1
            default:
                break
            }
        }
        let outcome = await model.rewind(sessionKey: uid, promptSeq: 2, editedPrompt: "turn 2 again")
        XCTAssertEqual(outcome, .applied(.notSent))
        // The computer's recovery sends them after all.
        model.connection.injectForTesting(.event(try event(
            4, "user_message",
            #"{"type":"user","request_id":"rewind-prompt:op-1","message":{"role":"user","content":"turn 2 again"}}"#)))
        let went = await model.sendEdit(sessionKey: uid, promptSeq: 2, text: "turn 2 again")
        XCTAssertEqual(went, .sent, "the words are there")
        XCTAssertEqual(sends, 0, "nothing sent a second time")
    }

    /// An edit changes the words and keeps the message's files: the rewind's edited prompt, and the words sent again
    /// after a rewind whose words didn't go, carry the paths the message was sent with. A message of files alone keeps
    /// them under the new words.
    func testAnEditKeepsTheFilesTheMessageWasSentWith() async throws {
        let files = "/h/.codeconnect/uploads/run-1/up-1/shot.png\n/h/.codeconnect/uploads/run-1/up-2/log.txt"
        for (sent, edit, expected) in [
            ("look at this\n\nAttached:\n" + files, "look at that", "look at that\n\nAttached:\n" + files),
            ("Attached:\n" + files, "what is in these", "what is in these\n\nAttached:\n" + files),
            ("no files here", "still none", "still none"),
        ] {
            let model = AppModel(
                cache: EventCache(),
                codexSpentLedger: CodexSpentLedger(defaults: UserDefaults(suiteName: "cc.tests.\(UUID().uuidString)")!))
            model.connection.simulateConnectedForTesting()
            model.connection.simulateCapabilitiesForTesting(
                Capabilities(canApproveReliably: true, sendText: true, extra: ["rewind": .bool(true)]), minor: 77)
            model.connection.injectForTesting(.event(try event(1, "user_message", #"{"text":"turn 1"}"#)))
            let payload = String(data: try JSONSerialization.data(withJSONObject: ["text": sent]), encoding: .utf8)!
            model.connection.injectForTesting(.event(try event(2, "user_message", payload)))
            var prompts: [String] = []
            var texts: [String] = []
            model.connection.sendStub = { [weak connection = model.connection] message in
                switch message {
                case .rewind(let session, let requestID, _, let prompt, _):
                    prompts.append(prompt)
                    connection?.injectForTesting(
                        .rewindResult(
                            sessionID: session, requestID: requestID,
                            result: .applied(
                                opID: "op-1", sessionUID: session, rewindEpoch: 1,
                                cut: RewindCut(fromSeq: 2, throughSeq: 2)!, delivery: .notSent)))
                case .sendText(let session, let text, _, _, _, _):
                    texts.append(text)
                    connection?.injectForTesting(.sendTextResult(sessionID: session, result: .sent(matched: "")))
                default:
                    break
                }
            }
            let outcome = await model.rewind(sessionKey: uid, promptSeq: 2, editedPrompt: edit)
            XCTAssertEqual(outcome, .applied(.notSent))
            _ = await model.sendEdit(sessionKey: uid, promptSeq: 2, text: edit)
            XCTAssertEqual(prompts, [expected], "the rewind's edited prompt")
            XCTAssertEqual(texts, [expected], "the words sent again")
        }
    }

}
