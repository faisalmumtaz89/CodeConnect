import XCTest
@testable import CodeConnectKit

/// What a session in a sandbox waits on (C10, C12, C13, C14): its words, the link's state, the timeline's notices, and
/// ending and signing in again, against stand-in providers and homes.
@MainActor
final class SandboxStatesTests: XCTestCase {
    private func standing(
        paused: Bool = true, waking: Bool = false, capped: Bool = false, signIn: SandboxSignInState? = nil
    ) -> SandboxStanding {
        SandboxStanding(
            provider: .e2b, agent: .claude, home: "lumen5090", paused: paused, waking: waking, quietAt: nil, capped: capped,
            signIn: signIn)
    }

    private let expired = SandboxSignInState(agent: "claude", step: .expired, message: "401")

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
        XCTAssertEqual(standing(signIn: expired).prompt, "Sign in again to carry on")
        XCTAssertEqual(SandboxStateWords.capTitle(.e2b), "E2B monthly cap reached")
        XCTAssertEqual(SandboxStateWords.capLine(.e2b), "Every E2B session is paused.")
        XCTAssertEqual(SandboxStateWords.signInTitle(.claude), "Claude Code needs to sign in again in this sandbox")
        XCTAssertEqual(SandboxStateWords.signInLine(.claude), "Sign In Again shows Claude’s sign-in here, on any device.")
        XCTAssertEqual(
            SandboxStateWords.capUse(SandboxBudget(cap: 500, used: 503.2), resets: Date(timeIntervalSince1970: 1_798_761_600)),
            "500 of 500 vCPU-hours · resets Jan 1")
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
        XCTAssertEqual(standing(capped: true, signIn: expired).band, .cap)
        XCTAssertEqual(standing(signIn: expired).band, .signIn)
        XCTAssertNil(standing().band)
        XCTAssertFalse(standing().blocksReply)
        XCTAssertTrue(standing(capped: true).blocksReply)
        XCTAssertTrue(standing(signIn: expired).blocksReply)
    }

    func testTheEndCardRowsWordsAndTheLostWorkRow() {
        let card = SandboxMoveWords.endAsk(
            title: "Load-test the router", home: "lumen5090", agent: .claude, ran: "45m, 1.5 vCPU-hours in all", stashes: 0, workLost: false)
        XCTAssertEqual(card.title, "End “Load-test the router”?")
        XCTAssertEqual(
            card.items.map(\.words),
            ["Claude stops", "Brings back all the code and Claude’s conversation", "Signs Claude out and deletes the sandbox",
             "The session moves to Ended on lumen5090"])
        XCTAssertEqual(
            card.note, "It ran 45m, 1.5 vCPU-hours in all. Files git ignores that were made there, like results/, are deleted with it.")
        XCTAssertEqual(card.confirm, "End Session")
        let lost = SandboxMoveWords.endAsk(
            title: "t", home: "lumen5090", agent: .claude, ran: nil, stashes: 2, workLost: true)
        XCTAssertEqual(lost.items.count, 5)
        XCTAssertEqual(lost.items.last?.words, "Work only in the sandbox is lost")
        XCTAssertEqual(lost.note, "Files git ignores that were made there, like results/, and 2 stashes made there, are deleted with it.")
        XCTAssertEqual(SandboxMoveWords.lost(1), "Files git ignores that were made there, like results/, and 1 stash made there, are deleted with it.")
        XCTAssertEqual(
            SandboxMoveWords.lost(nil), "Files git ignores that were made there, like results/, and any stashes made there, are deleted with it.",
            "a count that could not be asked is not a count of none")
    }

    func testOnlyAGoneFolderOrAGoneSandboxSayTheWorkCannotComeHome() {
        XCTAssertTrue(SandboxStateWords.cannotComeHome("lumen5090 has no folder for this session."))
        XCTAssertTrue(SandboxStateWords.cannotComeHome(SandboxError.gone(.e2b).localizedDescription))
        XCTAssertFalse(SandboxStateWords.cannotComeHome("E2B did not answer in time."))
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
        func make(sessionID: String, secret: String, size: SandboxSize) async throws -> ActiveSandbox { fatalError() }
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

    // MARK: Ending and signing in again

    final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var _lines: [String] = []
        var lines: [String] { lock.withLock { _lines } }
        func add(_ line: String) { lock.withLock { _lines.append(line) } }
    }

    private let claimed = MoveState(moveID: "m", stage: .claimed, sessionUID: "UID1", root: "/Users/me/.codeconnect", cwd: "/w/local-ai")
    private let back = try! JSONDecoder().decode(
        MoveState.self, from: Data(#"{"type":"move_state","move_id":"m","stage":"home","usage":{"month":"2026-12","vcpu_ms":0}}"#.utf8))

    private func flow(
        _ log: Log, job: SandboxFlow.Job, answers: [String: MoveState], script: [SandboxSignInState] = [],
        linked: SandboxStartTests.Said = SandboxStartTests.Said(),
        opening: @escaping @MainActor @Sendable () async throws -> Void = {}
    ) -> SandboxFlow {
        let link = SandboxStartTests.Link(linked, script: script)
        let doing = SandboxFlow.Doing(
            client: { SandboxMoveTests.Provider(log: SandboxMoveTests.Log()) },
            home: { message in
                let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(message)) as! [String: Any]
                let type = json["type"] as! String
                log.add("home " + type + (json["interrupt"] as? Bool == true ? " interrupt" : ""))
                return answers[type] ?? MoveState(moveID: "m", stage: .unknown)
            },
            records: .init(save: { _ in }, remove: { _ in }), job: job, link: { _ in link },
            open: { _, _ in
                log.add("open")
                try await opening()
            },
            failed: { log.add("failed " + $0) })
        return SandboxFlow(provider: .e2b, agent: .claude, folder: "local-ai", home: "lumen5090", message: "", doing: doing)
    }

    private func settle(_ flow: SandboxFlow) async {
        for _ in 0..<200 where flow.outcome == .running { try? await Task.sleep(for: .milliseconds(25)) }
    }

    /// **End stops the turn at once, brings the work home, deletes the sandbox, and only then does the session end at
    /// home.** The steps are a move home's rows. Must-fail: an end that does not interrupt waits for the turn.
    func testEndStopsTheTurnAtOnceBringsTheWorkHomeAndEndsTheSessionThere() async {
        let log = Log()
        let flow = flow(log, job: .end(record, withoutHome: false), answers: ["claim_move": claimed, "run_move": back])
        flow.begin()
        await settle(flow)
        XCTAssertEqual(flow.kind, .end)
        XCTAssertEqual(flow.outcome, .opened(session: "UID1"))
        XCTAssertEqual(log.lines, ["home claim_move", "home run_move interrupt", "open"])
        XCTAssertEqual(flow.lines.map(\.text), ["Brought back the code and Claude’s conversation", "Signed Claude out and deleted the sandbox"])
        XCTAssertFalse(flow.canCancel)
    }

    /// **A session whose folder is gone at home fails in home's words and the sandbox stays; the next End goes without
    /// home.** Must-fail: a failure the flow keeps to itself leaves the next card without its row.
    func testAnEndHomeRefusesIsToldItsWordsAndTheSandboxStays() async {
        let log = Log()
        let words = "lumen5090 has no folder for this session."
        let refused = MoveState(moveID: "m", stage: .failed, reason: words)
        let flow = flow(log, job: .end(record, withoutHome: false), answers: ["claim_move": claimed, "run_move": refused])
        flow.begin()
        await settle(flow)
        XCTAssertEqual(flow.outcome, .failed(words))
        XCTAssertEqual(log.lines.last, "failed \(words)")
        XCTAssertEqual(
            SandboxMoveWords.failed(flow, words), "Couldn’t end the session · \(words) The session is still on E2B; nothing was lost.")
    }

    /// **A provider that no longer has the sandbox does not leave the session "still" on it.** Must-fail: the notice reads
    /// that nothing was lost under the card that next says the work only in the sandbox is lost.
    func testAnEndTheProviderCannotHonourDoesNotSayTheSessionIsStillThere() {
        let words = SandboxError.gone(.e2b).localizedDescription
        let flow = flow(Log(), job: .end(record, withoutHome: false), answers: [:])
        XCTAssertEqual(SandboxMoveWords.failed(flow, words), "Couldn’t end the session · \(words)")
    }

    /// **Once home has the session, a refused end at home does not claim the session is still in the sandbox.**
    func testAnEndRefusedAtHomeAfterTheReturnDoesNotSayTheSessionIsStillInTheSandbox() async {
        let log = Log()
        let flow = flow(
            log, job: .end(record, withoutHome: false), answers: ["claim_move": claimed, "run_move": back],
            opening: { throw SandboxMove.Failure.refused("It is still starting.") })
        flow.begin()
        await settle(flow)
        XCTAssertEqual(flow.outcome, .failed("It is still starting."))
        XCTAssertEqual(SandboxMoveWords.failed(flow, "It is still starting."), "Couldn’t end the session · It is still starting.")
    }

    /// **The agent signs in again in its woken sandbox, as a new sign-in, and the session carries on after.** Must-fail: a
    /// sign-in that does not ask for another reads "signed in as" at once, with the refused credential still there.
    func testSigningInAgainAsksForAnotherSignInAndOpensTheSession() async {
        let log = Log()
        let linked = SandboxStartTests.Said()
        let waiting = SandboxSignInState(agent: "claude", step: .waiting, link: URL(string: "https://claude.ai/x")!, needsCode: true)
        let flow = flow(
            log, job: .signInAgain(record), answers: [:],
            script: [waiting, SandboxSignInState(agent: "claude", step: .signedIn, email: "fm@example.test")], linked: linked)
        XCTAssertEqual(flow.kind, .signInAgain)
        flow.begin()
        for _ in 0..<200 where flow.signIn?.needsCode != true { try? await Task.sleep(for: .milliseconds(25)) }
        XCTAssertTrue(flow.needsYou)
        XCTAssertTrue(flow.canCancel)
        flow.submit(code: "abc#def")
        await settle(flow)
        XCTAssertEqual(flow.outcome, .opened(session: "UID1"))
        XCTAssertEqual(log.lines, ["open"])
        XCTAssertEqual(linked.said, ["link open UID1", "link begin claude again", "link submit 7", "link close"])
        XCTAssertNil(SandboxMoveWords.replyWait(flow))
    }

    func testCancellingTheSignInAgainLeavesTheSessionAsItWas() async {
        let log = Log()
        let flow = flow(
            log, job: .signInAgain(record), answers: [:],
            script: [SandboxSignInState(agent: "claude", step: .waiting, link: URL(string: "https://claude.ai/x")!, needsCode: true)])
        flow.begin()
        for _ in 0..<200 where flow.signIn?.needsCode != true { try? await Task.sleep(for: .milliseconds(25)) }
        flow.cancel()
        await settle(flow)
        XCTAssertEqual(flow.outcome, .cancelled)
        XCTAssertEqual(log.lines, [], "nothing opens")
    }
}
