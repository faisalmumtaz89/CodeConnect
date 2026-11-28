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
        XCTAssertEqual(StartAskWords.sayInstead, "Or say what to do instead…")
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
            {"value":"sonnet","label":"Sonnet","efforts":["low","medium","high"],"detail":"Sonnet 5.5 · Efficient for routine tasks","resolved_model":"claude-sonnet-5-5"}],\
            "modes":[{"value":"default","label":"Ask before edits"},{"value":"acceptEdits","label":"Accept edits"},\
            {"value":"bypassPermissions","label":"Bypass permissions","confirm":true}]}}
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

    /// A changed model or mode is white; Bypass permissions is red, chosen or inherited.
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
        XCTAssertEqual(inherited.mode, "Bypass permissions")
        XCTAssertFalse(inherited.modeChanged)
        XCTAssertTrue(inherited.danger)
    }

    /// An ask that started nothing says why where its trail was; one that started its sessions says nothing.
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
}

