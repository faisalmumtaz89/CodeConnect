import XCTest
@testable import CodeConnectKit

/// What a session in a sandbox waits on (C10, C12, C13, C14): its words, the link's state and the timeline's notices,
/// against stand-in providers and homes.
@MainActor
final class SandboxStatesTests: XCTestCase {
    private func standing(
        paused: Bool = true, waking: Bool = false, capped: Bool = false, signIn: SandboxStanding.SignIn? = nil,
        agent: StartAgent = .claude
    ) -> SandboxStanding {
        SandboxStanding(
            provider: .e2b, agent: agent, home: "lumen5090", paused: paused, waking: waking, quietAt: nil, capped: capped,
            signIn: signIn)
    }

    // MARK: Words

    func testTheWordsOfThePausedCapAndSignInStates() {
        XCTAssertEqual(standing().state, "Paused")
        XCTAssertEqual(standing(waking: true).state, "Waking")
        XCTAssertEqual(standing(paused: false).state, nil)
        XCTAssertEqual(standing().place, "E2B · Paused")
        XCTAssertEqual(standing(waking: true).place, "E2B · Waking")
        XCTAssertEqual(standing(paused: false).place, nil)
        XCTAssertEqual(standing().prompt, "Reply to wake Claude on E2B")
        XCTAssertEqual(standing(capped: true).prompt, "Raise the cap or move the session to carry on")
        XCTAssertEqual(SandboxStateWords.capTitle(.e2b), "E2B monthly cap reached")
        XCTAssertEqual(SandboxStateWords.capLine(.e2b), "Every E2B session is paused.")
        XCTAssertEqual(
            SandboxStateWords.capUse(SandboxBudget(cap: 500, used: 503.2), resets: Date(timeIntervalSince1970: 1_798_761_600)),
            "500 of 500 vCPU-hours · resets Jan 1")
    }

    /// **A sign-in that ran out says what gives the agent a new one**: its computer on, Claude allowed for another year, or
    /// what its computer gave as the reason, which asks for no approval.
    func testTheWordsOfASignInThatRanOut() {
        for (agent, signIn, title, line, prompt) in [
            (StartAgent.codex, SandboxStanding.SignIn.homeOff, "Codex’s sign-in ran out",
             "Turn on lumen5090, then send your message again.", "Turn on lumen5090 to carry on"),
            (.claude, .homeOff, "Claude Code needs your approval again",
             "Turn on lumen5090, then allow Claude for another year.", "Turn on lumen5090 to carry on"),
            (.claude, .allow(account: "a"), "Claude Code needs your approval again",
             "Allow it for another year, then send your message again.", "Allow Claude again to carry on"),
            (.codex, .refused("Codex isn’t signed in on lumen5090."), "Codex’s sign-in ran out",
             "Codex isn’t signed in on lumen5090.", "Codex’s sign-in ran out"),
            (.claude, .refused("Update CodeConnect on lumen5090, then send your message again."), "Claude Code’s sign-in ran out",
             "Update CodeConnect on lumen5090, then send your message again.", "Claude Code’s sign-in ran out"),
        ] {
            let standing = standing(signIn: signIn, agent: agent)
            XCTAssertEqual(standing.band, .signIn(signIn))
            XCTAssertEqual([standing.title(.signIn(signIn)), standing.line(.signIn(signIn)), standing.prompt], [title, line, prompt])
        }
    }

    /// **The reset date is the first of the provider's next month, read as the usage readings read months (UTC).**
    /// Must-fail: a date read in the person's zone says Dec 31 in the Americas.
    func testTheCapResetsOnTheFirstOfTheNextMonth() {
        let late = ISO8601DateFormatter().date(from: "2026-12-31T23:30:00Z")!
        XCTAssertEqual(SandboxStateWords.date(SandboxStateWords.monthEnd(after: late)), "Jan 1")
        XCTAssertEqual(SandboxStateWords.date(SandboxStateWords.monthEnd(after: ISO8601DateFormatter().date(from: "2026-02-10T00:00:00Z")!)), "Mar 1")
    }

    /// **A cap holds the reply and wins over a sign-in; a pause alone holds nothing.**
    func testTheCapWinsAndOnlyTheCapAndTheSignInHoldTheReply() {
        XCTAssertEqual(standing(capped: true, signIn: .homeOff).band, .cap)
        XCTAssertEqual(standing(signIn: .homeOff).band, .signIn(.homeOff))
        XCTAssertNil(standing().band)
        XCTAssertFalse(standing().blocksReply)
        XCTAssertTrue(standing(capped: true).blocksReply)
        XCTAssertTrue(standing(signIn: .homeOff).blocksReply)
    }

    /// **Resume is offered on any paused sandbox but one whose agent's sign-in ran out; the cap turns it off and is its
    /// only reason.** Must-fail: a cap that also states a cost says the cap twice over a button that cannot be pressed.
    func testAPausedSandboxOffersResumeAndTheCapTurnsItOff() {
        XCTAssertTrue(standing().offersResume)
        XCTAssertFalse(standing(signIn: .homeOff).offersResume)
        XCTAssertEqual(standing().resumeTitle, "Resume")
        XCTAssertEqual(standing().resumeCost, "Resuming uses billable E2B time again.")
        XCTAssertEqual(standing().resumeHelp, "Resuming uses billable E2B time again.")
        XCTAssertTrue(standing(capped: true).offersResume)
        XCTAssertNil(standing(capped: true).resumeCost)
        XCTAssertEqual(standing(capped: true).resumeHelp, SandboxStateWords.capTitle(.e2b))
    }

    // MARK: The timeline

    private func notice(_ type: String, sandbox: (provider: String, agent: String)?) throws -> NoticeItem? {
        let event = try JSONDecoder().decode(
            Event.self,
            from: Data(
                #"{"kind":"notification","payload":{"notification_type":"\#(type)","message":"ccd's words"},"seq":1,"session_id":"s1","session_uid":"s1","source":"daemon","ts":"2026-12-11T13:56:00.000Z"}"#
                    .utf8))
        return TimelineBuilder.build([event], sandbox: sandbox).compactMap { item -> NoticeItem? in
            if case .notice(let notice) = item.content { notice } else { nil }
        }.first
    }

    /// **A sandbox daemon's cap and sign-in notices read in the board's words, in red, with what is kept.** Must-fail: a
    /// session that is not in a sandbox keeps the generic notice.
    func testTheSandboxsCapAndSignInNoticesNameTheProviderAndWhatIsKept() throws {
        let cap = try XCTUnwrap(notice("sandbox_cap", sandbox: ("E2B", "Claude Code")))
        XCTAssertEqual(cap.title, "Paused at your E2B cap")
        XCTAssertTrue(try XCTUnwrap(cap.detail).hasPrefix("E2B · "))
        XCTAssertTrue(try XCTUnwrap(cap.detail).hasSuffix(". Your code and conversation are kept."))
        XCTAssertEqual(cap.severity, .failure)
        let signIn = try XCTUnwrap(notice("sandbox_sign_in", sandbox: ("E2B", "Claude Code")))
        XCTAssertEqual(signIn.title, "Claude Code’s sandbox sign-in was refused")
        XCTAssertEqual(try XCTUnwrap(notice("sandbox_cap", sandbox: nil)).title, "Sandbox Cap")
    }

    // MARK: The link

    final class Said: @unchecked Sendable {
        private let lock = NSLock()
        private var _lines: [String] = []
        var lines: [String] { lock.withLock { _lines } }
        func add(_ line: String) { lock.withLock { _lines.append(line) } }
    }

    struct Provider: SandboxClient {
        let said: Said
        let release = SandboxRelease(version: "0.19.70", image: "image", installer: Data(), versions: Data())
        func checkKey() async throws {}
        func make(name: String, sessionID: String, secret: String, size: SandboxSize) async throws -> ActiveSandbox { fatalError() }
        func wake(_ id: String) async throws -> ActiveSandbox {
            said.add("wake")
            return ActiveSandbox(id: id, address: URL(string: "https://8787-sbx-1.example")!, headers: [:],
                                 commandURL: URL(string: "https://command.example")!, commandHeaders: [:], timerSeconds: 3600)
        }
        func pause(_ id: String) async throws {}
        func setTimer(_ box: ActiveSandbox) async throws {}
        func command(_ script: String, in box: ActiveSandbox) async throws -> String {
            try await Task.sleep(for: .seconds(600))
            return ""
        }
        func startCCD(in box: ActiveSandbox, sessionID: String, secret: String, root: String?) async throws {}
        func list() async throws -> [SandboxListing] { [SandboxListing(id: "sbx-1", name: "cc-UID1", state: "paused")] }
        func delete(_ id: String) async throws {}
    }

    private let record = SandboxRecord(provider: .e2b, id: "sbx-1", size: SandboxSize(), sessionID: "UID1", home: nil, secret: "s")

    /// **A paused sandbox is woken only while it is below its cap; at the cap it stays paused, says so, and nothing is
    /// woken.** While a wake is under way it reads waking. Must-fail: a link that wakes at the cap bills past it.
    func testASandboxAtItsCapIsPausedAndNotWokenAndABelowCapOneReadsWaking() async throws {
        let capped = Said()
        let atCap = DaemonConnection()
        atCap.startSandbox(record, client: Provider(said: capped), wake: false, budget: { SandboxBudget(cap: 1, used: 1) })
        while !atCap.sandboxPaused { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(atCap.sandboxAtCap)
        atCap.retrySandbox()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(capped.lines, [], "nothing is woken at the cap")
        XCTAssertTrue(atCap.sandboxAtCap)
        atCap.stop()

        let said = Said()
        let connection = DaemonConnection()
        connection.startSandbox(record, client: Provider(said: said), wake: false, budget: { SandboxBudget(cap: 500, used: 0) })
        while !connection.sandboxPaused { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(connection.sandboxAtCap)
        XCTAssertFalse(connection.sandboxWaking)
        connection.retrySandbox()
        while !said.lines.contains("wake") { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(connection.sandboxWaking)
        XCTAssertFalse(connection.sandboxPaused)
        connection.stop()
        XCTAssertFalse(connection.sandboxWaking)
    }

    /// **A paused sandbox says when it was paused for being quiet, after a relaunch and on any device** (C10, "Paused
    /// after 5 quiet minutes · time"). The device that pauses it keeps the time on the sandbox's synced record; a link
    /// that finds it paused reads it from the record, and a wake, or a pause at the cap, clears it. Must-fail: the time
    /// lives only in the memory of the device that paused it, and a relaunch reads none.
    func testAPausedSandboxSaysWhenItWasPausedForBeingQuietAfterARelaunch() async throws {
        let budget = { SandboxBudget(cap: 500, used: 0) }
        var kept: [Date?] = []
        let pausing = SandboxLink(client: Provider(said: Said()), record: record, budget: budget) { kept.append($0) }
        let quietAt = try await pausing.pause(capped: false)
        XCTAssertNotNil(quietAt)
        XCTAssertEqual(kept, [quietAt], "kept on its record")

        var synced = record
        synced.quietAt = quietAt
        let said = Said()
        let relaunched = DaemonConnection()
        relaunched.startSandbox(synced, client: Provider(said: said), wake: false, budget: budget) { kept.append($0) }
        while !relaunched.sandboxPaused { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(relaunched.sandboxQuietAt, quietAt, "read from its record")
        relaunched.retrySandbox()
        while !said.lines.contains("wake") { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNil(relaunched.sandboxQuietAt)
        XCTAssertEqual(kept, [quietAt, nil], "woken: no longer kept")
        relaunched.stop()

        let atCap = try await pausing.pause(capped: true)
        XCTAssertNil(atCap)
        XCTAssertEqual(kept, [quietAt, nil, nil], "paused at the cap: none")
    }

    /// **The terminal says what the sandbox is doing where it said "offline", and Try Again wakes it.** Must-fail: a Try
    /// Again that only redials a link with no computer behind it does nothing for a paused sandbox.
    func testTheTerminalSaysPausedWakingOrTheCapAndTryAgainWakes() async throws {
        XCTAssertEqual(standing().terminal, "E2B · Paused")
        XCTAssertEqual(standing(waking: true).terminalState, "Waking")
        XCTAssertEqual(standing(capped: true).terminal, "E2B · Paused at the cap")
        XCTAssertNil(standing(paused: false).terminal)
        let said = Said()
        let connection = DaemonConnection()
        connection.startSandbox(record, client: Provider(said: said), wake: false, budget: { SandboxBudget(cap: 500, used: 0) })
        while !connection.sandboxPaused { try await Task.sleep(for: .milliseconds(20)) }
        connection.retryNow()
        while !said.lines.contains("wake") { try await Task.sleep(for: .milliseconds(20)) }
        connection.stop()
    }

    /// **A start or a move out onto a provider at its cap is refused in the cap's words before home is asked anything.**
    /// Must-fail: a move that claims first leaves the session claimed at home with no sandbox.
    func testAMoveOutAtTheCapIsRefusedBeforeAnythingIsClaimed() async {
        let log = SandboxMoveTests.Log()
        let move = SandboxMove(
            provider: .e2b, client: SandboxMoveTests.Provider(log: log), records: .init(save: { _ in }, remove: { _ in }),
            budget: SandboxBudget(cap: 500, used: 500)
        ) { message in
            log.add("home")
            return MoveState(moveID: "m", stage: .unknown)
        }
        do {
            _ = try await move.out(session: "UID1", place: "E2B", size: SandboxSize(), homeName: "lumen5090")
            XCTFail("the move was not refused")
        } catch {
            XCTAssertEqual(error.localizedDescription, "The monthly cap has been reached.")
        }
        XCTAssertEqual(log.steps, [])
    }
}
