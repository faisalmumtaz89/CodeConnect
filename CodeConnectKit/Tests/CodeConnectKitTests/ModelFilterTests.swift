import XCTest

@testable import CodeConnectKit

final class ModelFilterTests: XCTestCase {
    private let agents = PickerFixture.agents

    func testPickerWireHoldsEveryAgentsWholeList() {
        XCTAssertEqual(agents.map(\.agent), StartAgent.allCases)
        XCTAssertTrue(agents.allSatisfy { $0.available && $0.signedIn == true })
        XCTAssertEqual(
            ModelFilter.counts(agents, query: ""),
            [.claude: 14, .codex: 2, .antigravity: 8, .opencode: 49, .hermes: 44, .omp: 21, .grok: 4, .copilot: 27,
             .qwenCode: 3])
        XCTAssertEqual(agents.map(\.models.count).reduce(0, +), 172)
        XCTAssertEqual(agents.first?.models.first?.detail, "Opus 5.5 · Best for everyday, complex tasks")
        XCTAssertFalse(PickerFixture.agentsJSON.contains("@"))
    }

    func testEveryWordMustMatchLabelValueOrDetailInAnyCase() {
        let opus = ModelFilter.groups(agents, query: "  OPUS   5.5 ")
        XCTAssertEqual(opus.map(\.agent), [.claude, .antigravity, .hermes, .omp, .copilot])
        XCTAssertEqual(opus.first?.models.map(\.value), ["default", "opus"])
        XCTAssertEqual(
            ModelFilter.groups(agents, query: "fastest").map { $0.models.map(\.value) },
            [["haiku", "claude-haiku-4-5-20251001"]])
        XCTAssertEqual(ModelFilter.groups(agents, query: "qwen-subscription").first?.models.count, 3)
        XCTAssertEqual(
            ModelFilter.counts(agents, query: "gpt-6 luna"),
            [.claude: 0, .codex: 1, .antigravity: 0, .opencode: 3, .hermes: 2, .omp: 0, .grok: 0, .copilot: 1,
             .qwenCode: 0])
        XCTAssertEqual(ModelFilter.groups(agents, query: "zzz"), [])
    }

    func testAnAgentNarrowsTheSearchToItsOwnModels() {
        XCTAssertEqual(
            ModelFilter.groups(agents, query: "opus 5.5", agent: .copilot),
            [ModelMatches(agent: .copilot, models: agents.first { $0.agent == .copilot }!.models.filter {
                $0.value == "claude-opus-5.5"
            })])
        XCTAssertEqual(ModelFilter.groups(agents, query: "", agent: .grok).first?.models.count, 4)
        XCTAssertEqual(ModelFilter.groups(agents, query: "grok", agent: .claude), [])
    }

    func testPickerFleetGivesEachRunItsAgentsMenus() throws {
        let frames = PickerFixture.frames(now: Date())
        guard case .sessions(let runs)? = frames.dropFirst().first else { return XCTFail("no sessions frame") }
        XCTAssertEqual(runs.map(\.agent.rawValue), PickerFixture.runs.map(\.agent.rawValue))
        for run in runs {
            let offered = try XCTUnwrap(agents.first { $0.agent.rawValue == run.agent.rawValue }).models
            XCTAssertEqual(run.menus?.models.map(\.value), offered.map(\.value), run.sessionID)
            XCTAssertNotNil(run.menus?.selectedModel.flatMap { value in offered.first { $0.value == value } }, run.sessionID)
        }
        XCTAssertEqual(frames.count, 2 + 17 + 5 + 3 * 7)
        let diff = UnifiedDiff.parse(PickerFixture.diffText)
        XCTAssertEqual([diff.additions, diff.deletions], [8, 2])
    }
}
