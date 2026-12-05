import XCTest

@testable import CodeConnectKit

final class StoppedTurnTests: XCTestCase {
    func testRecordedStopsStayWithTheirTurn() throws {
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let file = directory.appendingPathComponent("../../../fixtures/claude/sdk-session-events.json")
        let capture = try JSONDecoder().decode([Event].self, from: Data(contentsOf: file))
        let ends = capture.filter(\.isStoppedTurnEnd)
        let first = try XCTUnwrap(ends.first)
        let second = try XCTUnwrap(ends.first { $0.turnID != first.turnID })
        let marker = try XCTUnwrap(capture.first { $0.turnID == first.turnID && $0.isClaudeInterrupt })

        func stopped(_ events: [Event]) -> [UInt64] {
            TimelineBuilder.build(events).compactMap { item in
                guard case .notice(let notice) = item.content, notice.kind == .turnInterrupted else { return nil }
                return item.seq
            }
        }
        XCTAssertEqual(stopped([marker]), [marker.seq])
        XCTAssertEqual(stopped([marker, first]), [marker.seq])
        let data = try JSONEncoder().encode(first)
        var replay = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        replay["seq"] = first.seq + 1
        let repeatedEnd = try JSONDecoder().decode(Event.self, from: JSONSerialization.data(withJSONObject: replay))
        XCTAssertEqual(stopped([first, repeatedEnd, second]), [first.seq, second.seq])
    }
}
