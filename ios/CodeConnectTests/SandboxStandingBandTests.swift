import SwiftUI
import XCTest

@testable import CodeConnect
@testable import CodeConnectKit

@MainActor
final class SandboxStandingBandTests: XCTestCase {
    private let uid = "01K8N0AAAAAAAAAAAAAAAAAAAA"

    private struct Client: SandboxClient {
        let release = SandboxRelease(version: "0.0.0", image: "image", installer: Data(), versions: Data())
        func active(_ id: String) -> ActiveSandbox {
            let url = URL(string: "https://sandbox.example.test")!
            return ActiveSandbox(id: id, address: url, headers: [:], commandURL: url, commandHeaders: [:], timerSeconds: 3600)
        }
        func checkKey() async throws {}
        func make(name: String, sessionID: String, secret: String, size: SandboxSize) async throws -> ActiveSandbox { active("sbx-1") }
        func wake(_ id: String) async throws -> ActiveSandbox { active(id) }
        func pause(_ id: String) async throws {}
        func setTimer(_ box: ActiveSandbox) async throws {}
        func command(_ script: String, in box: ActiveSandbox) async throws -> String { try await Task.sleep(for: .seconds(600)); return "" }
        func startCCD(in box: ActiveSandbox, sessionID: String, secret: String, root: String?) async throws {}
        func list() async throws -> [SandboxListing] { [SandboxListing(id: "sbx-1", name: "cc-u", state: "running")] }
        func delete(_ id: String) async throws {}
    }

    private typealias SetAccessibilityEnabled = @convention(c) (Int32) -> Void

    private func setAccessibility(_ enabled: Bool) throws {
        let library = try XCTUnwrap(dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW))
        unsafeBitCast(try XCTUnwrap(dlsym(library, "_AXSApplicationAccessibilitySetEnabled")), to: SetAccessibilityEnabled.self)(enabled ? 1 : 0)
    }

    private func press(_ label: String, in object: NSObject, depth: Int = 0) -> Bool {
        guard depth < 60 else { return false }
        if object.isAccessibilityElement, object.accessibilityLabel == label { return object.accessibilityActivate() }
        var children = (object as? UIView)?.subviews as [NSObject]? ?? []
        let count = object.accessibilityElementCount()
        if count != NSNotFound { children += (0..<max(0, count)).compactMap { object.accessibilityElement(at: $0) as? NSObject } }
        return children.contains { press(label, in: $0, depth: depth + 1) }
    }

    private func until(_ done: () -> Bool) async throws {
        for _ in 0..<250 where !done() { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(done())
    }

    /// **The window that allows Claude for another year outlasts the band that opened it**: the sandbox's link drops while
    /// the person approves, the band goes and comes back, and the approval goes on. Must-fail: a window hung on the band
    /// closes with it, and the approval is cancelled.
    func testTheApprovalOutlastsTheBand() async throws {
        let service = Keychain.service
        Keychain.service = nil
        defer { Keychain.service = service }
        let pairing = PairingStore(ephemeral: true)
        pairing.save(DaemonEndpoint(host: "lumen.tail1234.ts.net", port: 8787, credential: .token("t"), useTLS: false))
        let machines = Machines(
            pairing: pairing, cache: EventCache(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)),
            settings: AppSettings(defaults: UserDefaults(suiteName: UUID().uuidString)!))
        let home = machines.models[0]
        home.connection.simulateConnectedForTesting()
        home.connection.simulateCapabilitiesForTesting(
            Capabilities(canApproveReliably: true, sendText: true, extra: ["session_uid": .bool(true)]), minor: Wire.sandboxStartMinor)
        var started: [String] = [], cancelled: [String] = []
        home.connection.sendStub = { [weak home] message in
            switch message {
            case .signInAccount(let id, "acct", true, Wire.sandboxesMethod): started.append(id)
            case .cancelAccountLogin(let id): cancelled.append(id)
            case .signInSandbox(let id, _, _):
                Task { @MainActor in
                    home?.connection.injectForTesting(
                        .moveState(MoveState(moveID: id, stage: .failed, reason: "Allow it.", allowAccount: "acct")))
                }
            default: break
            }
        }
        home.connection.injectForTesting(.sessions([try JSONDecoder().decode(SessionSummary.self, from: Data("""
            {"session_uid":"\(uid)","session_id":"\(uid)","cwd":"/work/app","project_label":"app","title":"t",
             "lifecycle":"live","link":"attached","last_seq":0,"created_at":"2026-12-14T10:00:00Z",
             "updated_at":"2026-12-14T10:00:00Z","blocked_on":[],"agent":"claude","git_branch":"main","place":{"at":"E2B","here":false}}
            """.utf8))]))
        home.connection.injectForTesting(try JSONDecoder().decode(ServerMessage.self, from: Data("""
            {"type":"accounts","active":[{"agent":"claude","account_id":"acct"}],"accounts":[{"id":"acct","agent":"claude","label":"a","signed_in":true}]}
            """.utf8)))
        let held = try XCTUnwrap(machines.holdSandbox(session: uid))
        defer { held.connection.stop() }
        held.connection.startSandbox(
            SandboxRecord(provider: .e2b, id: "sbx-1", size: SandboxSize(), sessionID: uid, home: "lumen", secret: "s"),
            client: Client(), wake: true, budget: { SandboxBudget(used: 0) }, keepQuietAt: { _ in })
        try await until {
            held.connection.simulateConnectedForTesting()
            return held.connection.sandboxReach != nil
        }
        held.connection.simulateSandboxForTesting()
        func expires() {
            held.connection.simulateConnectedForTesting()
            held.connection.injectForTesting(.sandboxSignIn(SandboxSignInState(agent: "claude", step: .expired)))
        }
        expires()
        try await until { machines.standing(session: uid)?.signIn == .allow(account: "acct") }

        try setAccessibility(true)
        defer { try? setAccessibility(false) }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let host = Host(
            SandboxStandingBand(session: uid).environment(machines).ccConfirmationHost(), scene: scene, size: scene.screen.bounds.size)
        defer { host.dismantle() }
        var open: Bool { host.view.window?.rootViewController?.presentedViewController != nil }
        try await until { press(SandboxStateWords.allowAgain, in: host.view) }
        try await until { open && started.count == 1 }
        home.connection.injectForTesting(.accountLoginStarted(
            requestID: started[0], link: URL(string: "https://example.test/x")!, needsCode: true, hint: "", userCode: nil))

        held.connection.simulateDisconnectForTesting()
        try await until { machines.standing(session: uid) == nil }
        try await Task.sleep(for: .seconds(1))
        expires()
        try await until { machines.standing(session: uid)?.signIn == .allow(account: "acct") }
        try await Task.sleep(for: .seconds(1))
        XCTAssertTrue(open)
        XCTAssertEqual(started.count, 1)
        XCTAssertEqual(cancelled, [])
    }
}
