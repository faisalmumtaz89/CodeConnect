import CryptoKit
import XCTest

@testable import CodeConnectKit

/// A started session's block row says its command is running only while it runs (50, 51), through the app's own path:
/// ccd's capture of a Codex command the phone allowed (`phone-turn-stream-0.153.4.json`): its call, its card, the
/// answer, then its result (seqs 1–7). Once the result is in, the answered card is the session's last item, and the row
/// reads the session's status.
@MainActor
final class BlockRowFinishedCallTests: XCTestCase {

    func testAnAllowedCommandThatHasFinishedIsNotRunning() async throws {
        let shown = try await allowed(through: 7)
        XCTAssertEqual(shown.activity?.argument?.contains("touch"), true, "the command answered is the row's")
        XCTAssertEqual(StartAskWords.doing(shown), shown.status.label)
    }

    /// Between the answer (seq 6) and the result (seq 7) the command runs, and the row says so.
    func testAnAllowedCommandStillRunningIsRunning() async throws {
        let row = try await allowed(through: 6)
        XCTAssertEqual(StartAskWords.doing(row), "Running touch /work/marker.txt")
    }

    /// The capture's session after its first `count` events, as the fleet shows it.
    private func allowed(through count: Int) async throws -> FleetRow {
        let url = try XCTUnwrap(
            Bundle(for: type(of: self)).url(forResource: "phone-turn-stream-0.153.4", withExtension: "json"))
        let frames = try XCTUnwrap(try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))["frames"]?.arrayValue)
        let events = frames.dropFirst().prefix(count)
        let uid = try XCTUnwrap(events.first?["event"]?["session_uid"]?.stringValue)

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("block-row-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(cache: EventCache(root: root))
        model.connection.simulateConnectedForTesting()
        addTeardownBlock { @MainActor in model.scenePhaseChanged(to: .background) }
        let summary: JSONValue = .object([
            "session_uid": .string(uid), "session_id": .string("cc-1"), "cwd": .string("/work"),
            "project_label": .string("work"), "lifecycle": .string("live"), "link": .string("attached"),
            "last_seq": .int(Int64(count)), "agent": .string("codex"), "codex_link": .string("subscribed"), "blocked_on": .array([]),
            "created_at": .string("2026-09-07T00:00:00Z"), "updated_at": .string("2026-09-07T00:00:00Z"),
        ])
        for frame in [JSONValue.object(["type": .string("sessions"), "sessions": .array([summary])])] + events {
            model.connection.injectForTesting(try XCTUnwrap(try JSONDecoder().decode(ServerMessage.self, from: JSONEncoder().encode(frame))))
        }
        // The row once it has stopped changing: every event built into its session.
        var seen: FleetRow?
        for _ in 0..<100 {
            try await Task.sleep(for: .milliseconds(50))
            guard let row = model.fleet.first, row.activity != nil else { continue }
            if row == seen { return row }
            seen = row
        }
        return try XCTUnwrap(seen, "no fleet row with an activity: \(model.fleet)")
    }

    // MARK: A waiting row names its card

    /// A Claude session waiting on its card for `git push origin main`, with `then` after the card: its calls as Claude's
    /// SDK files them (a `tool_use` in an agent message, a `tool_result` message), the card as minor 22 holds it.
    private func waiting(cardArrived: Bool, then: [JSONValue]) async throws -> FleetRow {
        let uid = "01K1B3XQ8ZC0DE5FGH7JKMNPQR"
        func event(_ seq: Int, _ kind: String, _ payload: JSONValue, source: String = "sdk") -> JSONValue {
            .object([
                "session_uid": .string(uid), "session_id": .string("cc-1"), "seq": .int(Int64(seq)),
                "ts": .string("2026-10-08T00:00:0\(seq).000Z"), "kind": .string(kind), "payload": payload,
                "source": .string(source), "source_event_id": .string("e\(seq)"),
            ])
        }
        func use(_ id: String, _ command: String) -> JSONValue {
            .object(["message": .object(["content": .array([.object([
                "type": .string("tool_use"), "id": .string(id), "name": .string("Bash"),
                "input": .object(["command": .string(command)]),
            ])])])])
        }
        var events = [event(1, "agent_message", use("toolu_allowed", "git push origin main"))]
        if cardArrived {
            let url = try XCTUnwrap(Bundle(for: type(of: self)).url(forResource: "minor-22-wire", withExtension: "json"))
            var request = try XCTUnwrap(try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))["held_request"]?.objectValue)
            var payload = try XCTUnwrap(request["payload"]?.objectValue)
            var card = try XCTUnwrap(payload["card"]?.objectValue)
            let input = JSONValue.object(["command": .string("git push origin main")])
            let text = "Bash\n\(input.canonicalJSONString)"
            card["tool_input"] = input
            card["display_text"] = .string(text)
            card["payload_hash"] = .string(SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined())
            payload["card"] = .object(card)
            request["payload"] = .object(payload)
            request["seq"] = .int(2)
            request["session_uid"] = .string(uid)
            events.append(.object(request))
        }
        events += then.enumerated().map { event(events.count + 1 + $0.offset, $0.element["kind"]!.stringValue!, $0.element["payload"]!) }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("block-row-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(cache: EventCache(root: root))
        model.connection.simulateConnectedForTesting()
        addTeardownBlock { @MainActor in model.scenePhaseChanged(to: .background) }
        let summary: JSONValue = .object([
            "session_uid": .string(uid), "session_id": .string("cc-1"), "cwd": .string("/work"),
            "project_label": .string("work"), "lifecycle": .string("live"), "link": .string("attached"),
            "last_seq": .int(Int64(events.count)), "blocked_on": .array([.string("toolu_allowed")]),
            "created_at": .string("2026-10-08T00:00:00Z"), "updated_at": .string("2026-10-08T00:00:00Z"),
        ])
        let frames = [JSONValue.object(["type": .string("sessions"), "sessions": .array([summary])])]
            + events.map { JSONValue.object(["type": .string("event"), "event": $0]) }
        for frame in frames {
            model.connection.injectForTesting(try XCTUnwrap(try JSONDecoder().decode(ServerMessage.self, from: JSONEncoder().encode(frame))))
        }
        // The row once it is blocked and has stopped changing: every event built into its session.
        var seen: FleetRow?
        for _ in 0..<100 {
            try await Task.sleep(for: .milliseconds(50))
            guard let row = model.fleet.first, row.status == .blocked else { continue }
            if row == seen { return row }
            seen = row
        }
        return try XCTUnwrap(seen, "no blocked row: \(model.fleet)")
    }

    /// Claude's parallel calls: the card waits while a call allowed without asking has finished after it.
    func testAWaitingRowNamesItsCardNotTheCallThatFinishedAfterIt() async throws {
        let row = try await waiting(cardArrived: true, then: [
            .object(["kind": .string("agent_message"), "payload": .object(["message": .object(["content": .array([.object([
                "type": .string("tool_use"), "id": .string("toolu_status"), "name": .string("Bash"),
                "input": .object(["command": .string("git status")]),
            ])])])])]),
            .object(["kind": .string("tool_result"), "payload": .object(["message": .object(["content": .array([.object([
                "type": .string("tool_result"), "tool_use_id": .string("toolu_status"), "content": .string("clean"),
                "is_error": .bool(false),
            ])])])])]),
        ])
        XCTAssertEqual(StartAskWords.doing(row), "Waiting for you · asks to run git push origin main")
    }

    /// Blocked before its card has arrived (ccd's `blocked_on` ahead of the card): no ask to name yet.
    func testAWaitingRowWhoseCardHasNotArrivedNamesNoAsk() async throws {
        let row = try await waiting(cardArrived: false, then: [])
        XCTAssertEqual(StartAskWords.doing(row), "Waiting for you")
    }
}
