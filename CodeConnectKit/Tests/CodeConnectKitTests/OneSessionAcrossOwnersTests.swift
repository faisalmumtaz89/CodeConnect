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

    // MARK: - The rig

    /// The home computer paired, over a cache and settings of their own.
    private func machines() -> (Machines, URL) {
        let pairing = PairingStore(ephemeral: true)
        pairing.save(studio)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("owners-\(UUID().uuidString)")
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

    /// The session as a daemon lists it, at `place` (none: it never moved).
    private func listing(_ place: String?, lastSeq: UInt64) -> ServerMessage {
        let placed = place.map { #","place":\#($0)"# } ?? ""
        // swiftlint:disable:next force_try
        let summary = try! JSONDecoder().decode(
            SessionSummary.self,
            from: Data(
                """
                {"session_uid":"\(uid)","session_id":"\(uid)","cwd":"/work/app","project_label":"app",
                 "lifecycle":"live","link":"attached","last_seq":\(lastSeq),"created_at":"2026-12-14T10:00:00Z",
                 "updated_at":"2026-12-14T10:00:00Z","blocked_on":[],"agent":"claude"\(placed)}
                """.utf8))
        return .sessions([summary])
    }

    /// The session's event `seq`: a message the person sent it.
    private func message(_ seq: UInt64, _ text: String) -> ServerMessage {
        // swiftlint:disable:next force_try
        .event(try! JSONDecoder().decode(
            Event.self,
            from: Data(
                """
                {"seq":\(seq),"session_uid":"\(uid)","session_id":"\(uid)","ts":"2026-12-14T10:00:0\(seq).000Z",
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
}
