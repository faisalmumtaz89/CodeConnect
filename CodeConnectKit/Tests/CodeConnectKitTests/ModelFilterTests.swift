import XCTest

@testable import CodeConnectKit

final class ModelFilterTests: XCTestCase {
    /// Every agent's models as a start offers them: the agent's own list, a Default that names no model ahead of it for
    /// an agent whose list has none.
    private let choices: [StartModelChoice] = PickerFixture.agents.flatMap { status -> [StartModelChoice] in
        let listed = status.models.map {
            StartModelChoice(agent: status.agent, model: $0.value, label: $0.label, detail: $0.detail)
        }
        let leading = listed.contains(where: \.isDefault)
            ? [] : [StartModelChoice(agent: status.agent, model: nil, label: "Default", detail: nil)]
        return leading + listed
    }

    func testNoWordsKeepEveryChoiceUnderItsAgentInOrder() {
        let all = ModelFilter.groups(choices, query: "  ")
        XCTAssertEqual(all.map(\.agent), StartAgent.allCases)
        XCTAssertEqual(all.flatMap(\.choices), choices)
        XCTAssertEqual(all.map(\.choices.count), [14, 3, 9, 50, 45, 22, 5, 28, 4])
    }

    func testEveryWordMustBeInLabelModelOrDescriptionInAnyCase() {
        let opus = ModelFilter.groups(choices, query: "  OPUS   5.5 ")
        XCTAssertEqual(opus.map(\.agent), [.claude, .antigravity, .hermes, .omp, .copilot])
        XCTAssertEqual(opus.first?.choices.map(\.model), ["default", "opus"])
        XCTAssertEqual(
            ModelFilter.groups(choices, query: "fastest").map { $0.choices.map(\.model) },
            [["haiku", "claude-haiku-4-5-20251001"]])
        XCTAssertEqual(ModelFilter.groups(choices, query: "qwen-subscription").first?.choices.count, 3)
        XCTAssertEqual(
            ModelFilter.groups(choices, query: "gpt-6 luna").map(\.agent), [.codex, .opencode, .hermes, .copilot])
        XCTAssertEqual(ModelFilter.groups(choices, query: "zzz"), [])
    }

    func testTheAgentsNameFindsEveryChoiceOfThatAgent() {
        let codex = ModelFilter.groups(choices, query: "codex")
        XCTAssertEqual(codex.first { $0.agent == .codex }?.choices.count, 3)
        let claude = ModelFilter.groups(choices, query: "CLAUDE code")
        XCTAssertEqual(claude.first { $0.agent == .claude }?.choices.count, 14)
    }

    func testADefaultThatNamesNoModelMatchesByItsLabel() {
        let codex = ModelFilter.groups(choices, query: "default").first { $0.agent == .codex }
        XCTAssertEqual(codex?.choices.map(\.model), [nil])
    }

    func testARunsOwnModelIsAChoiceOfItsAgentAsItsMenuLists() {
        let own = MenuModel(value: "own-1", label: "Own One", efforts: ["low"], detail: "Its own")
        XCTAssertEqual(
            StartModelChoice(running: .codex, model: own),
            StartModelChoice(agent: .codex, model: "own-1", label: "Own One", detail: "Its own"))
    }

    func testTheFixtureComputerHasTwoAgentsSignedOutWhichAPickerOmits() {
        let signedOut = PickerFixture.agents.filter { $0.signedIn == false }.map(\.agent)
        XCTAssertEqual(signedOut, [.grok, .qwenCode])
        XCTAssertTrue(PickerFixture.agents.filter { $0.signedIn != false }.allSatisfy { $0.available })
        XCTAssertEqual(PickerFixture.agents.count, 9)
    }

    func testPickerFleetGivesEachRunItsAgentsMenus() throws {
        let frames = PickerFixture.frames(now: Date())
        guard case .sessions(let runs)? = frames.dropFirst().first else { return XCTFail("no sessions frame") }
        XCTAssertEqual(runs.map(\.agent.rawValue), PickerFixture.fleet.map(\.agent.rawValue))
        for run in runs {
            let offered = try XCTUnwrap(PickerFixture.agents.first { $0.agent.rawValue == run.agent.rawValue }).models
            XCTAssertEqual(run.menus?.models.map(\.value), offered.map(\.value), run.sessionID)
            XCTAssertNotNil(run.menus?.selectedModel.flatMap { value in offered.first { $0.value == value } }, run.sessionID)
        }
    }
}
