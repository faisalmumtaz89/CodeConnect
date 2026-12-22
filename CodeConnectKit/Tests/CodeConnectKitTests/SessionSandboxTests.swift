import XCTest

@testable import CodeConnectKit

/// A session's sandbox block (board C7): where it runs and the way home, or on a computer the way to the Default
/// provider; live sessions only, dimmed with the reason.
final class SessionSandboxTests: XCTestCase {
    private func summary(
        place: String? = nil, lifecycle: String = "live", agent: String = "claude", branch: String? = "main",
        archived: Bool = false, startedBy: Bool = false
    ) throws -> SessionSummary {
        let fields = [
            place.map { #""place":{"at":"\#($0)","here":true}"# }, branch.map { #""git_branch":"\#($0)""# },
            archived ? #""archived":true"# : nil,
            startedBy ? #""started_by":{"session_uid":"main","reports_on_end":false}"# : nil,
        ].compactMap { $0 }.joined(separator: ",")
        return try JSONDecoder().decode(
            SessionSummary.self,
            from: Data(
                """
                {"session_uid":"u1","session_id":"u1","cwd":"/work/app","project_label":"app","lifecycle":"\(lifecycle)",
                 "link":"attached","last_seq":1,"created_at":"2026-12-14T10:00:00Z","updated_at":"2026-12-14T10:00:00Z",
                 "blocked_on":[],"agent":"\(agent)"\(fields.isEmpty ? "" : "," + fields)}
                """.utf8))
    }

    private func block(
        _ summary: SessionSummary, minor: UInt32 = Wire.sandboxStartMinor, offline: Bool = false, startedOpen: Bool = false,
        paused: Bool = false, vcpuMS: UInt64 = 0, chosen: SandboxProvider? = .e2b
    ) -> SessionSandbox? {
        SessionSandbox.of(
            summary, home: "lumen5090", homeMinor: minor, homeOffline: offline, startedOpen: startedOpen, record: nil,
            paused: paused, vcpuMS: vcpuMS, chosen: chosen)
    }

    /// **A session names its provider only while it runs in one.**
    func testASessionNamesItsSandboxProvider() throws {
        XCTAssertNil(try summary().sandboxProvider)
        XCTAssertNil(try summary(place: "home").sandboxProvider)
        XCTAssertEqual(try summary(place: "E2B").sandboxProvider, "E2B")
    }

    /// **In a sandbox the block says where it runs, for how long, and the way home**; paused, how long it ran.
    func testASandboxSessionSaysWhereItRunsAndOffersTheWayHome() throws {
        let sandbox = try XCTUnwrap(block(try summary(place: "E2B"), vcpuMS: 4_560_000))
        XCTAssertEqual(sandbox.size, "E2B · 2 vCPU · 4 GB")
        XCTAssertEqual(sandbox.ran, "Running 38m · 1.3 vCPU-hours so far")
        XCTAssertEqual(sandbox.move, .init(title: "Move to lumen5090", unavailable: nil))
        XCTAssertEqual(block(try summary(place: "E2B"), paused: true, vcpuMS: 4_560_000)?.ran, "Ran 38m · 1.3 vCPU-hours")
        XCTAssertEqual(SandboxSessionWords.ran(vcpuMS: 7_200_000, cpus: 2, paused: false), "Running 1h · 2.0 vCPU-hours so far")
        XCTAssertEqual(SandboxSessionWords.ran(vcpuMS: 8_280_000, cpus: 2, paused: false), "Running 1h 9m · 2.3 vCPU-hours so far")
        XCTAssertEqual(SandboxSessionWords.ran(vcpuMS: 0, cpus: 2, paused: false), "Running 0m · 0 vCPU-hours so far")
    }

    /// **On a computer the block is one item, the Default provider, and is dimmed with its reason** (home's age first).
    func testAComputerSessionOffersTheDefaultProviderOrWhyNot() throws {
        let home = try summary()
        XCTAssertEqual(block(home)?.move, .init(title: "Move to E2B", unavailable: nil))
        XCTAssertNil(block(home)?.size)
        XCTAssertEqual(block(home, offline: true)?.move.unavailable, "lumen5090 is offline")
        XCTAssertEqual(
            block(home, minor: Wire.sandboxStartMinor - 1)?.move.unavailable,
            StartSandboxWords.olderHome("lumen5090"))
        XCTAssertEqual(block(try summary(startedBy: true))?.move.unavailable, "Choose a sandbox when it’s started")
        XCTAssertEqual(block(home, startedOpen: true)?.move.unavailable, "Choose a sandbox when it’s started")
        XCTAssertEqual(block(try summary(branch: nil))?.move.unavailable, "Needs a git branch with a commit")
        XCTAssertEqual(block(try summary(agent: "opencode"))?.move.unavailable, "Not with OpenCode yet")
        XCTAssertNil(block(try summary(agent: "codex"))?.move.unavailable)
    }

    /// **Only a session that can go on, and no block where no provider is added.** The way home from a sandbox is dimmed only
    /// while home is away.
    func testOnlyASessionThatCanGoOnHasASandboxBlock() throws {
        XCTAssertNil(block(try summary(lifecycle: "exited")))
        XCTAssertNil(block(try summary(place: "E2B", lifecycle: "exited")))
        XCTAssertNil(block(try summary(archived: true)))
        XCTAssertNil(block(try summary(), chosen: nil))
        XCTAssertEqual(block(try summary(place: "E2B"), offline: true)?.move.unavailable, "lumen5090 is offline")
        XCTAssertNil(block(try summary(place: "E2B", startedBy: true))?.move.unavailable, "a sandbox session can always go home")
    }
}
