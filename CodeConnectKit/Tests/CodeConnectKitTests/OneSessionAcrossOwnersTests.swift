import XCTest

@testable import CodeConnectKit

/// One session, whichever daemon writes it: its home computer, a sandbox it moved out to, its home again. The app shows
/// it once, sends every action to the daemon that writes it now, keeps what this device holds for it across each
/// handover, takes nothing from a daemon that no longer writes it, and never counts a sandbox as a computer.
@MainActor
final class OneSessionAcrossOwnersTests: XCTestCase {
    private let uid = "01K8N0AAAAAAAAAAAAAAAAAAAA"
    private let studio = DaemonEndpoint(
        host: "studio.tail1234.ts.net", port: 8787, credential: .token("studio-token"), useTLS: false)

    private var remote: SandboxRecord {
        var record = sandboxRecord("sbx-1")
        record.folderComputerID = "F"
        record.agentComputerID = "A"
        record.workspaceCWD = "/work/app"
        return record
    }

    func testWorkspaceUsesFolderComputerAndKeepsTheConversation() throws {
        let (machines, _) = machines()
        let agent = machines.current
        live(agent, minor: Wire.workspaceMinor)
        agent.connection.injectForTesting(listing(inSandbox, lastSeq: 1))
        let box = try sandbox(of: machines)
        box.connection.injectForTesting(.sessions([]))
        XCTAssertTrue(machines.model(forSession: uid) === agent)
        XCTAssertTrue(machines.workspaceModel(forSession: uid) === box)
        XCTAssertTrue(box.conversation === agent)
        let block = SessionSandbox.of(try XCTUnwrap(agent.summary(for: uid)), home: "Agent", homeMinor: Wire.workspaceMinor,
            homeOffline: false, startedOpen: false, record: remote, paused: false, vcpuMS: 0, chosen: nil)
        XCTAssertEqual(block?.move.title, "Move to Studio")
    }

    /// The agent on a computer has an empty folder of its own there; what is shown is where its files are.
    func testAWorkspaceSessionShowsTheSandboxsFolder() throws {
        func shown(_ place: String?, _ cwd: String) throws -> SessionSummary {
            var rows: [SessionSummary] = []
            if case .sessions(let listed) = listing(place, lastSeq: 1, cwd: cwd) { rows = listed }
            return try XCTUnwrap(rows.first)
        }
        let own = "/Users/x/.codeconnect/remote/\(uid)/app"
        XCTAssertEqual(try shown(inSandbox, own).shownCwd, "/work/app")
        XCTAssertEqual(try shown(inSandbox, own).workingFolder, "/work/app")
        XCTAssertEqual(try shown(inSandbox, "/Users/x/app").shownCwd, "/Users/x/app", "its agent runs in the sandbox, at its home's path")
        XCTAssertEqual(try shown(out, "/Users/x/app").shownCwd, "/Users/x/app")
        XCTAssertEqual(try shown(nil, "/Users/x/app").shownCwd, "/Users/x/app")
    }

    /// Its project is the folder its code came from, on the computer that has it, whichever computer its agent is on.
    func testAWorkspaceSessionBelongsToItsProjectsFolder() throws {
        let (pair, a, f) = try twoComputers()
        let own = "/Users/x/.codeconnect/remote/\(uid)/app"
        a.connection.injectForTesting(listing(inSandbox, lastSeq: 1, cwd: own))
        f.connection.injectForTesting(listing(nil, lastSeq: 1, session: "01K8N0BBBBBBBBBBBBBBBBBBBB", cwd: "/Users/x/app"))
        var record = remote
        record.folderCWD = "/Users/x/app/.claude/worktrees/fix"
        pair.holdSandbox(session: uid, sandboxID: remote.id, record: record)
        let row = try XCTUnwrap(rows(pair).first { $0.id == uid })
        XCTAssertEqual(SessionList.home(row), "/Users/x/app")
        XCTAssertEqual(SessionList.homeMachine(row), f.machineID)
        XCTAssertEqual(pair.fleet.count, 2)
        XCTAssertEqual(Set(SessionList.keys(pair.fleet).values).count, 1, "one project in the list")
    }

    func testWorkspaceLinksWithoutACopy() throws {
        let (machines, _) = machines()
        let agent = machines.current
        live(agent, minor: Wire.workspaceMinor)
        agent.connection.injectForTesting(listing(inSandbox, lastSeq: 1))
        XCTAssertEqual(SandboxCleanup.Standing(agent.summary(for: uid)?.place), .away)
        XCTAssertEqual(machines.sandboxesToLink(record: { _ in self.remote }), [remote])
        _ = try sandbox(of: machines)
        XCTAssertTrue(machines.sandboxesToDrop(record: { _ in self.remote }).isEmpty)
    }

    func testWorkspaceReplyWakesBeforeRefreshingReach() async throws {
        let (machines, _) = machines()
        let agent = machines.current
        live(agent, minor: Wire.workspaceMinor)
        agent.connection.injectForTesting(listing(inSandbox, lastSeq: 1))
        let box = try sandbox(of: machines)
        let said = SandboxWakeOnReplyTests.Said()
        box.connection.startSandbox(remote, client: SandboxWakeOnReplyTests.Provider(said: said), wake: false,
            budget: { SandboxBudget(used: 0) }, keepQuietAt: { _ in })
        await until { box.connection.sandboxPaused }
        agent.connection.sendStub = { [weak agent] frame in
            let data = try JSONEncoder().encode(frame)
            let json = try JSONSerialization.jsonObject(with: data) as! [String: Any]
            guard let id = json["move_id"] as? String else { return }
            said.add(json["type"] as! String)
            agent?.connection.injectForTesting(.moveState(MoveState(moveID: id, stage: .moved)))
        }
        let task = Task { await agent.wakeSandbox(for: uid) }
        await until { !said.lines.isEmpty }
        box.connection.simulateSandboxForTesting()
        live(box, minor: Wire.workspaceMinor)
        let why = await task.value
        XCTAssertNil(why)
        XCTAssertEqual(said.lines, ["wake", "sandbox_reach"])
    }

    func testWorkspaceRemoveWaitsForTheFolderComputer() async throws {
        let (machines, _) = machines()
        live(machines.current, minor: Wire.workspaceMinor)
        machines.current.connection.injectForTesting(listing(inSandbox, lastSeq: 1))
        let ask = machines.removeAsk(for: try XCTUnwrap(rows(machines).first))
        let log = SandboxRemoveTests.Log()
        let why = await remove(ask, machines, log, record: remote)
        XCTAssertEqual(why, "Studio is offline.")
        XCTAssertTrue(log.steps.isEmpty)
    }

    private var returning: String {
        #"{"at":"E2B","here":false,"moving":"home","move_id":"home-\#(uid)","epoch":1}"#
    }

    private func twoComputers() throws -> (Machines, AppModel, AppModel) {
        let first = machines()
        let pairing = first.0.pairing
        let id = try XCTUnwrap(pairing.machines.first?.id)
        pairing.noteMachine(name: "Agent", os: "linux", daemonID: "A", id: id)
        pairing.save(DaemonEndpoint(host: "folder.tail1234.ts.net", port: 8787, credential: .token("folder"), useTLS: false), id: "folder")
        pairing.noteMachine(name: "Studio", os: "macos", daemonID: "F", id: "folder")
        let (pair, _) = machines(after: first)
        let a = try XCTUnwrap(pair.model(daemonID: "A"))
        let f = try XCTUnwrap(pair.model(daemonID: "F"))
        live(a, minor: Wire.workspaceMinor)
        live(f, minor: Wire.workspaceMinor)
        return (pair, a, f)
    }

    func testAbandonedWorkspaceNeedsAnHourAndAFreshList() async throws {
        let (machines, a, f) = try twoComputers()
        var forgotten: [String] = []
        for model in [a, f] {
            model.connection.sendStub = { [weak model] frame in
                switch frame {
                case .sessions: Task { @MainActor in model?.connection.injectForTesting(.sessions([])) }
                case .workspaceControl(let id, let uid, "forget"):
                    XCTAssertTrue(model === f)
                    forgotten.append(uid)
                    model?.connection.injectForTesting(.moveState(MoveState(moveID: id, stage: .home)))
                default: break
                }
            }
        }
        let fresh = SandboxFlow.sessionID(at: .now.addingTimeInterval(-3590))
        let young = await machines.standing(of: fresh, record: remote)
        XCTAssertEqual(young, .unknown)
        XCTAssertTrue(forgotten.isEmpty)
        let abandoned = await machines.standing(of: uid, record: remote)
        XCTAssertEqual(abandoned, .atHome)
        XCTAssertEqual(forgotten, [uid])
        a.connection.sendStub = { [weak a] frame in
            guard case .sessions = frame else { return }
            Task { @MainActor in
                a?.connection.injectForTesting(.sessions([]))
                a?.connection.simulateDisconnectForTesting()
            }
        }
        let fell = await machines.standing(of: uid, record: remote)
        XCTAssertEqual(fell, .unknown, "the link fell with the list")
        XCTAssertEqual(forgotten, [uid])
        a.connection.stop()
        let offline = await machines.standing(of: uid, record: remote)
        XCTAssertEqual(offline, .unknown)
        XCTAssertEqual(forgotten, [uid])
    }

    func testWorkspaceFrozenMoveCanBeRemoved() async throws {
        let (pair, a, f) = try twoComputers()
        a.connection.injectForTesting(listing(returning, lastSeq: 0))
        f.connection.injectForTesting(.sessions([]))
        XCTAssertTrue(pair.screenModel(forSession: uid) === a)
        let wait = try XCTUnwrap(pair.sandboxWait(for: uid))
        XCTAssertEqual(a.sendBlockedReason(for: uid, draft: "wait"), wait)
        let blocked = await a.wakeSandbox(for: uid)
        XCTAssertEqual(blocked, wait)
        let row = try XCTUnwrap(rows(pair).first)
        let log = SandboxRemoveTests.Log()
        let record = remote
        let provider = SandboxRemoveTests.Provider(log: log, rows: [.init(id: record.id, name: record.name, state: "running")])
        a.connection.sendStub = { [weak a] frame in
            if case .cancelMove(let id) = frame {
                log.add("cancel")
                a?.connection.injectForTesting(.moveState(MoveState(moveID: id, stage: .cancelled)))
            }
            if case .workspaceControl(let id, _, let step) = frame {
                log.add(step)
                a?.connection.injectForTesting(.moveState(MoveState(moveID: id, stage: step == "release" ? .released : .frozen)))
            }
        }
        a.connection.deleteStub = { _ in .notFound }
        f.connection.deleteStub = { _ in log.add("folder delete"); return .notFound }
        f.connection.sendStub = { [weak f] frame in
            if case .workspaceControl(let id, _, "forget") = frame {
                f?.connection.injectForTesting(.moveState(MoveState(moveID: id, stage: .home)))
            }
        }
        let why = await pair.remove(pair.removeAsk(for: row), record: { _ in record }) { _, home in
            SandboxMove(provider: .e2b, client: provider, records: .init(save: { _ in }, remove: { _ in }), home: home)
        }
        XCTAssertNil(why)
        XCTAssertTrue(log.steps.contains("folder delete"), "The landing may precede its listing")
        XCTAssertFalse(log.steps.contains("cancel"))
        XCTAssertTrue(log.steps.contains("release"))
        XCTAssertTrue(log.steps.contains("delete sbx-1"))
    }

    func testWorkspaceLandedMoveRecoversOnce() async throws {
        let (pair, a, f) = try twoComputers()
        let log = SandboxRemoveTests.Log()
        let frozen = listing(returning, lastSeq: 0)
        let landed = listing(#"{"at":"home","here":true,"epoch":2}"#, lastSeq: 0)
        let provider = SandboxRemoveTests.Provider(log: log, rows: [.init(id: remote.id, name: remote.name, state: "running")])
        var released = false
        a.connection.sendStub = { [weak a] frame in
            if case .workspaceControl(let id, _, "release") = frame {
                log.add("release")
                released = true
                a?.connection.injectForTesting(.moveState(MoveState(moveID: id, stage: .released)))
            }
            if case .sessions = frame { a?.connection.injectForTesting(released ? .sessions([]) : frozen) }
        }
        f.connection.sendStub = { [weak f] frame in
            if case .sessions = frame { f?.connection.injectForTesting(landed) }
        }
        pair.sweepClients = { [(.e2b, provider)] }
        a.connection.injectForTesting(frozen)
        _ = pair.holdSandbox(session: uid, sandboxID: remote.id, record: remote)
        f.connection.injectForTesting(landed)
        XCTAssertEqual(rows(pair).count, 1)
        XCTAssertEqual(rows(pair).first?.summary.sandboxProvider, "E2B")
        XCTAssertEqual(pair.sandboxWait(for: uid), SandboxMoveWords.replyWait(movingTo: "Studio"))
        XCTAssertFalse(pair.sandboxes.isEmpty)
        await until { log.steps.contains("delete sbx-1") }
        XCTAssertEqual(log.steps, ["release", "delete sbx-1"])
        XCTAssertTrue(pair.screenModel(forSession: uid) === f)
    }

    func testWorkspaceRefusedMoveRoutesChangesAndPausesOffline() async throws {
        let (pair, a, _) = try twoComputers()
        let sent = written(a)
        a.connection.injectForTesting(listing(returning, lastSeq: 0))
        let box = try XCTUnwrap(pair.holdSandbox(session: uid, sandboxID: remote.id, record: remote))
        a.connection.injectForTesting(listing(inSandbox, lastSeq: 1))
        await until { sent.subscribed }
        a.connection.injectForTesting(message(1, "work"))
        await until { a.fleet.first?.status == .running }
        XCTAssertTrue(pair.workspaceModel(forSession: uid)?.conversation === a)
        XCTAssertTrue(box.connection.workspaceBusy())
        a.connection.setPhaseForTesting(.waiting(until: Date().addingTimeInterval(30), reason: "offline"))
        XCTAssertFalse(box.connection.workspaceBusy())
    }

    /// The sandbox's daemon lists no session while its agent is on a computer: its list takes nothing from the changes
    /// read there.
    func testAWorkspacesListKeepsTheChangesOnScreen() async throws {
        let (pair, a, _) = try twoComputers()
        a.connection.injectForTesting(listing(inSandbox, lastSeq: 1))
        let box = try XCTUnwrap(pair.holdSandbox(session: uid, sandboxID: remote.id, record: remote))
        live(box, minor: Wire.workspaceMinor)
        let session = uid
        box.connection.sendStub = { [weak box] frame in
            guard case .getDiff = frame else { return }
            box?.connection.injectForTesting(
                .diff(SessionDiff(sessionID: session, unified: "", truncated: false, capturedAt: "", note: nil)))
        }
        box.connection.injectForTesting(.sessions([]))
        box.loadDiff(key: uid)
        func shown() -> Bool { if case .loaded = box.diffState(for: session) { true } else { false } }
        await until { shown() }
        XCTAssertTrue(shown(), "read once")
        box.connection.injectForTesting(.sessions([]))
        XCTAssertTrue(shown(), "and still there after the next list")
    }

    func testWorkspaceBusyNeedsCurrentWork() async throws {
        let (pair, a, _) = try twoComputers()
        let sent = written(a)
        a.connection.injectForTesting(listing(inSandbox, lastSeq: 1))
        let box = try XCTUnwrap(pair.holdSandbox(session: uid, sandboxID: remote.id, record: remote))
        await until { sent.subscribed }
        a.connection.injectForTesting(message(1, "work"))
        await until { box.connection.workspaceBusy() }
        XCTAssertTrue(box.connection.workspaceBusy())
        a.connection.injectForTesting(listing(inSandbox, lastSeq: 2))
        XCTAssertFalse(box.connection.workspaceBusy())
        a.connection.injectForTesting(message(2, "work"))
        a.connection.injectForTesting(listing(inSandbox, lastSeq: 2, blocked: true))
        await until { a.fleet.first?.status == .blocked }
        XCTAssertEqual(box.connection.workspaceStatus(), .blocked)
        XCTAssertFalse(box.connection.workspaceBusy())
        a.connection.setPhaseForTesting(.waiting(until: Date().addingTimeInterval(30), reason: "offline"))
        XCTAssertFalse(box.connection.workspaceBusy())
    }

    func testWorkspaceDisconnectLeavesAgentFrozen() async throws {
        let log = SandboxRemoveTests.Log()
        let record = remote
        let provider = SandboxRemoveTests.Provider(log: log, rows: [.init(id: record.id, name: record.name, state: "running")])
        let frozen = try JSONDecoder().decode(MoveState.self, from: Data(#"{"move_id":"home","stage":"frozen","parts":1,"digest":"abc"}"#.utf8))
        let move = SandboxMove(provider: .e2b, client: provider) { frame in
            if case .workspaceControl(_, _, let step) = frame { log.add(step); return frozen }
            throw URLError(.networkConnectionLost)
        }
        do { try await move.home(record); XCTFail("expected disconnect") } catch {}
        XCTAssertEqual(log.steps, ["wake sbx-1", "freeze"])

        let id = "home-" + uid
        let records = SandboxMove.Records(save: { _ in }, remove: { _ in })
        for answer in [MoveStage.failed, .home, .released] {
            let retry = SandboxMove(provider: .e2b, client: provider, records: records) { frame in
                switch frame {
                case .workspaceControl(let key, _, let step):
                    XCTAssertEqual(key, id)
                    log.add(step)
                    if step == "freeze", answer != .released { return frozen }
                    if step == "release", answer == .home { throw URLError(.networkConnectionLost) }
                    return MoveState(moveID: key, stage: step == "resume" ? .active : .released)
                case .fetchMove(let key, _): return MoveState(moveID: key, stage: .frozen, data: "abc")
                case .stageMove(let key, _, _, _, _, _): return MoveState(moveID: key, stage: .staged)
                case .workspaceMove(let key, _, _, _, _, _):
                    XCTAssertEqual(key, id)
                    log.add("land")
                    return MoveState(moveID: key, stage: answer == .failed ? .failed : .home)
                default: throw SandboxError.invalidResponse
                }
            }
            do {
                try await retry.home(record)
                XCTAssertEqual(answer, .released)
            } catch {
                XCTAssertNotEqual(answer, .released)
            }
        }
        XCTAssertEqual(Array(log.steps.dropFirst(2)), [
            "wake sbx-1", "freeze", "land", "resume",
            "wake sbx-1", "freeze", "land", "release",
            "wake sbx-1", "freeze", "land", "release", "delete sbx-1",
        ])
    }

    // MARK: - The rig

    /// The home computer paired, over a cache and settings of their own; or the pairing and cache of `earlier`, as the
    /// app finds them when it opens again.
    private func machines(after earlier: (Machines, URL)? = nil) -> (Machines, URL) {
        let pairing = earlier?.0.pairing ?? PairingStore(ephemeral: true)
        if earlier == nil { pairing.save(studio) }
        let root = earlier?.1 ?? FileManager.default.temporaryDirectory.appendingPathComponent("owners-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let machines = Machines(
            pairing: pairing, cache: EventCache(root: root),
            settings: AppSettings(defaults: UserDefaults(suiteName: UUID().uuidString)!))
        addTeardownBlock {
            for model in machines.models + machines.sandboxes { model.leave() }
        }
        return (machines, root)
    }

    /// The model of the sandbox that serves the session, held once its home lists it.
    private func sandbox(of machines: Machines) throws -> AppModel {
        try XCTUnwrap(machines.holdSandbox(session: uid))
    }

    /// The sandbox's model let go.
    private func dropSandbox(of machines: Machines) {
        machines.dropSandbox(session: uid)
    }

    // MARK: - Daemons

    /// Where the session is, as each daemon lists it: home's copy while it is out, the sandbox writing it, home
    /// writing it again, and the sandbox's copy once it is home.
    private let out = #"{"at":"E2B","here":false}"#
    private let inSandbox = #"{"at":"E2B","here":true}"#
    private let back = #"{"at":"home","here":true}"#
    private let left = #"{"at":"home","here":false}"#

    /// A daemon's link, live, at `minor`.
    private func live(_ model: AppModel, minor: UInt32) {
        model.connection.simulateConnectedForTesting()
        model.connection.simulateCapabilitiesForTesting(
            Capabilities(
                canApproveReliably: true, sendText: true,
                extra: [
                    "session_uid": .bool(true), "delete_session": .bool(true), "uploads": .bool(true),
                    "run_terminal": .bool(true), "provider_handoff": .bool(true),
                ]),
            minor: minor)
    }

    /// The session `session` as a daemon lists it, live, at `place` (none: it never moved), with `title`, in the
    /// permission mode `mode` when one is filed, run by `agent`.
    private func listing(
        _ place: String?, lastSeq: UInt64, session: String? = nil, title: String? = nil, mode: String? = nil,
        agent: String = "claude", codexLink: String = "none", blocked: Bool = false, cwd: String = "/work/app"
    ) -> ServerMessage {
        let session = session ?? uid
        let placed = (place.map { #","place":\#($0)"# } ?? "")
            + (mode.map { #","permission_mode":{"value":"\#($0)","seq":1}"# } ?? "")
        let titled = title.map { #","title":"\#($0)""# } ?? ""
        // swiftlint:disable:next force_try
        let summary = try! JSONDecoder().decode(
            SessionSummary.self,
            from: Data(
                """
                {"session_uid":"\(session)","session_id":"\(session)","cwd":"\(cwd)","project_label":"app",
                 "lifecycle":"live","link":"attached","last_seq":\(lastSeq),"created_at":"2026-12-14T10:00:00Z",
                 "updated_at":"2026-12-14T10:00:00Z","blocked_on":\(blocked ? #"["ask"]"# : "[]"),"codex_link":"\(codexLink)","agent":"\(agent)"\(placed)\(titled)}
                """.utf8))
        return .sessions([summary])
    }

    /// The session `session`'s event `seq`: a message the person sent it.
    private func message(_ seq: UInt64, _ text: String, session: String? = nil) -> ServerMessage {
        let session = session ?? uid
        // swiftlint:disable:next force_try
        return .event(try! JSONDecoder().decode(
            Event.self,
            from: Data(
                """
                {"seq":\(seq),"session_uid":"\(session)","session_id":"\(session)","ts":"2026-12-14T10:00:0\(seq).000Z",
                 "kind":"user_message","source":"daemon","payload":{"text":"\(text)"}}
                """.utf8)))
    }

    /// The session's one row, or rows.
    private func rows(_ machines: Machines) -> [FleetRow] { machines.fleet.filter { $0.id == uid } }

    /// The events the home computer's cache holds for the session.
    private func cached(_ root: URL, _ home: AppModel) async throws -> [UInt64]? {
        let file = await EventCache(root: root).machine(try XCTUnwrap(home.machineID)).loadEvents(key: uid)
        return file?.events.map(\.seq)
    }

    /// Waits until `done`, at most five seconds.
    private func until(_ done: () -> Bool) async {
        for _ in 0..<500 where !done() { try? await Task.sleep(for: .milliseconds(10)) }
    }

    /// Every frame a daemon's link would have written, by the model it left.
    private final class Written {
        var frames: [ClientMessage] = []
        var subscribed: Bool {
            frames.contains { if case .subscribe = $0 { true } else { false } }
        }
    }

    private func written(_ model: AppModel) -> Written {
        let written = Written()
        model.connection.sendStub = { written.frames.append($0) }
        return written
    }

    /// The uploads a daemon took, by id, each answered whole.
    private final class Uploads {
        var ids: [String] = []
    }

    private func uploads(_ model: AppModel) -> Uploads {
        let uploads = Uploads()
        model.connection.putFileStub = { message in
            guard case .putFile(_, let id, _, let size, _, _) = message else { return .refused("Not a file.") }
            if !uploads.ids.contains(id) { uploads.ids.append(id) }
            return .received(size)
        }
        return uploads
    }

    /// The session pinned in the Mac's list, as it lays it out: once, whatever daemon writes it.
    private func pinned(_ machines: Machines) -> [String] {
        let list = SessionList(machines.fleet, pinned: [uid])
        return list.pinned.map(\.id) + list.groups.flatMap(\.entries).map(\.id).filter { $0 == uid }
    }

    // MARK: - T1: one row

    /// Before, in the gap before the sandbox lists it, while it is out and after it is home, the session is one row,
    /// and that row names its home: the sandbox's own while the sandbox writes it.
    func testTheSessionIsOneRowThroughoutAndNamesItsHome() throws {
        let (machines, _) = machines()
        let home = machines.models[0]
        let homeID = home.machineID
        live(home, minor: 94)
        home.connection.injectForTesting(listing(nil, lastSeq: 1))
        home.connection.injectForTesting(message(1, "start"))
        XCTAssertEqual(rows(machines).map(\.machineID), [homeID], "before")

        home.connection.injectForTesting(listing(out, lastSeq: 1))
        let sandbox = try sandbox(of: machines)
        live(sandbox, minor: 94)
        XCTAssertEqual(rows(machines).map(\.machineID), [homeID], "in the gap before the sandbox lists it")

        sandbox.connection.injectForTesting(listing(inSandbox, lastSeq: 2))
        sandbox.connection.injectForTesting(message(2, "in the sandbox"))
        XCTAssertEqual(rows(machines).map(\.machineID), [homeID], "while out")
        XCTAssertEqual(rows(machines).first?.summary.lastSeq, 2, "the sandbox's own row")
        XCTAssertEqual(rows(machines).first?.machineName, home.machineName)

        home.connection.injectForTesting(listing(back, lastSeq: 3))
        XCTAssertEqual(rows(machines).map(\.machineID), [homeID], "home again, the sandbox not yet told")
        sandbox.connection.injectForTesting(listing(left, lastSeq: 2))
        XCTAssertEqual(rows(machines).map(\.machineID), [homeID], "after the return")
        XCTAssertEqual(rows(machines).first?.summary.lastSeq, 3, "home's own row")
    }

    /// The Move card of the session in the sandbox names the mode it carries on in at home (board C11), as home's
    /// modes name it, from home's own listing of it, never the sandbox's row: new sessions' mode for one begun in a
    /// sandbox, which home lists with none, or the mode home filed when it left, whichever of Claude Code's and Codex's.
    /// A mode that asks nothing, listed for a session that has been home from a sandbox before, may be the sandbox's
    /// own brought home with its log: that one stays unnamed.
    func testTheMoveCardNamesTheModeTheSessionCarriesOnInAtHome() async throws {
        let (machines, _) = machines()
        let home = machines.models[0]
        live(home, minor: 94)
        home.starter.receive(projects: [], agents: PickerFixture.agents)
        let firstTrip = #"{"at":"E2B","here":false,"epoch":1}"#
        let afterATripHome = #"{"at":"E2B","here":false,"epoch":3}"#
        home.connection.injectForTesting(listing(firstTrip, lastSeq: 1))
        let sandbox = try sandbox(of: machines)
        live(sandbox, minor: 94)
        let providers = SandboxProviders(store: SandboxProvidersTests.Memory().store)
        let cases: [(agent: String, place: String, mode: String?, words: String)] = [
            ("claude", firstTrip, nil, "Claude carries on there in Ask before edits"),
            ("claude", firstTrip, "default", "Claude carries on there in Ask before edits"),
            ("claude", firstTrip, "acceptEdits", "Claude carries on there in Accept edits"),
            ("claude", afterATripHome, "plan", "Claude carries on there in Plan"),
            ("claude", firstTrip, "bypassPermissions", "Claude carries on there in Full Access"),
            ("claude", afterATripHome, "bypassPermissions", "Claude carries on there in its mode from home"),
            ("codex", firstTrip, nil, "Codex carries on there in Default"),
            ("codex", firstTrip, "read-only", "Codex carries on there in Read Only"),
            ("codex", firstTrip, "full-access", "Codex carries on there in Full Access"),
        ]
        for (agent, place, mode, words) in cases {
            home.connection.injectForTesting(listing(place, lastSeq: 1, mode: mode, agent: agent))
            let there = agent == "codex" ? "full-access" : "bypassPermissions"
            sandbox.connection.injectForTesting(listing(inSandbox, lastSeq: 2, mode: there, agent: agent))
            let row = try XCTUnwrap(rows(machines).first)
            XCTAssertEqual(row.summary.permissionMode?.value, there, "the sandbox’s own row")
            let ask = await machines.moveAsk(for: row, providers: providers)
            XCTAssertEqual(
                try XCTUnwrap(ask).items.first { $0.mark == "terminal" }?.words, words,
                "\(agent) listed by home in \(mode ?? "no mode") at \(place)")
        }
    }

    // MARK: - T2: actions reach the owner

    /// Every action goes to the daemon that writes the session at that moment, and to none while no daemon this app
    /// holds writes it; a session no daemon lists keeps the app's link's answer.
    func testActionsReachTheDaemonThatWritesTheSessionNow() throws {
        let (machines, _) = machines()
        let home = machines.models[0]
        live(home, minor: 94)
        home.connection.injectForTesting(listing(nil, lastSeq: 0))
        XCTAssertTrue(machines.model(forSession: uid) === home, "before")
        XCTAssertEqual(machines.profile(forSession: uid).protocolMinor, 94)

        home.connection.injectForTesting(listing(out, lastSeq: 0))
        let sandbox = try sandbox(of: machines)
        live(sandbox, minor: 95)
        XCTAssertNil(machines.model(forSession: uid), "in the gap: no daemon this app holds writes it")
        XCTAssertNil(machines.profile(forSession: uid).capabilities, "in the gap: nothing can be done")

        sandbox.connection.injectForTesting(listing(inSandbox, lastSeq: 0))
        XCTAssertTrue(machines.model(forSession: uid) === sandbox, "while out")
        XCTAssertEqual(machines.profile(forSession: uid).protocolMinor, 95)

        home.connection.injectForTesting(listing(back, lastSeq: 0))
        sandbox.connection.injectForTesting(listing(left, lastSeq: 0))
        XCTAssertTrue(machines.model(forSession: uid) === home, "after the return")
        XCTAssertEqual(machines.profile(forSession: uid).protocolMinor, 94)

        dropSandbox(of: machines)
        XCTAssertTrue(machines.model(forSession: uid) === home, "the sandbox let go")
        XCTAssertEqual(machines.profile(forSession: "01K8N0ZZZZZZZZZZZZZZZZZZZZ").protocolMinor, 94, "listed nowhere")
    }

    // MARK: - T3: what this device keeps for the session

    /// The reply typed and not sent, the file going with it, the review mark, the pin and the cache are the session's,
    /// whichever daemon writes it: each is there on the sandbox after the move out and at home after the return, and
    /// the file goes again, under a new id, to the daemon that writes the session now. The sandbox's copy leaving its
    /// list, and its model let go, take none of it.
    func testWhatThisDeviceKeepsForTheSessionFollowsItOutAndBack() async throws {
        defer {
            KeptReplies().forget(sessionKey: uid)
            ReviewMarks.forget(sessionKey: uid)
        }
        let (machines, root) = machines()
        let home = machines.models[0]
        live(home, minor: 94)
        let homeUploads = uploads(home)
        home.connection.injectForTesting(listing(nil, lastSeq: 1))
        home.connection.injectForTesting(message(1, "start"))
        try XCTUnwrap(home.drafts(for: uid)).reply = "half a thought"
        home.attach(data: Data("trace".utf8), name: "trace.log", to: uid)
        await until { home.files(for: uid).first?.state == .arrived }
        ReviewMarks.markReviewed(sessionKey: uid, seq: 1)
        home.flushCache()
        await home.cacheSettledForTesting()
        XCTAssertEqual(homeUploads.ids.count, 1)
        XCTAssertEqual(pinned(machines), [uid])

        home.connection.injectForTesting(listing(out, lastSeq: 1))
        let sandbox = try sandbox(of: machines)
        live(sandbox, minor: 94)
        let sandboxUploads = uploads(sandbox)
        let sent = written(sandbox)
        sandbox.connection.injectForTesting(listing(inSandbox, lastSeq: 2))
        await until { sent.subscribed && sandbox.files(for: uid).first?.state == .arrived }
        XCTAssertEqual(sandbox.drafts(for: uid)?.reply, "half a thought", "out: the reply")
        XCTAssertEqual(sandbox.files(for: uid).map(\.name), ["trace.log"], "out: the file")
        XCTAssertEqual(sandboxUploads.ids.count, 1, "out: the file went again, to the sandbox")
        XCTAssertEqual(sandbox.files(for: uid).map(\.id), sandboxUploads.ids)
        XCTAssertFalse(homeUploads.ids.contains(sandboxUploads.ids.first ?? ""), "under a new id")
        XCTAssertEqual(ReviewMarks.reviewedSeq(for: uid), 1, "out: the review mark")
        XCTAssertEqual(pinned(machines), [uid], "out: the pin")
        sandbox.connection.injectForTesting(message(2, "in the sandbox"))
        try XCTUnwrap(sandbox.drafts(for: uid)).reply = "half a thought, and more"
        sandbox.flushCache()
        await sandbox.cacheSettledForTesting()
        let whileOut = try await cached(root, home)
        XCTAssertEqual(whileOut, [1, 2], "out: one cache, home's, written by the sandbox")

        home.connection.injectForTesting(listing(back, lastSeq: 2))
        sandbox.connection.injectForTesting(listing(left, lastSeq: 2))
        await until { homeUploads.ids.count == 2 && home.files(for: uid).first?.state == .arrived }
        XCTAssertEqual(home.drafts(for: uid)?.reply, "half a thought, and more", "back: the reply")
        XCTAssertEqual(home.files(for: uid).map(\.name), ["trace.log"], "back: the file")
        XCTAssertEqual(homeUploads.ids.count, 2, "back: the file went again, home")
        XCTAssertEqual(home.files(for: uid).map(\.id), Array(homeUploads.ids.suffix(1)))
        XCTAssertEqual(ReviewMarks.reviewedSeq(for: uid), 1, "back: the review mark")
        XCTAssertEqual(pinned(machines), [uid], "back: the pin")
        let afterReturn = try await cached(root, home)
        XCTAssertEqual(afterReturn, [1, 2], "back: the cache")

        sandbox.connection.injectForTesting(.sessions([]))
        dropSandbox(of: machines)
        await home.cacheSettledForTesting()
        XCTAssertEqual(KeptReplies().text(for: uid), "half a thought, and more")
        XCTAssertEqual(home.drafts(for: uid)?.reply, "half a thought, and more")
        XCTAssertEqual(home.files(for: uid).map(\.name), ["trace.log"])
        XCTAssertEqual(ReviewMarks.reviewedSeq(for: uid), 1)
        let atTheEnd = try await cached(root, home)
        XCTAssertEqual(atTheEnd, [1, 2])
    }

    /// A sandbox that stops listing the session it writes, and its model let go, forget nothing this device keeps for
    /// the session: only its home decides that it is gone.
    func testASandboxThatStopsListingItsSessionOrIsLetGoForgetsNothing() async throws {
        defer {
            KeptReplies().forget(sessionKey: uid)
            ReviewMarks.forget(sessionKey: uid)
        }
        let (machines, root) = machines()
        let home = machines.models[0]
        live(home, minor: 94)
        home.connection.injectForTesting(listing(out, lastSeq: 0))
        let sandbox = try sandbox(of: machines)
        live(sandbox, minor: 94)
        let sent = written(sandbox)
        sandbox.connection.injectForTesting(listing(inSandbox, lastSeq: 1))
        await until { sent.subscribed }
        sandbox.connection.injectForTesting(message(1, "in the sandbox"))
        try XCTUnwrap(sandbox.drafts(for: uid)).reply = "kept"
        ReviewMarks.markReviewed(sessionKey: uid, seq: 1)
        sandbox.flushCache()
        await sandbox.cacheSettledForTesting()

        sandbox.connection.injectForTesting(.sessions([]))
        await sandbox.cacheSettledForTesting()
        XCTAssertEqual(KeptReplies().text(for: uid), "kept", "its list without the session")
        XCTAssertEqual(ReviewMarks.reviewedSeq(for: uid), 1)
        let afterLeaving = try await cached(root, home)
        XCTAssertEqual(afterLeaving, [1])

        dropSandbox(of: machines)
        XCTAssertEqual(KeptReplies().text(for: uid), "kept", "its model let go")
        XCTAssertEqual(ReviewMarks.reviewedSeq(for: uid), 1)
        let afterDrop = try await cached(root, home)
        XCTAssertEqual(afterDrop, [1])
    }

    /// A file attached at home, gone out to the sandbox and home again, arrived at home each time; the sandbox has not
    /// yet said the session is a copy.
    private func returnedWithAFile(_ machines: Machines) async throws -> (
        home: AppModel, sandbox: AppModel, homeUploads: Uploads
    ) {
        let home = machines.models[0]
        live(home, minor: 94)
        let homeUploads = uploads(home)
        home.connection.injectForTesting(listing(nil, lastSeq: 1))
        home.connection.injectForTesting(message(1, "start"))
        home.attach(data: Data("trace".utf8), name: "trace.log", to: uid)
        await until { home.files(for: uid).first?.state == .arrived }
        XCTAssertEqual(homeUploads.ids.count, 1)

        home.connection.injectForTesting(listing(out, lastSeq: 1))
        let sandbox = try sandbox(of: machines)
        live(sandbox, minor: 94)
        let sandboxUploads = uploads(sandbox)
        sandbox.connection.injectForTesting(listing(inSandbox, lastSeq: 2))
        await until { sandbox.files(for: uid).first?.state == .arrived }
        XCTAssertEqual(sandboxUploads.ids.count, 1, "out: the file went to the sandbox")

        home.connection.injectForTesting(listing(back, lastSeq: 2))
        await until { homeUploads.ids.count == 2 && home.files(for: uid).first?.state == .arrived }
        XCTAssertTrue(machines.model(forSession: uid) === home, "home writes it again")
        XCTAssertEqual(home.files(for: uid).first?.state, .arrived, "back: the file arrived at home")
        XCTAssertNil(home.filesBlockedReason(for: uid), "back: nothing holds the message back")
        return (home, sandbox, homeUploads)
    }

    /// The sandbox's link dropping after the return loses only what went over it: the file home took is still there.
    func testTheSandboxsLinkDroppingAfterTheReturnLeavesHomesArrivedFileArrived() async throws {
        let (machines, _) = machines()
        let (home, sandbox, _) = try await returnedWithAFile(machines)
        sandbox.connection.simulateDisconnectForTesting()
        XCTAssertEqual(home.files(for: uid).first?.state, .arrived, "home's file, which arrived at home")
        XCTAssertNil(home.filesBlockedReason(for: uid), "home's message is not held back")
    }

    /// The sandbox's model let go after the return, its link closing with it, leaves home's file as it arrived.
    func testDroppingTheSandboxAfterTheReturnLeavesHomesArrivedFileArrived() async throws {
        let (machines, _) = machines()
        let (home, _, _) = try await returnedWithAFile(machines)
        dropSandbox(of: machines)
        XCTAssertEqual(home.files(for: uid).first?.state, .arrived, "home's file, which arrived at home")
        XCTAssertNil(home.filesBlockedReason(for: uid), "home's message is not held back")
    }

    // MARK: - T6: the shell's replay offset

    /// A daemon that writes the session anew opens its shell from no replay offset: the sandbox after the move out, and
    /// home again after the return, though home had shown the shell before the move.
    func testANewOwnerOpensTheShellFromNoReplayOffset() throws {
        let (machines, _) = machines()
        let home = machines.models[0]
        live(home, minor: 94)
        let homeSent = written(home)
        home.connection.injectForTesting(listing(nil, lastSeq: 0))
        home.terminal.show(session: uid, cols: 80, rows: 24)
        let opened = try XCTUnwrap(opens(homeSent).last)
        home.connection.injectForTesting(
            .terminalOpened(
                attachmentID: opened.attachment, inputCredit: 1024, maxChunkBytes: 16_384, folder: "/work/app",
                replayEnd: 0))
        home.connection.injectForTesting(
            .terminalOutput(attachmentID: opened.attachment, data: Data("$ ".utf8), reset: true, offset: 42))
        home.terminal.hide()
        home.terminal.show(session: uid, cols: 80, rows: 24)
        XCTAssertEqual(opens(homeSent).last?.resumeAfter, 42, "home resumes its own shell where it left off")
        home.terminal.hide()

        home.connection.injectForTesting(listing(out, lastSeq: 0))
        let sandbox = try sandbox(of: machines)
        live(sandbox, minor: 94)
        let sandboxSent = written(sandbox)
        sandbox.connection.injectForTesting(listing(inSandbox, lastSeq: 0))
        sandbox.terminal.show(session: uid, cols: 80, rows: 24)
        XCTAssertEqual(opens(sandboxSent).map(\.resumeAfter), [nil], "out: the sandbox's shell from the start")
        sandbox.terminal.hide()

        home.connection.injectForTesting(listing(back, lastSeq: 0))
        sandbox.connection.injectForTesting(listing(left, lastSeq: 0))
        home.terminal.show(session: uid, cols: 80, rows: 24)
        XCTAssertEqual(opens(homeSent).count, 3)
        XCTAssertNil(opens(homeSent).last?.resumeAfter, "back: home's new shell from the start")
    }

    /// Each shell a link asked to open: its attachment and the offset it resumes after.
    private func opens(_ written: Written) -> [(attachment: String, resumeAfter: UInt64?)] {
        written.frames.compactMap { frame in
            guard case .terminalOpen(let attachment, _, _, _, _, let resumeAfter, _) = frame else { return nil }
            return (attachment, resumeAfter)
        }
    }

    // MARK: - Another agent's model

    /// Another agent's model chosen in a session continues its conversation in place at home, and never in a sandbox,
    /// where the choice starts a new session instead.
    func testAnotherAgentsModelContinuesTheConversationOnlyAtHome() async throws {
        let codex = StartModelChoice(agent: .codex, model: "gpt-6-luna", label: "GPT-6-Luna", detail: nil)
        let (machines, _) = machines()
        let home = machines.models[0]
        live(home, minor: 94)
        home.connection.injectForTesting(listing(nil, lastSeq: 1))
        home.connection.injectForTesting(message(1, "start"))
        await until { home.hasConversation(uid) }
        XCTAssertTrue(home.continuesConversation(uid), "at home")

        home.connection.injectForTesting(listing(inSandbox, lastSeq: 1))
        XCTAssertFalse(home.continuesConversation(uid), "its agent here, its files in the sandbox")

        home.connection.injectForTesting(listing(out, lastSeq: 1))
        let sandbox = try sandbox(of: machines)
        live(sandbox, minor: 94)
        sandbox.connection.injectForTesting(listing(inSandbox, lastSeq: 1))
        sandbox.connection.injectForTesting(message(1, "start"))
        await until { sandbox.hasConversation(uid) }
        XCTAssertTrue(sandbox.hasConversation(uid), "the conversation is there to carry")
        XCTAssertFalse(sandbox.continuesConversation(uid), "in the sandbox")
        XCTAssertNil(sandbox.continueConversation(uid, with: codex))
    }

    // MARK: - T4: a late frame from the old owner

    /// Once the sandbox writes the session, an event and a list from home, which no longer writes it, change no row,
    /// no cache and no draft; once home writes it again, a late event from the sandbox changes nothing either.
    func testALateFrameFromTheOldOwnerChangesNothing() async throws {
        defer { KeptReplies().forget(sessionKey: uid) }
        let (machines, root) = machines()
        let home = machines.models[0]
        live(home, minor: 94)
        home.connection.injectForTesting(listing(nil, lastSeq: 1))
        home.connection.injectForTesting(message(1, "start"))
        try XCTUnwrap(home.drafts(for: uid)).reply = "mine"
        home.flushCache()
        await home.cacheSettledForTesting()

        home.connection.injectForTesting(listing(out, lastSeq: 1))
        let sandbox = try sandbox(of: machines)
        live(sandbox, minor: 94)
        let sent = written(sandbox)
        sandbox.connection.injectForTesting(listing(inSandbox, lastSeq: 2))
        await until { sent.subscribed }
        sandbox.connection.injectForTesting(message(2, "in the sandbox"))
        sandbox.flushCache()
        await sandbox.cacheSettledForTesting()
        await sandbox.statesForTesting[uid]?.settleForTesting()
        let row = rows(machines)
        let file = try await cached(root, home)
        XCTAssertEqual(file, [1, 2])

        home.connection.injectForTesting(message(2, "late from home"))
        home.connection.injectForTesting(listing(out, lastSeq: 1))
        home.flushCache()
        await home.cacheSettledForTesting()
        XCTAssertNil(home.statesForTesting[uid], "home takes nothing for a session it no longer writes")
        XCTAssertEqual(rows(machines), row)
        let afterHome = try await cached(root, home)
        XCTAssertEqual(afterHome, file)
        XCTAssertEqual(sandbox.drafts(for: uid)?.reply, "mine")
        XCTAssertEqual(KeptReplies().text(for: uid), "mine")

        home.connection.injectForTesting(listing(back, lastSeq: 2))
        sandbox.connection.injectForTesting(listing(left, lastSeq: 2))
        await home.statesForTesting[uid]?.settleForTesting()
        // Home has read its kept events of the session back.
        await until { home.shown(for: self.uid)?.drawnThrough == 2 }
        let homeRow = rows(machines)
        sandbox.connection.injectForTesting(message(3, "late from the sandbox"))
        sandbox.flushCache()
        await sandbox.cacheSettledForTesting()
        XCTAssertNil(sandbox.statesForTesting[uid], "the sandbox takes nothing once home writes the session")
        XCTAssertEqual(rows(machines), homeRow)
        let afterSandbox = try await cached(root, home)
        XCTAssertEqual(afterSandbox, file)
        XCTAssertEqual(home.drafts(for: uid)?.reply, "mine")
    }

    // MARK: - T5: a sandbox is never a computer

    /// A sandbox's daemon saying hello and listing the owner's computers adds no computer, writes nothing into any
    /// pairing (not home's name or daemon id, not a device token) and joins none of the computers it lists.
    func testASandboxIsNeverAComputer() throws {
        let (machines, _) = machines()
        let home = machines.models[0]
        let homeID = try XCTUnwrap(home.machineID)
        machines.pairing.noteMachine(name: "Studio", os: "macos", daemonID: "studio-daemon", id: homeID)
        live(home, minor: 94)
        home.connection.injectForTesting(listing(out, lastSeq: 0))
        let records = machines.pairing.machines

        let sandbox = try sandbox(of: machines)
        sandbox.connection.injectForTesting(
            .helloAck(
                HelloAck(
                    protocolVersion: Wire.protocolVersion, protocolMinor: 94, serverTime: "",
                    capabilities: Capabilities(extra: ["session_uid": .bool(true)]),
                    deviceToken: "sandbox-device-token", deviceID: "sandbox-device", machineName: "e2b-sandbox",
                    machineOS: "linux", machineID: "sandbox-daemon")))
        sandbox.connection.injectForTesting(
            .peers(
                PeerDirectory(
                    tailnet: "running", login: "owner@example.com", tagged: false,
                    computers: [PeerComputer(name: "laptop", host: "laptop.tail1234.ts.net", port: 8787)])))
        addTeardownBlock { for joined in machines.joining { joined.model.leave() } }

        XCTAssertEqual(machines.models.map(\.machineID), [homeID], "no computer added")
        XCTAssertEqual(machines.pairing.machines, records, "no pairing written")
        XCTAssertEqual(machines.pairing.machine(id: homeID)?.name, "Studio")
        XCTAssertEqual(machines.pairing.machine(id: homeID)?.daemonID, "studio-daemon")
        XCTAssertEqual(machines.pairing.machine(id: homeID)?.endpoint.token, "studio-token")
        XCTAssertNil(machines.model(daemonID: "sandbox-daemon"))
        XCTAssertTrue(machines.joining.isEmpty, "no computer it lists is joined")
        XCTAssertTrue(machines.current === home)
    }

    /// **A computer whose sessions are in sandboxes cannot be removed (Q7):** the count is the sessions it is home of that
    /// run in a sandbox, whether home lists them or the sandbox that writes them does, and falls to none on the return.
    func testAComputerCountsTheSessionsOfItsThatAreInSandboxes() throws {
        let (machines, _) = machines()
        let home = machines.models[0]
        live(home, minor: 94)
        XCTAssertEqual(machines.sessionsInSandboxes(of: home.machineID), 0)
        home.connection.injectForTesting(listing(nil, lastSeq: 0))
        XCTAssertEqual(machines.sessionsInSandboxes(of: home.machineID), 0, "at home")
        home.connection.injectForTesting(listing(out, lastSeq: 0))
        XCTAssertEqual(machines.sessionsInSandboxes(of: home.machineID), 1, "home lists it as out")
        let sandbox = try sandbox(of: machines)
        live(sandbox, minor: 94)
        sandbox.connection.injectForTesting(listing(inSandbox, lastSeq: 0))
        XCTAssertEqual(machines.sessionsInSandboxes(of: home.machineID), 1, "the sandbox that writes it lists it too")
        XCTAssertEqual(machines.sessionsInSandboxes(of: "another"), 0)
        home.connection.injectForTesting(listing(back, lastSeq: 0))
        sandbox.connection.injectForTesting(listing(left, lastSeq: 0))
        XCTAssertEqual(machines.sessionsInSandboxes(of: home.machineID), 0, "back at home")
        XCTAssertNil(ComputerRemoval.inSandboxes(0))
        XCTAssertEqual(ComputerRemoval.inSandboxes(1), "1 session is in a sandbox")
        XCTAssertEqual(ComputerRemoval.inSandboxes(2), "2 sessions are in sandboxes")
    }

    /// **A session an agent starts in a sandbox is made only for a computer that gives it its sign-in**: an older one's row
    /// is answered in words. Must-fail: made all the same, its agent starts signed out.
    func testAnOlderComputersChildIsAnsweredInWordsAndNotMade() async throws {
        let (machines, _) = machines()
        let home = machines.models[0]
        var answers: [String?] = []
        home.connection.sendStub = { if case .childSandbox("ask", 0, let reason) = $0 { answers.append(reason) } }
        home.startRows["ask"] = [
            StartAsk.Row(title: "t", agent: .codex, model: nil, effort: nil, mode: nil, brief: "b", branch: "main", place: "e2b")
        ]
        let child = StartedChild(index: 0, moveID: "ask-0", sessionUID: "child", cwd: "/w/app", agent: "codex", place: "E2B")
        live(home, minor: Wire.sandboxStartMinor - 1)
        machines.begin([child], of: "ask", from: home)
        await until { !answers.isEmpty }
        XCTAssertEqual(answers, [StartSandboxWords.olderHome(home.machineName ?? "your computer")])
        XCTAssertNil(machines.flows["child"])
    }

    // MARK: - A session already in a sandbox

    private var record: SandboxRecord {
        SandboxRecord(provider: .e2b, id: "sbx-1", size: SandboxSize(), sessionID: uid, home: "studio", secret: "s")
    }

    /// **A session its computer lists as in a sandbox is linked to when this device has a record for it** (C7): not one at
    /// home, not one this device has no record of, not one already held, and not one whose move is still under way (its flow
    /// links it). Must-fail: a rule that links every listed sandbox session links the one with no record.
    func testASessionInASandboxIsLinkedOnlyWithARecordAndNoLink() throws {
        let (machines, _) = machines()
        let home = machines.models[0]
        live(home, minor: Wire.sandboxStartMinor)
        home.connection.injectForTesting(listing(nil, lastSeq: 0))
        XCTAssertEqual(machines.sandboxesToLink(record: { _ in self.record }), [], "it is at home")
        home.connection.injectForTesting(listing(out, lastSeq: 0))
        XCTAssertEqual(machines.sandboxesToLink(record: { _ in self.record }), [record])
        XCTAssertEqual(machines.sandboxesToLink(record: { _ in nil }), [], "no record of its sandbox on this device")
        machines.flows[uid] = .fixture(step: .configuring, job: .moveOut(session: uid))
        XCTAssertEqual(machines.sandboxesToLink(record: { _ in self.record }), [], "its move links it")
        machines.flows[uid] = nil
        _ = try sandbox(of: machines)
        XCTAssertEqual(machines.sandboxesToLink(record: { _ in self.record }), [], "already held")
    }

    /// **The link goes when the session comes home** (C11): once home writes it again; a sandbox that still writes it, or
    /// lists it handed home before home's list says home writes it, is kept.
    func testTheLinkGoesOnceTheSessionIsHome() throws {
        let (machines, _) = machines()
        let home = machines.models[0]
        live(home, minor: Wire.sandboxStartMinor)
        home.connection.injectForTesting(listing(out, lastSeq: 0))
        let sandbox = try sandbox(of: machines)
        live(sandbox, minor: Wire.sandboxStartMinor)
        XCTAssertEqual(machines.sandboxesToDrop(), [], "it does not list the session yet")
        sandbox.connection.injectForTesting(listing(inSandbox, lastSeq: 0))
        XCTAssertEqual(machines.sandboxesToDrop(), [], "it writes the session")
        sandbox.connection.injectForTesting(listing(left, lastSeq: 0))
        XCTAssertEqual(machines.sandboxesToDrop(), [], "handed home, not yet written there")
        home.connection.injectForTesting(listing(back, lastSeq: 0))
        XCTAssertTrue(machines.sandboxes.isEmpty)
    }

    // MARK: - What a session in a sandbox waits on

    private let refused = SandboxSignInState(agent: "claude", step: .expired)

    /// **A paused or waking sandbox's session opens from its sandbox's model.** Its link lists nothing while it is not
    /// connected, and the session's home lists it as a copy, so no model writes it; the screen with the reply that wakes it
    /// still draws from the sandbox. Must-fail: with no model the row of a paused session after a cold launch opens nothing.
    func testAPausedSandboxSessionOpensFromItsSandboxModel() throws {
        let (machines, _) = machines()
        let home = machines.models[0]
        live(home, minor: Wire.sandboxStartMinor)
        home.connection.injectForTesting(listing(out, lastSeq: 0))
        let sandbox = try sandbox(of: machines)
        XCTAssertNil(machines.screenModel(forSession: uid), "a link that has not answered owns nothing yet")
        sandbox.connection.simulateSandboxForTesting(paused: true)
        XCTAssertTrue(machines.screenModel(forSession: uid) === sandbox)
        sandbox.connection.simulateSandboxForTesting(paused: true, waking: true)
        XCTAssertTrue(machines.model(forSession: uid) === sandbox)
    }

    /// **A paused sandbox's session reads as this device last saw it when the app opens again** (C10): its title, its own
    /// status, its conversation, the reply that wakes it, End and Move, and a menu that says how long it ran, while its
    /// sandbox lists nothing and its home lists only its copy (`flipped` in `sandbox-start-wire.json`, as ccd emits it).
    /// Must-fail: 0.19.71 draws home's copy after the relaunch: untitled, ended, nothing recorded, no reply box, and
    /// Remove in End's and Move's place.
    func testAPausedSandboxSessionReadsAsLastSeenWhenTheAppOpensAgain() async throws {
        defer { KeptReplies().forget(sessionKey: "01K1B3XQ8ZC0DE5FGH7JKMS1A0") }
        let copy = try sandboxStart("flipped")
        let key = copy.sessionUID
        let launch = machines()
        let first = launch.0
        let home = first.models[0]
        live(home, minor: Wire.sandboxStartMinor)
        home.connection.injectForTesting(.sessions([copy]))
        home.flushCache()
        await home.cacheSettledForTesting()
        let sandbox = try XCTUnwrap(first.holdSandbox(session: key))
        live(sandbox, minor: Wire.sandboxStartMinor)
        let sent = written(sandbox)
        sandbox.connection.injectForTesting(
            listing(#"{"at":"E2B","here":true,"epoch":1}"#, lastSeq: 2, session: key, title: "Load-test the router"))
        await until { sent.subscribed }
        sandbox.connection.injectForTesting(message(1, "Load-test the router", session: key))
        sandbox.connection.injectForTesting(message(2, "and find where it falls over", session: key))
        let seen = try XCTUnwrap(first.fleet.first { $0.id == key })
        sandbox.flushCache()
        await sandbox.cacheSettledForTesting()

        let (again, _) = machines(after: launch)
        let homeAgain = again.models[0]
        let wired = homeAgain.onSessions
        var reconciled = false
        homeAgain.onSessions = {
            reconciled = true
            wired?()
        }
        await homeAgain.loadCachedFleetForTesting()
        XCTAssertTrue(reconciled, "its home's kept list holds the sandboxes its sessions are in, the computer asleep")
        let record = SandboxRecord(provider: .e2b, id: "sbx-1", size: SandboxSize(), sessionID: key, home: nil, secret: "s")
        XCTAssertEqual(again.sandboxesToLink(record: { _ in record }), [record], "this one among them")
        // Holding it takes the provider's key, which a test has no keychain for: held here as the link holds it.
        let paused = try XCTUnwrap(again.holdSandbox(session: key))
        paused.connection.simulateSandboxForTesting(paused: true)
        await until { paused.shown(for: key) != nil }
        let row = try XCTUnwrap(again.fleet.first { $0.id == key })
        XCTAssertEqual(row.title, "Load-test the router", "its title")
        XCTAssertEqual(row.status, seen.status, "its own status")
        XCTAssertTrue(again.screenModel(forSession: key) === paused)
        XCTAssertEqual(paused.shown(for: key)?.drawnThrough, 2, "its conversation")
        XCTAssertFalse(paused.shown(for: key)?.timeline.isEmpty ?? true)
        XCTAssertNotNil(paused.drafts(for: key), "its reply box")
        XCTAssertEqual(paused.sandboxReplyPrompt(for: key), "Reply to wake Claude on E2B")
        XCTAssertNil(paused.sendBlockedReason(for: key, draft: "go"), "a reply wakes it")
        XCTAssertNil(paused.standingNote(for: key, draft: ""), "and the box says nothing else")
        XCTAssertEqual(row.summary.lifecycle, .live)
        XCTAssertNotNil(
            SessionSandbox.of(
                row.summary, home: "Studio", homeMinor: Wire.sandboxStartMinor, homeOffline: false, startedOpen: false,
                record: nil, paused: true, vcpuMS: 0, chosen: nil),
            "Move")
        XCTAssertEqual(
            again.sandboxBlock(for: row, providers: SandboxProviders(store: SandboxProvidersTests.Memory().store))?.ran,
            "Ran 0m · 0 vCPU-hours", "its menu says what it ran, not that it runs")
        XCTAssertTrue(again.canRemove(row), "Remove")

        live(homeAgain, minor: Wire.sandboxStartMinor)
        homeAgain.connection.injectForTesting(listing(back, lastSeq: 2, session: key, title: "Load-test the router"))
        homeAgain.connection.injectForTesting(.sessions([]))
        await homeAgain.cacheSettledForTesting()
        let kept = await EventCache(root: launch.1).machine(try XCTUnwrap(homeAgain.machineID)).loadFleet(sandbox: key)
        XCTAssertNil(kept, "home, then gone from its home's list: its sandbox's list goes with it")
    }

    /// **A session's next trip to a sandbox starts from nothing its last one kept.** Once the first sandbox lists the
    /// session as home's again, the list it keeps for a cold launch goes; the second sandbox's link, held as home lists the
    /// session out again, is kept until it answers. Must-fail: the second link loads the first sandbox's last list, which
    /// says the session is home, and is let go before it connects.
    func testASessionsNextTripToASandboxStartsFromNothingItsLastOneKept() async throws {
        let (machines, _) = machines()
        let home = machines.models[0]
        live(home, minor: Wire.sandboxStartMinor)
        home.connection.injectForTesting(listing(out, lastSeq: 1))
        let first = try sandbox(of: machines)
        live(first, minor: Wire.sandboxStartMinor)
        first.connection.injectForTesting(listing(inSandbox, lastSeq: 1))
        home.connection.injectForTesting(listing(back, lastSeq: 1))
        first.connection.injectForTesting(listing(left, lastSeq: 1))
        await first.cacheSettledForTesting()
        machines.reconcileSandboxes()
        XCTAssertTrue(machines.sandboxes.isEmpty, "home again")

        home.connection.injectForTesting(listing(out, lastSeq: 1))
        let second = try sandbox(of: machines)
        await second.loadCachedFleetForTesting()
        machines.reconcileSandboxes()
        XCTAssertTrue(machines.sandboxes.first === second, "the second sandbox's link is kept")
        XCTAssertFalse(second.lists(uid), "nothing of the first trip")
    }

    /// **A key replaced in Settings lets go of the links held with the old one.** Each link to a sandbox of that provider is
    /// held again with the new key; another provider's are kept. Must-fail: a link keeps dialling with the revoked key
    /// until the app is opened again.
    func testReplacingAKeyLetsGoOfTheLinksHeldWithTheOldOne() throws {
        let (machines, _) = machines()
        live(machines.models[0], minor: Wire.sandboxStartMinor)
        machines.models[0].connection.injectForTesting(listing(out, lastSeq: 0))
        _ = try sandbox(of: machines)
        SandboxProviders.app().keyReplaced(.daytona)
        XCTAssertEqual(machines.sandboxes.count, 1, "another provider's key")
        SandboxProviders.app().keyReplaced(.e2b)
        XCTAssertTrue(machines.sandboxes.isEmpty)
    }

    private func pausedCodexReply() async throws -> (AppModel, SandboxWakeOnReplyTests.Said, Task<ComposeResult?, Never>) {
        let (machines, _) = machines()
        let home = machines.models[0]
        live(home, minor: Wire.sandboxStartMinor)
        home.connection.injectForTesting(listing(out, lastSeq: 0, agent: "codex"))
        let sandbox = try sandbox(of: machines)
        sandbox.connection.injectForTesting(listing(inSandbox, lastSeq: 0, agent: "codex", codexLink: "subscribed"))
        let said = SandboxWakeOnReplyTests.Said()
        sandbox.connection.startSandbox(
            record, client: SandboxWakeOnReplyTests.Provider(said: said), wake: false, budget: { SandboxBudget(used: 0) })
        await until { sandbox.connection.sandboxPaused }
        XCTAssertTrue(sandbox.connection.sandboxPaused)
        let model = try XCTUnwrap(machines.model(forSession: uid))
        XCTAssertTrue(model === sandbox)
        let drafts = try XCTUnwrap(model.drafts(for: uid))
        drafts.reply = "go"
        XCTAssertEqual(model.summary(for: uid)?.codexLink, .subscribed)
        XCTAssertFalse(model.daemonProfile.isConnected)
        XCTAssertEqual(model.sandboxReplyPrompt(for: uid), "Reply to wake Codex on E2B")
        XCTAssertNil(model.sendBlockedReason(for: uid, draft: drafts.reply))
        XCTAssertEqual(model.submission(of: drafts.reply, to: uid), .codex)
        let key = uid
        let reply = Task { await model.composeToCodex(sessionKey: key, text: drafts.reply, files: true) }
        await until { !said.lines.isEmpty || model.outcomeNote(for: key, lastSend: nil) != nil }
        XCTAssertEqual(said.lines, ["wake"], model.outcomeNote(for: uid, lastSend: nil)?.text ?? "No note")
        XCTAssertEqual(machines.standing(session: uid)?.place, "E2B · Waking")
        XCTAssertTrue(model.connection.sentAttachments.isEmpty)
        return (model, said, reply)
    }

    private func reconnectCodex(_ model: AppModel, said: SandboxWakeOnReplyTests.Said) {
        model.connection.sendStub = { [weak model] message in
            guard case .compose(let session, let request, let text, _, _) = message else { return }
            said.add("send " + text)
            model?.connection.injectForTesting(
                .composeResult(sessionID: session, requestID: request, result: .started(turnID: "t")))
        }
        model.connection.simulateSandboxForTesting()
        model.connection.simulateCapabilitiesForTesting(
            Capabilities(canApproveReliably: true, sendText: true, extra: ["codex_compose": .bool(true)]),
            minor: Wire.sandboxStartMinor)
        model.connection.simulateConnectedForTesting()
    }

    /// An upload lost when the sandbox pauses holds back the whole reply, before it can wake the sandbox.
    func testPausedCodexReplyKeepsTextAndFileWhenTheLinkLostTheUpload() async throws {
        let (machines, _) = machines()
        let home = machines.models[0]
        live(home, minor: Wire.sandboxStartMinor)
        home.connection.injectForTesting(listing(out, lastSeq: 0, agent: "codex"))
        let model = try sandbox(of: machines)
        defer { model.connection.stop() }
        live(model, minor: Wire.sandboxStartMinor)
        model.connection.injectForTesting(listing(inSandbox, lastSeq: 0, agent: "codex", codexLink: "subscribed"))
        let drafts = try XCTUnwrap(model.drafts(for: uid))
        drafts.reply = "Read the log"
        let uploaded = uploads(model)
        model.attach(data: Data("trace".utf8), name: "trace.log", to: uid)
        await until { drafts.files.first?.state == .arrived }
        XCTAssertEqual(drafts.files.first?.state, .arrived)
        model.connection.simulateDisconnectForTesting()
        let said = SandboxWakeOnReplyTests.Said()
        model.connection.startSandbox(
            record, client: SandboxWakeOnReplyTests.Provider(said: said), wake: false, budget: { SandboxBudget(used: 0) })
        await until { model.connection.sandboxPaused }
        XCTAssertTrue(model.connection.sandboxPaused)
        let reason = try XCTUnwrap(model.filesBlockedReason(for: uid))
        XCTAssertEqual(reason, "Retry or remove the file that didn’t arrive.")
        let key = uid
        let reply = Task { await model.composeToCodex(sessionKey: key, text: drafts.reply, files: true) }
        await until { !said.lines.isEmpty || model.outcomeNote(for: key, lastSend: nil) != nil }
        if !said.lines.isEmpty { reconnectCodex(model, said: said) }
        let result = await reply.value
        XCTAssertNil(result)
        XCTAssertEqual(said.lines, [])
        XCTAssertEqual(model.connection.sentAttachments, [])
        XCTAssertEqual(model.outcomeNote(for: uid, lastSend: nil)?.text, reason)
        XCTAssertEqual(drafts.reply, "Read the log")
        XCTAssertEqual(drafts.files.map(\.id), uploaded.ids)
    }

    /// **Retry on a file the pause lost wakes the sandbox and sends the file again**, the reply kept in the box until
    /// it is sent; while the file is missing, Send says so. Must-fail: Retry uploads over the paused link, fails again
    /// and wakes nothing, and Send looks ready.
    func testRetryingAFileThePauseLostWakesTheSandbox() async throws {
        let (machines, _) = machines()
        let home = machines.models[0]
        live(home, minor: Wire.sandboxStartMinor)
        home.connection.injectForTesting(listing(out, lastSeq: 0, agent: "codex"))
        let model = try sandbox(of: machines)
        defer { model.connection.stop() }
        live(model, minor: Wire.sandboxStartMinor)
        model.connection.injectForTesting(listing(inSandbox, lastSeq: 0, agent: "codex", codexLink: "subscribed"))
        let drafts = try XCTUnwrap(model.drafts(for: uid))
        drafts.reply = "Read the log"
        let uploaded = uploads(model)
        model.attach(data: Data("trace".utf8), name: "trace.log", to: uid)
        await until { drafts.files.first?.state == .arrived }
        model.connection.simulateDisconnectForTesting()
        let said = SandboxWakeOnReplyTests.Said()
        model.connection.startSandbox(
            record, client: SandboxWakeOnReplyTests.Provider(said: said), wake: false, budget: { SandboxBudget(used: 0) })
        await until { model.connection.sandboxPaused }
        let reason = try XCTUnwrap(model.filesBlockedReason(for: uid))
        XCTAssertEqual(model.sendBlockedReason(for: uid, draft: drafts.reply), reason)
        let lost = try XCTUnwrap(drafts.files.first)
        model.retryFile(lost.id, in: uid)
        await until { !said.lines.isEmpty || drafts.files.first?.state != .uploading(sent: 0) }
        XCTAssertEqual(said.lines, ["wake"])
        live(model, minor: Wire.sandboxStartMinor)
        await until { drafts.files.first?.state == .arrived }
        XCTAssertEqual(drafts.files.first?.state, .arrived)
        XCTAssertEqual(uploaded.ids.count, 2, "the lost upload, then the retry")
        XCTAssertNil(model.filesBlockedReason(for: uid))
        XCTAssertEqual(drafts.reply, "Read the log")
    }

    /// The box offers a reply while paused. It leaves once, after the sandbox advertises Codex compose.
    func testPausedCodexReplyFromComposerWakesSandbox() async throws {
        let (model, said, reply) = try await pausedCodexReply()
        defer { model.connection.stop() }
        reconnectCodex(model, said: said)
        let result = await reply.value
        XCTAssertEqual(result, .started(turnID: "t"))
        XCTAssertEqual(said.lines, ["wake", "send go"])
    }

    /// When the link returns to paused instead of answering its hello, the reply stays in the box.
    func testPausedCodexReplyStaysInTheBoxWhenTheSandboxRemainsPaused() async throws {
        let (model, said, reply) = try await pausedCodexReply()
        defer { model.connection.stop() }
        let sent = written(model)
        model.connection.simulateSandboxForTesting(paused: true)
        let result = await reply.value
        XCTAssertNil(result)
        XCTAssertEqual(model.outcomeNote(for: uid, lastSend: nil)?.text, ConnectionError.notConnected.localizedDescription)
        XCTAssertEqual(model.drafts(for: uid)?.reply, "go")
        XCTAssertEqual(said.lines, ["wake"])
        XCTAssertTrue(sent.frames.isEmpty)
        XCTAssertTrue(model.connection.sentAttachments.isEmpty)
    }

    /// **Pulling to refresh and coming to the foreground leave a paused sandbox paused.** Only a reply, or Try Again on the
    /// session itself, wakes it, and a wake costs the person's provider. Must-fail: a retry of every link wakes it.
    func testRefreshingAndComingToTheForegroundDoNotWakeAPausedSandbox() async throws {
        let (machines, _) = machines()
        live(machines.models[0], minor: Wire.sandboxStartMinor)
        machines.models[0].connection.injectForTesting(listing(out, lastSeq: 0))
        let sandbox = try sandbox(of: machines)
        let said = SandboxWakeOnReplyTests.Said()
        sandbox.connection.startSandbox(
            record, client: SandboxWakeOnReplyTests.Provider(said: said), wake: false, budget: { SandboxBudget(used: 0) })
        while !sandbox.connection.sandboxPaused { try await Task.sleep(for: .milliseconds(20)) }
        machines.retryNow()
        machines.scenePhaseChanged(to: .active)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(said.lines, [])
        XCTAssertTrue(sandbox.connection.sandboxPaused)
        XCTAssertFalse(sandbox.connection.sandboxWaking)
    }

    /// **A session reads its standing from the link this device holds to its sandbox** (C10, C13, C14): paused and woken, at
    /// the cap, or with its agent's sign-in run out and its home off; its row waits on the person for the sign-in and stops
    /// at the cap, a reply is held only by the cap and the sign-in, and the box says what to do. A session with no link
    /// says nothing.
    /// Must-fail: a standing read from the home's model instead of the sandbox's link says nothing of any of it.
    func testASessionReadsWhatItWaitsOnFromItsSandboxLink() throws {
        let (machines, _) = machines()
        let home = machines.models[0]
        live(home, minor: Wire.sandboxStartMinor)
        home.connection.injectForTesting(listing(out, lastSeq: 0))
        XCTAssertNil(machines.standing(session: uid), "no link is held")
        let sandbox = try sandbox(of: machines)
        XCTAssertNil(machines.standing(session: uid), "it runs")
        func row() throws -> FleetRow { try XCTUnwrap(machines.fleet.first { $0.id == uid }) }

        sandbox.connection.simulateSandboxForTesting(paused: true)
        XCTAssertEqual(machines.standing(session: uid)?.place, "E2B · Paused")
        XCTAssertEqual(sandbox.sandboxReplyPrompt(for: uid), "Reply to wake Claude on E2B")
        XCTAssertNil(machines.sandboxWait(for: uid), "a reply to a paused sandbox wakes it")
        XCTAssertNil(sandbox.sendBlockedReason(for: uid, draft: "go"))

        sandbox.connection.simulateSandboxForTesting(paused: true, waking: true)
        XCTAssertEqual(machines.standing(session: uid)?.place, "E2B · Waking")

        sandbox.connection.simulateSandboxForTesting(paused: true, atCap: true)
        XCTAssertEqual(machines.sandboxWait(for: uid), "Raise the cap or move the session to carry on")
        XCTAssertEqual(sandbox.sendBlockedReason(for: uid, draft: "go"), "Raise the cap or move the session to carry on")
        XCTAssertEqual(try row().status, .failed)

        sandbox.connection.simulateSandboxForTesting(signIn: refused)
        XCTAssertNil(machines.standing(session: uid), "its home, on, gives it a new one")
        home.connection.setPhaseForTesting(.waiting(until: Date().addingTimeInterval(30), reason: "offline"))
        XCTAssertEqual(machines.standing(session: uid)?.signIn, .homeOff)
        XCTAssertEqual(machines.sandboxWait(for: uid), "Turn on studio.tail1234.ts.net to carry on")
        XCTAssertEqual(try row().status, .blocked)

        sandbox.connection.simulateSandboxForTesting(signIn: SandboxSignInState(agent: "claude", step: .signedIn))
        XCTAssertNil(machines.standing(session: uid), "with a new sign-in, it carries on")
    }

    /// **A sandbox whose agent's sign-in is due or refused gets a new one from its session's home, asked once** (minor 102):
    /// any device that reaches both hands home the way to the sandbox. It is asked again only when a link, the sign-in's
    /// standing or home's accounts change. Nothing is shown while home is asked, nor for one only due; home's reason is,
    /// and goes with the answer that ends it. Must-fail: a device that never asks leaves the agent refused for ever.
    func testASandboxsSignInIsRenewedByItsHomeOnce() async throws {
        let (machines, _) = machines()
        let home = machines.models[0]
        live(home, minor: Wire.sandboxStartMinor)
        home.connection.injectForTesting(listing(out, lastSeq: 0))
        let sandbox = try sandbox(of: machines)
        sandbox.connection.startSandbox(
            sandboxRecord("sbx-1"), client: SandboxWakeOnReplyTests.Provider(said: SandboxWakeOnReplyTests.Said()), wake: true,
            budget: { SandboxBudget(used: 0) }, keepQuietAt: { _ in })
        sandbox.connection.simulateSandboxForTesting()
        var asked: [SandboxReach] = []
        var answer = MoveState(moveID: "", stage: .active)
        home.connection.sendStub = { [weak home] frame in
            guard case .signInSandbox(let id, let session, let reach) = frame else { return }
            XCTAssertEqual(session, self.uid)
            asked.append(reach)
            let said = MoveState(moveID: id, stage: answer.stage, reason: answer.reason, allowAccount: answer.allowAccount)
            Task { @MainActor in home?.connection.injectForTesting(.moveState(said)) }
        }
        func accounts(allowed: Bool) throws {
            home.connection.injectForTesting(try JSONDecoder().decode(ServerMessage.self, from: Data(#"""
                {"type":"accounts","active":[{"agent":"claude","account_id":"acct"}],
                 "accounts":[{"id":"acct","agent":"claude","label":"a","signed_out":false,"signing_in":false,"sandboxes":\#(allowed)}]}
                """#.utf8)))
        }
        func says(_ step: SandboxSignInStep, due: Bool = false) {
            sandbox.connection.injectForTesting(.sandboxSignIn(SandboxSignInState(agent: "claude", step: step, due: due)))
        }
        await until {
            sandbox.connection.simulateConnectedForTesting()
            return sandbox.connection.sandboxReach != nil
        }

        try accounts(allowed: true)
        says(.signedIn, due: true)
        await until { asked.count == 1 }
        XCTAssertEqual(asked.first?.secret, sandboxRecord("sbx-1").secret)
        XCTAssertNil(machines.standing(session: uid), "one only due shows nothing")
        machines.reconcileSandboxes()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(asked.count, 1, "nothing changed")
        says(.signedIn)

        answer = MoveState(moveID: "", stage: .failed, reason: "Allow it.", allowAccount: "acct")
        try accounts(allowed: false)
        says(.expired)
        await until { machines.standing(session: uid)?.signIn != nil }
        XCTAssertEqual(machines.standing(session: uid)?.signIn, .allow(account: "acct"))
        XCTAssertEqual(asked.count, 2)

        // A start or a move on this device that waits for the account goes on as well.
        machines.flows["other"] = .fixture(step: .making, allowing: "acct", job: .moveOut(session: "other"))
        try accounts(allowed: false)
        XCTAssertEqual(machines.flows["other"]?.allowing, "acct")
        answer = MoveState(moveID: "", stage: .active)
        try accounts(allowed: true)
        XCTAssertNil(machines.flows["other"]?.allowing)
        await until { asked.count == 3 }
        XCTAssertNil(machines.standing(session: uid), "allowed, home gives the new sign-in")
        says(.signedIn)
        XCTAssertNil(machines.standing(session: uid))

        live(home, minor: Wire.sandboxStartMinor - 1)
        says(.expired)
        await until { machines.standing(session: uid)?.signIn != nil }
        XCTAssertEqual(machines.standing(session: uid)?.signIn, .refused("Update CodeConnect on studio.tail1234.ts.net, then send your message again."))
        XCTAssertEqual(asked.count, 3)
    }

    /// **A card on a paused sandbox says the sandbox is paused** (C10): a card that waits past the quiet time lets the
    /// sandbox pause, and its link is then closed with nothing known of the daemon, not unpaired; what stops an answer,
    /// under the dock's buttons or on the card, reads as the session's row does, and while the sandbox wakes, so.
    /// Must-fail: the closed link's own sentence, "Not paired with a computer.", for a session whose computer is paired.
    func testACardOnAPausedSandboxSaysTheSandboxIsPaused() async throws {
        let (machines, _) = machines()
        let home = machines.models[0]
        live(home, minor: Wire.sandboxStartMinor)
        home.connection.injectForTesting(listing(out, lastSeq: 0))
        let sandbox = try sandbox(of: machines)
        sandbox.connection.injectForTesting(listing(inSandbox, lastSeq: 1))
        sandbox.connection.injectForTesting(event(
            1, "approval_request",
            #"{"card":{"request_id":"toolu_1","payload_hash":"h","tool_name":"Bash","tool_input":{"command":"make"},"display_text":"Bash"}}"#))
        let state = try XCTUnwrap(sandbox.statesForTesting[uid])
        await state.settleForTesting()
        let card = try XCTUnwrap(state.pendingApprovals.first)
        func onTheCard() -> String {
            DecisionCard.claudeUnanswerableReason(
                isQuestion: false, hookOnlyApprovals: sandbox.daemonProfile.capabilities?.hookOnlyApprovals,
                linkReason: sandbox.actionsBlockedReason, computer: sandbox.machineName)
        }

        sandbox.connection.simulateSandboxForTesting(paused: true)
        XCTAssertEqual(sandbox.answerBlockedReason(for: card, inFlight: false), "E2B · Paused")
        XCTAssertEqual(onTheCard(), "E2B · Paused")
        sandbox.connection.simulateSandboxForTesting(paused: true, waking: true)
        sandbox.connection.setPhaseForTesting(.connecting)
        XCTAssertEqual(sandbox.answerBlockedReason(for: card, inFlight: false), "E2B · Waking")
        XCTAssertEqual(onTheCard(), "E2B · Waking")
    }

    /// **A call waiting on its card has no line, paused or not** (C4, C10): the card that holds the call stands for it, so
    /// no line says that the call runs or that it ran, while the sandbox runs as while it is paused or waking. A call at
    /// work with no card is drawn, paused too: a sandbox can pause mid-call (its provider's own timeout, the cap).
    /// Must-fail: the call's line beside its card.
    func testACallWaitingOnItsCardHasNoLinePausedOrNot() async throws {
        let (machines, _) = machines()
        let home = machines.models[0]
        live(home, minor: Wire.sandboxStartMinor)
        home.connection.injectForTesting(listing(out, lastSeq: 0))
        let sandbox = try sandbox(of: machines)
        sandbox.connection.injectForTesting(listing(inSandbox, lastSeq: 1))
        sandbox.connection.injectForTesting(event(
            1, "tool_call", #"{"tool_use_id":"toolu_1","tool_name":"Bash","tool_input":{"command":"make"}}"#))
        let state = try XCTUnwrap(sandbox.statesForTesting[uid])
        await state.settleForTesting()
        func drawn() -> [String] {
            TimelineBuilder.drawn(state.timeline).map { item in
                switch item.content {
                case .tool: "call"
                case .approval: "card"
                default: "other"
                }
            }
        }
        let states: [(paused: Bool, waking: Bool, named: String)] = [
            (false, false, "the sandbox runs"), (true, false, "paused"), (false, true, "waking"),
        ]

        for (paused, waking, named) in states {
            sandbox.connection.simulateSandboxForTesting(paused: paused, waking: waking)
            XCTAssertEqual(sandbox.sandboxPaused, paused || waking, named)
            XCTAssertEqual(drawn(), ["call"], "no card, \(named)")
        }
        sandbox.connection.injectForTesting(listing(inSandbox, lastSeq: 2))
        sandbox.connection.injectForTesting(event(
            2, "approval_request",
            #"{"card":{"request_id":"toolu_1","payload_hash":"h","tool_name":"Bash","tool_input":{"command":"make"},"display_text":"Bash"}}"#))
        await state.settleForTesting()
        for (paused, waking, named) in states {
            sandbox.connection.simulateSandboxForTesting(paused: paused, waking: waking)
            XCTAssertEqual(drawn(), ["card"], "its card, \(named)")
        }
    }

    /// **A copy says nothing of a mode that asks nothing** (Gemini 4): a session its sandbox has handed home, or is
    /// moving home, runs nowhere until home writes it, and home then runs it in the mode it keeps for it (ccd's
    /// `mode_from`), not in the sandbox's Full Access. Where its sandbox writes it, it says so. Must-fail: the Full
    /// Access notice for a copy.
    func testACopySaysNothingOfAModeThatAsksNothing() throws {
        let (machines, _) = machines()
        let home = machines.models[0]
        live(home, minor: Wire.sandboxStartMinor)
        home.connection.injectForTesting(listing(out, lastSeq: 0))
        let sandbox = try sandbox(of: machines)
        let notice = SessionState.silentNotice(permissionMode: "bypassPermissions")

        sandbox.connection.injectForTesting(listing(inSandbox, lastSeq: 0, mode: "bypassPermissions"))
        XCTAssertNotNil(notice)
        XCTAssertEqual(sandbox.silentNotice(for: uid), notice, "its sandbox writes it")
        let movingHome = #"{"at":"E2B","here":false,"moving":"home","move_id":"m-home","epoch":1}"#
        for (place, named) in [(movingHome, "moving home"), (left, "handed home")] {
            sandbox.connection.injectForTesting(listing(place, lastSeq: 0, mode: "bypassPermissions"))
            XCTAssertNil(sandbox.silentNotice(for: uid), named)
        }
    }

    /// **Remove asks about the session by the title its row shows**, on a computer as in a sandbox. Must-fail: a question
    /// that names the project reads the same for each of its sessions.
    func testRemoveNamesTheSession() throws {
        for place in [nil, out] {
            let (machines, _) = machines()
            for title in ["Fix the login form", "Write the tests"] {
                machines.models[0].connection.injectForTesting(listing(place, lastSeq: 0, title: title))
                let ask = machines.removeAsk(for: try XCTUnwrap(machines.fleet.first { $0.id == uid }))
                XCTAssertEqual(ask.words.title, "Remove “\(title)”?", place ?? "on its computer")
            }
        }
    }

    /// **Remove is offered on a session in a sandbox, and waits for its home, which keeps the session.** Must-fail: a Remove
    /// that never reads home's link deletes a sandbox whose session stays listed while home is away.
    func testRemovingASandboxSessionNeedsItsHome() throws {
        let (machines, _) = machines()
        let home = machines.models[0]
        home.connection.injectForTesting(listing(out, lastSeq: 0))
        let row = try XCTUnwrap(machines.fleet.first { $0.id == uid })
        XCTAssertTrue(machines.canRemove(row))
        XCTAssertTrue(try XCTUnwrap(machines.removeBlocked(row)).hasSuffix(" is offline"), "home has not answered")
        live(home, minor: Wire.sandboxStartMinor)
        XCTAssertNil(machines.removeBlocked(row))
    }

    /// **Removing a session in a sandbox deletes the sandbox, then the session at home**; when the sandbox could not be
    /// deleted, says why and asks home to delete nothing. Must-fail: a home asked first loses a session whose sandbox runs on.
    func testRemovingASandboxSessionDeletesTheSandboxThenTheSessionAtHome() async throws {
        for failure in [nil, SandboxError.refused(503, "unavailable")] {
            let (machines, _) = machines()
            let home = machines.models[0]
            live(home, minor: Wire.sandboxStartMinor)
            home.connection.injectForTesting(listing(out, lastSeq: 0))
            let log = SandboxRemoveTests.Log()
            var provider = SandboxRemoveTests.Provider(log: log)
            provider.deleteFailure = failure
            home.connection.deleteStub = { session in
                log.add("home delete \(session)")
                return .deleted(events: 1)
            }
            let row = try XCTUnwrap(machines.fleet.first { $0.id == uid })
            let ask = machines.removeAsk(for: row)
            XCTAssertEqual(ask.words.items.map(\.words).suffix(2), ["Deletes the sandbox", "Work that hasn’t come home is lost"])
            XCTAssertEqual(ask.words.confirm, "Remove")
            // A turn under way, or held on a card, stops with it.
            for (status, stops) in [(FleetStatus.running, true), (.blocked, true), (.done, false)] {
                var turn = row
                turn.status = status
                XCTAssertEqual(machines.removeAsk(for: turn).words.items.first?.words == "Claude stops", stops, "\(status)")
            }
            let record = sandboxRecord("sbx-1")
            let why = await machines.remove(ask, record: { _ in record }, move: { record, _ in
                SandboxMove(provider: record.provider, client: provider, records: .init(save: { _ in }, remove: { _ in })) { message in
                    log.add("home takes it back")
                    return MoveState(moveID: "m", stage: .home)
                }
            })
            if failure == nil {
                XCTAssertNil(why)
                XCTAssertEqual(log.steps.suffix(3), ["delete sbx-1", "home takes it back", "home delete \(uid)"])
            } else {
                XCTAssertNotNil(why)
                XCTAssertEqual(log.steps.last, "delete sbx-1", "\(log.steps)")
            }
        }
    }

    /// **A Remove card says what goes, so a session that moved while it stood open stays.** Must-fail: a card opened on a
    /// session at home deletes the sandbox another device has moved it to since, with work the card never named.
    func testARemoveCardNeverReachesASessionThatHasMovedSince() async throws {
        for (opened, now) in [(back, out), (out, back)] {
            let (machines, _) = machines()
            let home = machines.models[0]
            live(home, minor: Wire.sandboxStartMinor)
            home.connection.injectForTesting(listing(opened, lastSeq: 0))
            let log = SandboxRemoveTests.Log()
            home.connection.deleteStub = { log.add("home delete \($0)"); return .deleted(events: 1) }
            let ask = machines.removeAsk(for: try XCTUnwrap(rows(machines).first))
            home.connection.injectForTesting(listing(now, lastSeq: 0))
            let why = await remove(ask, machines, log)
            XCTAssertEqual(why, "This session has moved since you asked, so it stays.")
            XCTAssertEqual(log.steps, [])
        }
    }

    /// **A Remove card deletes only the sandbox the session was in as it opened**: one that went home and out again since,
    /// to the same provider, stays, and its sandbox is asked nothing, also at Vercel, whose sandboxes of one session share
    /// their id. Must-fail: the sandbox recorded as Remove is confirmed goes, with work the card never named.
    func testARemoveCardNeverReachesASandboxMadeSince() async throws {
        let vercel = sandboxRecord("cc-\(uid)", provider: .vercel)
        for now in [sandboxRecord("sbx-Y"), vercel] {
            let (machines, _) = machines()
            let home = machines.models[0]
            live(home, minor: Wire.sandboxStartMinor)
            let place = { (epoch: Int) in #"{"at":"\#(now.provider.displayName)","here":false,"epoch":\#(epoch)}"# }
            home.connection.injectForTesting(listing(place(1), lastSeq: 0))
            let log = SandboxRemoveTests.Log()
            home.connection.deleteStub = { log.add("home delete \($0)"); return .deleted(events: 1) }
            let ask = machines.removeAsk(for: try XCTUnwrap(rows(machines).first))
            home.connection.injectForTesting(listing(place(3), lastSeq: 0))
            let why = await remove(ask, machines, log, record: now)
            XCTAssertEqual(why, "This session has moved since you asked, so it stays.", now.id)
            XCTAssertEqual(log.steps, [], now.id)
        }
    }

    /// **A Remove card opened before this device had the sandbox's record still removes it**: the record came while the
    /// card was open, and the session has not moved. Must-fail: it reads as moved, and stays.
    func testARemoveCardOpenedBeforeItsRecordCameRemoves() async throws {
        let (machines, _) = machines()
        let home = machines.models[0]
        live(home, minor: Wire.sandboxStartMinor)
        home.connection.injectForTesting(listing(#"{"at":"E2B","here":false,"epoch":1}"#, lastSeq: 0))
        let log = SandboxRemoveTests.Log()
        home.connection.deleteStub = { log.add("home delete \($0)"); return .deleted(events: 1) }
        let ask = machines.removeAsk(for: try XCTUnwrap(rows(machines).first))
        let why = await remove(ask, machines, log)
        XCTAssertNil(why)
        XCTAssertEqual(log.steps.suffix(3), ["delete sbx-1", "home takes it back", "home delete \(uid)"])
    }

    /// **Sessions chosen to be removed together go from their computer only**: one that has moved to a sandbox since stays,
    /// and its sandbox is asked nothing.
    func testABatchLeavesASessionThatHasMovedToASandbox() async throws {
        let (machines, _) = machines()
        let home = machines.models[0]
        live(home, minor: Wire.sandboxStartMinor)
        home.connection.injectForTesting(listing(out, lastSeq: 0))
        let box = try sandbox(of: machines)
        live(box, minor: Wire.sandboxStartMinor)
        box.connection.injectForTesting(listing(inSandbox, lastSeq: 2))
        box.connection.injectForTesting(message(1, "go"))
        box.connection.injectForTesting(event(2, "turn_complete", "{}"))
        await box.statesForTesting[uid]?.settleForTesting()
        XCTAssertEqual(rows(machines).first.map(SessionList.bucket), .done)
        let log = SandboxRemoveTests.Log()
        box.connection.deleteStub = { log.add("sandbox delete \($0)"); return .deleted(events: 1) }
        let refused = await machines.removeSessions(keys: [uid])
        XCTAssertEqual(refused, [uid: "Changed since you chose it"])
        XCTAssertEqual(log.steps, [])
    }

    /// **A move that only began while the card stood open is given up, as one begun before it is**: the session has not
    /// changed place. Must-fail: a session that never moved is listed with no place until then, and reads as moved.
    func testARemoveCardGivesUpAMoveBegunSinceItOpened() async throws {
        let (machines, _) = machines()
        let home = machines.models[0]
        live(home, minor: Wire.sandboxStartMinor)
        home.connection.injectForTesting(listing(nil, lastSeq: 0))
        let log = SandboxRemoveTests.Log()
        home.connection.deleteStub = { log.add("home delete \($0)"); return .deleted(events: 1) }
        home.connection.sendStub = { [weak home] message in
            guard case .cancelMove(let moveID) = message else { return }
            log.add("home cancel \(moveID)")
            home?.connection.injectForTesting(.moveState(MoveState(moveID: moveID, stage: .cancelled)))
        }
        let ask = machines.removeAsk(for: try XCTUnwrap(rows(machines).first))
        home.connection.injectForTesting(
            listing(#"{"at":"home","here":true,"moving":"out","move_id":"m-out","epoch":0,"going_to":"E2B"}"#, lastSeq: 0))
        let why = await remove(ask, machines, log, recorded: false)
        XCTAssertNil(why)
        XCTAssertEqual(log.steps, ["home cancel m-out", "home delete \(uid)"])
    }

    /// **Remove gives up a move whose device went away, then removes the session** (D6): one that never left home goes from
    /// home, one whose return never began goes with its sandbox. A move home is running is never cut: home says so, and
    /// nothing is deleted. Must-fail: home's claim outlives the app that made it, so the session reads as moving, with
    /// Remove off, for ever.
    func testRemoveGivesUpAMoveWhoseDeviceWentAway() async throws {
        let leaving = #"{"at":"home","here":true,"moving":"out","move_id":"m-out","epoch":0,"going_to":"E2B"}"#
        let returning = #"{"at":"E2B","here":false,"moving":"home","move_id":"m-home","epoch":1}"#
        for (place, taken) in [(leaving, ["home cancel m-out", "home delete \(uid)"]),
                               (returning, ["home cancel m-home", "delete sbx-1", "home takes it back", "home delete \(uid)"])] {
            for running in [false, true] {
                let (machines, _) = machines()
                let home = machines.models[0]
                live(home, minor: Wire.sandboxStartMinor)
                home.connection.injectForTesting(listing(place, lastSeq: 0))
                let log = SandboxRemoveTests.Log()
                home.connection.deleteStub = { log.add("home delete \($0)"); return .deleted(events: 1) }
                home.connection.sendStub = { [weak home] message in
                    guard case .cancelMove(let moveID) = message else { return }
                    log.add("home cancel \(moveID)")
                    home?.connection.injectForTesting(.moveState(MoveState(
                        moveID: moveID, stage: running ? .sending : .cancelled, reason: running ? "This session is moving." : nil)))
                }
                let row = try XCTUnwrap(rows(machines).first)
                XCTAssertNil(machines.removeBlocked(row))
                let ask = machines.removeAsk(for: row)
                let why = await remove(ask, machines, log, recorded: place == returning)
                XCTAssertEqual(why, running ? "This session is moving." : nil)
                XCTAssertEqual(log.steps, running ? [taken[0]] : taken)
            }
        }
    }

    private func sandboxRecord(_ id: String, provider: SandboxProvider = .e2b) -> SandboxRecord {
        SandboxRecord(provider: provider, id: id, size: SandboxSize(), sessionID: uid, home: "Studio", secret: "s")
    }

    /// Removes the session as `ask` says, its sandbox `record` recorded on this device (`sbx-1` unless named) when
    /// `recorded`, over a stand-in provider that logs to `log`.
    private func remove(
        _ ask: RemoveAsk, _ machines: Machines, _ log: SandboxRemoveTests.Log, recorded: Bool = true,
        record: SandboxRecord? = nil
    ) async -> String? {
        let record = record ?? sandboxRecord("sbx-1")
        var provider = SandboxRemoveTests.Provider(log: log)
        provider.rows = [SandboxListing(id: record.id, name: "cc-UID1", state: "running")]
        return await machines.remove(ask, record: { _ in recorded ? record : nil }, move: { record, _ in
            SandboxMove(
                provider: record.provider, client: provider, records: .init(save: { _ in }, remove: { _ in })
            ) { _ in
                log.add("home takes it back")
                return MoveState(moveID: "m", stage: .home)
            }
        })
    }

    // MARK: - A session that begins in a sandbox

    /// Home's listing of a session a device begins in an E2B sandbox, as ccd emits it (`fixtures/wire/sandbox-start-wire.json`,
    /// which ccd's `the_sandbox_start_fixture_is_what_this_build_emits` re-derives): `claimed` while the sandbox is made, its
    /// agent signed in and the code sent; `flipped` once home's record names the sandbox, before the move is over.
    private func sandboxStart(_ moment: String) throws -> SessionSummary {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../fixtures/wire/sandbox-start-wire.json")
        let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        let listed = try XCTUnwrap(wire[moment], "no \(moment) in sandbox-start-wire.json")
        return try JSONDecoder().decode(SessionSummary.self, from: JSONSerialization.data(withJSONObject: listed))
    }

    /// **A session starting in a sandbox reads as a start on a computer reads, in the sandbox, whenever home lists it**: a
    /// start on a computer is listed `starting` and reads Running on that computer, so this one reads Running in E2B from the
    /// claim on, titled by its first message, never on its home computer and never as a session whose link
    /// is lost. A device that does not begin it links its sandbox once the session is there. Must-fail: 0.19.71's home lists it ended at home, untitled, until
    /// the flip and ended in E2B after it, which reads as over on its home computer, then in E2B.
    func testASessionStartingInASandboxReadsRunningInIt() throws {
        let (machines, _) = machines()
        let home = machines.models[0]
        live(home, minor: Wire.sandboxStartMinor)
        for (moment, starting) in [("claimed", true), ("flipped", false)] {
            let summary = try sandboxStart(moment)
            let record = SandboxRecord(
                provider: .e2b, id: "sbx-1", size: SandboxSize(), sessionID: summary.sessionUID, home: "Studio", secret: "s")
            home.connection.injectForTesting(.sessions([summary]))
            let row = try XCTUnwrap(machines.fleet.first { $0.id == summary.sessionUID }, moment)
            XCTAssertEqual(row.status, .running, moment)
            XCTAssertEqual(row.summary.sandboxProvider, "E2B", moment)
            XCTAssertTrue(row.title.hasPrefix("Load-test the router at 200 concurrent requests"), "\(moment): \(row.title)")
            XCTAssertEqual(machines.sandboxesToLink(record: { _ in record }), starting ? [] : [record], moment)
            XCTAssertEqual(machines.startsElsewhere(summary.sessionUID), starting, moment)
            // Never a lost link; while it starts a reply waits for it: home refuses a change to a session
            // whose move is under way ("This session is moving."), and to its copy once the sandbox has it.
            XCTAssertEqual(
                home.standingNote(for: summary.sessionUID, draft: "")?.text, "Starting in E2B. You can reply once it’s there.",
                "\(moment): its link is not lost")
        }
    }

    /// **Remove gives up a start another device began, while home still holds its claim**: its card says the start goes and
    /// nothing ran there, and it asks home to cancel the start's move, also when this device holds no record of its
    /// sandbox. Once home's record names the sandbox the start is no longer given up here. Must-fail: a start whose device
    /// went away reads "Moving to E2B" for ever.
    func testRemoveGivesUpAStartAnotherDeviceBegan() async throws {
        let (machines, _) = machines()
        let home = machines.models[0]
        live(home, minor: Wire.sandboxStartMinor)
        let written = Written()
        home.connection.sendStub = { [weak home] message in
            written.frames.append(message)
            if case .cancelMove(let moveID) = message {
                home?.connection.injectForTesting(.moveState(MoveState(moveID: moveID, stage: .cancelled)))
            }
        }
        let flipped = try sandboxStart("flipped")
        home.connection.injectForTesting(.sessions([flipped]))
        XCTAssertFalse(machines.canRemoveStart(try XCTUnwrap(machines.fleet.first { $0.id == flipped.sessionUID })), "flipped")
        let claimed = try sandboxStart("claimed")
        home.connection.injectForTesting(.sessions([claimed]))
        let row = try XCTUnwrap(machines.fleet.first { $0.id == claimed.sessionUID })
        XCTAssertNil(machines.removeBlocked(row), "a start another device began")
        let ask = machines.removeAsk(for: row)
        XCTAssertEqual(ask.words.title, "Remove “\(row.title)”?")
        XCTAssertEqual(ask.words.items.map(\.words), ["Claude won’t start in E2B"])
        XCTAssertEqual(ask.words.note, "Nothing ran there, so nothing is lost.")
        XCTAssertEqual([ask.words.cancel, ask.words.confirm], ["Cancel", "Remove"])
        let why = await machines.remove(ask, record: { _ in nil }, move: { _, _ in throw CancellationError() })
        XCTAssertNil(why)
        let cancelled = written.frames.compactMap { if case .cancelMove(let moveID) = $0 { moveID } else { nil } }
        XCTAssertEqual(cancelled, ["m-start"])
    }

    /// **Remove never gives up a start this device is making**: a child an agent started, whose sandbox this device makes, is
    /// this device's own flow, not another device's start. Must-fail (review 1): only `starts` was counted, so its row
    /// offered to give it up, which would cancel this device's own claim.
    func testRemoveWaitsForAChildThisDeviceIsStarting() throws {
        let (machines, _) = machines()
        let home = machines.models[0]
        live(home, minor: Wire.sandboxStartMinor)
        let claimed = try sandboxStart("claimed")
        home.connection.injectForTesting(.sessions([claimed]))
        let child = StartedChild(
            index: 0, moveID: "m-start", sessionUID: claimed.sessionUID, cwd: "/work/app", agent: "claude", place: "E2B")
        machines.flows[claimed.sessionUID] = .fixture(step: .making, job: .child(child, requestID: "r", say: { _ in }))
        let row = try XCTUnwrap(machines.fleet.first { $0.id == claimed.sessionUID })
        XCTAssertFalse(machines.canRemoveStart(row))
        XCTAssertEqual(machines.removeBlocked(row), "This session is moving")
    }

    /// **A start's card gives up the start it was opened on, whatever the row says once Remove is confirmed**: the session
    /// moved on while the card was open, home refuses the start's cancel in its words, and nothing else is asked, never
    /// the removal of a session that is in its sandbox. Must-fail (review 2): confirming chose again, and went to that.
    func testTheStartsCardOnlyGivesUpTheStart() async throws {
        let service = SyncedKeychain.service
        SyncedKeychain.service = "com.codeconnect.synced.test-\(UUID().uuidString)"
        addTeardownBlock { SyncedKeychain.service = service }
        let (machines, _) = machines()
        let home = machines.models[0]
        live(home, minor: Wire.sandboxStartMinor)
        let written = Written()
        home.connection.sendStub = { [weak home] message in
            written.frames.append(message)
            if case .cancelMove(let moveID) = message {
                home?.connection.injectForTesting(
                    .moveState(MoveState(moveID: moveID, stage: .sending, reason: "This session is moving.")))
            }
        }
        let claimed = try sandboxStart("claimed")
        home.connection.injectForTesting(.sessions([claimed]))
        let row = try XCTUnwrap(machines.fleet.first { $0.id == claimed.sessionUID })
        let ask = machines.removeAsk(for: row)
        home.connection.injectForTesting(.sessions([try sandboxStart("flipped")]))
        let why = await machines.remove(ask, record: { _ in nil }, move: { _, _ in throw CancellationError() })
        XCTAssertEqual(why, "This session is moving.")
        let cancelled = written.frames.compactMap { if case .cancelMove(let moveID) = $0 { moveID } else { nil } }
        XCTAssertEqual(cancelled, ["m-start"])
        XCTAssertTrue(home.connection.deleteRequests.isEmpty, "nothing was removed")
    }

    // MARK: - A session a move stopped

    /// The session's event `seq` of `kind`, as its daemon files it.
    private func event(_ seq: UInt64, _ kind: String, _ payload: String) -> ServerMessage {
        // swiftlint:disable:next force_try
        .event(try! JSONDecoder().decode(
            Event.self,
            from: Data(
                """
                {"seq":\(seq),"session_uid":"\(uid)","session_id":"\(uid)","ts":"2026-12-14T10:00:0\(seq).000Z",
                 "kind":"\(kind)","source":"daemon","payload":\(payload)}
                """.utf8)))
    }

    /// **A session a move stopped reads as it carries on, until its next message** (C8, C9): its sandbox lists it live,
    /// which gives it End and Move and no Remove (ccd's `a_session_a_move_stopped_reads_live_until_its_next_message`), and
    /// the end its move filed (`moved`) draws nothing, so it reads as its last turn left it. Must-fail: 0.19.71 draws that
    /// end as "Session ended".
    func testASessionAMoveStoppedReadsAsItCarriesOn() async throws {
        let (machines, _) = machines()
        let home = machines.models[0]
        live(home, minor: Wire.sandboxStartMinor)
        home.connection.injectForTesting(listing(out, lastSeq: 3))
        let sandbox = try sandbox(of: machines)
        live(sandbox, minor: Wire.sandboxStartMinor)
        let sent = written(sandbox)
        sandbox.connection.injectForTesting(listing(inSandbox, lastSeq: 3, title: "Load-test the router"))
        await until { sent.subscribed }
        sandbox.connection.injectForTesting(message(1, "Load-test the router"))
        sandbox.connection.injectForTesting(event(2, "turn_complete", "{}"))
        sandbox.connection.injectForTesting(
            event(3, "session_end", #"{"exit_code":null,"reason":"Stopped: its process ended","moved":true}"#))
        await until { sandbox.shown(for: self.uid)?.drawnThrough == 3 }
        let row = try XCTUnwrap(machines.fleet.first { $0.id == uid })
        let timeline = try XCTUnwrap(sandbox.shown(for: uid)).timeline
        XCTAssertFalse(
            timeline.contains { if case .notice(let notice) = $0.content { notice.kind == .sessionEnded } else { false } },
            "no Session ended")
        XCTAssertTrue([.done, .doneUnreviewed].contains(row.status), "as its last turn left it: \(row.status)")
    }

    // MARK: - A move under way

    /// **A session moving home stays the sandbox's until home writes it** (C9, C11): once the sandbox has frozen it to
    /// send it, both daemons list it as a copy, and the sandbox, which sends it, is still its model: its row keeps the
    /// sandbox's title and its pane its conversation, and the sandbox's link is kept. Home writing it again takes it over;
    /// the sandbox's copy then lets the link go. A computer sending a session out is its model the same way. Must-fail:
    /// 0.19.71 has no model for it until home writes it, so its open pane closes, its row reads home's copy, and the
    /// sandbox's link is let go.
    func testASessionMovingIsTheModelOfTheDaemonSendingIt() async throws {
        let comingHome = #"{"at":"E2B","here":false,"moving":"home","move_id":"m-home","epoch":1}"#
        let (machines, _) = machines()
        let home = machines.models[0]
        live(home, minor: Wire.sandboxStartMinor)
        home.connection.injectForTesting(listing(out, lastSeq: 1))
        let sandbox = try sandbox(of: machines)
        live(sandbox, minor: Wire.sandboxStartMinor)
        let sent = written(sandbox)
        sandbox.connection.injectForTesting(listing(inSandbox, lastSeq: 1, title: "Load-test the router"))
        await until { sent.subscribed }
        sandbox.connection.injectForTesting(message(1, "Load-test the router"))
        await until { sandbox.shown(for: self.uid)?.drawnThrough == 1 }

        home.connection.injectForTesting(listing(comingHome, lastSeq: 1))
        sandbox.connection.injectForTesting(listing(comingHome, lastSeq: 1, title: "Load-test the router"))
        machines.reconcileSandboxes()
        XCTAssertTrue(machines.model(forSession: uid) === sandbox, "the sandbox sends it")
        XCTAssertTrue(machines.screenModel(forSession: uid) === sandbox)
        XCTAssertEqual(sandbox.shown(for: uid)?.drawnThrough, 1, "its conversation")
        XCTAssertEqual(machines.sandboxes.count, 1, "its link kept")
        XCTAssertEqual(rows(machines).map(\.title), ["Load-test the router"])

        home.connection.injectForTesting(listing(back, lastSeq: 1))
        XCTAssertTrue(machines.model(forSession: uid) === home, "home writes it")
        sandbox.connection.injectForTesting(listing(left, lastSeq: 1))
        machines.reconcileSandboxes()
        XCTAssertTrue(machines.sandboxes.isEmpty)

        home.connection.injectForTesting(listing(try sandboxStartPlace("flipped"), lastSeq: 1))
        XCTAssertTrue(machines.model(forSession: uid) === home, "home sends it out")
    }

    /// **A reply waits while the session moves home, on a device not moving it** (C11). Once the sandbox froze it for the
    /// move, the daemon a reply goes to takes no change to it ("This session is moving."), nor once it handed it home
    /// ("it changes only there"), so its reply box says why, by home's name, as on the device moving it; a reply goes
    /// again once home writes it. Home's claim alone, the sandbox still writing it, takes a reply there: a claim a move
    /// never carried on locks nothing. Must-fail: the box takes a reply the sandbox refuses.
    func testAReplyWaitsWhileTheSessionMovesHomeOnADeviceNotMovingIt() throws {
        let comingHome = #"{"at":"E2B","here":false,"moving":"home","move_id":"m-home","epoch":1}"#
        let (machines, _) = machines()
        let home = machines.models[0]
        live(home, minor: Wire.sandboxStartMinor)
        home.connection.injectForTesting(listing(out, lastSeq: 1))
        let sandbox = try sandbox(of: machines)
        live(sandbox, minor: Wire.sandboxStartMinor)
        sandbox.connection.injectForTesting(listing(inSandbox, lastSeq: 1))
        XCTAssertNil(machines.sandboxWait(for: uid), "in E2B, a reply goes")
        home.connection.injectForTesting(listing(comingHome, lastSeq: 1))
        XCTAssertNil(machines.sandboxWait(for: uid), "home's claim alone: the sandbox still writes it and takes a reply")

        sandbox.connection.injectForTesting(listing(comingHome, lastSeq: 1))
        let wait = "Moving to \(try XCTUnwrap(home.machineName)). You can reply once it’s there."
        XCTAssertEqual(machines.sandboxWait(for: uid), wait, "a reply waits")
        XCTAssertEqual(machines.sandboxPrompt(session: uid), wait, "and its reply box says why")
        sandbox.connection.injectForTesting(listing(left, lastSeq: 1))
        XCTAssertEqual(machines.sandboxWait(for: uid), wait, "handed home, not yet written there")

        home.connection.injectForTesting(listing(back, lastSeq: 1))
        XCTAssertNil(machines.sandboxWait(for: uid), "home writes it: a reply goes")
    }

    /// **A session moving out reads as moving on a device not moving it** (C9), from home's claim on, while the device
    /// moving it makes the sandbox and signs its agent in: home lists where it goes, so its header says the route and its
    /// reply box waits, as for a move home, while home refuses a reply ("This session is moving."). Must-fail: the header
    /// names home alone and the box takes a reply home refuses.
    func testASessionMovingOutReadsAsMovingOnADeviceNotMovingIt() throws {
        let claimed = #"{"at":"home","here":true,"moving":"out","move_id":"m-out","epoch":0,"going_to":"E2B"}"#
        let (machines, _) = machines()
        let home = machines.models[0]
        live(home, minor: Wire.sandboxStartMinor)
        home.connection.injectForTesting(listing(claimed, lastSeq: 1))
        let name = try XCTUnwrap(home.machineName)
        XCTAssertEqual(machines.route(try XCTUnwrap(rows(machines).first))?.words, "\(name) → E2B", "its header")
        let wait = "Moving to E2B. You can reply once it’s there."
        XCTAssertEqual(machines.sandboxWait(for: uid), wait, "a reply waits")
        XCTAssertEqual(machines.sandboxPrompt(session: uid), wait, "and its reply box says why")
    }

    /// **The header and the reply box read a move home from one listing, on a device not moving it** (C9, C11): the one of
    /// the daemon a reply would go to, so the header says the route while the box waits, until home has the session back.
    /// Once home has flipped it home and holds the move until the sandbox lets it go, no listing names the sandbox: the
    /// box still waits, as home refuses a reply ("This session is moving."), and the header names home, where it is.
    /// Must-fail: the sandbox has handed the session home, home does not write it yet, and the box waits for home while
    /// the header names home alone; and, flipped home, the box takes a reply home refuses.
    func testTheHeaderAndTheReplyBoxReadAMoveHomeFromOneListing() throws {
        let comingHome = #"{"at":"E2B","here":false,"moving":"home","move_id":"m-home","epoch":1}"#
        let (machines, _) = machines()
        let home = machines.models[0]
        live(home, minor: Wire.sandboxStartMinor)
        home.connection.injectForTesting(listing(out, lastSeq: 1))
        let sandbox = try sandbox(of: machines)
        live(sandbox, minor: Wire.sandboxStartMinor)
        sandbox.connection.injectForTesting(listing(inSandbox, lastSeq: 1))
        let name = try XCTUnwrap(home.machineName)
        let homeward = ["E2B → \(name)", "Moving to \(name). You can reply once it’s there."]
        func said() -> [String?] { [rows(machines).first.flatMap(machines.route)?.words, machines.sandboxWait(for: uid)] }
        XCTAssertEqual(said(), [nil, nil], "in E2B")
        home.connection.injectForTesting(listing(comingHome, lastSeq: 1))
        XCTAssertEqual(said(), [nil, nil], "home's claim alone: the sandbox still writes it")
        sandbox.connection.injectForTesting(listing(comingHome, lastSeq: 1))
        XCTAssertEqual(said(), homeward, "the sandbox sending it home")
        sandbox.connection.injectForTesting(listing(left, lastSeq: 1))
        XCTAssertEqual(said(), homeward, "handed home, not yet written there")
        let flipped = #"{"at":"home","here":true,"moving":"home","move_id":"m-home","epoch":2}"#
        home.connection.injectForTesting(listing(flipped, lastSeq: 1))
        XCTAssertEqual(said(), [nil, homeward[1]], "flipped home, its move not over yet")
        home.connection.injectForTesting(listing(back, lastSeq: 1))
        XCTAssertEqual(said(), [nil, nil], "home writes it")
    }

    /// **A route names each place with the kind its mark is drawn for** (C9), as rows draw each place's mark: the sandbox
    /// as a sandbox, home by its computer's OS, whichever way the session goes and whichever device moves it. Must-fail:
    /// the route is words alone, and the header draws a mark only for where the session leaves.
    func testARouteNamesEachPlaceByItsKind() throws {
        let comingHome = #"{"at":"E2B","here":false,"moving":"home","move_id":"m-home","epoch":1}"#
        let claimed = #"{"at":"home","here":true,"moving":"out","move_id":"m-out","epoch":0,"going_to":"E2B"}"#
        func device() throws -> (Machines, AppModel) {
            let (machines, _) = machines()
            let home = machines.models[0]
            live(home, minor: Wire.sandboxStartMinor)
            machines.pairing.noteMachine(name: "lumen5090", os: "linux", daemonID: "lumen", id: try XCTUnwrap(home.machineID))
            return (machines, home)
        }
        func route(_ machines: Machines) throws -> SandboxRoute? { machines.route(try XCTUnwrap(rows(machines).first)) }
        let (outward, home) = try device()
        home.connection.injectForTesting(listing(claimed, lastSeq: 1))
        let way = try XCTUnwrap(route(outward))
        XCTAssertEqual([way.from, way.fromOS, way.to, way.toOS], ["lumen5090", "linux", "E2B", "sandbox"], "on its way out")

        let (back, homeAgain) = try device()
        homeAgain.connection.injectForTesting(listing(comingHome, lastSeq: 1))
        let sandbox = try sandbox(of: back)
        live(sandbox, minor: Wire.sandboxStartMinor)
        sandbox.connection.injectForTesting(listing(comingHome, lastSeq: 1))
        let wayBack = try XCTUnwrap(route(back))
        XCTAssertEqual([wayBack.from, wayBack.fromOS, wayBack.to, wayBack.toOS], ["E2B", "sandbox", "lumen5090", "linux"], "on its way home")

        let (moving, own) = try device()
        own.connection.injectForTesting(listing(out, lastSeq: 1))
        let record = SandboxRecord(provider: .e2b, id: "sbx", size: SandboxSize(), sessionID: uid, home: "lumen5090", secret: "s")
        moving.flows[uid] = .fixture(step: .sending, job: .moveHome(record))
        let ownWay = try XCTUnwrap(route(moving))
        XCTAssertEqual([ownWay.from, ownWay.fromOS, ownWay.to, ownWay.toOS], ["E2B", "sandbox", "lumen5090", "linux"], "this device's own move home")
    }

    /// **A relaunch while a session moves home shows its conversation** (C9). The sandbox sending it home keeps it in the
    /// list it keeps for a cold launch, and a relaunch reads it back with its events, as the live list holds it. Must-fail:
    /// a cold launch reads only the sessions a sandbox writes, and the pane it opens has nothing recorded.
    func testARelaunchWhileASessionMovesHomeShowsItsConversation() async throws {
        let comingHome = #"{"at":"E2B","here":false,"moving":"home","move_id":"m-home","epoch":1}"#
        let launch = machines()
        let home = launch.0.models[0]
        live(home, minor: Wire.sandboxStartMinor)
        home.connection.injectForTesting(listing(out, lastSeq: 1))
        let sandbox = try sandbox(of: launch.0)
        live(sandbox, minor: Wire.sandboxStartMinor)
        let sent = written(sandbox)
        sandbox.connection.injectForTesting(listing(inSandbox, lastSeq: 1, title: "Load-test the router"))
        await until { sent.subscribed }
        sandbox.connection.injectForTesting(message(1, "Load-test the router"))
        await until { sandbox.shown(for: self.uid)?.drawnThrough == 1 }
        home.connection.injectForTesting(listing(comingHome, lastSeq: 1))
        sandbox.connection.injectForTesting(listing(comingHome, lastSeq: 1, title: "Load-test the router"))
        for model in [home, sandbox] {
            model.flushCache()
            await model.cacheSettledForTesting()
        }

        let (again, _) = machines(after: launch)
        await again.models[0].loadCachedFleetForTesting()
        let sending = try self.sandbox(of: again)
        await until { sending.shown(for: self.uid) != nil }
        XCTAssertTrue(again.model(forSession: uid) === sending, "the sandbox sends it")
        XCTAssertEqual(sending.shown(for: uid)?.drawnThrough, 1, "its conversation")
        XCTAssertEqual(rows(again).map(\.title), ["Load-test the router"])
    }

    /// **A session that came home leaves nothing of its sandbox to its next one** (C11). The sandbox's link is let go as the
    /// session comes home, by its move, its End or home's list, also when the sandbox, paused or deleted, never lists it as
    /// home's; the list the link kept for a cold launch goes with it. A key replaced keeps it: the session is still there.
    /// Must-fail: the next sandbox's link loads the last trip's list.
    func testASessionThatCameHomeLeavesNothingOfItsSandboxToTheNextOne() async throws {
        let (machines, _) = machines()
        let home = machines.models[0]
        live(home, minor: Wire.sandboxStartMinor)
        home.connection.injectForTesting(listing(out, lastSeq: 1))
        let first = try sandbox(of: machines)
        live(first, minor: Wire.sandboxStartMinor)
        first.connection.injectForTesting(listing(inSandbox, lastSeq: 1, title: "Load-test the router"))
        await first.cacheSettledForTesting()
        SandboxProviders.app().keyReplaced(.e2b)
        XCTAssertTrue(machines.sandboxes.isEmpty, "let go with the old key")
        let renewed = try sandbox(of: machines)
        await renewed.loadCachedFleetForTesting()
        XCTAssertTrue(renewed.lists(uid), "held again with the new key, as last seen")

        home.connection.injectForTesting(listing(back, lastSeq: 1))
        machines.reconcileSandboxes()
        XCTAssertTrue(machines.sandboxes.isEmpty, "home again")
        await renewed.cacheSettledForTesting()
        home.connection.injectForTesting(listing(out, lastSeq: 1))
        let second = try sandbox(of: machines)
        await second.loadCachedFleetForTesting()
        XCTAssertFalse(second.lists(uid), "nothing of the first trip")
    }

    /// **A sandbox's kept list is that sandbox's** (C10). A device closed while the session is in E2B opens again after
    /// another device brought the session home and moved it to Daytona, which paused it. At launch its kept lists, home's
    /// and E2B's, are both from the E2B trip, and the session's synced record names Daytona's sandbox: the link held to it
    /// reads nothing of E2B's, before home answers and after. Must-fail: it reads E2B's last list, its title and its
    /// provider, for Daytona's sandbox.
    func testASandboxsKeptListIsOnlyThatSandboxs() async throws {
        let launch = machines()
        let home = launch.0.models[0]
        live(home, minor: Wire.sandboxStartMinor)
        home.connection.injectForTesting(listing(#"{"at":"E2B","here":false,"epoch":1}"#, lastSeq: 1))
        let first = try XCTUnwrap(launch.0.holdSandbox(session: uid, sandboxID: "sbx-1"))
        live(first, minor: Wire.sandboxStartMinor)
        first.connection.injectForTesting(listing(#"{"at":"E2B","here":true,"epoch":1}"#, lastSeq: 1, title: "Load-test the router"))
        for model in [home, first] {
            model.flushCache()
            await model.cacheSettledForTesting()
        }

        let (again, _) = machines(after: launch)
        let homeAgain = again.models[0]
        await homeAgain.loadCachedFleetForTesting()
        let paused = try XCTUnwrap(again.holdSandbox(session: uid, sandboxID: "sbx-2"))
        paused.connection.simulateSandboxForTesting(paused: true)
        await paused.loadCachedFleetForTesting()
        XCTAssertFalse(paused.lists(uid), "nothing of the E2B trip, before home answers")
        live(homeAgain, minor: Wire.sandboxStartMinor)
        homeAgain.connection.injectForTesting(listing(#"{"at":"Daytona","here":false,"epoch":3}"#, lastSeq: 2))
        XCTAssertFalse(paused.lists(uid), "nor after")
        XCTAssertEqual(again.fleet.first { $0.id == uid }?.summary.sandboxProvider, "Daytona")
    }

    /// **A link held to a sandbox the session has left for another is let go** (C11). A device heard its sandbox hand the
    /// session home, then nothing from home until the session was in Daytona: the session's record names Daytona's
    /// sandbox, so the E2B link goes and Daytona's is held. Must-fail: the handed-home copy keeps the dead E2B link, and no
    /// link to Daytona is made.
    func testALinkToASandboxTheSessionLeftForAnotherIsLetGo() throws {
        let (machines, _) = machines()
        let home = machines.models[0]
        live(home, minor: Wire.sandboxStartMinor)
        home.connection.injectForTesting(listing(out, lastSeq: 1))
        let e2b = try XCTUnwrap(machines.holdSandbox(session: uid, sandboxID: "sbx-1"))
        live(e2b, minor: Wire.sandboxStartMinor)
        e2b.connection.injectForTesting(listing(inSandbox, lastSeq: 1))
        e2b.connection.injectForTesting(listing(left, lastSeq: 1))
        home.connection.injectForTesting(listing(#"{"at":"Daytona","here":false,"epoch":3}"#, lastSeq: 1))
        let daytona = SandboxRecord(provider: .daytona, id: "sbx-2", size: SandboxSize(), sessionID: uid, home: nil, secret: "s")
        XCTAssertEqual(machines.sandboxesToDrop(record: { _ in daytona }), [uid])
        machines.dropSandbox(session: uid)
        XCTAssertEqual(machines.sandboxesToLink(record: { _ in daytona }), [daytona])
    }

    /// **A session moving home keeps its model whichever daemon answers first** (C11, L12). On a device that did not run
    /// the move, the sandbox lists the session handed home before home's list says home writes it: the sandbox stays its
    /// model, with its conversation and its link, until home writes it. The device that ran the move lets the sandbox's
    /// link go only once home has listed the session again. Must-fail: no model has the session between the two lists, so
    /// its open pane closes, and the move lets the link go before home's list says it has the session.
    func testASessionMovingHomeKeepsItsModelWhicheverDaemonAnswersFirst() async throws {
        let comingHome = #"{"at":"E2B","here":false,"moving":"home","move_id":"m-home","epoch":1}"#
        let (machines, _) = machines()
        let home = machines.models[0]
        live(home, minor: Wire.sandboxStartMinor)
        home.connection.injectForTesting(listing(out, lastSeq: 1))
        let sandbox = try sandbox(of: machines)
        live(sandbox, minor: Wire.sandboxStartMinor)
        let sent = written(sandbox)
        sandbox.connection.injectForTesting(listing(inSandbox, lastSeq: 1, title: "Load-test the router"))
        await until { sent.subscribed }
        sandbox.connection.injectForTesting(message(1, "Load-test the router"))
        await until { sandbox.shown(for: self.uid)?.drawnThrough == 1 }
        home.connection.injectForTesting(listing(comingHome, lastSeq: 1))
        sandbox.connection.injectForTesting(listing(comingHome, lastSeq: 1, title: "Load-test the router"))

        sandbox.connection.injectForTesting(listing(left, lastSeq: 1, title: "Load-test the router"))
        machines.reconcileSandboxes()
        XCTAssertTrue(machines.model(forSession: uid) === sandbox, "handed home, not yet written there")
        XCTAssertEqual(sandbox.shown(for: uid)?.drawnThrough, 1, "its conversation")
        XCTAssertEqual(machines.sandboxes.count, 1, "its link kept")

        let asked = written(home)
        let letGo = Task { await machines.handedHome(uid, to: home) }
        await until { asked.frames.contains { if case .sessions = $0 { true } else { false } } }
        XCTAssertEqual(machines.sandboxes.count, 1, "kept until home lists the session again")
        home.connection.injectForTesting(listing(back, lastSeq: 1))
        await letGo.value
        XCTAssertTrue(machines.model(forSession: uid) === home, "home writes it")
        XCTAssertTrue(machines.sandboxes.isEmpty)
    }

    /// The place of the session `moment` of `sandbox-start-wire.json`, as ccd emits it.
    private func sandboxStartPlace(_ moment: String) throws -> String {
        let place = try XCTUnwrap(sandboxStart(moment).place)
        return String(decoding: try JSONEncoder().encode(place), as: UTF8.self)
    }
}
