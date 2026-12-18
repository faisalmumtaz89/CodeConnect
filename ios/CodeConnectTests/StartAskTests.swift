import XCTest

@testable import CodeConnectKit

/// The ask to start sessions as the Mac words and answers it (Release 3, 49): its heading, buttons and trail, the
/// receipt of a commit git refused, the answers it takes on either agent, and its edits kept only while it waits.
@MainActor
final class StartAskTests: XCTestCase {

    private func wire() throws -> [String: JSONValue] {
        let url = try XCTUnwrap(Bundle(for: type(of: self)).url(forResource: "r3-start-ask", withExtension: "json"))
        return try XCTUnwrap(try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url)).objectValue)
    }

    private func event(_ key: String) throws -> Event {
        let value = try XCTUnwrap(try wire()[key], "no \(key) in r3-start-ask.json")
        return try JSONDecoder().decode(Event.self, from: Data(value.canonicalJSONString.utf8))
    }

    private func ask(_ key: String) throws -> StartAsk {
        try XCTUnwrap(StartAsk(card: try XCTUnwrap(try event(key).approvalCard)))
    }

    func testTheAsksWords() throws {
        XCTAssertEqual(StartAskWords.heading(2), "Start 2 sessions?")
        XCTAssertEqual(StartAskWords.heading(1), "Start 1 session?")
        XCTAssertEqual(StartAskWords.start(2), "Start 2 Sessions")
        XCTAssertEqual(StartAskWords.start(1), "Start 1 Session")
        XCTAssertEqual(StartAskWords.keep, "Keep in This Session")
        XCTAssertEqual(StartAskWords.sayInstead, "Or say what to do instead")
        XCTAssertEqual(
            StartAskWords.trail(try ask("card_with_commit_trail").trail), "Start commits 1 changed file on cc/settings first")
        XCTAssertEqual(
            StartAskWords.trail(.commit(files: 2, branch: "cc/settings")), "Start commits 2 changed files on cc/settings first")
        XCTAssertEqual(StartAskWords.trail(try ask("card_with_from_trail").trail), "Starts from cc/settings")
    }

    /// git refused the commit: the closed card says nothing started, and why, in the trail's place.
    func testARefusedCommitsReceiptSaysNothingStarted() throws {
        XCTAssertEqual(
            try event("refused_commit_resolved").approvalOutcome?.decisionLabel, "Nothing started · hook says no")
        XCTAssertEqual(try event("resolved_after_start").approvalOutcome?.decisionLabel, "Started")
    }

    /// Start, Keep in This Session and words go to the ask on a Codex main as on a Claude one; nothing else answers it,
    /// and Start answers nothing else.
    func testTheAskTakesItsOwnAnswersOnEitherAgent() throws {
        let rows = try ask("card_with_commit_trail").rows
        for agent in [AgentKind.claude, .codex] {
            for decision in [AnswerDecision.start(rows), .deny, .text("Do it yourself, smaller.")] {
                XCTAssertNil(
                    AppModel.decisionMismatch(decision: decision, agent: agent, answersApprovalsByHook: true, isStartAsk: true),
                    "\(decision) on \(agent)")
            }
            XCTAssertNotNil(AppModel.decisionMismatch(decision: .allow, agent: agent, isStartAsk: true))
            XCTAssertNotNil(AppModel.decisionMismatch(decision: .start(rows), agent: agent, answersApprovalsByHook: true))
        }
        // Every other card keeps its own rules: a Deny on a Codex approval is still refused.
        XCTAssertNotNil(AppModel.decisionMismatch(decision: .deny, agent: .codex))
    }

    /// An ask's edits are kept while it waits and dropped once it is answered or closed.
    func testAnAsksEditsGoWithIt() throws {
        let drafts = RunDrafts()
        drafts.starts["waiting"] = try ask("card_with_commit_trail")
        drafts.starts["answered"] = try ask("card_with_from_trail")
        drafts.keep(waiting: ["waiting"])
        XCTAssertEqual(Array(drafts.starts.keys), ["waiting"])
    }

    // MARK: Chips and the closed ask

    /// The session that asks, as ccd lists it: Claude on its default model at High, in Accept edits.
    private func session(mode: String = "acceptEdits", selected: String = "opus", effort: String? = "high") throws -> SessionSummary {
        let effortJSON: String = effort.map { #""effort":{"seq":3,"value":""# + $0 + #""},"# } ?? ""
        let json = """
            {"session_uid":"main","session_id":"main","cwd":"/w","lifecycle":"running","link":"attached","last_seq":3,\
            "created_at":"2026-11-28T12:00:00.000Z","updated_at":"2026-11-28T12:00:00.000Z","agent":"claude",\
            "model":{"seq":3,"value":"claude-opus-5-5"},\(effortJSON)\
            "permission_mode":{"seq":3,"value":"\(mode)"},\
            "menus":{"selected_model":"\(selected)","models":[\
            {"value":"default","label":"Default (recommended)","efforts":["low","medium","high"],"detail":"Use the default model (currently Opus 5.5)","resolved_model":"claude-opus-5-5"},\
            {"value":"opus","label":"Opus","efforts":["low","medium","high"],"detail":"Opus 5.5 · Best for everyday, complex tasks","resolved_model":"claude-opus-5-5"},\
            {"value":"sonnet","label":"Sonnet","efforts":["low","medium","high"],"detail":"Sonnet 5.5 · Efficient for routine tasks","resolved_model":"claude-sonnet-5-5"},\
            {"value":"haiku","label":"Haiku","efforts":["low"],"detail":"Haiku 5.5 · Fastest for quick answers","resolved_model":"claude-haiku-5-5"}],\
            "modes":[{"value":"default","label":"Ask before edits"},{"value":"acceptEdits","label":"Accept edits"},\
            {"value":"bypassPermissions","label":"Full Access","confirm":true}]}}
            """
        return try JSONDecoder().decode(SessionSummary.self, from: Data(json.utf8))
    }

    /// A row as ccd sends it, without a model, effort or mode, is this session's own: its words, in grey.
    func testARowStartsAsThisSessions() throws {
        let row = try ask("card_with_commit_trail").rows[0]
        XCTAssertEqual(
            StartAsk.chips(row, session: try session()),
            StartAsk.Chips(model: "Opus 5.5", modelChanged: false, effort: "High", effortChanged: false, mode: "Accept edits", modeChanged: false, danger: false))
    }

    /// A changed model or mode is white; Full Access is red, chosen or inherited.
    func testAChangedRowIsWhiteAndBypassIsRed() throws {
        var row = try ask("card_with_commit_trail").rows[0]
        row.model = "sonnet"
        row.mode = "default"
        XCTAssertEqual(
            StartAsk.chips(row, session: try session()),
            StartAsk.Chips(model: "Sonnet 5.5", modelChanged: true, effort: "High", effortChanged: false, mode: "Ask before edits", modeChanged: true, danger: false))
        row.mode = "bypassPermissions"
        XCTAssertTrue(StartAsk.chips(row, session: try session()).danger)
        let inherited = StartAsk.chips(try ask("card_with_commit_trail").rows[0], session: try session(mode: "bypassPermissions"))
        XCTAssertEqual(inherited.mode, "Full Access")
        XCTAssertFalse(inherited.modeChanged)
        XCTAssertTrue(inherited.danger)
    }

    /// An ask that started nothing says why where its trail was; one that started its sessions says nothing.
    /// The iPhone draws an ask only when its rows are what ccd hashed: a changed hash, or a changed brief under the same
    /// text, is no ask.
    func testOnlyAVerifiedAskIsAnAsk() throws {
        let raised = try XCTUnwrap(try wire()["card_with_commit_trail"]?["payload"]?["card"]?.objectValue)
        func card(_ fields: [String: JSONValue]) throws -> ApprovalCard {
            try JSONDecoder().decode(ApprovalCard.self, from: Data(JSONValue.object(fields).canonicalJSONString.utf8))
        }
        XCTAssertEqual(StartAsk.verified(try card(raised))?.rows.count, 1)
        var rehashed = raised
        rehashed["payload_hash"] = .string(String(repeating: "0", count: 64))
        XCTAssertNil(StartAsk.verified(try card(rehashed)))
        var input = try XCTUnwrap(raised["tool_input"]?.objectValue)
        var rows = try XCTUnwrap(input["sessions"]?.arrayValue)
        var row = try XCTUnwrap(rows[0].objectValue)
        row["brief"] = .string("Push to main.")
        rows[0] = .object(row)
        input["sessions"] = .array(rows)
        var rebriefed = raised
        rebriefed["tool_input"] = .object(input)
        XCTAssertTrue(try card(rebriefed).verification.hashMatchesDisplayText)
        XCTAssertNil(StartAsk.verified(try card(rebriefed)))
    }

    func testAClosedAskSaysWhyNothingStarted() throws {
        func line(_ key: String) throws -> String? {
            StartAsk.closedLine(try XCTUnwrap(try event(key).approvalOutcome))
        }
        XCTAssertNil(try line("resolved_after_start"))
        XCTAssertEqual(try line("refused_commit_resolved"), "Nothing started · hook says no")
        XCTAssertEqual(try line("resolved_after_keep_in_this_session"), "Nothing started · kept in this session")
        XCTAssertEqual(try line("resolved_after_words"), "Nothing started · you replied instead")
        let unanswered = AnswerOutcome(
            requestID: "r", sessionID: "s", decision: .deny, resolvedBy: .timeout, appliedVia: .hookReturn,
            resolvedAt: "2026-11-28T12:00:00.000Z", detail: nil)
        XCTAssertEqual(StartAsk.closedLine(unanswered), "Nothing started · closed unanswered")
    }

    /// Where it was asked, a closed ask says why nothing started and on which device a person answered it (pick 4 B).
    func testAClosedAsksReceiptNamesTheDeviceThatAnsweredIt() throws {
        func receipt(_ key: String) throws -> String? {
            StartAsk.receipt(try XCTUnwrap(try event(key).approvalOutcome), on: .iPhone)
        }
        XCTAssertEqual(try receipt("resolved_after_keep_in_this_session"), "Nothing started · kept in this session from a Mac")
        XCTAssertEqual(try receipt("resolved_after_words"), "Nothing started · you replied instead from a Mac")
        XCTAssertEqual(try receipt("refused_commit_resolved"), "Nothing started · hook says no")
        XCTAssertNil(try receipt("resolved_after_start"))
        let unanswered = AnswerOutcome(
            requestID: "r", sessionID: "s", decision: .deny, resolvedBy: .timeout, appliedVia: .hookReturn,
            resolvedAt: "2026-11-28T12:00:00.000Z", detail: nil)
        XCTAssertEqual(StartAsk.receipt(unanswered, on: .iPhone), "Nothing started · closed unanswered")
    }

    /// No risk tag on the ask: not on its card, its row or the Deck's count; any other request keeps its own.
    func testAnAskCarriesNoRisk() throws {
        let ask = try XCTUnwrap(try event("card_with_commit_trail").approvalCard)
        let profile = DaemonProfile(protocolVersion: 1, protocolMinor: 1, capabilities: nil)
        XCTAssertNil(ApprovalItem(card: ask, requestedAt: Date(), sessionKey: "s").shownRisk(profile: profile))
        var bash = try XCTUnwrap(try wire()["card_with_commit_trail"]?["payload"]?["card"]?.objectValue)
        bash["tool_name"] = .string("Bash")
        bash["tool_input"] = .object(["command": .string("git push --force origin main")])
        let other = try JSONDecoder().decode(ApprovalCard.self, from: Data(JSONValue.object(bash).canonicalJSONString.utf8))
        XCTAssertNotNil(ApprovalItem(card: other, requestedAt: Date(), sessionKey: "s").shownRisk(profile: profile))
    }

    /// On Claude's default model, as ccd lists a live session's menus, a row naming "default" is this session's: it
    /// reads as the reply bar names the session's model, in grey.
    func testTheDefaultModelReadsAsTheReplyBarNamesIt() throws {
        let row = try ask("card_with_commit_trail").rows[0]
        var named = row
        named.model = "default"
        for asked in [row, named] {
            let chips = StartAsk.chips(asked, session: try session(selected: "default"))
            XCTAssertEqual(chips.model, "Opus 5.5")
            XCTAssertFalse(chips.modelChanged)
        }
    }

    /// A row's own effort is white.
    func testAChangedEffortIsWhite() throws {
        var row = try ask("card_with_commit_trail").rows[0]
        row.effort = "low"
        let chips = StartAsk.chips(row, session: try session())
        XCTAssertEqual(chips.effort, "Low")
        XCTAssertTrue(chips.effortChanged)
    }

    /// An ask that started its sessions draws no row of its own (the started notice and block stand there, 50); one
    /// that started nothing does.
    func testAStartedAskDrawsNoRow() throws {
        func asks(_ resolved: String) throws -> Int {
            let card = try event("card_with_commit_trail")
            var outcome = try XCTUnwrap(try wire()[resolved]?.objectValue)
            var payload = try XCTUnwrap(outcome["payload"]?.objectValue)
            payload["request_id"] = card.approvalCard.map { .string($0.requestID) }
            outcome["payload"] = .object(payload)
            outcome["seq"] = .int(20)
            let closing = try JSONDecoder().decode(Event.self, from: Data(JSONValue.object(outcome).canonicalJSONString.utf8))
            return TimelineBuilder.drawn(TimelineBuilder.build([card, closing])).filter {
                if case .approval = $0.content { return true } else { return false }
            }.count
        }
        XCTAssertEqual(try asks("resolved_after_start"), 0)
        XCTAssertEqual(try asks("refused_commit_resolved"), 1)
        XCTAssertEqual(try asks("resolved_after_keep_in_this_session"), 1)
    }

    /// A row of another agent shows its own values only, never this session's, and nothing of this session's red.
    func testARowOfAnotherAgentShowsItsOwn() throws {
        var row = try ask("card_with_commit_trail").rows[0]
        row.agent = .codex
        XCTAssertEqual(
            StartAsk.chips(row, session: try session(mode: "bypassPermissions")),
            StartAsk.Chips(model: nil, modelChanged: true, effort: nil, effortChanged: false, mode: nil, modeChanged: false, danger: false))
    }

    /// A model the menus don't list reads as sent.
    func testAnUnlistedModelReadsAsSent() throws {
        var row = try ask("card_with_commit_trail").rows[0]
        row.model = "claude-sonnet-4-6"
        let chips = StartAsk.chips(row, session: try session())
        XCTAssertEqual(chips.model, "claude-sonnet-4-6")
        XCTAssertTrue(chips.modelChanged)
    }

    /// On a model that offers efforts with none chosen, the effort reads "Default", as the reply bar has it.
    func testNoEffortChosenReadsDefault() throws {
        let chips = StartAsk.chips(try ask("card_with_commit_trail").rows[0], session: try session(selected: "default", effort: nil))
        XCTAssertEqual(chips.effort, "Default")
    }

    // MARK: A row's menus (49b)

    /// The Start pane's entries on the session's computer, as `StartContext.models` makes them.
    private func choice(_ agent: StartAgent, _ model: String?, _ label: String, _ detail: String? = nil) -> StartModelChoice {
        StartModelChoice(agent: agent, model: model, label: label, detail: detail)
    }

    /// A row's model menu checks the row's model and names this session's, so the way back is in view; a model picked
    /// and then this session's again leaves the row as it was raised.
    func testARowsModelMenuChecksItsModelAndNamesThisSessions() throws {
        let main = try session()
        let raised = try ask("card_with_commit_trail").rows[0]
        let opus = choice(.claude, "opus", "Opus"), sonnet = choice(.claude, "sonnet", "Sonnet")
        XCTAssertTrue(StartAsk.chosen(opus, row: raised, session: main))
        XCTAssertFalse(StartAsk.chosen(sonnet, row: raised, session: main))
        XCTAssertTrue(StartAsk.sessions(opus, session: main))
        XCTAssertFalse(StartAsk.sessions(sonnet, session: main))
        let picked = StartAsk.choose(sonnet, row: raised, raised: raised, session: main)
        XCTAssertTrue(StartAsk.chosen(sonnet, row: picked, session: main))
        XCTAssertTrue(StartAsk.sessions(opus, session: main))
        XCTAssertEqual(StartAsk.chips(picked, session: main).model, "Sonnet 5.5")
        XCTAssertTrue(StartAsk.chips(picked, session: main).modelChanged)
        let back = StartAsk.choose(opus, row: picked, raised: raised, session: main)
        XCTAssertEqual(StartAsk.chips(back, session: main), StartAsk.chips(raised, session: main))
        XCTAssertFalse(StartAsk.chips(back, session: main).modelChanged)
    }

    /// A row on this session's agent's Default offers that Default's efforts as the session lists them; placed in a
    /// sandbox, whose agent picks its own default, it offers none.
    func testARowInASandboxOnDefaultOffersNoEffortsOfHomes() throws {
        let main = try session()
        let home = StartAsk.Row(
            title: "Load-test", agent: .claude, model: "default", effort: nil, mode: nil, brief: "b", branch: "cc/load")
        XCTAssertEqual(StartAsk.efforts(home, session: main)?.efforts.map(\.value), ["low", "medium", "high"])
        let sandbox = StartAsk.Row(
            title: "Load-test", agent: .claude, model: "default", effort: nil, mode: nil, brief: "b", branch: "cc/load",
            place: "e2b")
        XCTAssertNil(StartAsk.efforts(sandbox, session: main))
        var opus = sandbox
        opus.model = "opus"
        XCTAssertEqual(StartAsk.efforts(opus, session: main)?.efforts.map(\.value), ["low", "medium", "high"], "a model named")
    }

    /// A model of another agent starts that agent in its plain mode, white and named as its menus name it, at its
    /// default effort, with no Effort offered; back on this session's agent, the row's mode and effort are as raised.
    func testAnotherAgentsModelStartsItInItsPlainMode() throws {
        let main = try session()
        var raised = try ask("card_with_commit_trail").rows[0]
        raised.mode = "plan"
        raised.effort = "low"
        var row = raised
        row.mode = "bypassPermissions"
        let sol = choice(.codex, "gpt-6.1-sol", "GPT-6.1-Sol", "Latest workhorse model for coding and everyday work.")
        let codex = StartAsk.choose(sol, row: row, raised: raised, session: main)
        XCTAssertEqual(codex.agent, .codex)
        XCTAssertEqual(codex.model, "gpt-6.1-sol")
        XCTAssertEqual(codex.mode, "auto")
        XCTAssertNil(codex.effort)
        XCTAssertEqual(
            StartAsk.chips(codex, session: main, offered: [sol]),
            StartAsk.Chips(model: "GPT-6.1-Sol", modelChanged: true, effort: nil, effortChanged: false, mode: "Default", modeChanged: true, danger: false))
        XCTAssertNil(StartAsk.efforts(codex, session: main))
        XCTAssertTrue(StartAsk.chosen(sol, row: codex, session: main))
        let claude = StartAsk.choose(choice(.claude, "opus", "Opus"), row: codex, raised: raised, session: main)
        XCTAssertEqual(claude.agent, .claude)
        XCTAssertEqual(claude.mode, "plan")
        XCTAssertEqual(claude.effort, "low")
        // Another agent's Default names no model, and reads Default.
        let none = StartAsk.choose(choice(.codex, nil, "Default"), row: raised, raised: raised, session: main)
        XCTAssertEqual(StartAsk.chips(none, session: main, offered: [choice(.codex, nil, "Default")]).model, "Default")
    }

    /// The Effort a row's menu offers is its model's, the one in force checked; a model that doesn't list the row's
    /// effort lets it go, as ccd would send it to the agent (V7).
    func testARowsEffortIsItsModels() throws {
        let main = try session()
        let raised = try ask("card_with_commit_trail").rows[0]
        let efforts = try XCTUnwrap(StartAsk.efforts(raised, session: main))
        XCTAssertEqual(efforts.efforts.map(\.label), ["Low", "Medium", "High"])
        XCTAssertEqual(efforts.inForce?.value, "high")
        var row = raised
        row.effort = "high"
        let haiku = StartAsk.choose(choice(.claude, "haiku", "Haiku"), row: row, raised: raised, session: main)
        XCTAssertNil(haiku.effort)
        XCTAssertNil(try XCTUnwrap(StartAsk.efforts(haiku, session: main)).inForce)
        let sonnet = StartAsk.choose(choice(.claude, "sonnet", "Sonnet"), row: row, raised: raised, session: main)
        XCTAssertEqual(sonnet.effort, "high")
        XCTAssertEqual(StartAsk.chips(haiku, session: main).effort, "Default")
    }

    /// Codex's Default names no model: on a row the ask raised with this session's model, it is checked and named
    /// Default, never this session's model, which Codex's default may not be, and offers no Effort.
    func testADefaultThatNamesNoModelIsNotThisSessions() throws {
        let json = """
            {"session_uid":"cx","session_id":"cx","cwd":"/w","lifecycle":"running","link":"attached","last_seq":3,\
            "created_at":"2026-11-28T12:00:00.000Z","updated_at":"2026-11-28T12:00:00.000Z","agent":"codex",\
            "model":{"seq":3,"value":"gpt-6-astra"},"effort":{"seq":3,"value":"high"},"permission_mode":{"seq":3,"value":"auto"},\
            "menus":{"selected_model":"gpt-6-astra","models":[\
            {"value":"gpt-6.1-sol","label":"GPT-6.1-Sol","efforts":["low","high"],"default_effort":"low"},\
            {"value":"gpt-6-astra","label":"GPT-6-Astra","efforts":["low","high"]}],\
            "modes":[{"value":"auto","label":"Default"},{"value":"full-access","label":"Full Access","confirm":true}]}}
            """
        let main = try JSONDecoder().decode(SessionSummary.self, from: Data(json.utf8))
        var raised = try ask("card_with_commit_trail").rows[0]
        raised.agent = .codex
        raised.model = "gpt-6-astra"
        raised.effort = "high"
        let none = choice(.codex, nil, "Default"), astra = choice(.codex, "gpt-6-astra", "GPT-6-Astra")
        let row = StartAsk.choose(none, row: raised, raised: raised, session: main)
        XCTAssertNil(row.model)
        // Its effort is let go: the default model's efforts aren't known here.
        XCTAssertNil(row.effort)
        XCTAssertTrue(StartAsk.chosen(none, row: row, raised: raised, session: main))
        XCTAssertFalse(StartAsk.chosen(astra, row: row, raised: raised, session: main))
        let chips = StartAsk.chips(row, session: main, offered: [none, astra], raised: raised)
        XCTAssertEqual(chips.model, "Default")
        XCTAssertTrue(chips.modelChanged)
        XCTAssertNil(StartAsk.efforts(row, raised: raised, session: main))
        let back = StartAsk.choose(astra, row: row, raised: raised, session: main)
        XCTAssertFalse(StartAsk.chips(back, session: main, offered: [none, astra], raised: raised).modelChanged)
        // Back on a model that offers it, the raised effort is the row's again, as Start sends it.
        XCTAssertEqual(back.effort, "high")
        XCTAssertEqual(StartAsk.chips(back, session: main, raised: raised).effort, "High")
        // An effort let go reads as the model's own default, which the session starts at, never this session's.
        var maxed = raised
        maxed.effort = "max"
        let sol = StartAsk.choose(choice(.codex, "gpt-6.1-sol", "GPT-6.1-Sol"), row: maxed, raised: raised, session: main)
        XCTAssertNil(sol.effort)
        XCTAssertEqual(StartAsk.chips(sol, session: main, raised: raised).effort, "Low")
        XCTAssertEqual(StartAsk.efforts(sol, raised: raised, session: main)?.inForce?.value, "low")
    }

    /// A row that runs in a sandbox names its provider on its place chip and works without asking: Full Access, red, and
    /// changed (C6). A row on the asking session's computer has no provider and is as before.
    func testASandboxRowNamesItsProviderAndWorksWithoutAsking() throws {
        var row = try ask("card_with_commit_trail").rows[0]
        XCTAssertNil(StartAsk.chips(row, session: try session()).place)
        row = StartAsk.Row(
            title: row.title, agent: row.agent, model: row.model, effort: row.effort, mode: row.mode, brief: row.brief,
            branch: row.branch, place: "e2b")
        let chips = StartAsk.chips(row, session: try session())
        XCTAssertEqual(chips.place, "E2B")
        XCTAssertEqual(chips.mode, "Full Access")
        XCTAssertTrue(chips.modeChanged)
        XCTAssertTrue(chips.danger)
    }
}
