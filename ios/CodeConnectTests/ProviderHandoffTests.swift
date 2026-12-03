import XCTest

@testable import CodeConnectKit

@MainActor
final class ProviderHandoffTests: XCTestCase {
    private let source = "source-uid"
    private let target = "target-uid"
    private let caps = Capabilities(extra: ["provider_handoff": .bool(true), "private_transport": .bool(true)])

    private func row(_ uid: String, agent: String = "claude", extra: [String: Any] = [:]) throws -> SessionSummary {
        let json: [String: Any] = [
            "session_id": uid, "session_uid": uid, "agent": agent, "cwd": "/example",
            "created_at": "", "updated_at": "", "lifecycle": "live", "link": "attached", "last_seq": 1,
        ].merging(extra) { _, new in new }
        return try JSONDecoder().decode(SessionSummary.self, from: JSONSerialization.data(withJSONObject: json))
    }

    private func model() throws -> AppModel {
        let model = AppModel()
        model.adoptSummariesForTesting([try row(source)])
        model.connection.simulateConnectedForTesting()
        model.connection.simulateCapabilitiesForTesting(caps, minor: 78)
        return model
    }

    private func fails(_ operation: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await operation()
            XCTFail("Request should have failed", file: file, line: line)
        } catch {}
    }

    func testWireUsesExactReviewedTextAndStrictResultShapes() throws {
        func frame(_ message: ClientMessage) throws -> [String: String] {
            try JSONDecoder().decode([String: String].self, from: JSONEncoder().encode(message))
        }
        let brief = "  Do not change 🧪.\n"
        XCTAssertEqual(try frame(.previewHandoff(session: source, requestID: "1", agent: .codex, model: "m")),
                       ["type": "preview_handoff", "session_id": source, "request_id": "1", "agent": "codex", "model": "m"])
        XCTAssertEqual(try frame(.confirmHandoff(session: source, requestID: "2", agent: .codex, model: "m", token: "t", brief: brief)),
                       ["type": "confirm_handoff", "session_id": source, "request_id": "2", "agent": "codex", "model": "m", "token": "t", "brief": brief])
        XCTAssertEqual(try frame(.handoffLookup(session: source, requestID: "3", query: "q")),
                       ["type": "handoff_lookup", "session_id": source, "request_id": "3", "query": "q"])
        func result(_ body: String) throws -> HandoffResult {
            let bytes = Data(#"{"type":"handoff_result","request_id":"1","session_id":"s","result":\#(body)}"#.utf8)
            guard case .handoffResult("s", "1", let result) = try JSONDecoder().decode(ServerMessage.self, from: bytes) else {
                throw ConnectionError.transport("Wrong envelope")
            }
            return result
        }
        XCTAssertEqual(try result(#"{"status":"preview","token":"t","brief":"b","omitted":true}"#), .preview(token: "t", brief: "b", omitted: true))
        XCTAssertEqual(try result(#"{"status":"evidence","text":"e","omitted":false}"#), .evidence(text: "e", omitted: false))
        XCTAssertEqual(try result(#"{"status":"started","session_uid":"new"}"#), .started(sessionUID: "new"))
        XCTAssertEqual(try result(#"{"status":"refused","detail":"busy"}"#), .refused(detail: "busy"))
        XCTAssertThrowsError(try result(#"{"status":"preview","token":"t","brief":"b"}"#))
        XCTAssertThrowsError(try result(#"{"status":"starting","session_uid":"new"}"#))
        XCTAssertFalse(Capabilities().providerHandoff)
    }

    func testNoHandoffFrameLeavesOnOldUnpairedOrPublicConnections() async throws {
        let model = try model()
        model.connection.sendStub = { _ in XCTFail("Untrusted connection wrote a frame") }
        for (advertised, device) in [
            (Capabilities(extra: ["private_transport": .bool(true)]), Optional("device")),
            (Capabilities(extra: ["provider_handoff": .bool(true)]), "device"), (caps, nil),
        ] {
            model.connection.simulateCapabilitiesForTesting(advertised, minor: 78, deviceID: device)
            XCTAssertFalse(model.canHandoff(sessionKey: source))
            await fails { _ = try await model.previewHandoff(sessionKey: source, agent: .codex, model: "m") }
            await fails { _ = try await model.lookupHandoff(sessionKey: source, query: "q") }
            await fails { try await model.connection.send(.confirmHandoff(session: source, requestID: "r", agent: .codex, model: "m", token: "t", brief: "b")) }
        }
    }

    func testOnlyMatchingSessionAndRequestReceiveEachReply() async throws {
        let model = try model()
        let c = model.connection
        var preview: String?, lookup: String?
        c.sendStub = { [weak c, source] message in
            switch message {
            case .previewHandoff(_, let id, _, _): preview = id
            case .handoffLookup(_, let id, _): lookup = id
            default: return XCTFail("Unexpected message")
            }
            guard let preview, let lookup else { return }
            XCTAssertNotEqual(preview, lookup)
            c?.injectForTesting(.handoffResult(sessionID: "other", requestID: preview, result: .refused(detail: "wrong run")))
            c?.injectForTesting(.handoffResult(sessionID: source, requestID: "unknown", result: .refused(detail: "unknown request")))
            c?.injectForTesting(.handoffResult(sessionID: source, requestID: lookup, result: .evidence(text: "found", omitted: false)))
            c?.injectForTesting(.handoffResult(sessionID: source, requestID: preview, result: .preview(token: "t", brief: "mine", omitted: true)))
        }
        async let a = model.previewHandoff(sessionKey: source, agent: .codex, model: "m")
        async let b = model.lookupHandoff(sessionKey: source, query: "q")
        let (receivedPreview, receivedEvidence) = try await (a, b)
        XCTAssertEqual(receivedPreview, .preview(token: "t", brief: "mine", omitted: true))
        XCTAssertEqual(receivedEvidence, .evidence(text: "found", omitted: false))
    }

    func testConfirmRequiresMatchingLiveReviewAndSendsOnlyEditedBrief() async throws {
        let model = try model()
        let c = model.connection
        var confirmations: [String] = []
        c.sendStub = { [weak c, source, target] message in
            switch message {
            case .previewHandoff(_, let id, _, _):
                c?.injectForTesting(.handoffResult(sessionID: source, requestID: id, result: .preview(token: "t", brief: "unapproved", omitted: true)))
            case .confirmHandoff(_, let id, _, _, _, let brief):
                confirmations.append(brief)
                c?.injectForTesting(.handoffResult(sessionID: source, requestID: id, result: .started(sessionUID: target)))
            case .sessions: break
            default: XCTFail("Unexpected write")
            }
        }
        func confirm(_ choice: String = "m", brief: String = "  approved only\n") async throws -> HandoffResult {
            try await model.confirmHandoff(sessionKey: source, agent: .codex, model: choice, token: "t", brief: brief)
        }
        await fails { _ = try await confirm() }
        _ = try await model.previewHandoff(sessionKey: source, agent: .codex, model: "m")
        await fails { _ = try await confirm("different") }
        await fails { _ = try await confirm(brief: String(repeating: "🧪", count: 2049)) }
        c.simulateDisconnectForTesting()
        c.simulateConnectedForTesting()
        c.simulateCapabilitiesForTesting(caps, minor: 78)
        await fails { _ = try await confirm() }
        XCTAssertTrue(confirmations.isEmpty)
        _ = try await model.previewHandoff(sessionKey: source, agent: .codex, model: "m")
        let started = try await confirm()
        XCTAssertEqual(started, .started(sessionUID: target))
        await fails { _ = try await confirm() }
        XCTAssertEqual(confirmations, ["  approved only\n"])
        XCTAssertFalse(model.canHandoff(sessionKey: source))
        await fails { try await c.send(.stopRun(session: source, requestID: "delayed")) }
    }

    func testDisconnectSettlesRequestAndLateReplyCannotReviveReview() async throws {
        let model = try model()
        let c = model.connection
        var abandoned = ""
        c.sendStub = { [weak c] message in
            guard case .previewHandoff(_, let id, _, _) = message else { return XCTFail("No confirm expected") }
            abandoned = id
            c?.simulateDisconnectForTesting()
        }
        await fails { _ = try await model.previewHandoff(sessionKey: source, agent: .codex, model: "m") }
        XCTAssertFalse(abandoned.isEmpty)
        c.simulateConnectedForTesting()
        c.simulateCapabilitiesForTesting(caps, minor: 78)
        c.injectForTesting(.handoffResult(sessionID: source, requestID: abandoned, result: .preview(token: "late", brief: "old", omitted: false)))
        await fails { _ = try await model.confirmHandoff(sessionKey: source, agent: .codex, model: "m", token: "late", brief: "old") }
    }

    func testListedLineageBlocksOldWritesButRetainsHistoryAndTargetLookup() async throws {
        let model = try model()
        let old = try row(source, extra: ["handoff_to": target])
        let new = try row(target, agent: "codex", extra: ["handoff_from": source, "lifecycle": "exited"])
        model.adoptSummariesForTesting([old, new])
        XCTAssertEqual(old.handoffTo, target)
        XCTAssertEqual(new.handoffFrom, source)
        XCTAssertTrue(old.takesNoReply)
        XCTAssertFalse(model.canHandoff(sessionKey: source))
        XCTAssertFalse(model.canHandoff(sessionKey: target))
        XCTAssertTrue(model.canLookupHandoff(sessionKey: target))
        var reads = 0
        model.connection.sendStub = { [weak c = model.connection, target] message in
            switch message {
            case .history: reads += 1
            case .handoffLookup(let uid, let id, _):
                XCTAssertEqual(uid, target)
                c?.injectForTesting(.handoffResult(sessionID: uid, requestID: id, result: .evidence(text: "ancestor", omitted: true)))
            default: XCTFail("A write escaped the source fence")
            }
        }
        for message: ClientMessage in [
            .sendText(session: source, text: "delayed", submit: true, requestID: "r", payloadHash: nil),
            .rewind(session: source, requestID: "r", promptSeq: 1, editedPrompt: "again", expectedEpoch: 0),
            .archiveRun(requestID: "r", sessionUID: source, branch: "old", headOID: "h"),
            .answer(requestID: "r", payloadHash: "h", decision: .allow, session: source),
        ] {
            await fails { try await model.connection.send(message) }
        }
        try await model.connection.send(.history(session: source, beforeSeq: 100, limit: 10, requestID: "h"))
        XCTAssertEqual(reads, 1)
        let found = try await model.lookupHandoff(sessionKey: target, query: "identifier")
        XCTAssertEqual(found, .evidence(text: "ancestor", omitted: true))
    }

    func testDeletionUsesRetentionPolicyNotTheProviderWriteFence() async throws {
        let model = try model()
        let old = try row(source, extra: ["handoff_to": target, "lifecycle": "exited"])
        model.adoptSummariesForTesting([old])
        XCTAssertTrue(old.isRemovable)
        XCTAssertFalse(try row(source, extra: ["handoff_to": target, "handoff_pending": true, "lifecycle": "exited"]).isRemovable)
        XCTAssertFalse(model.canHandoff(sessionKey: source))
        var askedToDelete = false
        model.connection.sendStub = { [source] message in
            guard case .deleteSession(let uid) = message, uid == source else { return XCTFail("Unexpected write") }
            askedToDelete = true
        }
        try await model.connection.send(.deleteSession(sessionUID: source))
        XCTAssertTrue(askedToDelete)
        await fails { try await model.connection.send(.stopRun(session: source, requestID: "old")) }
    }

    func testRelaunchableExitedRunKeepsItsDraftButCannotStartAHandoff() async throws {
        let model = try model()
        for (agent, key) in [("claude", "claude_session_id"), ("codex", "codex_thread_id")] {
            let exited: [String: Any] = ["lifecycle": "exited", "relaunchable": true, key: "native-id"]
            let exitedRun = try row(source, agent: agent, extra: exited)
            model.connection.injectForTesting(.sessions([exitedRun]))
            XCTAssertFalse(exitedRun.takesNoReply)
            let draft = try XCTUnwrap(model.drafts(for: source))
            draft.reply = "Unsent recovery note"
            XCTAssertFalse(model.canHandoff(sessionKey: source))
            await fails { _ = try await model.previewHandoff(sessionKey: source, agent: agent == "claude" ? .codex : .claude, model: "m") }
            XCTAssertEqual(draft.reply, "Unsent recovery note")
            for ineligible: [String: Any] in [[key: ""], ["relaunchable": false], ["archived": true], ["handoff_to": target]] {
                model.adoptSummariesForTesting([try row(source, agent: agent, extra: exited.merging(ineligible) { _, new in new })])
                XCTAssertFalse(model.canHandoff(sessionKey: source))
            }
        }
    }

    func testReservationFencesBothEndsUntilDeliveryIsConfirmedOrRolledBack() async throws {
        let model = try model()
        let ready = try row(source)
        XCTAssertFalse(ready.handoffPending)
        let c = model.connection
        c.simulateCapabilitiesForTesting(Capabilities(extra: [
            "provider_handoff": .bool(true), "private_transport": .bool(true), "stop_run": .bool(true),
            "run_terminal": .bool(true), "uploads": .bool(true),
        ]), minor: 78)
        let old = try row(source, extra: ["handoff_pending": true, "handoff_to": target])
        let new = try row(target, agent: "codex", extra: ["handoff_pending": true, "handoff_from": source, "lifecycle": "starting"])
        var stopped: [String] = []
        c.sendStub = { [weak c] message in
            switch message {
            case .stopRun(let uid, let id):
                stopped.append(uid)
                c?.injectForTesting(.stopRunResult(sessionID: uid, requestID: id, result: .stopping))
            case .subscribe, .sessions: break
            default: XCTFail("The pending source and target are both read-only")
            }
        }
        c.injectForTesting(.sessions([old, new]))
        for run in [old, new] {
            XCTAssertTrue(run.handoffPending)
            XCTAssertTrue(run.takesNoReply)
            XCTAssertFalse(model.canHandoff(sessionKey: run.sessionUID))
            XCTAssertFalse(model.canLookupHandoff(sessionKey: run.sessionUID))
            XCTAssertEqual(run.canEndHandoffAttempt, run.sessionUID == target)
            XCTAssertEqual(model.canEndRun(run), run.sessionUID == target)
            XCTAssertNotNil(model.drafts(for: run.sessionUID))
            XCTAssertFalse(model.canUpload(run.sessionUID))
            await fails { _ = try await model.lookupHandoff(sessionKey: run.sessionUID, query: "needle") }
            if run.sessionUID == source {
                await fails { try await c.send(.stopRun(session: run.sessionUID, requestID: "delayed")) }
                let refusal = await model.endRun(run)
                XCTAssertNotNil(refusal)
            }
            XCTAssertFalse(c.sendInOrder(.setMode(session: run.sessionUID, requestID: "r", mode: "auto", confirmed: true)))
            model.terminal.show(session: run.sessionUID, cols: 80, rows: 24)
            XCTAssertNil(model.terminal.session)
            model.attach(name: "held.txt", size: 1, to: run.sessionUID) { XCTFail("Pending run read attachment bytes"); return Data() }
        }
        let ended = await model.endRun(new)
        XCTAssertNil(ended, "ending the unconfirmed target is allowed even while its run is starting")
        XCTAssertEqual(stopped, [target])
        let active = try row(target, agent: "codex", extra: ["handoff_from": source])
        c.injectForTesting(.sessions([old, active]))
        XCTAssertFalse(model.canEndRun(new), "a stale recovery confirmation cannot end an ordinary live run")
        let stale = await model.endRun(new)
        XCTAssertNotNil(stale)
        XCTAssertEqual(stopped, [target])
        model.adoptSummariesForTesting([ready])
        XCTAssertTrue(model.canHandoff(sessionKey: source), "rollback restores the eligible source")
    }

    func testAcknowledgedHandoffCarriesOnlyReplyToMatchingEmptyDraftAcrossListOrdering() async throws {
        for (alreadyListed, priorText, parent, retrying, expected) in [
            (false, "", source, false, "local only"), (true, "", source, false, "local only"),
            (true, "typed on target", source, false, "typed on target"), (false, "", "other-source", false, ""),
            (true, "", source, true, ""),
        ] {
            let model = try model()
            let old = try row(source)
            let new = try row(target, agent: "codex", extra: ["handoff_from": parent])
            let c = model.connection
            c.sendStub = { [weak c, source, target] message in
                switch message {
                case .previewHandoff(_, let id, _, _):
                    c?.injectForTesting(.handoffResult(sessionID: source, requestID: id, result: .preview(token: "t", brief: "public", omitted: false)))
                case .confirmHandoff(_, let id, _, _, _, let brief):
                    XCTAssertEqual(brief, "public")
                    c?.injectForTesting(.handoffResult(sessionID: source, requestID: id, result: .started(sessionUID: target)))
                case .sendText, .compose: XCTFail("Copying a local draft must not send it")
                default: break
                }
            }
            c.injectForTesting(.sessions(alreadyListed ? [old, new] : [old]))
            let original = try XCTUnwrap(model.drafts(for: source))
            original.reply = "local only"
            original.reasons["request"] = "private decision"
            model.drafts(for: target)?.reply = priorText
            if retrying { model.drafts(for: target)?.unanswered = UnansweredSend(text: "earlier", sentAt: Date()) }
            original.sending = true
            XCTAssertFalse(model.canHandoff(sessionKey: source))
            original.sending = false
            original.unanswered = UnansweredSend(text: "earlier", sentAt: Date())
            XCTAssertFalse(model.canHandoff(sessionKey: source))
            original.unanswered = nil
            _ = try await model.previewHandoff(sessionKey: source, agent: .codex, model: "m")
            _ = try await model.confirmHandoff(sessionKey: source, agent: .codex, model: "m", token: "t", brief: "public")
            if !alreadyListed {
                XCTAssertNil(model.drafts(for: target))
                let reserved = try row(target, agent: "codex", extra: ["handoff_from": parent, "handoff_pending": true])
                c.injectForTesting(.sessions([old, reserved]))
                XCTAssertEqual(model.drafts(for: target)?.reply, "", "the target has not acknowledged the brief")
                c.injectForTesting(.sessions([old, new]))
            }
            let destination = try XCTUnwrap(model.drafts(for: target))
            XCTAssertEqual(destination.reply, expected)
            XCTAssertTrue(destination.reasons.isEmpty)
            XCTAssertEqual(original.reply, "local only")
            destination.reply = ""
            c.injectForTesting(.sessions([old, new]))
            XCTAssertTrue(destination.reply.isEmpty, "a listing never repeats a consumed draft copy")
        }
    }
}
