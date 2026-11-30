import XCTest

@testable import CodeConnectKit

/// **The messages a Stop kept from their agent, as cards** (`StoppedCards`): each `send_not_sent {stopped}` notice the
/// daemon filed, joined by `request_id` to the person's own row for its words, in the order the notices came, until a
/// `send_not_sent_settled` event for it says it was sent again or deleted.
final class StoppedCardsTests: XCTestCase {

    private func event(_ seq: UInt64, _ kind: String, _ payload: [String: JSONValue]) throws -> Event {
        let json = """
            {"seq":\(seq),"session_id":"cc-1","ts":"2026-11-30T20:00:0\(seq).000Z",
             "kind":"\(kind)","source":"daemon","payload":\(JSONValue.object(payload).canonicalJSONString)}
            """
        return try JSONDecoder().decode(Event.self, from: Data(json.utf8))
    }

    private func said(_ seq: UInt64, _ requestID: String, _ text: String) throws -> Event {
        try event(seq, "user_message", [
            "type": .string("user"), "request_id": .string(requestID),
            "message": .object(["role": .string("user"), "content": .string(text)]),
        ])
    }

    private func stopped(_ seq: UInt64, _ requestID: String) throws -> Event {
        try event(seq, "notification", [
            "notification_type": .string("send_not_sent"), "message": .string("Not sent: stopped"),
            "request_id": .string(requestID), "reason": .string("stopped"),
        ])
    }

    /// Its own kind, so an app that knows nothing of it draws nothing for it.
    private func settled(_ seq: UInt64, _ requestID: String, _ how: String) throws -> Event {
        try event(seq, "send_not_sent_settled", ["request_id": .string(requestID), "how": .string(how)])
    }

    func testEachStoppedSendIsACardWithItsWordsInTheOrderItsNoticeCame() throws {
        let events = [
            try said(1, "r-a", "continue"), try said(2, "r-b", "and keep it short"),
            try stopped(3, "r-a"), try stopped(4, "r-b"),
        ]
        XCTAssertEqual(
            StoppedCards.of(events),
            [.init(requestID: "r-a", text: "continue"), .init(requestID: "r-b", text: "and keep it short")])
    }

    func testASettledCardGoesWhicheverWayItWasSettled() throws {
        let events = [
            try said(1, "r-a", "continue"), try said(2, "r-b", "and keep it short"), try said(3, "r-c", "then test"),
            try stopped(4, "r-a"), try stopped(5, "r-b"), try stopped(6, "r-c"),
            try settled(7, "r-a", "sent"), try settled(8, "r-c", "deleted"),
        ]
        XCTAssertEqual(StoppedCards.of(events), [.init(requestID: "r-b", text: "and keep it short")])
    }

    func testASendThatRanIsNoCardAndANoticeFiledTwiceIsOne() throws {
        let events = [
            try said(1, "r-a", "this ran"), try said(2, "r-b", "this did not"),
            try stopped(3, "r-b"), try stopped(4, "r-b"),
        ]
        XCTAssertEqual(StoppedCards.of(events), [.init(requestID: "r-b", text: "this did not")])
    }

    func testANoticeWhoseWordsAreNotLoadedIsNoCard() throws {
        XCTAssertEqual(StoppedCards.of([try stopped(1, "r-gone")]), [])
    }

    /// The settle notice is the cards' business, as the stopped notice is: neither draws a row of its own.
    func testASettledNoticeDrawsNoRow() throws {
        let events = [try said(1, "r-a", "continue"), try stopped(2, "r-a"), try settled(3, "r-a", "deleted")]
        let notices = TimelineBuilder.build(events).filter {
            if case .notice = $0.content { return true } else { return false }
        }
        XCTAssertEqual(notices, [])
    }
}
