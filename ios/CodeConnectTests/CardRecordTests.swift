import CryptoKit
import XCTest

@testable import CodeConnect
@testable import CodeConnectKit

/// **An answered card in the Mac conversation is one line** (`DecisionCard.record`) when its ending is settled and
/// happy, and stays whole, with its banner, for every other ending. The outcomes are a daemon's own
/// (`minor-34-wire.json`); the cards are the shapes ccd files.
final class CardRecordTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func recorded(_ key: String) throws -> AnswerOutcome {
        let url = try XCTUnwrap(Bundle(for: type(of: self)).url(forResource: "minor-34-wire", withExtension: "json"))
        let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let event = try XCTUnwrap(root[key] as? [String: Any])
        let payload = try JSONSerialization.data(withJSONObject: try XCTUnwrap(event["payload"]))
        return try JSONDecoder().decode(AnswerOutcome.self, from: payload)
    }

    /// A card as ccd files one: `display_text` is `"{tool}\n{input}"` and `payload_hash` its SHA-256, unless `hash`
    /// says otherwise.
    private func card(_ tool: String, _ input: [String: JSONValue], hash: String? = nil) throws -> ApprovalCard {
        let display = "\(tool)\n\(JSONValue.object(input).canonicalJSONString)"
        let digest = hash ?? SHA256.hash(data: Data(display.utf8)).map { String(format: "%02x", $0) }.joined()
        let frame: JSONValue = .object([
            "request_id": .string("r1"), "tool_name": .string(tool), "tool_input": .object(input),
            "display_text": .string(display), "payload_hash": .string(digest), "risk": .object(["class": .string("medium")]),
        ])
        return try JSONDecoder().decode(ApprovalCard.self, from: Data(frame.canonicalJSONString.utf8))
    }

    private var agyCommand: ApprovalCard {
        get throws { try card("cat NOTE.txt", ["command": .string("cat NOTE.txt")]) }
    }

    private func outcome(
        _ decision: AnswerDecision, by resolvedBy: ResolvedBy = .phone, detail: String? = nil,
        indeterminate: Bool = false
    ) -> AnswerOutcome {
        AnswerOutcome(
            requestID: "r1", sessionID: "s", decision: decision, resolvedBy: resolvedBy, answeredOn: .mac,
            appliedVia: .hookReturn, resolvedAt: "2027-01-15T08:00:00Z", detail: detail, indeterminate: indeterminate)
    }

    private func record(
        _ card: ApprovalCard, attempt: AnswerAttempt? = nil, persisted: AnswerOutcome? = nil,
        codex: CodexResolution? = nil, isBacked: Bool = false
    ) -> DecisionCard.Record? {
        DecisionCard.record(
            card: card, attempt: attempt, persisted: persisted, codex: codex, isBacked: isBacked, now: now, on: .mac)
    }

    /// This Mac's answer, and the same answer read back after a reload, are one line: what was decided and where,
    /// a shield, and how long ago.
    func testAHappyEndingIsOneLine() throws {
        let mac = try recorded("answered_on_mac")
        for line in [record(try agyCommand, attempt: .applied(mac)), record(try agyCommand, persisted: mac)] {
            let line = try XCTUnwrap(line)
            XCTAssertEqual(line.text, "\(mac.decisionLabel) from a Mac")
            XCTAssertEqual(line.age, Format.ago(since: mac.resolvedDate, now: now))
        }
        XCTAssertEqual(record(try agyCommand, attempt: .applied(outcome(.allow)))?.icon, "checkmark.shield")
        XCTAssertEqual(record(try agyCommand, persisted: outcome(.allow))?.text, "Allowed from a Mac")
        XCTAssertEqual(
            record(try agyCommand, persisted: outcome(.optionId("acceptForSession")))?.text,
            "Allowed for this session from a Mac")
        let denied = try XCTUnwrap(record(try agyCommand, persisted: outcome(.deny)))
        XCTAssertEqual(denied.text, "Denied from a Mac")
        XCTAssertEqual(denied.icon, "xmark.shield")
        let closed = try XCTUnwrap(
            record(try agyCommand, persisted: outcome(.deny, by: .timeout, detail: AnswerOutcome.turnStopped)))
        XCTAssertEqual(closed.text, "Closed when the turn was stopped")
        XCTAssertEqual(closed.icon, "shield")
    }

    /// Every other ending keeps the whole card and its banner.
    func testEveryOtherEndingKeepsTheCard() throws {
        let allowed = outcome(.allow)
        let unsettled: [(String, DecisionCard.Record?)] = [
            ("unconfirmed answer", record(try agyCommand, attempt: .indeterminate(outcome(.allow, indeterminate: true)))),
            ("unconfirmed record", record(try agyCommand, persisted: outcome(.allow, indeterminate: true))),
            ("duplicate", record(try agyCommand, attempt: .duplicate(outcome: allowed, staleHash: false))),
            ("refused", record(try agyCommand, attempt: .rejected("no"))),
            ("not delivered", record(try agyCommand, attempt: .failed("offline"))),
            ("out of date", record(try agyCommand, attempt: .staleCard("old"))),
            ("no longer available", record(try agyCommand)),
            ("pending", record(try agyCommand, isBacked: true)),
            (
                "a text that does not match its hash",
                record(
                    try card("cat NOTE.txt", ["command": .string("cat NOTE.txt")], hash: String(repeating: "0", count: 64)),
                    persisted: allowed)
            ),
        ]
        for (ending, line) in unsettled { XCTAssertNil(line, ending) }
    }

    /// A Codex answer reads as Codex's own banner title, never "Allowed", and with no age: the wire says no time.
    /// A Codex question that went away keeps its card.
    func testACodexAnswerReadsAnsweredWithNoAge() throws {
        let command = try card("command", ["command": .string("npm test")])
        let answered = try XCTUnwrap(
            record(command, codex: .answered(by: .phone, decision: .optionId("accept"), answeredOn: .mac)))
        XCTAssertEqual(answered.text, "Answered from a Mac")
        XCTAssertNil(answered.age)
        XCTAssertEqual(answered.icon, "shield")
        XCTAssertNil(record(command, codex: .cleared(cause: .turnAborted)))
        XCTAssertNil(record(command, codex: .timeout))
    }

    /// The line names the call: agy's command card by Codex's word, "command", and its command; a Claude tool and a
    /// Codex command as their rows already read.
    func testTheLineNamesTheCall() throws {
        XCTAssertEqual(try agyCommand.shownName(agent: .antigravity), "command")
        XCTAssertEqual(try agyCommand.shownArgument(agent: .antigravity), "cat NOTE.txt")
        let bash = try card("Bash", ["command": .string("git push origin main")])
        XCTAssertEqual(bash.shownName(agent: .claude), "Bash")
        XCTAssertEqual(bash.shownArgument(agent: .claude), "git push origin main")
        let codex = try card("command", ["command": .string("npm test")])
        XCTAssertEqual(codex.shownName(agent: .codex), "command")
        XCTAssertEqual(codex.shownArgument(agent: .codex), "npm test")
    }

    /// The iPhone's resolved row reads its words from the same rule.
    func testTheIPhoneRowReadsTheSameWords() {
        for answer in [outcome(.allow), outcome(.deny), outcome(.allow, indeterminate: true)] {
            XCTAssertEqual(ApprovalRow.resolutionText(for: answer), DecisionCard.resolutionText(for: answer))
        }
    }
}
