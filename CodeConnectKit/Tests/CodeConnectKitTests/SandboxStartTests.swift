import XCTest
@testable import CodeConnectKit

/// Start in a sandbox: the rows Start's computer menu offers (C4) and the start's steps and sign-in (C5).
@MainActor
final class SandboxStartTests: XCTestCase {
    private func rows(_ added: [SandboxProvider], default chosen: SandboxProvider? = nil) -> [SandboxProviders.Row] {
        SandboxProvider.allCases.map {
            SandboxProviders.Row(provider: $0, added: added.contains($0), isDefault: $0 == chosen, budget: SandboxBudget(cap: 500, used: 0))
        }
    }

    private let folder = StartProject(path: "/w/local-ai", name: "local-ai", lastUsed: .now, lastAgent: nil, gitBranch: nil, exists: true)

    private func git(_ branch: String?) throws -> StartGit {
        let name = branch.map { "\"\($0)\"" } ?? "null"
        return try JSONDecoder().decode(StartGit.self, from: Data(
            #"{"worktrees":[{"path":"/w/local-ai","branch":\#(name),"dirty":false,"missing":false}],"branches":[],"branches_truncated":false}"#.utf8))
    }

    private func offer(
        _ providers: [SandboxProviders.Row], minor: UInt32 = Wire.sandboxStartMinor, git: StartGit?? = .some(nil),
        agent: StartAgent? = .claude
    ) -> StartSandboxes {
        StartSandboxes.offer(providers: providers, home: "lumen5090", homeMinor: minor, folder: folder, git: git, agent: agent)
    }

    /// **Each added provider is a row, the Default first; none added is no row** (Set Up Sandboxes stands in its place).
    func testTheAddedProvidersAreRowsAndTheDefaultIsFirst() throws {
        let branched = try git("main")
        let offered = offer(rows([.daytona, .e2b], default: .e2b), git: .some(branched))
        XCTAssertEqual(offered.rows.map(\.name), ["E2B", "Daytona"])
        XCTAssertEqual(offered.rows.map(\.isDefault), [true, false])
        XCTAssertEqual(offered.rows.map(\.size), ["2 vCPU · 4 GB", "2 vCPU · 4 GB"])
        XCTAssertEqual(offered.rows.compactMap(\.unavailable), [])
        let other = offer(rows([.daytona, .e2b], default: .daytona), git: .some(branched))
        XCTAssertEqual(other.rows.map(\.name), ["Daytona", "E2B"], "the Default is first whichever it is")
        XCTAssertEqual(offer(rows([])).rows, [])
        XCTAssertEqual(offer(rows([.vercel]), git: .some(branched)).rows.map(\.name), ["Vercel Sandbox"])
    }

    /// **A row is dimmed with its reason (Q5, VG2), the home's age first.** Not a repository, a detached HEAD, another
    /// agent, a home from before sandboxes; a folder whose repository is still being read is not dimmed yet.
    func testARowIsDimmedWithItsReason() throws {
        let providers = rows([.e2b], default: .e2b)
        XCTAssertEqual(offer(providers, git: .some(nil)).rows[0].unavailable, "Needs a git branch with a commit")
        XCTAssertEqual(offer(providers, git: .some(try git(nil))).rows[0].unavailable, "Needs a git branch with a commit")
        XCTAssertEqual(offer(providers, git: .some(try git("main")), agent: .opencode).rows[0].unavailable, "Not with OpenCode yet")
        XCTAssertNil(offer(providers, git: .some(try git("main")), agent: .codex).rows[0].unavailable)
        XCTAssertNil(offer(providers, git: .none).rows[0].unavailable, "the repository has not been read")
        XCTAssertEqual(
            offer(providers, minor: Wire.sandboxStartMinor - 1, git: .some(try git("main"))).rows[0].unavailable,
            "lumen5090 has an older CodeConnect that cannot start a session in a sandbox. Update CodeConnect on it, then try again.")
    }

    /// **The line under the rows names the folder, the home and the agent.**
    func testTheLineSaysWhatWillHappen() {
        XCTAssertEqual(
            StartSandboxWords.line(folder: "local-ai", home: "lumen5090", agent: .claude, device: .mac),
            "Sends local-ai from lumen5090; once you approve Claude’s sign-in there, it works without asking and keeps going "
                + "with this Mac closed. Files git ignores, like .env, stay on lumen5090.")
        XCTAssertTrue(StartSandboxWords.line(folder: nil, home: "h", agent: .codex, device: .iPhone).hasPrefix("Sends the folder from h;"))
        XCTAssertTrue(StartSandboxWords.line(folder: "f", home: "h", agent: .codex, device: .iPhone).contains("Codex’s sign-in"))
    }

    // MARK: The start

    final class Said: @unchecked Sendable {
        private let lock = NSLock()
        private var _said: [String] = []
        var said: [String] { lock.withLock { _said } }
        func add(_ text: String) { lock.withLock { _said.append(text) } }
    }

    @MainActor final class Link: SandboxSignInLink {
        var state: SandboxSignInState?
        var told: [String] = []
        let said: Said
        var script: [SandboxSignInState]
        init(_ said: Said, script: [SandboxSignInState]) {
            self.said = said
            self.script = script
        }
        func open(_ record: SandboxRecord) async throws { said.add("link open \(record.sessionID)") }
        func begin(agent: String) async throws {
            said.add("link begin \(agent)")
            state = script.isEmpty ? nil : script.removeFirst()
        }
        func submit(code: String) async throws {
            said.add("link submit \(code.count)")
            state = script.isEmpty ? nil : script.removeFirst()
        }
        func cancel() async { said.add("link cancel") }
        func close() { said.add("link close") }
    }

    private func flow(
        _ said: Said, script: [SandboxSignInState], opening: @escaping @Sendable () async throws -> Void = {},
        answers: [String: MoveState]? = nil
    ) -> (SandboxStartFlow, SandboxStartFlow.Doing, Link) {
        let link = Link(said, script: script)
        let claimed = MoveState(moveID: "m", stage: .claimed, sessionUID: "UID1", root: "/Users/me/.codeconnect", cwd: "/w/local-ai")
        let answers = answers ?? ["claim_move": claimed, "run_move": MoveState(moveID: "m", stage: .moved),
                                  "cancel_move": MoveState(moveID: "m", stage: .cancelled)]
        let log = SandboxMoveTests.Log()
        let doing = SandboxStartFlow.Doing(
            client: { SandboxMoveTests.Provider(log: log) },
            home: { message in
                let type = try (JSONSerialization.jsonObject(with: JSONEncoder().encode(message)) as! [String: Any])["type"] as! String
                said.add("home " + type)
                return answers[type] ?? MoveState(moveID: "m", stage: .unknown)
            },
            records: .init(save: { _ in said.add("record kept") }, remove: { _ in said.add("record removed") }),
            start: SandboxStart(cwd: "/w/local-ai", agent: "claude"),
            link: { _ in link },
            open: { record, _ in
                said.add("open \(record.sessionID)")
                try await opening()
            })
        let flow = SandboxStartFlow(
            provider: .e2b, agent: .claude, folder: "local-ai", home: "lumen5090", message: "go", doing: doing)
        return (flow, doing, link)
    }

    private func settle(_ flow: SandboxStartFlow, until done: @MainActor (SandboxStartFlow) -> Bool = { $0.outcome != .running }) async {
        for _ in 0..<200 where !done(flow) { try? await Task.sleep(for: .milliseconds(25)) }
    }

    /// **The steps go in the engine's order and tick off; the account shows once approved (Q8).** The sandbox is made, the
    /// agent configured, the sign-in carried by a link to the sandbox, then home sends the folder and the session opens.
    func testTheStepsTickOffAndTheAccountIsTheOneApproved() async {
        let said = Said()
        let (flow, _, _) = flow(
            said, script: [SandboxSignInState(agent: "claude", step: .waiting, link: URL(string: "https://claude.ai/x")!, needsCode: true),
                           SandboxSignInState(agent: "claude", step: .signedIn, email: "fm@example.test")])
        flow.begin()
        await settle(flow, until: { $0.signIn?.needsCode == true })
        XCTAssertEqual(flow.step, .signingIn)
        XCTAssertEqual(flow.headline, "Signing in to Claude")
        XCTAssertEqual(flow.lines.map(\.mark), [.done, .done, .needsYou, .waiting, .waiting])
        XCTAssertEqual(flow.lines[0].text, "E2B made a sandbox · 2 vCPU · 4 GB")
        XCTAssertEqual(flow.lines[1].text, "Configured Claude Code")
        flow.submit(code: "abc#def")
        await settle(flow)
        XCTAssertEqual(flow.outcome, .opened(session: "UID1"))
        XCTAssertEqual(flow.email, "fm@example.test")
        XCTAssertEqual(flow.lines.map(\.mark), [.done, .done, .done, .done, .done])
        XCTAssertEqual(flow.lines[2].text, "Signed in as fm@example.test")
        XCTAssertEqual(flow.lines[3].text, "lumen5090 sent local-ai")
        XCTAssertEqual(said.said, ["home claim_move", "record kept", "link open UID1", "link begin claude", "link submit 7",
                                   "link close", "home run_move", "open UID1"])
    }

    /// **Cancel gives the start up: the claim is cancelled at home, the sandbox is deleted, nothing is opened.** At the
    /// sign-in step, where the person is asked, and the link tells the sandbox to stop.
    func testCancelGivesTheStartUpAtTheSignIn() async {
        let said = Said()
        let (flow, _, _) = flow(said, script: [SandboxSignInState(agent: "claude", step: .waiting, needsCode: true)])
        flow.begin()
        await settle(flow, until: { $0.signIn != nil })
        flow.cancel()
        await settle(flow)
        XCTAssertEqual(flow.outcome, .cancelled)
        XCTAssertTrue(said.said.contains("link cancel"), "\(said.said)")
        XCTAssertTrue(said.said.contains("home cancel_move"), "\(said.said)")
        XCTAssertFalse(said.said.contains("home run_move"))
        XCTAssertFalse(said.said.contains("open UID1"))
    }

    /// **A refusal at home is the failure, in home's words, and nothing is made.**
    func testAHomeThatRefusesFailsTheStartInItsWords() async {
        let said = Said()
        let refused = MoveState(moveID: "m", stage: .failed, reason: "Not with OpenCode yet.")
        let (flow, _, _) = flow(said, script: [], answers: ["claim_move": refused])
        flow.begin()
        await settle(flow)
        XCTAssertEqual(flow.outcome, .failed("Not with OpenCode yet."))
        XCTAssertFalse(said.said.contains("record kept"))
    }

    /// **A session that cannot be opened after the move fails in the words of what stopped it.**
    func testASessionThatCannotBeOpenedFails() async {
        struct Stopped: LocalizedError { var errorDescription: String? { "The sandbox did not finish starting in time." } }
        let said = Said()
        let (flow, _, _) = flow(said, script: [SandboxSignInState(agent: "claude", step: .signedIn, email: "a@b.test")],
                                opening: { throw Stopped() })
        flow.begin()
        await settle(flow)
        XCTAssertEqual(flow.outcome, .failed("The sandbox did not finish starting in time."))
        XCTAssertEqual(flow.step, .opening)
    }

    /// **A sign-in that failed is shown, waits for the person, and Try Again asks for a new one.**
    func testAFailedSignInWaitsForTryAgain() async {
        let said = Said()
        let (flow, _, link) = flow(
            said, script: [SandboxSignInState(agent: "claude", step: .failed, message: "That code wasn’t accepted."),
                           SandboxSignInState(agent: "claude", step: .signedIn, email: "a@b.test")])
        flow.begin()
        await settle(flow, until: { $0.signIn?.step == .failed })
        XCTAssertEqual(flow.lines[2].mark, .needsYou)
        XCTAssertEqual(flow.outcome, .running)
        flow.tryAgain()
        await settle(flow)
        XCTAssertEqual(flow.outcome, .opened(session: "UID1"))
        XCTAssertEqual(said.said.filter { $0 == "link begin claude" }.count, 2)
        _ = link
    }

    /// **The words of the page and its sign-in step.**
    func testTheWords() {
        XCTAssertEqual(SandboxStartWords.headline(.making, agent: .claude, folder: "local-ai"), "Making the sandbox")
        XCTAssertEqual(SandboxStartWords.headline(.configuring, agent: .codex, folder: "local-ai"), "Configuring Codex")
        XCTAssertEqual(SandboxStartWords.headline(.sending, agent: .claude, folder: "local-ai"), "Sending local-ai")
        XCTAssertEqual(SandboxStartWords.codexOpen("auth.openai.com/codex/device", code: "AB12-CD34"),
                       "Open auth.openai.com/codex/device and enter AB12-CD34")
        XCTAssertEqual(SandboxStartWords.timeLeft(899), "15 minutes left")
        XCTAssertEqual(SandboxStartWords.timeLeft(30), "1 minute left")
        XCTAssertEqual(StartAskWords.keyMissing(.e2b, on: .iPhone), "E2B’s key isn’t on this iPhone")
        XCTAssertEqual(StartAskWords.comingHome, "Finished · coming home")
    }

    /// **The release the app supplies carries the installer and versions of `ops/sandbox`**, so a first start can build
    /// E2B's template and Daytona and Vercel can install ccd.
    func testTheAppReleaseCarriesTheInstallerAndVersions() throws {
        let release = SandboxRelease.app()
        XCTAssertTrue(String(decoding: release.installer, as: UTF8.self).hasPrefix("#!/bin/bash"))
        XCTAssertTrue(String(decoding: release.versions, as: UTF8.self).contains("NODE_VERSION="))
        XCTAssertEqual(release.image, "ghcr.io/faisalmumtaz89/codeconnect/sandbox:\(release.version)")
        let ops = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("ops/sandbox")
        XCTAssertEqual(release.installer, try Data(contentsOf: ops.appendingPathComponent("install.sh")))
        XCTAssertEqual(release.versions, try Data(contentsOf: ops.appendingPathComponent("versions")))
    }

    /// **Adding a provider prepares it in the background once its key is kept** (E2B builds its template; the live
    /// preparation does nothing for the others).
    func testAddingAProviderPreparesIt() async throws {
        final class Prepared: @unchecked Sendable {
            private let lock = NSLock()
            private var _names: [String] = []
            var names: [String] { lock.withLock { _names } }
            func add(_ name: String) { lock.withLock { _names.append(name) } }
        }
        let prepared = Prepared()
        let memory = SandboxProvidersTests.Memory()
        let providers = SandboxProviders(
            store: memory.store,
            provider: .init(verify: { _, _ in }, held: { _, _ in 0 }, prepare: { provider, key in prepared.add("\(provider.rawValue) \(key)") }))
        try await providers.add(.e2b, key: "k1", cap: nil)
        try await providers.add(.daytona, key: "k2", cap: nil)
        for _ in 0..<100 where prepared.names.count < 2 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(prepared.names.sorted(), ["daytona k2", "e2b k1"])
    }

    /// **An ask whose row names a provider this device holds no key for cannot be answered here** (C6): the first such
    /// provider is named; rows on the session's own computer need no key.
    func testAnAskNeedsTheKeysOfItsSandboxRows() throws {
        func row(_ place: String?) -> StartAsk.Row {
            StartAsk.Row(title: "t", agent: .claude, model: nil, effort: nil, mode: nil, brief: "b", branch: "x", place: place)
        }
        let approval = try JSONDecoder().decode(ApprovalCard.self, from: Data(
            #"""
            {"request_id":"r","payload_hash":"h","tool_name":"sessions_start","display_text":"d",
             "tool_input":{"sessions":[{"title":"t","agent":"claude","brief":"b","branch":"x"}],"trail":{"from":"main"}}}
            """#.utf8))
        var ask = try XCTUnwrap(StartAsk(card: approval))
        XCTAssertNil(ask.missingKey(holds: { _ in false }), "a row on the session's computer needs no key")
        ask.rows = [row(nil), row("e2b"), row("daytona")]
        XCTAssertEqual(ask.missingKey(holds: { $0 == .e2b }), .daytona)
        XCTAssertNil(ask.missingKey(holds: { _ in true }))
        XCTAssertEqual(StartAsk.provider(of: row("vercel")), .vercel)
        XCTAssertNil(StartAsk.provider(of: row("elsewhere")))
    }
}
