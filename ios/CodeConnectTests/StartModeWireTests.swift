import XCTest

@testable import CodeConnect
@testable import CodeConnectKit

/// **A start the phone sends names the permission mode the person chose, and confirms it when the agent's list marks it
/// `confirm`** (minor 88): the bytes of the send, not the screen that led to it.
@MainActor
final class StartModeWireTests: XCTestCase {
    private final class Sent {
        var sent: [ClientMessage] = []
    }

    private func model() throws -> (AppModel, Sent) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("start-mode-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(
            cache: EventCache(root: root),
            codexSpentLedger: CodexSpentLedger(defaults: UserDefaults(suiteName: "cc.tests.\(UUID().uuidString)")!))
        model.connection.simulateConnectedForTesting()
        model.connection.simulateCapabilitiesForTesting(Capabilities(), minor: 88)
        let wire = Sent()
        model.connection.sendStub = { message in MainActor.assumeIsolated { wire.sent.append(message) } }
        addTeardownBlock { @MainActor in model.scenePhaseChanged(to: .background) }
        return (model, wire)
    }

    private func sentStart(_ mode: MenuMode?) async throws -> [String: Any] {
        let (model, wire) = try model()
        let project = StartProject(
            path: "/p", name: "p", lastUsed: Date(), lastAgent: nil, gitBranch: nil, exists: true)
        _ = model.startSession(project, agent: .claude, mode: mode, prompt: "go")
        for _ in 0..<5 { await Task.yield() }
        let message = try XCTUnwrap(wire.sent.first { if case .startSession = $0 { true } else { false } })
        return try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(message)) as? [String: Any])
    }

    /// A start from the app's flow names the agent's starting mode when none is chosen, and needs no confirmation for it.
    func testAStartThatChoosesNoModeSendsTheAgentsStartingMode() async throws {
        let (model, wire) = try model()
        model.starter.receive(
            projects: [],
            agents: [
                StartAgentStatus(
                    agent: .claude, available: true, detail: nil, models: [], signedIn: true,
                    modes: [
                        MenuMode(value: "default", label: "Ask before edits"), MenuMode(value: "plan", label: "Plan"),
                        MenuMode(value: "bypassPermissions", label: "Bypass permissions", confirm: true),
                    ])
            ])
        let project = StartProject(
            path: "/p", name: "p", lastUsed: Date(), lastAgent: nil, gitBranch: nil, exists: true)
        _ = StartContext(model: model).start(project, agent: .claude)
        for _ in 0..<5 { await Task.yield() }
        let message = try XCTUnwrap(wire.sent.first { if case .startSession = $0 { true } else { false } })
        let sent = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(message)) as? [String: Any])
        XCTAssertEqual(sent["permission_mode"] as? String, "default")
        XCTAssertNil(sent["mode_confirmed"])
    }

    func testAModeThatAsksFirstIsSentAndNeedsNoConfirmation() async throws {
        let sent = try await sentStart(MenuMode(value: "plan", label: "Plan"))
        XCTAssertEqual(sent["permission_mode"] as? String, "plan")
        XCTAssertNil(sent["mode_confirmed"])
    }

    func testAModeTheListMarksConfirmIsSentConfirmed() async throws {
        let sent = try await sentStart(MenuMode(value: "bypassPermissions", label: "Bypass permissions", confirm: true))
        XCTAssertEqual(sent["permission_mode"] as? String, "bypassPermissions")
        XCTAssertEqual(sent["mode_confirmed"] as? Bool, true)
    }

    func testAStartThatNamesNoModeSendsNone() async throws {
        let sent = try await sentStart(nil)
        XCTAssertNil(sent["permission_mode"])
        XCTAssertNil(sent["mode_confirmed"])
    }
}
