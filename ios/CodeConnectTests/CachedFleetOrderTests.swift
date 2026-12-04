import XCTest

@testable import CodeConnectKit

/// The saved fleet a cold open shows first is already in the order it settles into. The Mac list holds the place of
/// a session opened at launch (an update's Restart reopens one) from the first list that has it, so a first list
/// ordered by the daemon's stamps, before each run's saved events say when it last did anything, would hold that
/// session in a place the settled list does not give it.
@MainActor
final class CachedFleetOrderTests: XCTestCase {
    private let stamped = "01M9STAMPED000000000000000"
    private let active = "01M9ACTV000000000000000000"

    func testTheFirstSavedListIsInItsSettledOrder() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cached-order-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let cache = EventCache(root: root)
        // `stamped` carries the later daemon stamp, `active` the later event: by its events, `active` is the newer.
        await cache.saveFleet([
            try summary(stamped, updated: "2026-12-03T09:20:17.000Z"),
            try summary(active, updated: "2026-12-03T09:20:16.000Z"),
        ])
        await cache.saveEvents([try event(stamped, at: "2026-12-03T08:00:00.000Z")], key: stamped)
        await cache.saveEvents([try event(active, at: "2026-12-03T09:00:00.000Z")], key: active)
        let model = AppModel(cache: cache)

        let loading = Task { await model.loadCachedFleetForTesting() }
        while model.fleet.isEmpty { await Task.yield() }
        let first = order(model)
        await loading.value

        XCTAssertEqual(order(model), [active, stamped], "the settled order follows each run's last event")
        XCTAssertEqual(first, order(model), "the first list shown is the settled one")
    }

    private func order(_ model: AppModel) -> [String] {
        SessionList(model.fleet, grouping: .none).groups.flatMap(\.entries).map(\.id)
    }

    private func summary(_ uid: String, updated: String) throws -> SessionSummary {
        try JSONDecoder().decode(SessionSummary.self, from: Data("""
            {"session_uid":"\(uid)","session_id":"\(uid)","cwd":"/tmp/order","lifecycle":"exited","link":"detached",
             "last_seq":1,"created_at":"2026-12-01T00:00:00.000Z","updated_at":"\(updated)","blocked_on":[]}
            """.utf8))
    }

    private func event(_ uid: String, at ts: String) throws -> Event {
        try JSONDecoder().decode(Event.self, from: Data("""
            {"kind":"user_message","seq":1,"payload":{"text":"order"},"source":"daemon","session_id":"\(uid)",
             "session_uid":"\(uid)","ts":"\(ts)"}
            """.utf8))
    }
}
