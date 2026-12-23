import XCTest

@testable import CodeConnect
@testable import CodeConnectKit

/// **A cap raised in Settings lets a session paused at it carry on.** Its band goes and its reply box takes a reply again,
/// which is what wakes it; nothing wakes it before. Must-fail: the band and the blocked reply stay until the app is opened
/// again. The cap is kept in memory, and the save reaches the session through the callback the app's `Machines` sets.
@MainActor
final class SandboxCapRaisedTests: XCTestCase {
    private let uid = "01K8N0AAAAAAAAAAAAAAAAAAAA"

    func testRaisingTheCapLetsASessionPausedAtItCarryOn() async throws {
        let pairing = PairingStore(ephemeral: true)
        pairing.save(DaemonEndpoint(host: "lumen.tail1234.ts.net", port: 8787, credential: .token("t"), useTLS: false))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cap-raised-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let machines = Machines(
            pairing: pairing, cache: EventCache(root: root),
            settings: AppSettings(defaults: UserDefaults(suiteName: UUID().uuidString)!))
        addTeardownBlock { @MainActor in for model in machines.models + machines.sandboxes { model.leave() } }
        let cap = Cap()
        let providers = SandboxProviders(store: SandboxProviders.Store(
            key: { _ in "e2b-key" }, setKey: { _, _ in }, budget: { _ in cap.budget },
            setCap: { _, value in cap.set(value ?? SandboxBudget.unlimited) }, chosen: { .e2b }, choose: { _ in }))
        providers.capChanged = SandboxProviders.app().capChanged
        let home = machines.models[0]
        home.connection.simulateConnectedForTesting()
        home.connection.simulateCapabilitiesForTesting(
            Capabilities(canApproveReliably: true, sendText: true, extra: ["session_uid": .bool(true)]),
            minor: Wire.sandboxStartMinor)
        home.connection.injectForTesting(.sessions([try listing()]))
        let sandbox = try XCTUnwrap(machines.holdSandbox(session: uid))
        let said = Said()
        sandbox.connection.startSandbox(
            SandboxRecord(provider: .e2b, id: "sbx-1", size: SandboxSize(), sessionID: uid, home: "studio", secret: "s"),
            client: Paused(said: said), wake: false, budget: { cap.budget })
        for _ in 0..<50 where !sandbox.connection.sandboxPaused { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertEqual(machines.standing(session: uid)?.capped, true)
        XCTAssertNotNil(sandbox.sendBlockedReason(for: uid, draft: "go"))

        try providers.setCap(.e2b, cap: 500)
        XCTAssertEqual(machines.standing(session: uid)?.capped, false)
        XCTAssertNil(sandbox.sendBlockedReason(for: uid, draft: "go"))
        XCTAssertTrue(sandbox.connection.sandboxPaused)
        XCTAssertEqual(said.lines, [])
    }

    /// The month's cap, used up at the start: nothing is left until it is raised.
    final class Cap: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0.0
        var budget: SandboxBudget { lock.withLock { SandboxBudget(cap: value, used: 0) } }
        func set(_ cap: Double) { lock.withLock { value = cap } }
    }

    /// The session as its home lists it while it is in E2B.
    private func listing() throws -> SessionSummary {
        try JSONDecoder().decode(SessionSummary.self, from: Data("""
            {"session_uid":"\(uid)","session_id":"\(uid)","cwd":"/work/app","project_label":"app","title":"Settle",
             "lifecycle":"live","link":"attached","last_seq":0,"created_at":"2026-12-21T10:00:00Z",
             "updated_at":"2026-12-21T10:00:00Z","blocked_on":[],"agent":"codex","place":{"at":"E2B","here":false}}
            """.utf8))
    }

    final class Said: @unchecked Sendable {
        private let lock = NSLock()
        private var _lines: [String] = []
        var lines: [String] { lock.withLock { _lines } }
        func add(_ line: String) { lock.withLock { _lines.append(line) } }
    }

    /// A paused sandbox that records a wake and never answers after it.
    struct Paused: SandboxClient {
        let said: Said
        let release = SandboxRelease(version: "0.19.70", image: "image", installer: Data(), versions: Data())
        func checkKey() async throws {}
        func make(name: String, sessionID: String, secret: String, size: SandboxSize) async throws -> ActiveSandbox { fatalError() }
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
}
