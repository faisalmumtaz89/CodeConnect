@testable import CodeConnectKit
import CryptoKit
import XCTest

/// Release 4 (minor 74): a read card carries the messages its read hands over, outside the hash, and is answered only
/// where they are shown. The message's JSON is the protocol crate's own (`ws.rs`,
/// `a_read_card_carries_its_mail_and_every_other_card_none`).
final class ReadCardMailTests: XCTestCase {
    private static let message =
        #"{"message_id":"m1","from_uid":"u1","from_computer":"lumen5090","from_project":"router","text":"Which checkpoint?","at":"2026-11-29T16:13:00.000Z"}"#

    /// A Claude read card as ccd raises it, with `mail` as given (nil: no key).
    private func readCard(mail: String?, tool: String = "mcp__codeconnect__msg_read") throws -> ApprovalCard {
        let text = "\(tool)\n{}"
        let hash = SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
        let mailKey = mail.map { #","mail":\#($0)"# } ?? ""
        let json =
            #"{"request_id":"r1","payload_hash":"\#(hash)","tool_name":"\#(tool)","tool_input":{},"display_text":"\#(text.replacingOccurrences(of: "\n", with: "\\n"))"\#(mailKey)}"#
        return try JSONDecoder().decode(ApprovalCard.self, from: Data(json.utf8))
    }

    func testAReadCardCarriesItsMessages() throws {
        let mail = try XCTUnwrap(try readCard(mail: "[\(Self.message)]").mail)
        XCTAssertEqual(mail.count, 1)
        XCTAssertEqual(mail[0].messageID, "m1")
        XCTAssertEqual(mail[0].fromUID, "u1")
        XCTAssertEqual(mail[0].fromComputer, "lumen5090")
        XCTAssertEqual(mail[0].fromProject, "router")
        XCTAssertEqual(mail[0].text, "Which checkpoint?")
        XCTAssertEqual(mail[0].at, ISO8601.parse("2026-11-29T16:13:00.000Z"))
    }

    func testNoneWaitingIsEmptyAndNoKeyIsNone() throws {
        XCTAssertEqual(try readCard(mail: "[]").mail, [])
        XCTAssertNil(try readCard(mail: nil).mail)
    }

    /// A batch this build can't read in full is no batch: never a card answered on messages only partly shown. The card
    /// itself still reads.
    func testABatchWithAnUnreadableMessageIsNone() throws {
        let noText = #"{"message_id":"m2","from_uid":"u1","from_computer":"lumen5090","from_project":"router","at":"2026-11-29T16:13:00.000Z"}"#
        let badTime = Self.message.replacingOccurrences(of: "2026-11-29T16:13:00.000Z", with: "yesterday")
        for mail in ["[\(Self.message),\(noText)]", "[\(badTime)]", #"{"not":"a list"}"#] {
            let card = try readCard(mail: mail)
            XCTAssertNil(card.mail, mail)
            XCTAssertEqual(card.requestID, "r1")
        }
    }

    private func surface(_ card: ApprovalCard, showsReadMail: Bool) -> DecisionCard.AnswerSurface {
        DecisionCard.answerSurface(
            card: card, agent: .claude, hold: .held, hookOnlyApprovals: true, showsReadMail: showsReadMail)
    }

    func testAReadCardIsAnsweredOnlyWhereItsMessagesAreShown() throws {
        let card = try readCard(mail: "[\(Self.message)]")
        XCTAssertEqual(surface(card, showsReadMail: true), .allowDeny(allowForSession: false))
        XCTAssertEqual(surface(try readCard(mail: "[]"), showsReadMail: true), .allowDeny(allowForSession: false))
        // An app that doesn't draw them, or a card with none to draw.
        XCTAssertEqual(surface(card, showsReadMail: false), .noneAnswerable)
        XCTAssertEqual(surface(try readCard(mail: nil), showsReadMail: true), .noneAnswerable)
    }

    func testOtherCardsAreAnsweredAsBefore() throws {
        let send = try readCard(mail: nil, tool: "mcp__codeconnect__msg_send")
        XCTAssertEqual(surface(send, showsReadMail: false), .allowDeny(allowForSession: false))
    }
}
