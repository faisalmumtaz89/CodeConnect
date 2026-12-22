import XCTest

@testable import CodeConnectKit

/// The orphan sweep as the app runs it: a computer connects, its list says where each session is, and the sandboxes
/// the provider holds that no session needs are deleted (LC1), against a stand-in provider and a stand-in home.
@MainActor
final class SandboxOrphansTests: XCTestCase {
    private let uid = "01K8N0AAAAAAAAAAAAAAAAAAAA"
    private let studio = DaemonEndpoint(
        host: "studio.tail1234.ts.net", port: 8787, credential: .token("studio-token"), useTLS: false)

    /// The app over one paired computer, with a stand-in provider that holds the session's sandbox.
    private func rig() -> (Machines, AppModel, SandboxRemoveTests.Log) {
        let pairing = PairingStore(ephemeral: true)
        pairing.save(studio)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("orphans-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let machines = Machines(
            pairing: pairing, cache: EventCache(root: root),
            settings: AppSettings(defaults: UserDefaults(suiteName: UUID().uuidString)!))
        let log = SandboxRemoveTests.Log()
        let provider = SandboxRemoveTests.Provider(log: log, rows: [SandboxListing(id: "sbx-1", name: "cc-\(uid)", state: "paused")])
        machines.sweepClients = { [(.e2b, provider)] }
        let home = machines.models[0]
        addTeardownBlock { home.leave() }
        home.connection.simulateConnectedForTesting()
        home.connection.sendStub = { [weak self, weak home] message in
            Task { @MainActor in
                guard let self, let home else { return }
                self.written.append(message)
                guard case .sessions = message else { return }
                if self.repliesSentByTest > 0 {
                    self.repliesSentByTest -= 1
                } else if !self.homeIsSilent {
                    try? self.injectList(on: home)
                }
            }
        }
        return (machines, home, log)
    }

    /// Where the computer says the session is now, which it answers a request for its list with, unless it is silent.
    private var placeNow: String?
    private var homeIsSilent = false
    /// Lists owed for requests whose reply the test sends itself.
    private var repliesSentByTest = 0
    /// What the app wrote to the computer.
    private var written: [ClientMessage] = []

    /// The session as the computer lists it, at `place`, in answer to a request for the list.
    private func list(_ place: String?, on home: AppModel) throws {
        placeNow = place
        repliesSentByTest += 1
        home.refreshFleet()
        try injectList(on: home)
    }

    private func injectList(on home: AppModel) throws {
        let placed = placeNow.map { #","place":\#($0)"# } ?? ""
        let summary = try JSONDecoder().decode(
            SessionSummary.self,
            from: Data(
                """
                {"session_uid":"\(uid)","session_id":"\(uid)","cwd":"/work/app","project_label":"app",
                 "lifecycle":"live","link":"attached","last_seq":1,"created_at":"2026-12-14T10:00:00Z",
                 "updated_at":"2026-12-14T10:00:00Z","blocked_on":[],"agent":"claude"\(placed)}
                """.utf8))
        home.connection.injectForTesting(.sessions([summary]))
    }

    private func deletes(_ log: SandboxRemoveTests.Log) -> [String] { log.steps.filter { $0.hasPrefix("delete") } }

    /// Waits until `done`, at most two seconds.
    private func until(_ done: () -> Bool) async {
        for _ in 0..<200 where !done() { try? await Task.sleep(for: .milliseconds(10)) }
    }

    /// A moment for a sweep that must do nothing to have done it.
    private func settle() async { try? await Task.sleep(for: .milliseconds(300)) }

    /// **An orphan is deleted once home's list says its session is at home**, by the app, with no one asking.
    /// Must-fail: with the list no longer calling the sweep, nothing is ever deleted.
    func testAnOrphanIsDeletedOnceHomeSaysTheSessionIsAtHome() async throws {
        let (machines, home, log) = rig()
        withExtendedLifetime(machines) {}
        try list(#"{"at":"home","here":true}"#, on: home)
        await until { !deletes(log).isEmpty }
        XCTAssertEqual(deletes(log), ["delete sbx-1"])
    }

    /// **Nothing is deleted before home confirms**: a link that has sent no list, a list that does not name the
    /// session, and a list that says a sandbox writes it each leave the sandbox.
    func testNothingIsDeletedBeforeHomeConfirms() async throws {
        let (machines, home, log) = rig()
        withExtendedLifetime(machines) {}
        await settle()
        XCTAssertEqual(deletes(log), [], "no list yet")
        home.connection.injectForTesting(.sessions([]))
        await settle()
        XCTAssertEqual(deletes(log), [], "a list that does not name the session")
        try list(#"{"at":"E2B","here":false}"#, on: home)
        await settle()
        XCTAssertEqual(deletes(log), [], "a sandbox writes the session")
    }

    /// **A claim is another device's move or start under way, and the sweep leaves it whoever made it**: it neither
    /// gives the claim up nor deletes the sandbox. Must-fail: a sweep that gives up a claim no record here names
    /// cancels a move another device is making.
    func testASweepLeavesAClaimWhoeverMadeIt() async throws {
        let (machines, home, log) = rig()
        withExtendedLifetime(machines) {}
        try list(#"{"at":"home","here":true,"moving":"out","move_id":"m"}"#, on: home)
        await settle()
        XCTAssertEqual(deletes(log), [])
        XCTAssertFalse(written.contains { if case .cancelMove = $0 { true } else { false } }, "the sweep gave up a claim")
    }

    /// **The list that decides is one home wrote after the provider's inventory came**: a list that said the session was
    /// at home, and went stale while the inventory was read, deletes nothing once home says a device moved it.
    /// Must-fail: reading the list on hand deletes the only current copy of a session that moved out meanwhile.
    func testAListThatWentStaleBeforeTheInventoryCameDeletesNothing() async throws {
        let (machines, home, log) = rig()
        withExtendedLifetime(machines) {}
        try list(#"{"at":"home","here":true}"#, on: home)
        placeNow = #"{"at":"E2B","here":false}"#
        await settle()
        XCTAssertEqual(deletes(log), [])
    }

    /// **A home that does not answer for its list is not a home that said the session is at home.**
    func testNothingIsDeletedWhileHomeDoesNotAnswerForItsList() async throws {
        let (machines, home, log) = rig()
        withExtendedLifetime(machines) {}
        homeIsSilent = true
        try list(#"{"at":"home","here":true}"#, on: home)
        await settle()
        XCTAssertEqual(deletes(log), [])
    }

    /// **The sweep runs once on a link**: the lists that follow on it delete nothing more.
    func testTheSweepRunsOnceOnALink() async throws {
        let (machines, home, log) = rig()
        withExtendedLifetime(machines) {}
        try list(#"{"at":"home","here":true}"#, on: home)
        await until { !deletes(log).isEmpty }
        try list(#"{"at":"home","here":true}"#, on: home)
        await settle()
        XCTAssertEqual(deletes(log), ["delete sbx-1"])
    }

    /// **Removing a session whose move out was left behind leaves no sandbox behind**, on a device without the sandbox's
    /// record: Remove keeps the session, or the next device to connect finds the sandbox no session needs and deletes it.
    func testRemovingASessionLeftMovingLeavesNoSandbox() async throws {
        let (machines, home, log) = rig()
        home.connection.simulateCapabilitiesForTesting(
            Capabilities(
                canApproveReliably: true, sendText: true, extra: ["session_uid": .bool(true), "delete_session": .bool(true)]),
            minor: Wire.sandboxStartMinor)
        try list(#"{"at":"home","here":true,"moving":"out","move_id":"m","epoch":0,"going_to":"E2B"}"#, on: home)
        await settle()
        var listed = true
        home.connection.deleteStub = { _ in listed = false; return .deleted(events: 1) }
        home.connection.sendStub = { [weak self, weak home] message in
            Task { @MainActor in
                guard let self, let home else { return }
                switch message {
                case .cancelMove(let moveID):
                    self.placeNow = #"{"at":"home","here":true}"#
                    home.connection.injectForTesting(.moveState(MoveState(moveID: moveID, stage: .cancelled)))
                case .sessions:
                    if listed { try? self.injectList(on: home) } else { home.connection.injectForTesting(.sessions([])) }
                default: break
                }
            }
        }
        let ask = machines.removeAsk(for: try XCTUnwrap(machines.fleet.first))
        let kept = await machines.remove(ask, record: { _ in nil }, move: { _, _ in throw ConnectionError.notConnected })
        machines.sweptOn = [:]  // The next link.
        home.refreshFleet()
        await until { !deletes(log).isEmpty }
        XCTAssertTrue(
            kept != nil || deletes(log) == ["delete sbx-1"], "the session is removed and sbx-1 is still at the provider")
    }

    /// **A device making a sandbox sweeps nothing**: the session it is making is not yet named by any list.
    func testNothingIsSweptWhileThisDeviceIsMakingASandbox() async throws {
        let (machines, home, log) = rig()
        machines.flows[uid] = SandboxFlow.fixture(step: .making, job: .moveOut(session: uid))
        try list(#"{"at":"home","here":true}"#, on: home)
        await settle()
        XCTAssertEqual(deletes(log), [])
    }

    /// **A sandbox's own link never sweeps**: it lists the one session it serves, as written there.
    func testASandboxsOwnModelNeverSweeps() async throws {
        let (machines, home, log) = rig()
        try list(#"{"at":"E2B","here":false}"#, on: home)
        let sandbox = try XCTUnwrap(machines.holdSandbox(session: uid))
        addTeardownBlock { machines.dropSandbox(session: self.uid) }
        sandbox.connection.simulateConnectedForTesting()
        try list(#"{"at":"home","here":true}"#, on: sandbox)
        await settle()
        XCTAssertEqual(deletes(log), [])
    }
}
