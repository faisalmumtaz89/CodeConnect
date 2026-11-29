import XCTest

@testable import CodeConnectKit

/// A started session's block row says its command is running only while it runs (50, 51), through the app's own path:
/// ccd's capture of a Codex command the phone allowed (`phone-turn-stream-0.153.4.json`): its call, its card, the
/// answer, then its result (seqs 1–7). Once the result is in, the answered card is the session's last item, and the row
/// reads the session's status.
@MainActor
final class BlockRowFinishedCallTests: XCTestCase {

    func testAnAllowedCommandThatHasFinishedIsNotRunning() async throws {
        let url = try XCTUnwrap(
            Bundle(for: type(of: self)).url(forResource: "phone-turn-stream-0.153.4", withExtension: "json"))
        let frames = try XCTUnwrap(try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))["frames"]?.arrayValue)
        let events = frames.dropFirst().prefix(7)
        let uid = try XCTUnwrap(events.first?["event"]?["session_uid"]?.stringValue)

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("block-row-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(cache: EventCache(root: root))
        model.connection.simulateConnectedForTesting()
        addTeardownBlock { @MainActor in model.scenePhaseChanged(to: .background) }
        let summary: JSONValue = .object([
            "session_uid": .string(uid), "session_id": .string("cc-1"), "cwd": .string("/work"),
            "project_label": .string("work"), "lifecycle": .string("live"), "link": .string("attached"),
            "last_seq": .int(7), "agent": .string("codex"), "codex_link": .string("subscribed"), "blocked_on": .array([]),
            "created_at": .string("2026-09-07T00:00:00Z"), "updated_at": .string("2026-09-07T00:00:00Z"),
        ])
        for frame in [JSONValue.object(["type": .string("sessions"), "sessions": .array([summary])])] + events {
            model.connection.injectForTesting(try XCTUnwrap(try JSONDecoder().decode(ServerMessage.self, from: JSONEncoder().encode(frame))))
        }
        var row: FleetRow?
        for _ in 0..<100 {
            if let first = model.fleet.first, first.activity != nil { row = first; break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let shown = try XCTUnwrap(row, "no fleet row with an activity: \(model.fleet)")
        XCTAssertEqual(shown.activity?.argument?.contains("touch"), true, "the answered card for the command is last")
        XCTAssertEqual(StartAskWords.doing(shown), shown.status.label)
    }
}
