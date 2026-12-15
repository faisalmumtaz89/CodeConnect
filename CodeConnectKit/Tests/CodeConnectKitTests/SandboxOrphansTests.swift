import XCTest

@testable import CodeConnectKit

/// The orphan sweep as the app runs it: a computer connects, its list says where each session is, and the sandboxes
/// the provider holds that no session needs are deleted (LC1), against a stand-in provider and a stand-in home.
@MainActor
final class SandboxOrphansTests: XCTestCase {
    private let uid = "01K8N0AAAAAAAAAAAAAAAAAAAA"
    private let studio = DaemonEndpoint(
        host: "studio.tail1234.ts.net", port: 8787, credential: .token("studio-token"), useTLS: false)

    /// The app over one paired computer, with a stand-in provider that holds the session's sandbox and a device that
    /// holds records for `recorded`.
    private func rig(recorded: Set<String> = []) -> (Machines, AppModel, SandboxEndTests.Log) {
        let pairing = PairingStore(ephemeral: true)
        pairing.save(studio)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("orphans-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let machines = Machines(
            pairing: pairing, cache: EventCache(root: root),
            settings: AppSettings(defaults: UserDefaults(suiteName: UUID().uuidString)!))
        let log = SandboxEndTests.Log()
        let provider = SandboxEndTests.Provider(log: log, rows: [SandboxListing(id: "sbx-1", name: "cc-\(uid)", state: "paused")])
        machines.sweepClients = { [(.e2b, provider)] }
        machines.hasRecord = { recorded.contains($0) }
        let home = machines.models[0]
        addTeardownBlock { home.leave() }
        home.connection.simulateConnectedForTesting()
        return (machines, home, log)
    }

    /// The session as the computer lists it, at `place`.
    private func list(_ place: String?, on home: AppModel) throws {
        let placed = place.map { #","place":\#($0)"# } ?? ""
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

    private func deletes(_ log: SandboxEndTests.Log) -> [String] { log.steps.filter { $0.hasPrefix("delete") } }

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

    /// **A claim a record names is a move this device is making**: it is neither given up nor deleted; the same claim
    /// with no record anywhere is given up, then deleted.
    func testAClaimWithARecordIsLeftAndOneWithoutIsGivenUp() async throws {
        let claim = #"{"at":"home","here":true,"moving":"out","move_id":"m"}"#
        let (kept, keptHome, keptLog) = rig(recorded: [uid])
        withExtendedLifetime(kept) {}
        keptHome.connection.sendStub = { message in
            if case .cancelMove = message { XCTFail("a claim with a record was given up") }
        }
        try list(claim, on: keptHome)
        await settle()
        XCTAssertEqual(deletes(keptLog), [])

        let (machines, home, log) = rig()
        withExtendedLifetime(machines) {}
        home.connection.sendStub = { [weak home] message in
            guard case .cancelMove(let moveID) = message else { return }
            Task { @MainActor in home?.connection.injectForTesting(.moveState(MoveState(moveID: moveID, stage: .cancelled))) }
        }
        try list(claim, on: home)
        await until { !deletes(log).isEmpty }
        XCTAssertEqual(deletes(log), ["delete sbx-1"])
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
