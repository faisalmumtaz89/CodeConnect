import XCTest
@testable import CodeConnectKit

/// The device's side of a move (minor 94), against a stand-in provider and a stand-in home.
final class SandboxMoveTests: XCTestCase {
    /// What the device did, in order.
    final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var _steps: [String] = []
        private var _kept: [String: SandboxRecord] = [:]
        var steps: [String] { lock.withLock { _steps } }
        var kept: [String: SandboxRecord] { lock.withLock { _kept } }
        func add(_ step: String) { lock.withLock { _steps.append(step) } }
        func keep(_ record: SandboxRecord) { lock.withLock { _kept[record.sessionID] = record } }
        func drop(_ id: String) { lock.withLock { _kept[id] = nil } }
    }

    struct Provider: SandboxClient {
        let log: Log
        let release = SandboxRelease(version: "0.19.70", image: "image", installer: Data(), versions: Data())

        var box: ActiveSandbox {
            ActiveSandbox(id: "sbx-1", address: URL(string: "https://8787-sbx-1.example")!,
                          headers: ["traffic": "token"], commandURL: URL(string: "https://command.example")!,
                          commandHeaders: [:], timerSeconds: 3600)
        }

        func checkKey() async throws {}
        func make(name: String, sessionID: String, secret: String, size: SandboxSize) async throws -> ActiveSandbox {
            log.add("make \(name)")
            return box
        }
        func wake(_ id: String) async throws -> ActiveSandbox {
            log.add("wake \(id)")
            return box
        }
        func pause(_ id: String) async throws {}
        func setTimer(_ box: ActiveSandbox) async throws {}
        func command(_ script: String, in box: ActiveSandbox) async throws -> String {
            log.add("command " + script)
            return ""
        }
        func startCCD(in box: ActiveSandbox, sessionID: String, secret: String, root: String?) async throws {
            log.add("start \(sessionID) root=\(root ?? "none")")
        }
        func list() async throws -> [SandboxListing] {
            [SandboxListing(id: "sbx-1", name: "cc-UID1", state: "running")]
        }
        func delete(_ id: String) async throws {
            try Task.checkCancellation()
            log.add("delete \(id)")
        }
    }

    /// A home that answers each move message with `answers`' state for its type, and logs what it was told.
    func move(_ log: Log, _ answers: [String: MoveState], lost: Set<String> = []) -> SandboxMove {
        let records = SandboxMove.Records(save: { log.keep($0) }, remove: { log.drop($0) })
        return SandboxMove(provider: .e2b, client: Provider(log: log), records: records) { message in
            let data = try JSONEncoder().encode(message)
            let json = try JSONSerialization.jsonObject(with: data) as! [String: Any]
            let type = json["type"] as! String
            try Task.checkCancellation()
            var said = type
            if let secret = json["secret"] as? String { said += " secret=\(secret.count)" }
            if let address = json["address"] as? String { said += " \(address)" }
            log.add("home " + said)
            if lost.contains(type) { throw URLError(.networkConnectionLost) }
            return answers[type] ?? MoveState(moveID: "m", stage: .unknown)
        }
    }

    let claimed = MoveState(moveID: "m", stage: .claimed, sessionUID: "UID1", root: "/Users/me/.codeconnect",
                            cwd: "/Users/me/code/app")
    let record = SandboxRecord(provider: .e2b, id: "sbx-1", size: SandboxSize(), sessionID: "UID1", home: "Mac",
                               secret: "s3cret", root: "/Users/me/.codeconnect")

    /// **A move out is claimed at home before a sandbox is made, and home gets the sandbox in memory (SR5, CV2).** The
    /// record, with home's state root, is kept before anything is sent; home's paths are made in the sandbox and its
    /// daemon started with that root; home is handed the address, the headers and the secret; nothing is deleted.
    func testAMoveOutIsClaimedFirstAndHandsHomeTheSandbox() async throws {
        let log = Log()
        let made = try await move(log, ["claim_move": claimed, "run_move": MoveState(moveID: "m", stage: .moved)])
            .out(session: "UID1", place: "E2B", size: SandboxSize(), homeName: "Mac", moveID: "m")
        let steps = log.steps
        XCTAssertEqual(steps.first, "home claim_move")
        XCTAssertEqual(steps[1], "make cc-UID1")
        XCTAssertTrue(steps[2].hasPrefix("command ") && steps[2].contains("'/Users/me/.codeconnect'")
                      && steps[2].contains("'/Users/me/code'"), steps[2])
        XCTAssertEqual(steps[3], "start UID1 root=/Users/me/.codeconnect")
        XCTAssertEqual(steps[4], "home run_move secret=64 https://8787-sbx-1.example")
        XCTAssertEqual(steps.count, 5, "\(steps)")
        XCTAssertEqual(made.root, "/Users/me/.codeconnect")
        let kept = log.kept["UID1"]
        XCTAssertEqual(kept, made, "the record is kept before anything is sent")
    }

    /// **The sign-in is a step of the move, after the sandbox's daemon starts and before home is handed the sandbox
    /// (minor 96).** It is told the sandbox and its record. When it throws (Cancel, or the agent's refusal), the move is
    /// given up at home, the sandbox is signed out and deleted, its record is dropped, and the person's error is what
    /// comes back: on a start no sandbox is left, on a move out the session stays home. Must-fail: a step that runs after
    /// `run_move`, or one whose failure leaves the sandbox, shows in the steps.
    func testASignInThatFailsGivesUpTheMoveAndDeletesTheSandbox() async throws {
        struct Cancelled: Error {}
        let log = Log()
        let told = SignInTold()
        do {
            _ = try await move(log, ["claim_move": claimed, "cancel_move": MoveState(moveID: "m", stage: .cancelled)])
                .out(session: "UID1", place: "E2B", size: SandboxSize(), homeName: "Mac", moveID: "m") { box, record in
                    told.add("\(box.id) \(record.sessionID)")
                    throw Cancelled()
                }
            XCTFail("a failed sign-in went on")
        } catch is Cancelled {}
        let steps = log.steps.map { $0.contains("auth logout") ? "sign out" : $0 }
        XCTAssertEqual(steps.count, 7, "\(steps)")
        XCTAssertEqual([steps[0], steps[1], steps[3], steps[4], steps[5], steps[6]],
                       ["home claim_move", "make cc-UID1", "start UID1 root=/Users/me/.codeconnect", "home cancel_move",
                        "sign out", "delete sbx-1"])
        XCTAssertEqual(told.all, ["sbx-1 UID1"])
        XCTAssertNil(log.kept["UID1"], "the record is dropped with the sandbox")

        let ok = Log()
        _ = try await move(ok, ["claim_move": claimed, "run_move": MoveState(moveID: "m", stage: .moved)])
            .out(session: "UID1", place: "E2B", size: SandboxSize(), homeName: "Mac", moveID: "m") { _, _ in
                ok.add("sign in")
            }
        XCTAssertEqual(Array(ok.steps.suffix(2)), ["sign in", "home run_move secret=64 https://8787-sbx-1.example"])
        XCTAssertFalse(ok.steps.contains("delete sbx-1"))
    }

    /// **A Cancel that is the task's own cancelling still gives up the move and deletes the sandbox (SI2).** The sign-in
    /// step is waiting when its task is cancelled; every await in that task now fails, and the sandbox is deleted all
    /// the same. Must-fail: with the give-up in the cancelled task itself, the sandbox and its record are left.
    func testACancelledTaskStillGivesUpTheMoveAndDeletesTheSandbox() async {
        let log = Log()
        let entered = expectation(description: "the sign-in step is waiting")
        let task = Task {
            try await move(log, ["claim_move": claimed, "cancel_move": MoveState(moveID: "m", stage: .cancelled)])
                .out(session: "UID1", place: "E2B", size: SandboxSize(), homeName: "Mac", moveID: "m") { _, _ in
                    entered.fulfill()
                    try await Task.sleep(for: .seconds(60))
                }
        }
        await fulfillment(of: [entered], timeout: 30)
        task.cancel()
        _ = await task.result
        XCTAssertTrue(log.steps.contains("home cancel_move"), "\(log.steps)")
        XCTAssertTrue(log.steps.contains("delete sbx-1"), "\(log.steps)")
        XCTAssertNil(log.kept["UID1"])
    }

    final class SignInTold: @unchecked Sendable {
        private let lock = NSLock()
        private var _all: [String] = []
        var all: [String] { lock.withLock { _all } }
        func add(_ line: String) { lock.withLock { _all.append(line) } }
    }

    /// **A refused claim makes no sandbox.** Another device's move holds the session: nothing is made.
    func testARefusedClaimMakesNoSandbox() async {
        let log = Log()
        let busy = MoveState(moveID: "m", stage: .failed, reason: "This session is already moving.")
        do {
            _ = try await move(log, ["claim_move": busy]).out(session: "UID1", place: "E2B", size: SandboxSize(),
                                                              homeName: nil, moveID: "m")
            XCTFail("a refused claim went on")
        } catch {
            XCTAssertEqual(error as? SandboxMove.Failure, .refused("This session is already moving."))
        }
        let steps = log.steps
        XCTAssertEqual(steps, ["home claim_move"])
    }

    func testWorkspaceMoveHomeUsesTheCheckoutAndSkipsSignOut() async throws {
        var box = record
        box.agentComputerID = "F"
        box.folderComputerID = "F"
        box.workspaceCWD = "/work/app"
        let log = Log()
        try await move(log, ["workspace_move": MoveState(moveID: "m", stage: .home, cwd: "/project")]).home(box, moveID: "m")
        XCTAssertEqual(log.steps, ["wake sbx-1", "home workspace_move secret=6 https://8787-sbx-1.example", "delete sbx-1"])
    }

    func testMoveHomeKeepsSandboxUntilUsageIsKnown() async throws {
        let log = Log()
        let back = MoveState(moveID: "m", stage: .home)
        do {
            try await move(log, ["claim_move": claimed, "run_move": back]).home(record, moveID: "m")
            XCTFail("The final reading is missing")
        } catch SandboxError.invalidResponse {}
        XCTAssertFalse(log.steps.contains("delete sbx-1"))
    }

    /// **A sandbox is deleted only once home has written (gate G3).** Home's `home` deletes it; a lost answer is asked
    /// of home, and a move that stopped short keeps it. A move home that failed keeps the sandbox, where the session
    /// still is; a move out that failed deletes the one it made, the session home. Must-fail: deleting on a lost answer
    /// without asking home loses a session the sandbox still writes.
    func testASandboxIsDeletedOnlyOnceHomeHasWritten() async throws {
        let back = try JSONDecoder().decode(MoveState.self, from: Data(#"""
            {"type":"move_state","move_id":"m","stage":"home","usage":{"month":"2026-12","vcpu_ms":0}}
            """#.utf8))
        let log = Log()
        try await move(log, ["claim_move": claimed, "run_move": back]).home(record, moveID: "m")
        // Each delete comes after the sandbox's agents are signed out (minor 96).
        let signOut = { (steps: [String]) in steps.map { $0.contains("auth logout") ? "sign out" : $0 } }
        var steps = signOut(log.steps)
        XCTAssertEqual(steps, ["home claim_move", "wake sbx-1", "home run_move secret=6 https://8787-sbx-1.example",
                               "sign out", "delete sbx-1"])

        let lost = Log()
        try await move(lost, ["claim_move": claimed, "get_move": back], lost: ["run_move"]).home(record, moveID: "m")
        steps = signOut(lost.steps)
        XCTAssertEqual(Array(steps.suffix(3)), ["home get_move", "sign out", "delete sbx-1"], "\(steps)")

        let short = Log()
        let held = MoveState(moveID: "m", stage: .claimed, reason: "the sandbox did not answer in time")
        do {
            try await move(short, ["claim_move": claimed, "get_move": held], lost: ["run_move"]).home(record, moveID: "m")
            XCTFail("a move that stopped short finished")
        } catch {
            XCTAssertEqual(error as? SandboxMove.Failure,
                           .stoppedShort(moveID: "m", reason: "the sandbox did not answer in time"))
        }
        steps = short.steps
        XCTAssertFalse(steps.contains("delete sbx-1"), "\(steps)")

        let failedHome = Log()
        let failed = MoveState(moveID: "m", stage: .failed, reason: "Claude Code on Mac isn’t signed in. It stays in the sandbox.")
        do {
            try await move(failedHome, ["claim_move": claimed, "run_move": failed]).home(record, moveID: "m")
            XCTFail("a failed move home finished")
        } catch {}
        steps = failedHome.steps
        XCTAssertFalse(steps.contains("delete sbx-1"), "the session is still in its sandbox: \(steps)")

        let failedOut = Log()
        do {
            _ = try await move(failedOut, ["claim_move": claimed, "run_move": failed])
                .out(session: "UID1", place: "E2B", size: SandboxSize(), homeName: nil, moveID: "m")
            XCTFail("a failed move out finished")
        } catch {}
        steps = failedOut.steps
        XCTAssertEqual(steps.last, "delete sbx-1", "the session stayed home: \(steps)")
        let kept = failedOut.kept["UID1"]
        XCTAssertNil(kept)
    }

    /// **A move out that stopped short is given up, not left holding.** Nobody runs it again: home's claim is cancelled and
    /// the sandbox it made is signed out of and deleted, the session home. Must-fail: the claim stays, so the session reads
    /// "already moving", and a paid sandbox stays with no one to end it.
    func testAMoveOutThatStoppedShortIsGivenUp() async {
        let log = Log()
        let held = MoveState(moveID: "m", stage: .claimed, reason: "stopped")
        do {
            _ = try await move(log, ["claim_move": claimed, "run_move": held, "cancel_move": MoveState(moveID: "m", stage: .cancelled)])
                .out(session: "UID1", place: "E2B", size: SandboxSize(), homeName: nil, moveID: "m")
            XCTFail("a move that stopped short finished")
        } catch {
            XCTAssertEqual(error as? SandboxMove.Failure, .refused("stopped"))
        }
        let cancelled = log.steps.firstIndex(of: "home cancel_move")
        XCTAssertNotNil(cancelled, "\(log.steps)")
        XCTAssertEqual(log.steps.last, "delete sbx-1", "\(log.steps)")
        XCTAssertNil(log.kept["UID1"])
    }

    /// The move messages as home reads them.
    func testTheMoveMessagesAreWrittenAsHomeReadsThem() throws {
        let claim = ClientMessage.claimMove(moveID: "m", direction: .out, session: nil,
                                            start: SandboxStart(cwd: "/Users/me/app", agent: "codex"), place: "Vercel")
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(claim)) as! [String: Any]
        XCTAssertEqual(json["type"] as? String, "claim_move")
        XCTAssertEqual(json["direction"] as? String, "out")
        XCTAssertEqual((json["start"] as? [String: Any])?["agent"] as? String, "codex")
        XCTAssertNil(json["session_id"])
        let state = try JSONDecoder().decode(ServerMessage.self, from: Data(#"""
            {"type":"move_state","move_id":"m","stage":"claimed","session_uid":"U","root":"/r","cwd":"/c","parts":2}
            """#.utf8))
        guard case .moveState(let decoded) = state else { return XCTFail("\(state)") }
        XCTAssertEqual(decoded, MoveState(moveID: "m", stage: .claimed, sessionUID: "U", root: "/r", cwd: "/c", parts: 2))
        let reach = SandboxReach(address: URL(string: "https://sbx.example")!, headers: [:], secret: "s")
        let move = ClientMessage.workspaceMove(moveID: "m", sessionUID: "U", direction: .out, cwd: "/c",
                                              workspaceCWD: "/w", reach: reach)
        let sent = try JSONSerialization.jsonObject(with: JSONEncoder().encode(move)) as! [String: Any]
        XCTAssertEqual(sent["type"] as? String, "workspace_move")
        XCTAssertEqual(sent["workspace_cwd"] as? String, "/w")
        XCTAssertEqual(sent["session_uid"] as? String, "U")
        let moved = try JSONDecoder().decode(MoveState.self, from: Data(#"{"move_id":"m","stage":"moved","epoch":1}"#.utf8))
        XCTAssertEqual(moved.epoch, 1)
        let later = try JSONDecoder().decode(MoveState.self, from: Data(#"{"move_id":"m","stage":"teleported"}"#.utf8))
        XCTAssertEqual(later.stage, .unknown, "a stage this build does not know")
    }

    /// **Every device's header says where a moving session goes, as its listing says it (C9)**, not only the device
    /// whose move it is: on its way out "lumen5090 → E2B" (on its way home, with the sandbox sending it:
    /// `OneSessionAcrossOwnersTests.testTheHeaderAndTheReplyBoxReadAMoveHomeFromOneListing`). A start in a sandbox is
    /// the move out ccd lists it as (`claimed` in `fixtures/wire/sandbox-start-wire.json`), so it says the route its
    /// reply box waits on; a session not moving has no route. Must-fail: the rule read from this device's own move
    /// alone says none of them.
    @MainActor
    func testEveryDeviceSaysTheRouteOfAMoveItsListingNames() throws {
        func route(_ place: String, lifecycle: String = "live") throws -> String? {
            let summary = try JSONDecoder().decode(SessionSummary.self, from: Data("""
                {"session_uid":"s","session_id":"s","cwd":"/w/local-ai","project_label":"local-ai","lifecycle":"\(lifecycle)",
                 "link":"attached","last_seq":1,"created_at":"2026-12-15T16:30:00Z","updated_at":"2026-12-15T16:30:00Z",
                 "blocked_on":[],"agent":"claude","place":\(place)}
                """.utf8))
            let model = AppModel()
            model.connection.simulateConnectedForTesting()
            model.connection.simulateCapabilitiesForTesting(
                Capabilities(canApproveReliably: true, sendText: true, extra: ["session_uid": .bool(true)]),
                minor: Wire.sandboxStartMinor, machineName: "lumen5090")
            model.connection.injectForTesting(.sessions([summary]))
            let machines = Machines(holding: model)
            return machines.route(try XCTUnwrap(machines.fleet.first { $0.id == "s" }))?.words
        }
        XCTAssertEqual(try route(#"{"at":"E2B","here":false,"moving":"out","move_id":"m"}"#), "lumen5090 → E2B")
        XCTAssertEqual(
            try route(#"{"at":"E2B","epoch":0,"going_to":"E2B","here":true,"move_id":"m-start","moving":"out"}"#, lifecycle: "starting"),
            "lumen5090 → E2B", "a start, as ccd lists it")
        XCTAssertNil(try route(#"{"at":"E2B","here":false}"#), "not moving")
    }
}
