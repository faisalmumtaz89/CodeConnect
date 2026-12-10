import XCTest

@testable import CodeConnectKit

/// The Default of an effort control, one rule for both apps (`HostedSettings.markedEffort`, `canChooseDefault`).
final class EffortDefaultTests: XCTestCase {
    private func settings(
        efforts: [String], selected: String?, isDefault: Bool = false, model: MenuModel? = nil
    ) -> HostedSettings {
        HostedSettings(
            models: [], modes: [], selectedModel: model, selectedMode: nil, inPlan: false, efforts: efforts.map(EffortChoice.init),
            selectedEffort: selected.map(EffortChoice.init), effortIsDefault: isDefault, modelDisplay: "",
            modelDisplayReported: false, inFlight: false, lastOutcome: nil)
    }

    private func menu(_ model: StartModel) -> MenuModel {
        MenuModel(
            value: model.value, label: model.label, efforts: model.efforts, detail: model.detail,
            defaultEffort: model.defaultEffort)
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

    func testDefaultNamesTheLevelTheModelStartsAtWhenTheWireGivesOneItLists() {
        XCTAssertEqual(EffortScale.defaultLabel(level: "medium", listed: ["low", "medium"]), "Default · Medium")
        XCTAssertEqual(EffortScale.defaultLabel(level: "xhigh", listed: ["xhigh"]), "Default · Extra high")
        XCTAssertEqual(EffortScale.defaultLabel(level: nil, listed: ["low", "medium"]), "Default")
        XCTAssertEqual(EffortScale.defaultLabel(level: "medium", listed: ["low", "high"]), "Default", "one it does not list")
    }

    func testAStartsAndARunsDefaultAreWordedAlike() {
        let codex = PickerFixture.agents.first { $0.agent == .codex }?.models ?? []
        XCTAssertFalse(codex.isEmpty)
        for model in codex {
            let choice = StartModelChoice(
                agent: .codex, model: model.value, label: model.label, detail: model.detail, efforts: model.efforts,
                defaultEffort: model.defaultEffort)
            XCTAssertEqual(choice.defaultEffortLabel, "Default · Medium", model.value)
            let run = settings(efforts: model.efforts, selected: nil, model: menu(model))
            XCTAssertEqual(run.defaultEffortLabel, choice.defaultEffortLabel, "the same words in a session")
        }
        let claude = PickerFixture.agents.first { $0.agent == .claude }?.models ?? []
        XCTAssertFalse(claude.isEmpty)
        for model in claude {
            let run = settings(efforts: model.efforts, selected: nil, model: menu(model))
            XCTAssertEqual(run.defaultEffortLabel, "Default", "Claude Code's wire names no default level")
        }
        XCTAssertEqual(settings(efforts: [], selected: nil).defaultEffortLabel, "Default", "no model selected")
    }

    func testTheDefaultLevelIsTheWireWord() {
        XCTAssertEqual(EffortScale.defaultLevel, "default")
    }
}
