import XCTest

@testable import CodeConnectKit

@MainActor
final class StartEffortTests: XCTestCase {
    private func levels(_ values: [String]) -> [EffortChoice] { values.map(EffortChoice.init) }

    func testALevelListIsOrderedWeakestFirstWhateverOrderTheAgentSendsIt() {
        let strongestFirst = EffortScale(levels(["max", "xhigh", "high", "medium", "low"]))
        XCTAssertEqual(strongestFirst.steps.map(\.value), ["low", "medium", "high", "xhigh", "max"])
    }

    func testNoneIsTheWeakestAndUltraTheStrongestAndTheDefaultLevelIsNoStrength() {
        let hermes = EffortScale(
            levels(["minimal", "low", "medium", "high", "xhigh", "max", "default", "none", "ultra"]))
        XCTAssertEqual(
            hermes.steps.map(\.value), ["none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"])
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

    func testAnEffortIsChosenOnlyWhileTheModelListsIt() {
        let codex = StartModelChoice(
            agent: .codex, model: "gpt-6", label: "GPT-6", detail: nil, efforts: ["low", "high", "max"],
            defaultEffort: "low")
        XCTAssertEqual(codex.listed("max"), "max")
        XCTAssertNil(codex.listed(nil), "none chosen is Default, which sends none")
        XCTAssertNil(codex.listed("ultra"), "an effort the model does not list is none")
        let none = StartModelChoice(agent: .opencode, model: "m", label: "M", detail: nil)
        XCTAssertNil(none.listed("high"))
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

    func testAComputerTakesAStartsEffortFromMinor86AndResetsARunsFromMinor87() {
        let service = Keychain.service
        Keychain.service = nil
        defer { Keychain.service = service }
        let model = AppModel()
        let context = StartContext(model: model)
        for (minor, starts, resets) in [(85, false, false), (86, true, false), (87, true, true)] as [(UInt32, Bool, Bool)] {
            model.connection.simulateCapabilitiesForTesting(Capabilities(), minor: minor)
            XCTAssertEqual(context.takesStartEffort, starts, "minor \(minor)")
            XCTAssertEqual(context.resetsRunEffort, resets, "minor \(minor)")
        }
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

    /// A start carries its permission mode and the person's confirmation of it (minor 88) only when it names them,
    /// so a start that names none is the bytes of a start before 88.
    func testAStartCarriesItsModeAndItsConfirmationOnlyWhenItNamesThem() throws {
        func wire(_ mode: String?, confirmed: Bool) throws -> [String: Any] {
            let message = ClientMessage.startSession(
                requestID: "r1", path: "/p", agent: "codex", prompt: nil, permissionMode: mode, modeConfirmed: confirmed)
            let data = try JSONEncoder().encode(message)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }
        let named = try wire("full-access", confirmed: true)
        XCTAssertEqual(named["permission_mode"] as? String, "full-access")
        XCTAssertEqual(named["mode_confirmed"] as? Bool, true)
        let asking = try wire("plan", confirmed: false)
        XCTAssertEqual(asking["permission_mode"] as? String, "plan")
        XCTAssertNil(asking["mode_confirmed"])
        let none = try wire(nil, confirmed: false)
        XCTAssertNil(none["permission_mode"])
        XCTAssertNil(none["mode_confirmed"])
    }

    func testAComputerTakesAStartModeFromMinor88() {
        let service = Keychain.service
        Keychain.service = nil
        defer { Keychain.service = service }
        let model = AppModel()
        let context = StartContext(model: model)
        for (minor, takes) in [(87, false), (88, true)] as [(UInt32, Bool)] {
            model.connection.simulateCapabilitiesForTesting(Capabilities(), minor: minor)
            XCTAssertEqual(context.takesStartMode, takes, "minor \(minor)")
        }
    }
}
