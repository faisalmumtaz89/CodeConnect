import CryptoKit
import XCTest

@testable import CodeConnect
@testable import CodeConnectKit

/// **The dock answers a waiting call only where the call was on screen.** Allow is offered for a call of at most 400
/// characters and 6 lines that has room whole; a longer or taller one, and a file change, says Review. Deny is never
/// gated.
final class ApprovalDockTests: XCTestCase {
    private func call(characters: Int) -> String { String(repeating: "a", count: characters) }
    private func call(lines: Int) -> String { Array(repeating: "ls", count: lines).joined(separator: "\n") }
    private var bash: ApprovalCard { verified("Bash", #"{"command":"ls"}"#) }

    /// Whether the dock offers Allow on a Claude command whose call line is `call`.
    private func allows(_ call: String, shown: Bool = true) -> Bool {
        ApprovalDockRule.offersAllow(card: bash, agent: .claude, call: call, wholeCallShown: shown)
    }

    func testAllowIsOfferedUpToFourHundredCharacters() {
        XCTAssertTrue(allows(call(characters: 400)))
        XCTAssertFalse(allows(call(characters: 401)))
    }

    func testAllowIsOfferedUpToSixLines() {
        XCTAssertTrue(allows(call(lines: 6)))
        XCTAssertFalse(allows(call(lines: 7)))
    }

    /// A call that did not fit its room, so scrolls, was not all on screen: Review, however short in characters.
    func testAllowWaitsForTheWholeCallToBeShown() {
        XCTAssertFalse(allows("ls", shown: false))
    }

    // MARK: Which approvals dock

    private func waiting(tool: String = "Bash", input: String = "{\"command\":\"ls\"}", resolved: Bool = false) throws
        -> ApprovalItem
    {
        func event(_ json: String) throws -> Event { try JSONDecoder().decode(Event.self, from: Data(json.utf8)) }
        var events = [
            try event(
                """
                {"seq":1,"session_uid":"u-1","session_id":"cc-1","ts":"2026-08-18T09:00:00.000Z",
                 "kind":"approval_request","source":"hook","payload":{"card":{
                   "request_id":"toolu_1","payload_hash":"abc","tool_name":"\(tool)",
                   "tool_input":\(input),"display_text":"\(tool)"}}}
                """)
        ]
        if resolved {
            events.append(
                try event(
                    """
                    {"seq":2,"session_uid":"u-1","session_id":"cc-1","ts":"2026-08-18T09:00:01.000Z",
                     "kind":"approval_resolved","source":"daemon","payload":{
                       "request_id":"toolu_1","session_id":"cc-1","decision":{"type":"allow"},
                       "resolved_by":"phone","applied_via":"send_keys",
                       "resolved_at":"2026-08-18T09:00:01.000Z"}}
                    """))
        }
        for item in TimelineBuilder.build(events) {
            if case .approval(let approval) = item.content { return approval }
        }
        throw XCTSkip("no approval row was built")
    }

    func testAWaitingCallThatAllowAndDenyAnswerDocks() throws {
        XCTAssertTrue(
            ApprovalDockRule.dockable(try waiting(), agent: .claude, surface: .allowDeny(allowForSession: false)))
        XCTAssertTrue(
            ApprovalDockRule.dockable(try waiting(), agent: .claude, surface: .allowDeny(allowForSession: true)))
    }

    /// A Codex card that names its own options, and one nothing here can answer, keep their cards.
    func testACardThatAllowAndDenyDoNotAnswerKeepsItsCard() throws {
        XCTAssertFalse(ApprovalDockRule.dockable(try waiting(), agent: .codex, surface: .codexOptions([])))
        XCTAssertFalse(ApprovalDockRule.dockable(try waiting(), agent: .claude, surface: .noneAnswerable))
    }

    func testAnAnsweredCallDoesNotDock() throws {
        XCTAssertFalse(
            ApprovalDockRule.dockable(
                try waiting(resolved: true), agent: .claude, surface: .allowDeny(allowForSession: false)))
    }

    // MARK: What a waiting card says

    func testAWaitingCardSaysWhatTheAgentAsksToUse() throws {
        func asks(_ tool: String, _ input: String) throws -> String {
            CardWords.asks("Claude", card: try waiting(tool: tool, input: input).card, kind: .claude)
        }
        XCTAssertEqual(try asks("Bash", #"{"command":"ls"}"#), "Claude asks to use Bash")
        XCTAssertEqual(try asks("file change", "{}"), "Claude asks to change files")
        XCTAssertEqual(try asks("mcp__linear__create_issue", "{}"), "Claude asks to use mcp__linear__create_issue")
        XCTAssertEqual(try asks("Edit", #"{"file_path":"/w/a"}"#), "Claude asks to use Edit")
    }

    // MARK: Allow for This Session

    /// A session grant says yes beyond this call, so it is offered where Allow is and waits with it: for a card that
    /// offers it, a call this short that has room.
    func testASessionGrantIsOfferedBesideAnAllowTheCardOffers() {
        func offered(_ surface: DecisionCard.AnswerSurface, call: String = "ls", shown: Bool = true) -> Bool {
            ApprovalDockRule.offersAllowForSession(
                grantOffered: surface.offersSessionGrant, card: bash, agent: .claude, call: call, wholeCallShown: shown)
        }
        XCTAssertTrue(offered(.allowDeny(allowForSession: true)))
        XCTAssertFalse(offered(.allowDeny(allowForSession: false)), "the computer does not offer it on this card")
        XCTAssertFalse(offered(.allowDeny(allowForSession: true), call: call(characters: 401)), "Review stands in for Allow")
        XCTAssertFalse(offered(.allowDeny(allowForSession: true), shown: false), "the call was not all on screen")
        XCTAssertFalse(offered(.noneAnswerable))
    }

    // MARK: A Codex file change, from the recorded card

    /// The recorded Codex file-change card (`approval-card-0.153.json`, `file_change`); with `files` above one, its
    /// change repeated for that many paths, its display text and hash made again so it verifies as a real card does.
    private func recordedFileChange(files: Int = 1) throws -> JSONValue {
        let url = try XCTUnwrap(
            Bundle(for: type(of: self)).url(forResource: "approval-card-0.153", withExtension: "json"))
        var card = try XCTUnwrap(
            try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))["file_change"]?.objectValue)
        guard files > 1 else { return .object(card) }
        var input = try XCTUnwrap(card["tool_input"]?.objectValue)
        let first = try XCTUnwrap(input["changes"]?.arrayValue?.first?.objectValue)
        input["changes"] = .array(
            (0..<files).map { index in
                var change = first
                if index > 0 { change["path"] = .string("/work/other-\(index).txt") }
                return .object(change)
            })
        card["tool_input"] = .object(input)
        let display = "file change\n\(JSONValue.object(input).canonicalJSONString)"
        card["display_text"] = .string(display)
        card["payload_hash"] = .string(sha256(display))
        return .object(card)
    }

    /// A connected computer's Codex run `u` with `card` waiting, as the session screen reads it.
    @MainActor private func codexRun(waiting card: JSONValue) throws -> (AppModel, ApprovalItem) {
        let model = AppModel(
            cache: EventCache(),
            codexSpentLedger: CodexSpentLedger(defaults: UserDefaults(suiteName: "cc.tests.\(UUID().uuidString)")!))
        model.connection.simulateConnectedForTesting()
        model.connection.simulateCapabilitiesForTesting(Capabilities(extra: [:]), minor: 18)
        let frame = """
            {"type":"event","event":{"seq":2,"session_uid":"u","session_id":"u","ts":"2026-09-04T21:32:00.000Z",
             "kind":"approval_request","source":"codex","payload":{"card":\(card.canonicalJSONString)}}}
            """
        model.connection.injectForTesting(try JSONDecoder().decode(ServerMessage.self, from: Data(frame.utf8)))
        model.statesForTesting["u"]?.rebuildNow()
        let summary = """
            {"session_uid":"u","session_id":"u","cwd":"/work","project_label":"work","lifecycle":"live",
             "link":"attached","last_seq":2,"created_at":"2026-09-04T21:31:59.000Z",
             "updated_at":"2026-09-04T21:31:59.000Z","blocked_on":[],"agent":"codex","codex_link":"subscribed"}
            """
        model.connection.injectForTesting(
            .sessions([try JSONDecoder().decode(SessionSummary.self, from: Data(summary.utf8))]))
        model.statesForTesting["u"]?.rebuildNow()
        return (model, try XCTUnwrap(model.shown(for: "u")?.pendingApprovals.first, "the card is waiting"))
    }

    /// What the dock and the conversation card offer for a waiting Codex file change whose call line is `expected`.
    @MainActor private func assertReviewNotAllow(files: Int, expected: String) throws {
        let (model, approval) = try codexRun(waiting: try recordedFileChange(files: files))
        let surface = model.answerSurface(for: approval)
        XCTAssertEqual(surface, .allowDeny(allowForSession: true), "the computer offers Allow and the session grant")
        let call = approval.card.primaryText(verification: approval.card.verification, agent: .codex)
        XCTAssertEqual(call, expected, "the call line the dock and the card draw")
        XCTAssertFalse(call.contains("goodbye from the codex approvals probe"), "the change is not in the call line")
        XCTAssertEqual(
            ApprovalDockRule.waiting([approval], agent: .codex, model: model).map(\.id), [approval.id], "it docks")
        // The dock, its call measured whole in its room.
        let allow = ApprovalDockRule.offersAllow(card: approval.card, agent: .codex, call: call, wholeCallShown: true)
        let grant = ApprovalDockRule.offersAllowForSession(
            grantOffered: surface.offersSessionGrant, card: approval.card, agent: .codex, call: call,
            wholeCallShown: true)
        XCTAssertFalse(allow, "dock: Allow is offered on \"\(call)\" while the change is not on screen")
        XCTAssertFalse(
            grant, "dock: Allow for This Session is offered on \"\(call)\" while the change is not on screen")
        // The conversation card: answered where `dockable` holds, the call drawn whole.
        let answering = ApprovalDockRule.dockable(approval, agent: .codex, surface: surface)
        XCTAssertFalse(
            answering && allow, "conversation card: Allow is offered on \"\(call)\" while the change is not on screen")
        XCTAssertFalse(
            answering && grant,
            "conversation card: Allow for This Session is offered on \"\(call)\" while the change is not on screen")
    }

    @MainActor func testTheRecordedCodexFileChangeIsReviewedNotAllowed() throws {
        try assertReviewNotAllow(files: 1, expected: "/work/hello.txt")
    }

    @MainActor func testATwoFileCodexChangeIsReviewedNotAllowed() throws {
        try assertReviewNotAllow(files: 2, expected: "2 files")
    }

    /// The recorded Codex command card through the same path: its call line is its whole command.
    @MainActor func testTheRecordedCodexCommandOffersAllowOnItsCommand() throws {
        let url = try XCTUnwrap(
            Bundle(for: type(of: self)).url(forResource: "approval-card-0.153", withExtension: "json"))
        let card = try XCTUnwrap(try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))["command"])
        let (model, approval) = try codexRun(waiting: card)
        let surface = model.answerSurface(for: approval)
        XCTAssertEqual(surface, .allowDeny(allowForSession: false))
        let call = approval.card.primaryText(verification: approval.card.verification, agent: .codex)
        XCTAssertEqual(call, "/bin/zsh -lc 'touch /work/marker.txt'")
        XCTAssertTrue(ApprovalDockRule.dockable(approval, agent: .codex, surface: surface))
        XCTAssertTrue(
            ApprovalDockRule.offersAllow(card: approval.card, agent: .codex, call: call, wholeCallShown: true))
    }

    /// Control: a short Claude call, whose whole request is its call line, is answered with Allow.
    func testAShortClaudeCallStillOffersAllow() throws {
        let approval = try waiting()
        XCTAssertTrue(ApprovalDockRule.dockable(approval, agent: .claude, surface: .allowDeny(allowForSession: true)))
        let card = verified("Bash", #"{"command":"ls"}"#)
        let call = card.primaryText(verification: card.verification, agent: .claude)
        XCTAssertEqual(call, "ls")
        XCTAssertTrue(ApprovalDockRule.offersAllow(card: card, agent: .claude, call: call, wholeCallShown: true))
        XCTAssertTrue(
            ApprovalDockRule.offersAllowForSession(
                grantOffered: true, card: card, agent: .claude, call: call, wholeCallShown: true))
    }

    /// Claude's file changes: an Edit, a Write, a MultiEdit or a NotebookEdit, whose call line is its path, its change
    /// elsewhere.
    func testAClaudeFileChangeIsReviewedNotAllowed() {
        for (tool, input) in [
            ("Edit", #"{"file_path":"/w/a.swift","new_string":"let b = 2","old_string":"let a = 1"}"#),
            ("Write", #"{"content":"rm -rf ~","file_path":"/w/run.sh"}"#),
            ("MultiEdit", #"{"edits":[{"new_string":"b","old_string":"a"}],"file_path":"/w/m.swift"}"#),
            ("NotebookEdit", #"{"cell_id":"c1","new_source":"print(1)","notebook_path":"/w/n.ipynb"}"#),
        ] {
            let card = verified(tool, input)
            let call = card.primaryText(verification: card.verification, agent: .claude)
            XCTAssertFalse(
                ApprovalDockRule.offersAllow(card: card, agent: .claude, call: call, wholeCallShown: true),
                "\(tool): Allow is offered on \"\(call)\" while its change is not on screen")
            XCTAssertFalse(
                ApprovalDockRule.offersAllowForSession(
                    grantOffered: true, card: card, agent: .claude, call: call, wholeCallShown: true),
                "\(tool): Allow for This Session is offered on \"\(call)\" while its change is not on screen")
        }
    }

    /// Control: a Codex MCP call keeps its answers, Allow for This Session among them.
    @MainActor func testACodexMCPCallKeepsItsAnswers() throws {
        var input: [String: JSONValue] = [
            "tool": .string("create_issue"), "server": .string("github"), "message": .string("Allow the call?"),
            "arguments": .object(["title": .string("Rotate keys"), "body": .string("Paste the keys here")]),
        ]
        input["options"] = .array(
            ["accept", "acceptForSession", "decline"].map { .object(["id": .string($0), "label": .string($0)]) })
        let display = "MCP tool\n\(JSONValue.object(input).canonicalJSONString)"
        let card: JSONValue = .object([
            "request_id": .string("r-mcp"), "tool_name": .string("MCP tool"), "tool_input": .object(input),
            "display_text": .string(display),
            "payload_hash": .string(sha256(display)),
        ])
        let (model, approval) = try codexRun(waiting: card)
        let surface = model.answerSurface(for: approval)
        XCTAssertEqual(surface, .allowDeny(allowForSession: true))
        let call = approval.card.primaryText(verification: approval.card.verification, agent: .codex)
        XCTAssertEqual(call, "github · create_issue")
        XCTAssertTrue(ApprovalDockRule.dockable(approval, agent: .codex, surface: surface))
        XCTAssertTrue(
            ApprovalDockRule.offersAllow(card: approval.card, agent: .codex, call: call, wholeCallShown: true))
        XCTAssertTrue(
            ApprovalDockRule.offersAllowForSession(
                grantOffered: surface.offersSessionGrant, card: approval.card, agent: .codex, call: call,
                wholeCallShown: true))
    }

    /// A card's `payload_hash` for `display`.
    private func sha256(_ display: String) -> String {
        SHA256.hash(data: Data(display.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// A card whose display text is its own rendering, so it verifies.
    private func verified(_ tool: String, _ input: String) -> ApprovalCard {
        let json = try! JSONDecoder().decode(JSONValue.self, from: Data(input.utf8))
        let display = "\(tool)\n\(json.canonicalJSONString)"
        let draft = ApprovalCard(
            requestID: "r", payloadHash: "", toolName: tool, toolInput: json, displayText: display,
            permissionSuggestions: nil, permissionMode: nil, risk: nil)
        return ApprovalCard(
            requestID: "r", payloadHash: draft.sha256OfDisplayText, toolName: tool, toolInput: json,
            displayText: display, permissionSuggestions: nil, permissionMode: nil, risk: nil)
    }

    // MARK: The answered line

    /// Kit's icon names become the phone's marks; an ending that is neither an allow nor a deny is the dashed circle.
    func testTheLineMarkFollowsKitsIcon() {
        XCTAssertEqual(ApprovalRow.mark(for: "checkmark.shield"), "check-circle")
        XCTAssertEqual(ApprovalRow.mark(for: "xmark.shield"), "x-circle")
        XCTAssertEqual(ApprovalRow.mark(for: "shield"), "circle-dashed")
    }
}
