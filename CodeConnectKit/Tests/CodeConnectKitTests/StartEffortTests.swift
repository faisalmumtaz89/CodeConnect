import XCTest

@testable import CodeConnectKit

@MainActor
final class StartEffortTests: XCTestCase {
    private func levels(_ values: [String]) -> [EffortChoice] { values.map(EffortChoice.init) }

    func testALevelListIsOrderedWeakestFirstWhateverOrderTheAgentSendsIt() {
        let strongestFirst = EffortScale(levels(["max", "xhigh", "high", "medium", "low"]))
        XCTAssertEqual(strongestFirst.steps.map(\.value), ["low", "medium", "high", "xhigh", "max"])
        XCTAssertNil(strongestFirst.auto)
    }

    func testNoneIsTheWeakestAndUltraTheStrongestWithTheDefaultApart() {
        let hermes = EffortScale(
            levels(["minimal", "low", "medium", "high", "xhigh", "max", "default", "none", "ultra"]))
        XCTAssertEqual(
            hermes.steps.map(\.value), ["none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"])
        XCTAssertEqual(hermes.auto?.value, "default")
    }

    func testALevelWithNoRankKeepsItsPlaceAmongTheOthers() {
        let odd = EffortScale(levels(["high", "turbo", "low", "off"]))
        XCTAssertEqual(odd.steps.map(\.value), ["off", "turbo", "low", "high"])
    }

    func testNoneAndOffShareARankAndKeepTheirOrder() {
        XCTAssertEqual(EffortScale(levels(["low", "off", "none"])).steps.map(\.value), ["off", "none", "low"])
    }

    func testTheNamesTheAppsGiveTheLevels() {
        XCTAssertEqual(
            ["none", "off", "minimal", "xhigh", "max", "ultra", "turbo"].map { EffortChoice($0).label },
            ["None", "Off", "Minimal", "Extra high", "Maximum", "Ultra", "turbo"])
    }

    func testAComputerBelowMinor86ListsNoEffortsAndOneAtOrAboveListsThem() throws {
        let old = try JSONDecoder().decode(StartModel.self, from: Data(#"{"value":"opus","label":"Opus"}"#.utf8))
        XCTAssertEqual(old.efforts, [])
        XCTAssertNil(old.defaultEffort)
        let new = try JSONDecoder().decode(
            StartModel.self,
            from: Data(
                #"{"value":"gpt-6","label":"GPT-6","efforts":["low","high"],"default_effort":"low"}"#.utf8))
        XCTAssertEqual(new.efforts, ["low", "high"])
        XCTAssertEqual(new.defaultEffort, "low")
    }

    func testTheEffortMarkedIsTheOneChosenWhileTheModelListsItElseItsOwnDefault() {
        let codex = StartModelChoice(
            agent: .codex, model: "gpt-6", label: "GPT-6", detail: nil, efforts: ["low", "high", "max"],
            defaultEffort: "low")
        XCTAssertEqual(codex.marked(chosen: "max"), "max")
        XCTAssertEqual(codex.marked(chosen: nil), "low", "none chosen: the model's own default")
        XCTAssertEqual(codex.marked(chosen: "ultra"), "low", "an effort the model does not list is none")
        XCTAssertNil(codex.listed("ultra"))
        let claude = StartModelChoice(
            agent: .claude, model: "opus", label: "Opus", detail: nil, efforts: ["low", "max"])
        XCTAssertNil(claude.marked(chosen: nil), "Claude Code names no default, so none is marked")
        let hermes = StartModelChoice(
            agent: .hermes, model: "m", label: "M", detail: nil, efforts: ["low", "default"])
        XCTAssertEqual(hermes.marked(chosen: nil), "default", "an agent's own default level is the default")
        let none = StartModelChoice(agent: .opencode, model: "m", label: "M", detail: nil)
        XCTAssertNil(none.marked(chosen: "high"))
    }

    func testAnotherModelStartsAtItsOwnDefaultSoItClearsTheEffort() {
        let draft = StartDraft()
        let opus = StartModelChoice(agent: .claude, model: "opus", label: "Opus", detail: nil, efforts: ["low", "max"])
        let sonnet = StartModelChoice(agent: .claude, model: "sonnet", label: "Sonnet", detail: nil, efforts: ["low"])
        draft.edit(on: "mac") { $0.model = opus }
        draft.edit(on: "mac") { $0.effort = "max" }
        draft.edit(on: "mac") { $0.model = opus }
        XCTAssertEqual(draft.choices(on: "mac").effort, "max", "the same model keeps it")
        draft.edit(on: "mac") { $0.model = sonnet }
        XCTAssertNil(draft.choices(on: "mac").effort)
    }

    func testAnEffortChangeIsADifferentAskSoAWithdrawnStartIsNotResentWithTheOldOne() {
        func ask(_ effort: String?) -> StartDraft.Ask {
            StartDraft.Ask(
                computerID: "mac", folderPath: "/p", place: nil, agent: .claude, model: "opus", effort: effort,
                message: "go")
        }
        XCTAssertNotEqual(ask("max"), ask(nil))
        XCTAssertEqual(ask("max"), ask("max"))
    }

    func testAStartCarriesItsEffortOnTheWireAndOnlyWhenItNamesOne() throws {
        func wire(_ effort: String?) throws -> [String: Any] {
            let message = ClientMessage.startSession(
                requestID: "r1", path: "/p", agent: "claude", prompt: nil, effort: effort)
            let data = try JSONEncoder().encode(message)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }
        XCTAssertEqual(try wire("max")["effort"] as? String, "max")
        XCTAssertNil(try wire(nil)["effort"])
    }
}
