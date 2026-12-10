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

    func testAModeIsItsAgentsAndSurvivesTheChoiceOfAnotherModelOfIt() {
        let draft = StartDraft()
        let sonnet = StartModelChoice(agent: .claude, model: "sonnet", label: "Sonnet", detail: nil)
        let codex = StartModelChoice(agent: .codex, model: nil, label: "Default", detail: nil)
        draft.edit(on: "mac") { $0.mode = ChosenMode(plan, for: .claude) }
        draft.edit(on: "mac") { $0.model = sonnet }
        XCTAssertEqual(draft.choices(on: "mac").mode?.for(.claude), plan, "a model of the same agent keeps it")
        draft.edit(on: "mac") { $0.model = codex }
        XCTAssertNil(draft.choices(on: "mac").mode?.for(.codex), "Codex has its own mode, though it lists a Plan too")
    }

    func testAModeChangeIsADifferentAskSoAWithdrawnStartIsNotResentWithTheOldOne() {
        func ask(_ mode: MenuMode?) -> StartDraft.Ask {
            StartDraft.Ask(
                computerID: "mac", folderPath: "/p", place: nil, agent: .claude, model: "opus", mode: mode, message: "go")
        }
        XCTAssertNotEqual(ask(plan), ask(nil))
        XCTAssertEqual(ask(plan), ask(plan))
    }

    /// What the screen shows is what the agent runs in: a start that chooses no mode names the agent's starting mode, the
    /// first of its list, and one whose first mode asks first names none, as it is never sent unconfirmed.
    func testAStartNamesTheModeItsScreenShowsEvenWhenNoneIsChosen() {
        let service = Keychain.service
        Keychain.service = nil
        defer { Keychain.service = service }
        let model = AppModel()
        let ask = MenuMode(value: "default", label: "Ask before edits")
        model.starter.receive(
            projects: [],
            agents: [
                StartAgentStatus(agent: .claude, available: true, detail: nil, models: [], signedIn: true, modes: [ask, plan, bypass]),
                StartAgentStatus(agent: .codex, available: true, detail: nil, models: [], signedIn: true, modes: [bypass, plan]),
            ])
        let context = StartContext(model: model)
        let project = StartProject(
            path: "/p", name: "p", lastUsed: Date(), lastAgent: nil, gitBranch: nil, exists: true)
        func mode(_ minor: UInt32, _ agent: StartAgent, chosen: MenuMode? = nil) -> MenuMode? {
            model.connection.simulateCapabilitiesForTesting(Capabilities(), minor: minor)
            let id = context.start(project, agent: agent, mode: chosen, prompt: "go")
            return model.starter.starts[id]?.mode
        }
        XCTAssertEqual(mode(88, .claude), ask, "none chosen: the agent's starting mode")
        XCTAssertEqual(mode(88, .claude, chosen: plan), plan, "a chosen mode is the one named")
        XCTAssertNil(mode(88, .codex), "a first mode that asks first is never named unconfirmed")
        XCTAssertNil(mode(87, .claude), "a computer below minor 88 is unchanged")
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
