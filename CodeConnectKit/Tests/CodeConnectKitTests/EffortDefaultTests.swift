import XCTest

@testable import CodeConnectKit

/// The Default of an effort control, one rule for both apps (`HostedSettings.markedEffort`, `canChooseDefault`).
final class EffortDefaultTests: XCTestCase {
    private func settings(
        efforts: [String], selected: String?, isDefault: Bool = false
    ) -> HostedSettings {
        HostedSettings(
            models: [], modes: [], selectedModel: nil, selectedMode: nil, efforts: efforts.map(EffortChoice.init),
            selectedEffort: selected.map(EffortChoice.init), effortIsDefault: isDefault, modelDisplay: "",
            modelDisplayReported: false, inFlight: false, lastOutcome: nil)
    }

    func testTheLevelMarkedIsTheRunsOwnAndNoneWhileItIsTheAgentsDefault() {
        XCTAssertEqual(settings(efforts: ["low", "high"], selected: "high").markedEffort, "high")
        XCTAssertNil(settings(efforts: ["low", "high"], selected: nil).markedEffort, "the run has none")
        XCTAssertNil(
            settings(efforts: ["low", "high"], selected: "low", isDefault: true).markedEffort,
            "the model's own default, not one the run was set to")
        XCTAssertNil(
            settings(efforts: ["default", "low"], selected: "default").markedEffort, "the level that names the default")
    }

    func testDefaultIsOfferedWhereTheAgentListsItOrAComputerResetsAClaudeCodeOrCodexRun() {
        let plain = settings(efforts: ["low", "high"], selected: "high")
        XCTAssertTrue(plain.canChooseDefault(agent: .claude, computerResets: true))
        XCTAssertTrue(plain.canChooseDefault(agent: .codex, computerResets: true))
        XCTAssertFalse(plain.canChooseDefault(agent: .claude, computerResets: false), "a computer below minor 87")
        XCTAssertFalse(plain.canChooseDefault(agent: .codex, computerResets: false))
        XCTAssertFalse(plain.canChooseDefault(agent: .hermes, computerResets: true), "no reset for another agent")
        XCTAssertFalse(plain.canChooseDefault(agent: nil, computerResets: true))
        let lists = settings(efforts: ["default", "low"], selected: "low")
        XCTAssertTrue(lists.canChooseDefault(agent: .hermes, computerResets: false), "the agent lists a default level")
    }

    func testTheDefaultLevelIsTheWireWord() {
        XCTAssertEqual(EffortScale.defaultLevel, "default")
    }
}
