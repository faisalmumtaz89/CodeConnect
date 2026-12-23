import XCTest
@testable import CodeConnectKit

/// Sessions an agent starts in sandboxes (minor 100), the device's side, against a stand-in provider and home.
final class SandboxChildrenTests: XCTestCase {
    typealias Log = SandboxMoveTests.Log

    /// A provider whose `make` the test can refuse.
    struct Provider: SandboxClient {
        let inner: SandboxMoveTests.Provider
        let refuse: String?
        var release: SandboxRelease { inner.release }

        func checkKey() async throws {}
        func make(name: String, sessionID: String, secret: String, size: SandboxSize) async throws -> ActiveSandbox {
            inner.log.add("make \(sessionID) \(size.cpus)/\(size.memoryMB)/\(size.diskGB)")
            if let refuse { throw SandboxError.refused(402, refuse) }
            return inner.box
        }
        func wake(_ id: String) async throws -> ActiveSandbox { try await inner.wake(id) }
        func pause(_ id: String) async throws {}
        func setTimer(_ box: ActiveSandbox) async throws {}
        func command(_ script: String, in box: ActiveSandbox) async throws -> String {
            try await inner.command(script, in: box)
        }
        func startCCD(in box: ActiveSandbox, sessionID: String, secret: String, root: String?) async throws {
            try await inner.startCCD(in: box, sessionID: sessionID, secret: secret, root: root)
        }
        func list() async throws -> [SandboxListing] { try await inner.list() }
        func delete(_ id: String) async throws { try await inner.delete(id) }
    }

    let claimed = MoveState(moveID: "m", stage: .claimed, sessionUID: "UID1", root: "/Users/me/.codeconnect",
                            cwd: "/Users/me/code/app/.claude/worktrees/devices")
    let child = StartedChild(index: 1, moveID: "m", sessionUID: "UID1", cwd: "/Users/me/code/app/.claude/worktrees/devices",
                             agent: "claude", place: "E2B", size: .object(["cpuCount": .int(4)]))

    func children(_ log: Log, refuse: String? = nil, answers: [String: MoveState]) -> SandboxChildren {
        let records = SandboxMove.Records(save: { log.keep($0) }, remove: { log.drop($0) })
        let move = SandboxMove(provider: .e2b, client: Provider(inner: .init(log: log), refuse: refuse), records: records) { message in
            let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(message)) as! [String: Any]
            let type = json["type"] as! String
            log.add("home " + type)
            return answers[type] ?? MoveState(moveID: "m", stage: .unknown)
        }
        return SandboxChildren(move: move) { message in
            let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(message)) as! [String: Any]
            let reason = (json["reason"] as? String).map { " " + $0 } ?? ""
            log.add("say \(json["type"] as! String) \(json["request_id"] as? String ?? json["session_id"] as? String ?? "")#\(json["index"] as? Int ?? -1)\(reason)")
        }
    }

    /// **The row is answered once its sandbox exists, before anyone signs in, and the child starts only after the
    /// move** (PB-13, SS2): the call at home waits for the first and never for the second. Must-fail: a row answered
    /// after the sign-in, or a child started before home has the code, shows in the order of the steps.
    func testARowIsAnsweredWhenItsSandboxExistsAndTheChildStartsAfterTheMove() async throws {
        let log = Log()
        _ = try await children(log, answers: ["claim_move": claimed, "run_move": MoveState(moveID: "m", stage: .moved)])
            .begin(child, requestID: "start-1", homeName: "Mac",
                   signIn: { _, _ in log.add("sign in") }, start: { record in log.add("start \(record.sessionID)") })
        let steps = log.steps.map { $0.hasPrefix("command ") ? "command" : $0 }
        XCTAssertEqual(steps, ["home claim_move", "make UID1 4/4096/10", "say child_sandbox start-1#1", "command",
                               "start UID1 root=/Users/me/.codeconnect", "sign in", "home run_move", "start UID1"])
        XCTAssertEqual(log.kept["UID1"]?.size, SandboxSize(cpus: 4))
    }

    /// **A sandbox the provider refuses is answered in its words, once, and the child never starts.**
    func testARefusedSandboxIsAnsweredInTheProvidersWordsOnce() async {
        let log = Log()
        do {
            _ = try await children(log, refuse: "Out of sandbox hours", answers: ["claim_move": claimed,
                                                                               "cancel_move": MoveState(moveID: "m", stage: .cancelled)])
                .begin(child, requestID: "start-1", homeName: nil, signIn: { _, _ in }, start: { _ in log.add("started") })
            XCTFail("a refused sandbox began")
        } catch {}
        XCTAssertEqual(log.steps.filter { $0.hasPrefix("say") }, ["say child_sandbox start-1#1 Out of sandbox hours"])
        XCTAssertFalse(log.steps.contains("started"))
    }

    /// **A sign-in the person cancels was answered made already and is not answered again** (PB-13): the move is given
    /// up at home and the sandbox deleted, and nothing is said twice.
    func testACancelledSignInAnswersNothingMore() async {
        struct Cancelled: Error {}
        let log = Log()
        do {
            _ = try await children(log, answers: ["claim_move": claimed, "cancel_move": MoveState(moveID: "m", stage: .cancelled)])
                .begin(child, requestID: "start-1", homeName: nil, signIn: { _, _ in throw Cancelled() },
                       start: { _ in log.add("started") })
            XCTFail("a cancelled sign-in went on")
        } catch is Cancelled {} catch { XCTFail("\(error)") }
        XCTAssertEqual(log.steps.filter { $0.hasPrefix("say") }, ["say child_sandbox start-1#1"])
        XCTAssertTrue(log.steps.contains("delete sbx-1"))
        XCTAssertTrue(log.steps.contains("home cancel_move"))
    }

    /// **A row for another provider is refused where it is made, not on the wrong one.**
    func testARowForAnotherProviderIsRefused() async {
        let log = Log()
        let other = StartedChild(index: 0, moveID: "m", sessionUID: "UID1", cwd: child.cwd, agent: "claude", place: "Daytona")
        do {
            _ = try await children(log, answers: ["claim_move": claimed, "cancel_move": MoveState(moveID: "m", stage: .cancelled)])
                .begin(other, requestID: "r", homeName: nil, signIn: { _, _ in }, start: { _ in })
            XCTFail("a row for Daytona was made on E2B")
        } catch {}
        XCTAssertEqual(log.steps.filter { $0.hasPrefix("make") }, [])
        XCTAssertEqual(log.steps.filter { $0.hasPrefix("say") }.count, 1)
    }

    /// **A row's size is in its provider's own terms, and nothing else is guessed** (PB-13).
    func testSizeTermsAreTheProvidersOwn() throws {
        func size(_ provider: SandboxProvider, _ terms: JSONValue?) throws -> SandboxSize {
            try SandboxSize(provider: provider, terms: terms)
        }
        XCTAssertEqual(try size(.e2b, nil), SandboxSize())
        XCTAssertEqual(try size(.e2b, .object(["cpuCount": .int(4), "memoryMB": .int(8192)])), SandboxSize(cpus: 4, memoryMB: 8192))
        XCTAssertEqual(try size(.daytona, .object(["cpu": .int(4), "memory": .int(8), "disk": .int(20)])),
                       SandboxSize(cpus: 4, memoryMB: 8192, diskGB: 20))
        XCTAssertEqual(try size(.vercel, .object(["vcpus": .int(8)])), SandboxSize(cpus: 8))
        for (provider, terms, words) in [
            (SandboxProvider.vercel, JSONValue.object(["cpuCount": .int(2)]), "has no size term “cpuCount”. Its terms are vcpus"),
            (.e2b, .object(["cpuCount": .int(0)]), "a whole number of at least 1"),
            (.e2b, .object(["cpuCount": .double(1.5)]), "a whole number of at least 1"),
            (.daytona, .int(4), "an object of Daytona’s own terms"),
        ] {
            XCTAssertThrowsError(try size(provider, terms)) { XCTAssertTrue("\($0)".contains(words) || $0.localizedDescription.contains(words), "\($0)") }
        }
    }

    /// **A turn's end is a child finishing only when it was not stopped and did not fail** (PB-13, SS3), as each agent
    /// files it; a usage limit fails its turn.
    func testAFinishedChildIsOneWhoseTurnWasNotStoppedAndDidNotFail() throws {
        func payload(_ json: String) throws -> JSONValue { try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8)) }
        for (json, finished) in [
            ("{}", true), (#"{"status":"completed"}"#, true), (#"{"terminal_reason":"completed"}"#, true),
            (#"{"status":"interrupted"}"#, false), (#"{"status":"failed"}"#, false),
            (#"{"terminal_reason":"aborted_tools"}"#, false), (#"{"failed":{"status":529}}"#, false),
            (#"{"is_error":true}"#, false), (#"{"failed":null}"#, true),
        ] {
            XCTAssertEqual(SandboxChildren.finished(turnComplete: try payload(json)), finished, json)
        }
    }

    /// **A finished child is said at home, then moved home**, without resuming it (the move sends no turn).
    func testAChildComingHomeIsSaidThenMovedHome() async throws {
        let log = Log()
        let back = try JSONDecoder().decode(MoveState.self, from: Data(#"""
            {"type":"move_state","move_id":"m","stage":"home","usage":{"month":"2026-12","vcpu_ms":0}}
            """#.utf8))
        let record = SandboxRecord(provider: .e2b, id: "sbx-1", size: SandboxSize(), sessionID: "UID1", home: "Mac",
                                   secret: "s3cret", root: "/Users/me/.codeconnect")
        try await children(log, answers: ["claim_move": claimed, "run_move": back]).comeHome(record)
        XCTAssertEqual(log.steps.prefix(3), ["say child_finished UID1#-1", "home claim_move", "wake sbx-1"])
        XCTAssertEqual(log.steps.last, "delete sbx-1")
    }

    /// The new messages as home reads them, and the card's rows keeping the place a person answered with.
    func testTheMessagesAreWrittenAsHomeReadsThem() throws {
        let said = try JSONSerialization.jsonObject(
            with: JSONEncoder().encode(ClientMessage.childSandbox(requestID: "r", index: 2, reason: nil))) as! [String: Any]
        XCTAssertEqual(said["type"] as? String, "child_sandbox")
        XCTAssertEqual(said["index"] as? Int, 2)
        XCTAssertNil(said["reason"])
        let finished = try JSONSerialization.jsonObject(
            with: JSONEncoder().encode(ClientMessage.childFinished(session: "UID1"))) as! [String: Any]
        XCTAssertEqual(finished["type"] as? String, "child_finished")
        XCTAssertEqual(finished["session_id"] as? String, "UID1")
        let handed = try JSONDecoder().decode(ServerMessage.self, from: Data(#"""
            {"type":"started_children","request_id":"start-1","children":[{"index":0,"move_id":"start-1-0",
             "session_uid":"U","cwd":"/c","agent":"codex","place":"Vercel","size":{"vcpus":4}}]}
            """#.utf8))
        guard case .startedChildren(let requestID, let list) = handed else { return XCTFail("\(handed)") }
        XCTAssertEqual(requestID, "start-1")
        XCTAssertEqual(list, [StartedChild(index: 0, moveID: "start-1-0", sessionUID: "U", cwd: "/c", agent: "codex",
                                           place: "Vercel", size: .object(["vcpus": .int(4)]))])
        let row = try JSONDecoder().decode(StartAsk.Row.self, from: Data(#"""
            {"title":"T","agent":"claude","brief":"B","branch":"b","place":"daytona","size":{"cpu":2}}
            """#.utf8))
        let again = try JSONSerialization.jsonObject(with: JSONEncoder().encode(row)) as! [String: Any]
        XCTAssertEqual(again["place"] as? String, "daytona", "the answer carries the place the card gave")
        XCTAssertEqual((again["size"] as? [String: Any])?["cpu"] as? Int, 2)
    }
}
