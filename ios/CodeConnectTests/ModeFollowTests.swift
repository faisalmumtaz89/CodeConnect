import XCTest

@testable import CodeConnect
@testable import CodeConnectKit

/// **Decisions 214/215 follow-up: the Settings sheet's selection follows the open run's events, not the
/// periodic fleet poll.** A fact-bearing event — a permission-mode change, a model receipt, an effort
/// notice — newer than the list triggers a `sessions` ask the moment the fact exists, so the daemon's
/// resolved selection is pulled and the sheet's check moves at once, whether the event lands before or
/// after the setting's reply, with no race. The model's checked row stays the daemon's `menus.selected_model`
/// — never the receipt's full-id text in `summary.model` ("sonnet (claude-sonnet-5-5)"), the merges-108/109
/// escape. Today's code reads only the poll's summary, so the check lags several seconds (app-qa, 7599ead8);
/// each test here must-fails on that code.
@MainActor
final class ModeFollowTests: XCTestCase {

    private let key = "01K1B3XQ8ZC0DE5FGH7JKMNPQR"

    // MARK: Fixtures

    private func wire(_ name: String) throws -> [String: JSONValue] {
        let url = try XCTUnwrap(Bundle(for: type(of: self)).url(forResource: name, withExtension: "json"))
        return try XCTUnwrap(try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url)).objectValue)
    }

    private func liveObject() throws -> [String: Any] {
        try JSONSerialization.jsonObject(
            with: Data(try XCTUnwrap(try wire("minor-39-wire")["session_hosted_live"]).canonicalJSONString.utf8))
            as! [String: Any]
    }

    private func summary(_ object: [String: Any]) throws -> SessionSummary {
        try JSONDecoder().decode(SessionSummary.self, from: JSONSerialization.data(withJSONObject: object))
    }

    private func decoded(_ value: JSONValue) throws -> SessionSummary {
        try JSONDecoder().decode(SessionSummary.self, from: Data(value.canonicalJSONString.utf8))
    }

    private func event(_ json: String) throws -> Event {
        try JSONDecoder().decode(Event.self, from: Data(json.utf8))
    }

    // MARK: Per-fact shapes (daemon-emitted)

    // Mode: plan -> bypassPermissions, via a transcript_permission-mode event; the after-summary is the
    // daemon's own bypass summary (minor-40), same run key.
    private func modeInitial() throws -> SessionSummary {
        try decoded(try XCTUnwrap(try wire("minor-39-wire")["session_hosted_live"]))
    }
    private func modeAfter() throws -> SessionSummary {
        try decoded(try XCTUnwrap(try wire("minor-40-wire")["session_hosted_started_in_bypass"]))
    }
    private let modeEventJSON = #"{"seq":200,"session_uid":"01K1B3XQ8ZC0DE5FGH7JKMNPQR","session_id":"01K1B3XQ8ZC0DE5FGH7JKMNPQR","ts":"2026-11-13T12:30:00.000Z","kind":"transcript_permission-mode","payload":{"permissionMode":"bypassPermissions"},"source":"sdk"}"#

    // Model: menus.selected_model default -> sonnet, via a model receipt. summary.model.value stays the
    // receipt's full id throughout, so a pass proves the checked row is the menu's selected_model, never
    // that text.
    private func modelInitial() throws -> SessionSummary {
        var o = try liveObject()
        var menus = o["menus"] as! [String: Any]
        menus["selected_model"] = "default"
        o["menus"] = menus
        return try summary(o)
    }
    private func modelAfter() throws -> SessionSummary {
        var o = try liveObject()
        var menus = o["menus"] as! [String: Any]
        menus["selected_model"] = "sonnet"
        o["menus"] = menus
        return try summary(o)
    }
    private let modelEventJSON = #"{"seq":200,"session_uid":"01K1B3XQ8ZC0DE5FGH7JKMNPQR","session_id":"01K1B3XQ8ZC0DE5FGH7JKMNPQR","ts":"2026-11-13T12:30:00.000Z","kind":"user_message","payload":{"message":{"content":"<local-command-stdout>Set model to `claude-sonnet-5-5`</local-command-stdout>"}},"source":"sdk"}"#

    // Effort: high -> low, via an effort notice.
    private func effortInitial() throws -> SessionSummary {
        try decoded(try XCTUnwrap(try wire("minor-39-wire")["session_hosted_live"]))
    }
    private func effortAfter() throws -> SessionSummary {
        var o = try liveObject()
        var fact = o["effort"] as! [String: Any]
        fact["value"] = "low"
        fact["seq"] = (fact["seq"] as! Int) + 10
        o["effort"] = fact
        return try summary(o)
    }
    private let effortEventJSON = #"{"seq":200,"session_uid":"01K1B3XQ8ZC0DE5FGH7JKMNPQR","session_id":"01K1B3XQ8ZC0DE5FGH7JKMNPQR","ts":"2026-11-13T12:30:00.000Z","kind":"user_message","payload":{"message":{"content":"<local-command-stdout>Set effort level to low (this session only): Quick</local-command-stdout>"}},"source":"sdk"}"#

    // MARK: Harness

    private func settle(_ model: AppModel) async {
        for _ in 0..<5 {
            for state in model.statesForTesting.values { await state.settleForTesting() }
            for _ in 0..<20 { await Task.yield() }
        }
    }

    /// A model holding `initial`, whose stub — armed only after the initial list has landed — serves
    /// `after` on ANY `sessions` ask (the event-triggered pull) and applies ANY set*. The sheet's new
    /// selection can therefore come only from a fresh ask, never from the setting reply alone.
    private func live(initial: SessionSummary, after: SessionSummary) async throws -> AppModel {
        let caps = try JSONDecoder().decode(
            Capabilities.self,
            from: Data(try XCTUnwrap(try wire("minor-39-wire")["hello_ack_capabilities"]).canonicalJSONString.utf8))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("mf-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(
            cache: EventCache(root: root),
            codexSpentLedger: CodexSpentLedger(defaults: UserDefaults(suiteName: "cc.tests.\(UUID().uuidString)")!))
        model.connection.simulateConnectedForTesting()
        model.connection.simulateCapabilitiesForTesting(caps, minor: 39)
        model.connection.sendStub = { _ in }
        addTeardownBlock { @MainActor in model.scenePhaseChanged(to: .background) }
        model.refreshFleet()
        model.connection.injectForTesting(.sessions([initial]))
        await settle(model)
        model.connection.sendStub = { [weak model] message in
            switch message {
            case .sessions:
                model?.connection.injectForTesting(.sessions([after]))
            case .setMode(let session, let request, _, _):
                model?.connection.injectForTesting(
                    .settingResult(sessionID: session, requestID: request, result: .applied(applies: .now)))
            case .setModel(let session, let request, _, _):
                model?.connection.injectForTesting(
                    .settingResult(sessionID: session, requestID: request, result: .applied(applies: .now)))
            default:
                break
            }
        }
        return model
    }

    private func selectedMode(_ model: AppModel) -> String? {
        if case .hostedLive(let s) = model.runSettings(for: key) { return s.selectedMode?.value }
        return nil
    }
    private func selectedModel(_ model: AppModel) -> String? {
        if case .hostedLive(let s) = model.runSettings(for: key) { return s.selectedModel?.value }
        return nil
    }
    private func selectedEffort(_ model: AppModel) -> String? {
        if case .hostedLive(let s) = model.runSettings(for: key) { return s.selectedEffort?.value }
        return nil
    }

    // MARK: Mode

    func testModeCheckFollowsAFactEventBeforeTheReply() async throws {
        let model = try await live(initial: try modeInitial(), after: try modeAfter())
        model.connection.injectForTesting(.event(try event(modeEventJSON)))
        await settle(model)
        XCTAssertEqual(selectedMode(model), "bypassPermissions", "the mode event moves the check")
        _ = await model.setMode(for: key, modeValue: "bypassPermissions", confirmed: true)
        XCTAssertEqual(selectedMode(model), "bypassPermissions")
    }

    func testModeCheckFollowsAFactEventAfterTheReply() async throws {
        let model = try await live(initial: try modeInitial(), after: try modeAfter())
        _ = await model.setMode(for: key, modeValue: "bypassPermissions", confirmed: true)
        XCTAssertEqual(selectedMode(model), "plan", "the reply alone does not move the check")
        model.connection.injectForTesting(.event(try event(modeEventJSON)))
        await settle(model)
        XCTAssertEqual(selectedMode(model), "bypassPermissions", "the later mode event moves it")
    }

    // MARK: Mode of an ACP run (the frames the daemon emits for an OpenCode run put in Full Access mid-turn)

    private func acpWire(_ name: String) throws -> JSONValue {
        try XCTUnwrap(try wire("acp-mode-switch-wire")[name])
    }
    private func acpSummary(_ name: String) throws -> SessionSummary { try decoded(try acpWire(name)) }
    private func acpEvent(_ name: String) throws -> Event {
        try event(try XCTUnwrap(try acpWire(name).objectValue?["event"]).canonicalJSONString)
    }

    /// An ACP agent reports its run's mode as an `acp_settings` event; the apps draw the mode chip from the list's
    /// fact, and the daemon sends a list only when asked, so the report must ask for it, as a Claude run's mode event
    /// does. Without that the chip kept the old mode until the next timed refresh (measured on the real app: 9 to 13 s
    /// after the daemon had the new mode).
    func testAnAcpRunsModeCheckFollowsItsReportBeforeTheReply() async throws {
        let model = try await live(initial: try acpSummary("session_asking"), after: try acpSummary("session_full_access"))
        XCTAssertEqual(selectedMode(model), "build")
        model.connection.injectForTesting(.event(try acpEvent("event_full_access")))
        await settle(model)
        XCTAssertEqual(selectedMode(model), "full-access", "the report moves the check")
        _ = await model.setMode(for: key, modeValue: "full-access", confirmed: true)
        XCTAssertEqual(selectedMode(model), "full-access")
    }

    func testAnAcpRunsModeCheckFollowsItsReportAfterTheReply() async throws {
        let model = try await live(initial: try acpSummary("session_asking"), after: try acpSummary("session_full_access"))
        _ = await model.setMode(for: key, modeValue: "full-access", confirmed: true)
        XCTAssertEqual(selectedMode(model), "build", "the reply alone does not move the check")
        model.connection.injectForTesting(.event(try acpEvent("event_full_access")))
        await settle(model)
        XCTAssertEqual(selectedMode(model), "full-access", "the later report moves it")
    }

    /// And back: the report of the asking mode moves the check off Full Access.
    func testAnAcpRunsModeCheckFollowsItsReportBackToTheAskingMode() async throws {
        let model = try await live(initial: try acpSummary("session_full_access"), after: try acpSummary("session_asking_again"))
        XCTAssertEqual(selectedMode(model), "full-access")
        model.connection.injectForTesting(.event(try acpEvent("event_asking_again")))
        await settle(model)
        XCTAssertEqual(selectedMode(model), "build", "the report moves the check back")
    }

    /// An agent's report that names no mode (its model or effort alone) is no reason to ask: no poll storm.
    func testAnAcpReportWithoutAModeCausesNoFleetAsk() async throws {
        let model = try await live(initial: try acpSummary("session_asking"), after: try acpSummary("session_full_access"))
        var asks = 0
        model.connection.sendStub = { message in if case .sessions = message { asks += 1 } }
        let json = #"{"seq":300,"session_uid":"01K1B3XQ8ZC0DE5FGH7JKMNPQR","session_id":"01K1B3XQ8ZC0DE5FGH7JKMNPQR","ts":"2026-11-15T09:00:00.000Z","kind":"acp_settings","payload":{"effort":"low"},"source":"acp"}"#
        model.connection.injectForTesting(.event(try event(json)))
        await settle(model)
        XCTAssertEqual(asks, 0, "a report without a mode causes no fleet ask")
    }

    // MARK: Mode of a Codex run (the settings reports a real Codex run on ccvm gave when it was put in Full Access)

    /// A Codex run's mode is the one its settings report names: the report is filed as the run's mode fact, which only
    /// the list carries to the apps, so a report that names a mode must ask for the list. Without that the chip kept
    /// the old mode until the next timed refresh (measured on the combined app on ccvm: 7 to 13 s after the daemon had
    /// the new mode, in every one of six switches).
    private func codexReport(_ index: Int, seq: Int) throws -> Event {
        let url = try XCTUnwrap(
            Bundle(for: type(of: self)).url(forResource: "codex-plan-after-full-access-wire", withExtension: "json"))
        let file = try XCTUnwrap(try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url)).objectValue)
        var object = try XCTUnwrap(
            try JSONSerialization.jsonObject(
                with: Data(try XCTUnwrap(file["codex_settings_events"]?.arrayValue?[index]).canonicalJSONString.utf8))
                as? [String: Any])
        object["session_uid"] = key
        object["session_id"] = key
        object["seq"] = seq
        return try JSONDecoder().decode(Event.self, from: JSONSerialization.data(withJSONObject: object))
    }

    func testACodexRunsSettingsReportThatNamesAModeAsksForTheList() async throws {
        let model = try await live(initial: try summary(liveObject()), after: try summary(liveObject()))
        var asks = 0
        model.connection.sendStub = { message in if case .sessions = message { asks += 1 } }
        model.connection.injectForTesting(.event(try codexReport(1, seq: 900)))
        await settle(model)
        XCTAssertGreaterThan(asks, 0, "a Codex settings report that names the run's mode asks for the list")
    }

    /// A report that names no mode (the model or effort alone) is no reason to ask: no poll storm.
    func testACodexReportWithoutAModeCausesNoFleetAsk() async throws {
        let model = try await live(initial: try summary(liveObject()), after: try summary(liveObject()))
        var asks = 0
        model.connection.sendStub = { message in if case .sessions = message { asks += 1 } }
        let json = #"{"seq":901,"session_uid":"01K1B3XQ8ZC0DE5FGH7JKMNPQR","session_id":"01K1B3XQ8ZC0DE5FGH7JKMNPQR","ts":"2026-11-15T09:00:00.000Z","kind":"codex_settings","payload":{"model":"gpt-6-luna","effort":"low"},"source":"codex"}"#
        model.connection.injectForTesting(.event(try event(json)))
        await settle(model)
        XCTAssertEqual(asks, 0, "a report without a mode causes no fleet ask")
    }

    // MARK: Model (receipt-shaped; merges 108/109)

    func testModelCheckFollowsTheDaemonSelectionBeforeTheReply() async throws {
        let model = try await live(initial: try modelInitial(), after: try modelAfter())
        model.connection.injectForTesting(.event(try event(modelEventJSON)))
        await settle(model)
        XCTAssertEqual(
            selectedModel(model), "sonnet",
            "the check follows the daemon's selected_model, not the receipt's full-id text")
        _ = await model.setModel(for: key, modelValue: "sonnet")
        XCTAssertEqual(selectedModel(model), "sonnet")
    }

    func testModelCheckFollowsTheDaemonSelectionAfterTheReply() async throws {
        let model = try await live(initial: try modelInitial(), after: try modelAfter())
        _ = await model.setModel(for: key, modelValue: "sonnet")
        XCTAssertEqual(selectedModel(model), "default", "the reply alone does not move the check")
        model.connection.injectForTesting(.event(try event(modelEventJSON)))
        await settle(model)
        XCTAssertEqual(selectedModel(model), "sonnet", "the model receipt moves it to the daemon's row")
    }

    // MARK: Effort

    func testEffortCheckFollowsAFactEventBeforeTheReply() async throws {
        let model = try await live(initial: try effortInitial(), after: try effortAfter())
        model.connection.injectForTesting(.event(try event(effortEventJSON)))
        await settle(model)
        XCTAssertEqual(selectedEffort(model), "low", "the effort notice moves the check")
        _ = await model.setEffort(for: key, effortValue: "low")
        XCTAssertEqual(selectedEffort(model), "low")
    }

    func testEffortCheckFollowsAFactEventAfterTheReply() async throws {
        let model = try await live(initial: try effortInitial(), after: try effortAfter())
        _ = await model.setEffort(for: key, effortValue: "low")
        XCTAssertEqual(selectedEffort(model), "high", "the reply alone does not move the check")
        model.connection.injectForTesting(.event(try event(effortEventJSON)))
        await settle(model)
        XCTAssertEqual(selectedEffort(model), "low", "the later effort notice moves it")
    }

    // MARK: No poll storm on ordinary turn inits

    /// A run's ordinary turn inits — each a `session_start` carrying the current model — must trigger NO
    /// fleet ask. The model fact is read off session_start too, but that is the turn's init, not a change;
    /// asking on each would be a poll storm during a streaming turn. The model arm of the trigger excludes
    /// session_start, so only a /model receipt (a `.userMessage`) pulls. Must-fails the un-narrowed trigger.
    func testOrdinaryTurnInitsCauseNoFleetAsk() async throws {
        let model = try await live(initial: try modeInitial(), after: try modeAfter())
        var asks = 0
        model.connection.sendStub = { message in if case .sessions = message { asks += 1 } }
        for seq in [300, 400, 500] {
            let json = #"{"seq":\#(seq),"session_uid":"01K1B3XQ8ZC0DE5FGH7JKMNPQR","session_id":"01K1B3XQ8ZC0DE5FGH7JKMNPQR","ts":"2026-11-13T12:30:00.000Z","kind":"session_start","payload":{"model":"claude-sonnet-5-5","permissionMode":"plan"},"source":"sdk"}"#
            model.connection.injectForTesting(.event(try event(json)))
        }
        await settle(model)
        XCTAssertEqual(asks, 0, "ordinary turn inits cause no fleet ask (no poll storm)")
    }

    // MARK: The mode a list names as of a move

    /// The run `name` in the wire `wire` with its mode fact `mode` as of `seq`, its newest event, as a list names the
    /// mode its next run starts in right after a move, as of the move.
    private func listed(_ name: String, in wire: String, mode: String, seq: Int) throws -> SessionSummary {
        var object = try JSONSerialization.jsonObject(
            with: Data(try XCTUnwrap(try self.wire(wire)[name]).canonicalJSONString.utf8)) as! [String: Any]
        object["permission_mode"] = ["value": mode, "seq": seq]
        object["last_seq"] = seq
        return try summary(object)
    }

    /// A Codex settings report, `collaboration` its collaboration mode, as the daemon files Codex's.
    private func codexSettings(_ seq: Int, _ collaboration: String) throws -> Event {
        try event(
            #"{"seq":\#(seq),"session_uid":"01K1B3XQ8ZC0DE5FGH7JKMNPQR","session_id":"thr-1","ts":"2026-12-10T10:00:00Z","kind":"codex_settings","payload":{"model":"gpt-6-astra","effort":"high","approval_policy":"never","sandbox":"dangerFullAccess","collaboration_mode":"\#(collaboration)"},"source":"codex"}"#)
    }

    private func planMark(_ model: AppModel) -> Bool? {
        if case .hostedLive(let s) = model.runSettings(for: key) { return s.planMark }
        return nil
    }

    /// **The Full Access notice reads the mode the chip reads** (Part B 9): the list names the run's mode as of the
    /// same event as the window's newest mode line, as it does right after a move when that line was the last event:
    /// the list's mode is the run's, on the chip and in the notice.
    func testTheNoticeReadsTheListsModeAsOfTheWindowsNewestModeLine() async throws {
        let listed = try listed("session_hosted_live", in: "minor-39-wire", mode: "default", seq: 200)
        let model = try await live(initial: listed, after: listed)
        model.connection.injectForTesting(.event(try event(modeEventJSON)))
        await settle(model)
        XCTAssertEqual(selectedMode(model), "default", "the chip reads the list")
        XCTAssertEqual(model.permissionMode(for: key), "default", "and so does the notice")
    }

    /// **A Plan report older than the mode the list names marks no Plan** (Part B 6): a Codex run planning in a sandbox
    /// comes home, and the list names the mode home had for it, Default, as of the return: the sandbox's report, older,
    /// marks no Plan. A report newer than the listed mode marks it, as before.
    func testAPlanReportOlderThanTheListedModeMarksNoPlan() async throws {
        let inSandbox = try listed("session_codex_live", in: "codex-settings-wire", mode: "full-access", seq: 150)
        let home = try listed("session_codex_live", in: "codex-settings-wire", mode: "auto", seq: 200)
        let model = try await live(initial: inSandbox, after: home)
        model.connection.injectForTesting(.event(try codexSettings(150, "plan")))
        await settle(model)
        model.connection.injectForTesting(.sessions([home]))
        await settle(model)
        XCTAssertEqual(selectedMode(model), "auto", "the list names home's mode")
        XCTAssertEqual(planMark(model), false, "the sandbox's report is older than the listed mode")
        model.connection.injectForTesting(.event(try codexSettings(201, "plan")))
        await settle(model)
        XCTAssertEqual(planMark(model), true, "a report newer than the listed mode")
    }
}
