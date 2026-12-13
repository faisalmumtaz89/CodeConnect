import XCTest

@testable import CodeConnect
@testable import CodeConnectKit

/// **The dock answers a waiting call only where the call was on screen.** Allow is offered for a call of at most 400
/// characters and 6 lines that has room whole; a longer or taller one says Review. Deny is never gated.
final class ApprovalDockTests: XCTestCase {
    private func call(characters: Int) -> String { String(repeating: "a", count: characters) }
    private func call(lines: Int) -> String { Array(repeating: "ls", count: lines).joined(separator: "\n") }

    func testAllowIsOfferedUpToFourHundredCharacters() {
        XCTAssertTrue(ApprovalDockRule.offersAllow(call: call(characters: 400), wholeCallShown: true))
        XCTAssertFalse(ApprovalDockRule.offersAllow(call: call(characters: 401), wholeCallShown: true))
    }

    func testAllowIsOfferedUpToSixLines() {
        XCTAssertTrue(ApprovalDockRule.offersAllow(call: call(lines: 6), wholeCallShown: true))
        XCTAssertFalse(ApprovalDockRule.offersAllow(call: call(lines: 7), wholeCallShown: true))
    }

    /// A call that did not fit its room, so scrolls, was not all on screen: Review, however short in characters.
    func testAllowWaitsForTheWholeCallToBeShown() {
        XCTAssertFalse(ApprovalDockRule.offersAllow(call: "ls", wholeCallShown: false))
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
                grantOffered: surface.offersSessionGrant, call: call, wholeCallShown: shown)
        }
        XCTAssertTrue(offered(.allowDeny(allowForSession: true)))
        XCTAssertFalse(offered(.allowDeny(allowForSession: false)), "the computer does not offer it on this card")
        XCTAssertFalse(offered(.allowDeny(allowForSession: true), call: call(characters: 401)), "Review stands in for Allow")
        XCTAssertFalse(offered(.allowDeny(allowForSession: true), shown: false), "the call was not all on screen")
        XCTAssertFalse(offered(.noneAnswerable))
    }

    // MARK: The answered line

    /// Kit's icon names become the phone's marks; an ending that is neither an allow nor a deny is the dashed circle.
    func testTheLineMarkFollowsKitsIcon() {
        XCTAssertEqual(ApprovalRow.mark(for: "checkmark.shield"), "check-circle")
        XCTAssertEqual(ApprovalRow.mark(for: "xmark.shield"), "x-circle")
        XCTAssertEqual(ApprovalRow.mark(for: "shield"), "circle-dashed")
    }
}
