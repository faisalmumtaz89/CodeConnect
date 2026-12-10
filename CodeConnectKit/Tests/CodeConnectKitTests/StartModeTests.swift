import XCTest

@testable import CodeConnectKit

@MainActor
final class StartModeTests: XCTestCase {
    private let plan = MenuMode(value: "plan", label: "Plan")
    private let bypass = MenuMode(value: "bypassPermissions", label: "Bypass permissions", confirm: true)

    private func decoded(_ json: String) throws -> StartAgentStatus {
        try XCTUnwrap(JSONDecoder().decode(StartAgentStatus.Wire.self, from: Data(json.utf8)).status)
    }

    func testAnAgentListsItsModesAsTheComputerSendsThemAndNoneBelowMinor88() throws {
        let listed = try decoded(
            #"{"agent":"claude","available":true,"modes":[{"value":"plan","label":"Plan"},"#
                + #"{"value":"bypassPermissions","label":"Bypass permissions","confirm":true}]}"#)
        XCTAssertEqual(listed.modes, [plan, bypass])
        let old = try decoded(#"{"agent":"claude","available":true}"#)
        XCTAssertEqual(old.modes, [])
    }

    func testAStartOffersAnAgentsModesOnlyWhereTheComputerTakesThem() throws {
        let service = Keychain.service
        Keychain.service = nil
        defer { Keychain.service = service }
        let model = AppModel()
        model.starter.receive(
            projects: [], agents: [StartAgentStatus(agent: .claude, available: true, detail: nil, models: [], signedIn: true, modes: [plan, bypass])])
        let context = StartContext(model: model)
        for (minor, offered) in [(87, []), (88, [plan, bypass])] as [(UInt32, [MenuMode])] {
            model.connection.simulateCapabilitiesForTesting(Capabilities(), minor: minor)
            XCTAssertEqual(context.modes(.claude), offered, "minor \(minor)")
        }
        XCTAssertEqual(context.modes(.codex), [], "an agent the computer lists no modes for")
    }

    func testAStartKeepsTheModeItNamesWithItsConfirmation() {
        let starter = SessionStarter()
        let project = StartProject(
            path: "/p", name: "p", lastUsed: Date(), lastAgent: nil, gitBranch: nil, exists: true)
        let id = starter.start(project: project, agent: .claude, mode: bypass, prompt: "go", machineName: "Mac")
        XCTAssertEqual(starter.starts[id]?.mode, bypass)
        let none = starter.start(project: project, agent: .claude, prompt: "go", machineName: "Mac")
        XCTAssertNil(starter.starts[none]?.mode)
    }
}
