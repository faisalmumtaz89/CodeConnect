import XCTest

@testable import CodeConnectKit

/// A started session's opening (Release 3, 52), against ccd's own bytes (`r3-started.json`): its `started_by` notice drawn
/// first as "Started by … · you approved at <time>", and its first message, the brief, marked as its main's — whether ccd
/// filed the notice after the brief (a Claude child) or before it (a Codex child).
final class StartedByOpeningTests: XCTestCase {

    /// A child's recorded first events. The recording keeps each event's own fields; the two an app's event also
    /// carries, where missing (its run's name, its source), are added as ccd sends them for a run it started.
    private func events(_ key: String) throws -> [Event] {
        let url = try XCTUnwrap(Bundle(for: type(of: self)).url(forResource: "r3-started", withExtension: "json"))
        let wire = try XCTUnwrap(try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url)).objectValue)
        return try XCTUnwrap(wire[key]?.arrayValue).map { value in
            var event = try XCTUnwrap(value.objectValue)
            event["session_id"] = event["session_uid"]
            if event["source"] == nil { event["source"] = .string("daemon") }
            return try JSONDecoder().decode(Event.self, from: Data(JSONValue.object(event).canonicalJSONString.utf8))
        }
    }

    func testTheOpeningIsWhoStartedItThenTheBriefMarkedAsTheirs() throws {
        for (key, main) in [
            ("claude_child_first_events", "01M8GDGCW14NMYX3JSAXYZGD64"), ("codex_child_first_events", "01M8GDH21PXPFPG181YR3FSGYZ"),
        ] {
            let items = TimelineBuilder.drawn(TimelineBuilder.build(try events(key)))
            let startedBy = try XCTUnwrap(items.firstIndex { if case .notice(let n) = $0.content { n.startedBy != nil } else { false } }, key)
            let brief = try XCTUnwrap(items.firstIndex { if case .userMessage = $0.content { true } else { false } }, key)
            XCTAssertEqual(startedBy, 0, "\(key): who started it is the opening's first row")
            XCTAssertEqual(brief, 1, "\(key): then at once the brief")
            guard case .notice(let notice) = items[startedBy].content else { return XCTFail(key) }
            XCTAssertEqual(notice.startedBy?.mainUID, main, key)
            XCTAssertEqual(items[brief].briefFrom, main, key)
            XCTAssertEqual(items.filter { $0.briefFrom != nil }.count, 1, "\(key): the brief alone")
        }
    }

    func testTheWords() {
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        let time = at.formatted(.dateTime.hour().minute())
        XCTAssertEqual(StartAskWords.startedBy("Rebuild Settings", at: at), "Started by “Rebuild Settings” · you approved at \(time)")
        XCTAssertEqual(StartAskWords.startedBy(nil, at: at), "Started by another session · you approved at \(time)")
        XCTAssertEqual(StartAskWords.briefFrom("Rebuild Settings"), "From “Rebuild Settings”")
        XCTAssertEqual(StartAskWords.startedByHeader("Rebuild Settings"), "Started by “Rebuild Settings”")
    }

    /// A child opened past its first page (its brief not loaded, its started_by loaded): a later message is not the
    /// brief, so nothing is marked as the main's.
    func testALaterMessageIsNeverTheBrief() throws {
        let opening = try events("claude_child_first_events")
        var later = try XCTUnwrap(try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(opening[1])).objectValue)
        later["seq"] = .int(10)
        later["payload"] = .object(["text": .string("Which pane next?")])
        let loaded = opening.filter { $0.seq >= 3 }
            + [try JSONDecoder().decode(Event.self, from: Data(JSONValue.object(later).canonicalJSONString.utf8))]
        XCTAssertTrue(TimelineBuilder.build(loaded).allSatisfy { $0.briefFrom == nil })
    }
}

