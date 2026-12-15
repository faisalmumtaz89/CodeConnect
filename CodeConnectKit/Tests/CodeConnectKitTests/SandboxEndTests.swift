import XCTest
@testable import CodeConnectKit

/// Ending a session in a sandbox, and the sandboxes no session needs (minor 97), against a stand-in provider and a
/// stand-in home.
final class SandboxEndTests: XCTestCase {
    final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var _steps: [String] = []
        private var _records: [String: String] = ["UID1": "sbx-1"]
        var steps: [String] { lock.withLock { _steps } }
        var records: Set<String> { lock.withLock { Set(_records.keys) } }
        func add(_ step: String) { lock.withLock { _steps.append(step) } }
        func drop(_ id: String) { lock.withLock { _ = _records.removeValue(forKey: id) } }
        /// The sandbox the synced record of the session names.
        func recordedSandbox(_ uid: String) -> String? { lock.withLock { _records[uid] } }
        func keep(_ uid: String, sandbox: String) { lock.withLock { _records[uid] = sandbox } }
    }

    struct Provider: SandboxClient {
        let log: Log
        var rows = [SandboxListing(id: "sbx-1", name: "cc-UID1", state: "running")]
        var listFailure: Error?
        var wakeFailure: Error?
        var deleteFailure: Error?
        var project: SandboxProject?
        /// Another device records a sandbox for this session while this one is deleted.
        var replacement: (uid: String, sandbox: String)?
        let release = SandboxRelease(version: "0.19.70", image: "image", installer: Data(), versions: Data())
        let box = ActiveSandbox(id: "sbx-1", address: URL(string: "https://8787-sbx-1.example")!, headers: [:],
                                commandURL: URL(string: "https://command.example")!, commandHeaders: [:], timerSeconds: 3600)

        func checkKey() async throws {}
        func make(sessionID: String, secret: String, size: SandboxSize) async throws -> ActiveSandbox { box }
        func wake(_ id: String) async throws -> ActiveSandbox {
            log.add("wake \(id)")
            if let wakeFailure { throw wakeFailure }
            return box
        }
        func pause(_ id: String) async throws {}
        func setTimer(_ box: ActiveSandbox) async throws {}
        func command(_ script: String, in box: ActiveSandbox) async throws -> String {
            log.add(script.contains("auth logout") ? "sign out" : "command")
            return ""
        }
        func startCCD(in box: ActiveSandbox, sessionID: String, secret: String, root: String?) async throws {}
        func list() async throws -> [SandboxListing] {
            if let listFailure { throw listFailure }
            return rows
        }
        func delete(_ id: String) async throws {
            log.add("delete \(id)")
            if let deleteFailure { throw deleteFailure }
            if let replacement { log.keep(replacement.uid, sandbox: replacement.sandbox) }
        }
    }

    let record = SandboxRecord(provider: .e2b, id: "sbx-1", size: SandboxSize(), sessionID: "UID1", home: "lumen5090",
                               secret: "s3cret", root: "/Users/me/.codeconnect")
    let claimed = MoveState(moveID: "m", stage: .claimed, sessionUID: "UID1")
    let back = try! JSONDecoder().decode(MoveState.self, from: Data(#"""
        {"type":"move_state","move_id":"m","stage":"home","usage":{"month":"2026-12","vcpu_ms":0}}
        """#.utf8))

    /// A home that answers each move message with the state for its type, and logs what it was told.
    func move(_ log: Log, _ provider: Provider, _ answers: [String: MoveState]) -> SandboxMove {
        let records = SandboxMove.Records(save: { _ in }, remove: { log.drop($0) })
        return SandboxMove(provider: .e2b, client: provider, records: records) { message in
            let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(message)) as! [String: Any]
            let type = json["type"] as! String
            log.add("home " + type + (json["interrupt"] as? Bool == true ? " interrupt" : ""))
            return answers[type] ?? MoveState(moveID: "m", stage: .unknown)
        }
    }

    /// **End is a return and then an end, in that order, and it stops the turn at once.** Home is claimed, the sandbox
    /// woken, the move run with `interrupt`; only after home has written are the agents signed out and the sandbox
    /// deleted, and its record dropped. Must-fail: a move that does not carry `interrupt` waits for the turn.
    func testEndStopsTheTurnThenBringsTheWorkHomeThenDeletes() async throws {
        let log = Log()
        let ended = try await move(log, Provider(log: log), ["claim_move": claimed, "run_move": back])
            .end(record, moveID: "m")
        XCTAssertEqual(ended, .home)
        XCTAssertEqual(log.steps, ["home claim_move", "wake sbx-1", "home run_move interrupt", "sign out", "delete sbx-1"])
        XCTAssertFalse(log.records.contains("UID1"))
    }

    /// **A return of a sandbox that was paused stops its turn too, and one that was running does not wait or stop
    /// what it need not.** A paused sandbox's turn was frozen; a running one finishes its turn first (Q13).
    func testAReturnInterruptsOnlyAFrozenTurn() async throws {
        let paused = Log()
        var provider = Provider(log: paused)
        provider.rows = [SandboxListing(id: "sbx-1", name: "cc-UID1", state: "paused")]
        try await move(paused, provider, ["claim_move": claimed, "run_move": back]).home(record, moveID: "m")
        XCTAssertTrue(paused.steps.contains("home run_move interrupt"), "\(paused.steps)")

        let running = Log()
        try await move(running, Provider(log: running), ["claim_move": claimed, "run_move": back]).home(record, moveID: "m")
        XCTAssertTrue(running.steps.contains("home run_move"), "\(running.steps)")
    }

    /// **A sandbox the provider no longer has is not ended until the person has been told the work is lost.** The End
    /// throws in the provider's words, claims and deletes nothing; End without home, after the card with the lost row,
    /// takes the session back as it froze it and drops the record. Must-fail: an End that loses the work on its own
    /// ends a session whose card promised to bring everything back.
    func testASandboxDeletedInTheConsoleIsEndedOnlyOnceTheLostWorkRowWasShown() async throws {
        let log = Log()
        var provider = Provider(log: log)
        provider.rows = []
        let m = move(log, provider, ["lose_move": MoveState(moveID: "m", stage: .home)])
        do {
            _ = try await m.end(record, moveID: "m")
            XCTFail("the work was given up without a word")
        } catch {
            XCTAssertEqual((error as? SandboxError)?.localizedDescription, "E2B no longer has this sandbox.")
        }
        XCTAssertEqual(log.steps, [])
        let ended = try await m.end(record, withoutHome: true, moveID: "m")
        XCTAssertEqual(ended, .lostWork("Work only in the sandbox is lost."))
        XCTAssertEqual(log.steps, ["home lose_move", "delete sbx-1"])
        XCTAssertFalse(log.records.contains("UID1"))
    }

    /// **A 404 from the wake is the same.** The claim already made at home is given up, and the end waits for the
    /// person's word. Must-fail: leaving the claim leaves the session "already moving" for ever.
    func testAWakeThatIs404GivesUpTheClaimAndAsksBeforeLosingTheWork() async throws {
        let log = Log()
        var provider = Provider(log: log)
        provider.wakeFailure = SandboxError.refused(404, "not found")
        do {
            _ = try await move(log, provider, [
                "claim_move": claimed, "cancel_move": MoveState(moveID: "m", stage: .cancelled),
                "lose_move": MoveState(moveID: "m", stage: .home),
            ]).end(record, moveID: "m")
            XCTFail("the work was given up without a word")
        } catch {
            XCTAssertEqual((error as? SandboxError)?.localizedDescription, "E2B no longer has this sandbox.")
        }
        XCTAssertEqual(log.steps, ["home claim_move", "wake sbx-1", "home cancel_move"])
    }

    /// **A provider that is down means wait: nothing is claimed, lost or deleted.** The control for the two above.
    func testAnOutageEndsNothing() async {
        for failure in [SandboxError.refused(503, "unavailable"), SandboxError.refused(502, "bad gateway")] {
            let log = Log()
            var provider = Provider(log: log)
            provider.listFailure = failure
            do {
                _ = try await move(log, provider, [:]).end(record, moveID: "m")
                XCTFail("an outage ended the session")
            } catch {
                XCTAssertEqual((error as? SandboxError)?.isNotFound, false)
            }
            XCTAssertEqual(log.steps, [], "an outage touched something")
            XCTAssertTrue(log.records.contains("UID1"))
        }
        let log = Log()
        var provider = Provider(log: log)
        provider.wakeFailure = SandboxError.refused(503, "unavailable")
        do {
            _ = try await move(log, provider, ["claim_move": claimed, "cancel_move": MoveState(moveID: "m", stage: .cancelled)])
                .end(record, moveID: "m")
            XCTFail("an outage on the wake ended the session")
        } catch {}
        XCTAssertFalse(log.steps.contains("delete sbx-1"))
        XCTAssertFalse(log.steps.contains("home lose_move"))
        XCTAssertEqual(log.steps.last, "home cancel_move", "the claim is given up")
    }

    /// **Work that cannot come home is ended on the person's word.** A move home that failed in words ("lumen5090 has no
    /// folder for this session.") ends nothing; End without home takes the session back at home, signs the agents out
    /// and deletes the sandbox.
    func testEndWithoutHomeAfterAFailureNamedByCause() async throws {
        let log = Log()
        let failed = MoveState(moveID: "m", stage: .failed, reason: "lumen5090 has no folder for this session.")
        let m = move(log, Provider(log: log), ["claim_move": claimed, "run_move": failed,
                                              "lose_move": MoveState(moveID: "m", stage: .home)])
        do {
            _ = try await m.end(record, moveID: "m")
            XCTFail("a failed return ended the session")
        } catch {
            XCTAssertEqual(error as? SandboxMove.Failure, .refused("lumen5090 has no folder for this session."))
        }
        XCTAssertFalse(log.steps.contains("delete sbx-1"))
        let ended = try await m.end(record, withoutHome: true, moveID: "m")
        XCTAssertEqual(ended, .lostWork("Work only in the sandbox is lost."))
        XCTAssertEqual(Array(log.steps.suffix(4)), ["home lose_move", "wake sbx-1", "sign out", "delete sbx-1"])
        XCTAssertFalse(log.records.contains("UID1"))
    }

    /// **A delete the provider answers 404 for is deleted already; any other failure leaves the record.**
    func testAFailedDeleteKeepsTheRecord() async throws {
        let gone = Log()
        var provider = Provider(log: gone)
        provider.deleteFailure = SandboxError.refused(404, "not found")
        _ = try await move(gone, provider, ["claim_move": claimed, "run_move": back]).end(record, moveID: "m")
        XCTAssertFalse(gone.records.contains("UID1"))

        let down = Log()
        provider = Provider(log: down)
        provider.deleteFailure = SandboxError.refused(503, "unavailable")
        _ = try await move(down, provider, ["claim_move": claimed, "run_move": back]).end(record, moveID: "m")
        XCTAssertTrue(down.records.contains("UID1"), "the sandbox is still there, and its record says so")
    }

    // MARK: Cleanup

    func cleanup(_ log: Log, _ provider: Provider, _ standings: [String: SandboxCleanup.Standing]) -> SandboxCleanup {
        SandboxCleanup(move: move(log, provider, [:]), recordedSandbox: { log.recordedSandbox($0) }, standing: { standings[$0] ?? .unknown })
    }

    func rows(_ names: [String]) -> [SandboxListing] {
        names.enumerated().map { SandboxListing(id: "sbx-\($0.offset)", name: $0.element, state: "paused") }
    }

    /// **A sandbox is deleted only when home says nothing needs it.** At home with no claim: deleted. A session a
    /// sandbox writes, a session no computer names and a session with a claim are left alone, and home is told nothing.
    /// Sandboxes this app did not make are not touched.
    func testASweepDeletesOnlyWhatHomeSaysNothingNeeds() async throws {
        let log = Log()
        var provider = Provider(log: log)
        provider.rows = rows(["cc-A", "cc-B", "cc-C", "cc-D", "other"])
        let swept = try await cleanup(log, provider, ["A": .atHome, "B": .away, "C": .unknown]).sweep()
        XCTAssertEqual(swept.map(\.name), ["cc-A"])
        XCTAssertEqual(log.steps, ["wake sbx-0", "sign out", "delete sbx-0"], "home is told nothing")
    }

    /// **A record that names another sandbox than the one deleted is not the deleted sandbox's, and stays.** A device moved
    /// the session out again while this one deleted the old sandbox.
    /// Must-fail: removing the record by the session alone takes the replacement sandbox's connection secret with it.
    func testASweepLeavesTheRecordOfTheSandboxThatReplacedTheOneItDeleted() async throws {
        let log = Log()
        var provider = Provider(log: log)
        provider.replacement = ("UID1", "sbx-2")
        let swept = try await cleanup(log, provider, ["UID1": .atHome]).sweep()
        XCTAssertEqual(swept.map(\.id), ["sbx-1"])
        XCTAssertEqual(log.recordedSandbox("UID1"), "sbx-2")
    }

    /// **The record of the sandbox deleted goes with it.**
    func testASweepRemovesTheRecordOfTheSandboxItDeleted() async throws {
        let log = Log()
        _ = try await cleanup(log, Provider(log: log), ["UID1": .atHome]).sweep()
        XCTAssertNil(log.recordedSandbox("UID1"))
    }

    /// **A listing that fails deletes nothing, and a delete that fails is tried again by the next sweep.**
    func testASweepWaitsOnAnOutageAndRetriesAFailedDelete() async throws {
        let log = Log()
        var provider = Provider(log: log)
        provider.rows = rows(["cc-A"])
        provider.listFailure = SandboxError.refused(503, "unavailable")
        do {
            _ = try await cleanup(log, provider, ["A": .atHome]).sweep()
            XCTFail("a failed listing swept")
        } catch {}
        XCTAssertEqual(log.steps, [])

        provider.listFailure = nil
        provider.deleteFailure = SandboxError.refused(503, "unavailable")
        var swept = try await cleanup(log, provider, ["A": .atHome]).sweep()
        XCTAssertTrue(swept.isEmpty, "a delete that failed deleted nothing")
        provider.deleteFailure = nil
        swept = try await cleanup(log, provider, ["A": .atHome]).sweep()
        XCTAssertEqual(swept.map(\.name), ["cc-A"])
    }

    /// **A record that names another sandbox than the one the provider lists under the session's name is out of date, not
    /// gone.** End ends nothing and tells home nothing. Must-fail: reading a missing id as gone takes back a session whose
    /// work is in the current sandbox.
    func testEndWithAnOutOfDateRecordEndsNothing() async {
        let log = Log()
        var provider = Provider(log: log)
        provider.rows = [SandboxListing(id: "sbx-2", name: "cc-UID1", state: "running")]
        do {
            _ = try await move(log, provider, ["lose_move": MoveState(moveID: "m", stage: .home)]).end(record, moveID: "m")
            XCTFail("a stale record ended the session")
        } catch {
            XCTAssertEqual(error as? SandboxMove.Failure, .refused("This device's record of the sandbox is out of date."))
        }
        XCTAssertEqual(log.steps, [])
        XCTAssertTrue(log.records.contains("UID1"))
    }

    /// **A record of another project is not this client's sandbox.** Must-fail: an empty listing of the wrong project
    /// reads as gone.
    func testEndWithAnotherProjectsRecordEndsNothing() async {
        let log = Log()
        var provider = Provider(log: log)
        provider.rows = []
        provider.project = SandboxProject(team: "team_A", project: "prj_B")
        let other = SandboxRecord(provider: .vercel, id: "sbx-1", project: SandboxProject(team: "team_A", project: "prj_A"),
                                  size: SandboxSize(), sessionID: "UID1", home: nil, secret: "s")
        let m = SandboxMove(provider: .vercel, client: provider, records: .init(save: { _ in }, remove: { log.drop($0) })) { message in
            if case .loseMove = message { log.add("lose_move") }
            return MoveState(moveID: "m", stage: .home)
        }
        for without in [false, true] {
            _ = try? await m.end(other, withoutHome: without, moveID: "m")
        }
        XCTAssertEqual(log.steps, [])
        XCTAssertTrue(log.records.contains("UID1"))
    }

    /// **A claim that could not be given up after a failed wake is named, so the move is run again or given up.**
    /// Must-fail: the original error alone leaves the session "already moving" with no id to cancel.
    func testAClaimThatCouldNotBeGivenUpIsNamed() async {
        let log = Log()
        var provider = Provider(log: log)
        provider.wakeFailure = URLError(.networkConnectionLost)
        let m = SandboxMove(provider: .e2b, client: provider, records: .init(save: { _ in }, remove: { log.drop($0) })) { message in
            switch message {
            case .claimMove(let id, _, _, _, _): return MoveState(moveID: id, stage: .claimed, sessionUID: "UID1")
            default: throw URLError(.notConnectedToInternet)
            }
        }
        do {
            try await m.home(record, moveID: "m")
            XCTFail("a failed wake went on")
        } catch {
            guard case SandboxMove.Failure.stoppedShort("m", _)? = error as? SandboxMove.Failure else { return XCTFail("\(error)") }
        }
    }

    /// **Remove <provider> counts every sandbox this app made, in any state.**
    func testTheInventoryCountsEveryStateOfOurSandboxes() async throws {
        let log = Log()
        var provider = Provider(log: log)
        provider.rows = [SandboxListing(id: "1", name: "cc-A", state: "paused"), SandboxListing(id: "2", name: "cc-B", state: "error"),
                         SandboxListing(id: "3", name: "cc-C", state: "running"), SandboxListing(id: "4", name: "mine", state: "running")]
        let found = try await cleanup(log, provider, [:]).inventory()
        XCTAssertEqual(found.map(\.name), ["cc-A", "cc-B", "cc-C"])
        provider.rows = []
        let none = try await cleanup(log, provider, [:]).inventory()
        XCTAssertTrue(none.isEmpty)
    }

    /// **A listed session's place reads as home's standing.**
    func testHomesStandingReadsFromTheListedPlace() {
        XCTAssertEqual(SandboxCleanup.Standing(nil), .atHome)
        XCTAssertEqual(SandboxCleanup.Standing(SessionPlace(at: "home", here: true)), .atHome)
        XCTAssertEqual(SandboxCleanup.Standing(SessionPlace(at: "home", here: true, moving: .out, moveID: "m")), .away)
        XCTAssertEqual(SandboxCleanup.Standing(SessionPlace(at: "E2B", here: false)), .away)
        XCTAssertEqual(SandboxCleanup.Standing(SessionPlace(at: "E2B", here: false, moving: .home, moveID: "m")), .away)
    }
}

/// A reply to a paused sandbox (minor 97).
@MainActor
final class SandboxWakeOnReplyTests: XCTestCase {
    final class Said: @unchecked Sendable {
        private let lock = NSLock()
        private var _lines: [String] = []
        var lines: [String] { lock.withLock { _lines } }
        func add(_ line: String) { lock.withLock { _lines.append(line) } }
    }

    /// A paused sandbox: it lists as paused, wakes, and then its daemon never answers, so the link stays connecting.
    struct Provider: SandboxClient {
        let said: Said
        let release = SandboxRelease(version: "0.19.70", image: "image", installer: Data(), versions: Data())
        func checkKey() async throws {}
        func make(sessionID: String, secret: String, size: SandboxSize) async throws -> ActiveSandbox { fatalError() }
        func wake(_ id: String) async throws -> ActiveSandbox {
            said.add("wake")
            return ActiveSandbox(id: id, address: URL(string: "https://8787-sbx-1.example")!, headers: [:],
                                 commandURL: URL(string: "https://command.example")!, commandHeaders: [:], timerSeconds: 3600)
        }
        func pause(_ id: String) async throws {}
        func setTimer(_ box: ActiveSandbox) async throws {}
        func command(_ script: String, in box: ActiveSandbox) async throws -> String {
            try await Task.sleep(for: .seconds(600))
            return ""
        }
        func startCCD(in box: ActiveSandbox, sessionID: String, secret: String, root: String?) async throws {}
        func list() async throws -> [SandboxListing] { [SandboxListing(id: "sbx-1", name: "cc-UID1", state: "paused")] }
        func delete(_ id: String) async throws {}
    }

    /// **A reply sent while the sandbox is paused wakes it and is sent once, after it is back.** Nothing is sent while
    /// it is not; the one send leaves when the link is connected. Must-fail: a reply sent at once to a link that is not
    /// there is sent before the wake, or not at all.
    func testAReplyToAPausedSandboxWakesItAndGoesOnce() async throws {
        let said = Said()
        let connection = DaemonConnection()
        connection.sendTextStub = { _, text in
            said.add("send " + text)
            return .sent(matched: "x")
        }
        let record = SandboxRecord(provider: .e2b, id: "sbx-1", size: SandboxSize(), sessionID: "UID1", home: nil, secret: "s")
        connection.startSandbox(record, client: Provider(said: said), wake: false, budget: { SandboxBudget(used: 0) })
        while !connection.sandboxPaused { try await Task.sleep(for: .milliseconds(20)) }
        let reply = Task { try await connection.sendText(session: "UID1", text: "hello", submit: true, requestID: "r1") }
        while !said.lines.contains("wake") { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(said.lines, ["wake"], "nothing is sent before the sandbox is back")
        connection.simulateConnectedForTesting()
        let result = try await reply.value
        XCTAssertEqual(result, .sent(matched: "x"))
        XCTAssertEqual(said.lines, ["wake", "send hello"])
        connection.stop()
    }
}

extension SandboxWakeOnReplyTests {
    /// **A reply to a Codex session in a paused sandbox wakes it too.** Codex is sent by `compose`, which asks the
    /// sandbox's capabilities first, and a paused link has none. Must-fail: a compose that is refused at once for lack of
    /// capabilities never wakes the sandbox its box promised to.
    func testAReplyToACodexSessionInAPausedSandboxWakesIt() async throws {
        let said = Said()
        let connection = DaemonConnection()
        let record = SandboxRecord(provider: .e2b, id: "sbx-1", size: SandboxSize(), sessionID: "UID1", home: nil, secret: "s")
        connection.startSandbox(record, client: Provider(said: said), wake: false, budget: { SandboxBudget(used: 0) })
        defer { connection.stop() }
        while !connection.sandboxPaused { try await Task.sleep(for: .milliseconds(20)) }
        let reply = Task { try? await connection.compose(session: "UID1", requestID: "r1", text: "hello", payloadHash: "h") }
        defer { reply.cancel() }
        for _ in 0..<50 where !said.lines.contains("wake") { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(said.lines, ["wake"])
    }

    /// **A reply sent while the dial is still finding the sandbox paused wakes it too.** Must-fail: a reply that only
    /// wakes a sandbox already known to be paused throws when the dial finds it so a moment later.
    func testAReplySentBeforeTheDialFoundThePauseStillWakesIt() async throws {
        let said = Said()
        let connection = DaemonConnection()
        connection.sendTextStub = { _, text in
            said.add("send " + text)
            return .sent(matched: "x")
        }
        let record = SandboxRecord(provider: .e2b, id: "sbx-1", size: SandboxSize(), sessionID: "UID1", home: nil, secret: "s")
        connection.startSandbox(record, client: Provider(said: said), wake: false, budget: { SandboxBudget(used: 0) })
        defer { connection.stop() }
        let hello = Task {
            while !said.lines.contains("wake") { try await Task.sleep(for: .milliseconds(20)) }
            connection.simulateConnectedForTesting()
        }
        defer { hello.cancel() }
        let result = try await connection.sendText(session: "UID1", text: "hello", submit: true, requestID: "r1")
        XCTAssertEqual(result, .sent(matched: "x"))
        XCTAssertEqual(said.lines, ["wake", "send hello"])
    }
}
