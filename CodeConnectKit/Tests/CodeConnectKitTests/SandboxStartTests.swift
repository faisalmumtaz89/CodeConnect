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

    func testTheLineSaysWhatWillHappen() {
        for device in [HostDevice.mac, .iPhone] {
            XCTAssertEqual(StartSandboxWords.line(folder: "local-ai", home: "Studio", agent: .claude, device: device),
                           "Copies your code to the sandbox, except files git ignores")
        }
    }

    // MARK: The start

    final class Said: @unchecked Sendable {
        private let lock = NSLock()
        private var _said: [String] = []
        var said: [String] { lock.withLock { _said } }
        func add(_ text: String) { lock.withLock { _said.append(text) } }
    }

    private func flow(
        _ said: Said, starting: @escaping @Sendable () async throws -> Void = {},
        opening: @escaping @Sendable () async throws -> Void = {},
        answers: [String: MoveState]? = nil, job: SandboxFlow.Job = .start(SandboxStart(cwd: "/w/local-ai", agent: "claude")),
        sees: @escaping @Sendable (ClientMessage) -> Void = { _ in }
    ) -> SandboxFlow {
        let claimed = MoveState(moveID: "m", stage: .claimed, sessionUID: "UID1", root: "/Users/me/.codeconnect", cwd: "/w/local-ai")
        let answers = answers ?? ["claim_move": claimed, "run_move": MoveState(moveID: "m", stage: .moved),
                                  "cancel_move": MoveState(moveID: "m", stage: .cancelled)]
        let log = SandboxMoveTests.Log()
        let doing = SandboxFlow.Doing(
            client: { SandboxMoveTests.Provider(log: log, starting: starting) },
            home: { message in
                sees(message)
                let type = try (JSONSerialization.jsonObject(with: JSONEncoder().encode(message)) as! [String: Any])["type"] as! String
                said.add("home " + type)
                return answers[type] ?? MoveState(moveID: "m", stage: .unknown)
            },
            records: .init(save: { _ in said.add("record kept") }, remove: { _ in said.add("record removed") }),
            job: job,
            open: { record, _ in
                said.add("open \(record.sessionID)")
                try await opening()
            })
        return SandboxFlow(
            provider: .e2b, agent: .claude, folder: "local-ai", home: "lumen5090", message: "go", doing: doing)
    }

    /// Never comes back, but for a cancel: a sandbox whose daemon is still starting.
    private let held: @Sendable () async throws -> Void = { try await Task.sleep(for: .seconds(600)) }

    private func settle(_ flow: SandboxFlow, until done: @MainActor (SandboxFlow) -> Bool = { $0.outcome != .running }) async {
        for _ in 0..<200 where !done(flow) { try? await Task.sleep(for: .milliseconds(25)) }
    }

    private func computerFlow(_ log: SandboxMoveTests.Log, fail: String = "") -> SandboxFlow {
        let doing = SandboxFlow.Doing(
            client: { SandboxMoveTests.Provider(log: log) },
            home: { frame in
                let step: String
                switch frame {
                case .workspaceMove(_, let uid, .out, let folder, let path, let reach):
                    step = "send"
                    XCTAssertEqual(folder, "/w/local-ai")
                    XCTAssertEqual(path, log.kept[uid]?.workspaceCWD)
                    XCTAssertTrue(path.hasSuffix("/local-ai"))
                    XCTAssertEqual(reach.secret, log.kept[uid]?.secret)
                case .sandboxReach(_, let uid, let agent, let provider, let reach, let model, let effort):
                    XCTAssertEqual(model, "sonnet")
                    XCTAssertEqual(effort, "high")
                    step = "reach"
                    XCTAssertEqual([agent, provider], ["claude", "E2B"])
                    XCTAssertEqual(reach.secret, log.kept[uid]?.secret)
                case .workspaceControl(_, _, let action): step = action
                default: step = "claim"
                }
                log.add(step)
                if step == "reach", fail == "offline" { throw ConnectionError.notConnected }
                return MoveState(moveID: "m", stage: step == fail || step == "claim" ? .failed : .moved, reason: "refused")
            },
            records: .init(save: { log.keep($0) }, remove: { log.drop($0) }),
            job: .computer(SandboxStart(cwd: "/w/local-ai", agent: "claude"), folderID: "F", agentID: "A", model: "sonnet", effort: "high"),
            open: { _, _ in
                log.add("open")
                if fail == "open" { throw SandboxMove.Failure.refused("refused") }
            })
        return SandboxFlow(provider: .e2b, agent: .claude, folder: "local-ai", home: "Folder", message: "go", doing: doing)
    }

    func testCancelThenStartOnASignedInComputer() async throws {
        for device in [HostDevice.mac, .iPhone] {
            let log = SandboxMoveTests.Log()
            let saved = AgentPlace.computer("gone", "Office")
            let live = AgentPlace.computer("A", "Studio")
            let pairing = PairingStore(ephemeral: true)
            for (id, name) in [("A", "Studio"), ("F", "Folder"), ("out", "Desk"), ("gone", "Office")] {
                pairing.save(DaemonEndpoint(host: name + ".example", port: 8787, credential: .token(id), useTLS: false), id: id)
                pairing.noteMachine(name: name, os: "macos", daemonID: id, id: id)
            }
            let machines = Machines(pairing: pairing)
            defer { for model in machines.models { model.leave() } }
            let caps = Capabilities(extra: ["start_session": .bool(true)])
            for model in machines.models {
                model.connection.sendStub = { _ in log.add("frame") }
                if model.machineID != "gone" { model.connection.simulateConnectedForTesting() }
                model.connection.simulateCapabilitiesForTesting(caps, minor: Wire.workspaceMinor)
                let signed = model.machineID != "out"
                model.starter.receive(projects: [], agents: [
                    StartAgentStatus(agent: .claude, available: true, detail: signed ? nil : "Signed out", models: [], signedIn: signed)
                ])
            }
            let computers = machines.agentComputers
            let context = try XCTUnwrap(machines.computer(.computer("F", "Folder")))
            XCTAssertEqual(try JSONDecoder().decode(AgentPlace.self, from: JSONEncoder().encode(saved)), saved)
            XCTAssertEqual(AgentPlaceWords.title(saved), "Office")
            XCTAssertFalse(computers.contains(saved))
            XCTAssertEqual(saved.start(for: .opencode, computers: computers), .sandbox)
            XCTAssertEqual(live.start(for: .codex, computers: computers), live)
            XCTAssertEqual(AgentPlace.sandbox.start(for: .claude, computers: computers), .sandbox)
            let answers = machines.answers(saved, on: context, for: .claude)
            XCTAssertEqual(answers.first { $0.place == saved }?.problem, "Office is offline")
            XCTAssertEqual(answers.first { $0.place == .computer("out", "Desk") }?.problem, "Signed out")
            XCTAssertTrue(answers.contains { $0.place == live && $0.problem == nil })
            let message = device == .mac ? "go" : ""
            for place in [saved, .ask] {
                XCTAssertNil(try machines.sandboxStart(.e2b, on: context, folder: folder, agent: .claude, message: message, place: place))
            }
            XCTAssertTrue(machines.starts.isEmpty)
            let host = try XCTUnwrap(machines.computer(live))
            host.model.connection.simulateCapabilitiesForTesting(caps, minor: Wire.workspaceMinor - 1)
            XCTAssertEqual(host.computerProblem(.claude, folder: context), StartSandboxWords.olderHome("Studio"))
            host.model.connection.simulateCapabilitiesForTesting(caps, minor: Wire.workspaceMinor)
            XCTAssertNil(host.computerProblem(.claude, folder: context))
            XCTAssertNotNil(host.computerProblem(.codex, folder: context))
            let flow = computerFlow(log)
            XCTAssertTrue(log.steps.isEmpty, "Cancel on \(device) must leave no claim or sandbox")
            flow.begin()
            await settle(flow)
            XCTAssertFalse(log.steps.contains("claim"))
            XCTAssertEqual(log.steps.filter { $0.hasPrefix("make ") }.count, 1)
            XCTAssertEqual(log.steps.suffix(3), ["send", "reach", "open"])
            let record = try XCTUnwrap(log.kept.values.first)
            XCTAssertTrue(log.steps.contains("make ccw-" + record.sessionID))
            XCTAssertEqual(flow.outcome, .opened(session: record.sessionID))
            XCTAssertEqual(record.folderComputerID, "F")
            XCTAssertEqual(record.agentComputerID, "A")
            XCTAssertNotNil(record.sessionID.range(of: "^[0-7][0-9A-HJKMNP-TV-Z]{25}$", options: .regularExpression))
        }
    }

    func testAComputerStartStaysOnceItsAgentMayRun() async {
        for failure in ["offline", "open"] {
            let log = SandboxMoveTests.Log()
            let flow = computerFlow(log, fail: failure)
            flow.begin()
            await settle(flow)
            guard case .failed = flow.outcome else { return XCTFail(failure) }
            XCTAssertEqual(log.kept.count, 1, failure)
            XCTAssertFalse(log.steps.contains("forget") || log.steps.contains("delete sbx-1"), failure)
        }
    }

    func testStartUsesTheSelectedComputersModelsAndName() throws {
        let pairing = PairingStore(ephemeral: true)
        for id in ["A", "F"] {
            pairing.save(DaemonEndpoint(host: id + ".example", port: 8787, credential: .token(id), useTLS: false), id: id)
            pairing.noteMachine(name: id, os: "macos", daemonID: id, id: id)
        }
        let machines = Machines(pairing: pairing)
        defer { for m in machines.models { m.leave() } }
        for m in machines.models {
            m.connection.simulateConnectedForTesting()
            m.connection.simulateCapabilitiesForTesting(Capabilities(extra: ["start_session": .bool(true)]), minor: Wire.workspaceMinor)
            m.starter.receive(projects: [], agents: m.machineID == "A" ? [
                StartAgentStatus(agent: .claude, available: true, detail: nil, models: [], signedIn: nil)
            ] : [])
        }
        let saved = AgentPlace.computer("A", "Old")
        let a = try XCTUnwrap(machines.computer(saved))
        let f = try XCTUnwrap(machines.computer(.computer("F", "F")))
        XCTAssertNil(a.computerProblem(.claude, folder: f))
        XCTAssertEqual(AgentPlaceWords.title(saved.current(in: machines.agentComputers)), "A")
        let source = machines.computer(saved) ?? f
        XCTAssertEqual(source.modelChoices.map(\.agent), [.claude])
        XCTAssertTrue(f.modelChoices.isEmpty)
        f.starter.receive(projects: [], agents: [
            StartAgentStatus(agent: .opencode, available: true, detail: nil, models: [], signedIn: true)
        ])
        XCTAssertFalse(f.modelChoices.isEmpty)
        XCTAssertTrue(f.hasNoSandboxAgent, "OpenCode goes to no sandbox")
        XCTAssertFalse(source.hasNoSandboxAgent)
    }

    func testAComputerStartRollsBackEveryHandoffFailure() async {
        for step in ["send", "reach"] {
            let log = SandboxMoveTests.Log()
            let flow = computerFlow(log, fail: step)
            flow.begin()
            await settle(flow)
            XCTAssertEqual(flow.outcome, .failed("refused"))
            XCTAssertTrue(log.steps.contains("forget"), step)
            XCTAssertTrue(log.steps.contains("delete sbx-1"), step)
            XCTAssertTrue(log.kept.isEmpty)
            XCTAssertFalse(log.steps.contains("claim"))
        }
    }

    /// **The steps go in the engine's order and tick off** (Q8): the sandbox is made, the agent configured, home sends the
    /// folder and the session opens. The person is asked for nothing.
    func testTheStepsTickOff() async {
        let said = Said()
        let waits = flow(said, starting: held)
        waits.begin()
        await settle(waits, until: { $0.step == .configuring })
        XCTAssertEqual(waits.headline, "Configuring Claude Code")
        XCTAssertEqual(waits.lines.map(\.mark), [.done, .running, .waiting, .waiting])
        XCTAssertFalse(waits.needsYou)
        waits.cancel()

        let done = Said()
        let flow = flow(done)
        flow.begin()
        await settle(flow)
        XCTAssertEqual(flow.outcome, .opened(session: "UID1"))
        XCTAssertEqual(flow.lines.map(\.mark), [.done, .done, .done, .done])
        XCTAssertEqual(flow.lines[0].text, "E2B made a sandbox · 2 vCPU · 4 GB")
        XCTAssertEqual(flow.lines[1].text, "Configured Claude Code")
        XCTAssertEqual(flow.lines[2].text, "lumen5090 sent local-ai")
        XCTAssertEqual(done.said, ["home claim_move", "record kept", "home run_move", "open UID1"])
    }

    /// **Cancel gives the start up: the claim is cancelled at home, the sandbox is deleted, nothing is opened.**
    func testCancelGivesTheStartUp() async {
        let said = Said()
        let flow = flow(said, starting: held)
        flow.begin()
        await settle(flow, until: { $0.step == .configuring })
        XCTAssertTrue(flow.canCancel)
        flow.cancel()
        await settle(flow)
        XCTAssertEqual(flow.outcome, .cancelled)
        XCTAssertEqual(said.said, ["home claim_move", "record kept", "home cancel_move", "record removed"])
    }

    /// **A Claude account not allowed in sandboxes yet is allowed before anything is made** (minor 102): the start waits
    /// for the person, claims again once they have, and goes on; Cancel there leaves nothing to undo. Must-fail: a
    /// refused claim read as a failure ends the start.
    func testAStartWaitsForItsAccountToBeAllowed() async {
        final class Allowed: @unchecked Sendable { var now = false }
        for allows in [true, false] {
            let said = Said()
            let log = SandboxMoveTests.Log()
            let account = Allowed()
            let flow = SandboxFlow(
                provider: .e2b, agent: .claude, folder: "local-ai", home: "lumen5090", message: "go",
                doing: .init(
                    client: { SandboxMoveTests.Provider(log: log) },
                    home: { message in
                        guard case .claimMove = message else {
                            said.add("home")
                            return MoveState(moveID: "m", stage: .moved)
                        }
                        said.add("claim")
                        return account.now
                            ? MoveState(moveID: "m", stage: .claimed, sessionUID: "UID1", root: "/r", cwd: "/w/local-ai")
                            : MoveState(moveID: "m", stage: .failed, reason: "Allow it.", allowAccount: "acct")
                    },
                    records: .init(save: { _ in }, remove: { _ in }), job: .start(SandboxStart(cwd: "/w/local-ai", agent: "claude")),
                    open: { _, _ in }))
            flow.begin()
            await settle(flow, until: { $0.allowing != nil })
            XCTAssertEqual(flow.allowing, "acct")
            XCTAssertTrue(flow.needsYou)
            XCTAssertTrue(flow.canCancel)
            XCTAssertEqual(log.steps, [], "nothing is made yet")
            account.now = allows
            if allows { flow.allowed() } else { flow.cancel() }
            await settle(flow)
            XCTAssertEqual(flow.outcome, allows ? .opened(session: "UID1") : .cancelled)
            XCTAssertNil(flow.allowing)
            XCTAssertFalse(flow.needsYou)
            XCTAssertEqual(said.said, allows ? ["claim", "claim", "home"] : ["claim"])
        }
    }

    /// **A session whose move waits for its account to be allowed needs the person on its row** and is not Working.
    func testAMoveWaitingForItsAccountNeedsThePersonOnItsRow() throws {
        let claimed = try wire("claimed")
        let machines = device(listing: claimed)
        let home = try XCTUnwrap(machines.models.first)
        let key = claimed.sessionUID
        XCTAssertEqual(machines.fleet.first { $0.id == key }?.status, .running)
        XCTAssertNotNil(machines.workingLine(session: key, in: home))
        machines.flows[key] = .fixture(step: .making, allowing: "acct", job: .moveOut(session: key))
        XCTAssertEqual(machines.fleet.first { $0.id == key }?.status, .blocked)
        XCTAssertNil(machines.workingLine(session: key, in: home))
        XCTAssertTrue(machines.sandboxAsks(session: key))
    }

    // MARK: The start on every device

    /// Home's listing of the session a device begins in E2B, `moment` of `fixtures/wire/sandbox-start-wire.json`, as ccd
    /// emits it.
    private func wire(_ moment: String) throws -> SessionSummary {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../fixtures/wire/sandbox-start-wire.json")
        let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        return try JSONDecoder().decode(SessionSummary.self, from: JSONSerialization.data(withJSONObject: try XCTUnwrap(wire[moment])))
    }

    /// A device whose computer, the session's home, lists `summary`.
    private func device(listing summary: SessionSummary) -> Machines {
        let model = AppModel()
        model.connection.simulateConnectedForTesting()
        model.connection.simulateCapabilitiesForTesting(
            Capabilities(canApproveReliably: true, sendText: true, extra: ["session_uid": .bool(true)]), minor: Wire.sandboxStartMinor)
        model.connection.injectForTesting(.sessions([summary]))
        return Machines(holding: model)
    }

    /// **Every device sees a start wait in its reply box, and only the device starting it links to its sandbox** (C5, C9).
    /// Home lists the start (`claimed`, as ccd emits it): a reply waits until the session is there.
    func testEveryDeviceSeesTheStartAndOnlyItsStarterLinksToItsSandbox() throws {
        let claimed = try wire("claimed")
        let key = claimed.sessionUID
        let record = SandboxRecord(provider: .e2b, id: "sbx-1", size: SandboxSize(), sessionID: key, home: "Studio", secret: "s")
        let machines = device(listing: claimed)
        XCTAssertEqual(machines.sandboxesToLink(record: { _ in record }), [])
        XCTAssertEqual(machines.sandboxWait(for: key), "Starting in E2B. You can reply once it’s there.")
        XCTAssertEqual(machines.sandboxPrompt(session: key), "Starting in E2B. You can reply once it’s there.")
        XCTAssertNotNil(machines.workingLine(session: key, in: try XCTUnwrap(machines.models.first)), "the start is under way")
    }

    func testAnOrdinaryStartTakesThePageFromAnEarlierSandboxStart() {
        for outcome in [SandboxFlow.Outcome.running, .failed("no"), .opened(session: "UID1"), .cancelled] {
            let earlier = SandboxFlow.fixture(step: .configuring, outcome: outcome)
            XCTAssertEqual(StartPage(sent: "r1", sandbox: earlier), .sent(requestID: "r1"), "\(outcome)")
        }
    }

    func testOnlyAStartStillRunningOrFailedKeepsItsPage() {
        func page(_ outcome: SandboxFlow.Outcome) -> StartPage {
            StartPage(sent: nil, sandbox: .fixture(step: .configuring, outcome: outcome))
        }
        XCTAssertEqual(page(.running), .sandbox)
        XCTAssertEqual(page(.failed("no")), .sandbox, "its failure and Start Again are not lost")
        XCTAssertEqual(page(.opened(session: "UID1")), .none, "its session is in the list")
        XCTAssertEqual(page(.cancelled), .none)
        XCTAssertEqual(StartPage(sent: nil, sandbox: nil), .none)
    }

    func testLeavingAnOpenedStartsPageLeavesAFreshForm() {
        let draft = StartDraft()
        draft.message = "fix the parser"
        draft.begin(.fixture(step: .opening, outcome: .opened(session: "UID1")))
        draft.endSandboxStart()
        XCTAssertNil(draft.sandboxStart)
        XCTAssertEqual(draft.message, "", "the message went with the session")

        draft.message = "fix the parser"
        draft.begin(.fixture(step: .making, outcome: .failed("no")))
        draft.endSandboxStart()
        XCTAssertNil(draft.sandboxStart)
        XCTAssertEqual(draft.message, "fix the parser", "a start that failed keeps the message")
    }

    /// A device starting the session home lists as claimed, whose sandbox is still being configured.
    private func startUnderWay(giveUp: MoveStage = .cancelled) async throws -> (Machines, SandboxFlow, String) {
        let claimed = try wire("claimed")
        let key = claimed.sessionUID
        let answers = [
            "claim_move": MoveState(moveID: "m", stage: .claimed, sessionUID: key, root: "/Users/me/.codeconnect", cwd: "/w/local-ai"),
            "cancel_move": MoveState(moveID: "m", stage: giveUp),
        ]
        let flow = flow(Said(), starting: held, answers: answers)
        let starting = device(listing: claimed)
        starting.starts = [flow]
        flow.begin()
        await settle(flow, until: { $0.step == .configuring })
        return (starting, flow, key)
    }

    /// **A session this device is starting shows the start on its own page too**, while it runs.
    func testASessionThisDeviceIsStartingShowsItsStartOnItsOwnPage() async throws {
        let (starting, flow, key) = try await startUnderWay()
        XCTAssertEqual(starting.sandboxPrompt(session: key), "Starting in E2B. You can reply once it’s there.", "its reply box")
        XCTAssertTrue(starting.flow(session: key) === flow, "its page has the start")
        flow.cancel()
        await settle(flow)
        XCTAssertNil(starting.flow(session: key), "a start that is over is not on the page")
    }

    /// **A start knows its session from the claim**, before its sandbox is made, so the session's page has its steps from
    /// the first one.
    func testAStartKnowsItsSessionFromTheClaim() async {
        let log = SandboxMoveTests.Log()
        let claimed = MoveState(moveID: "m", stage: .claimed, sessionUID: "UID1", root: "/Users/me/.codeconnect", cwd: "/w/local-ai")
        let flow = SandboxFlow(
            provider: .e2b, agent: .claude, folder: "local-ai", home: "lumen5090", message: "go",
            doing: .init(
                client: { SandboxChildrenTests.Provider(inner: .init(log: log), refuse: "No room.") }, home: { _ in claimed },
                records: .init(save: { _ in }, remove: { _ in }),
                job: .start(SandboxStart(cwd: "/w/local-ai", agent: "claude")), open: { _, _ in }))
        flow.begin()
        await settle(flow)
        XCTAssertEqual(flow.session, "UID1", "claimed, though no sandbox was made or recorded")
    }

    /// **A start's page says it is starting**, never that the session moves from, or stays on, the computer.
    func testAStartOnItsSessionsPageSaysItIsStarting() async throws {
        let (starting, flow, key) = try await startUnderWay()
        XCTAssertEqual(SandboxMoveWords.header(try XCTUnwrap(starting.flow(session: key))), "Starting in E2B")
        XCTAssertEqual(SandboxMoveWords.folded(flow), "Started in E2B")
        XCTAssertEqual(SandboxMoveWords.failed(flow, "No room."), "Couldn’t start in E2B · No room.")
        flow.cancel()
        await settle(flow)
    }

    /// **A start given up on another device stops here** (C5). When home no longer lists the session this device is
    /// starting, another device's Remove took it: the start's flow gives up. Must-fail: the flow goes on without home.
    func testAStartGivenUpOnAnotherDeviceStopsHere() async throws {
        let (starting, flow, _) = try await startUnderWay(giveUp: .unknown)
        try XCTUnwrap(starting.models.first).connection.injectForTesting(.sessions([]))
        starting.reconcileSandboxes()
        await settle(flow)
        XCTAssertEqual(flow.outcome, .cancelled)
    }

    /// **Another computer's list never gives this device's start up** (C5). With two computers paired, the other one's
    /// list can come after home's claim and before home lists the session: the start goes on, and so it does while home's
    /// own list does not name the session yet. Only home's list, once it has named the session and names it no longer,
    /// gives the start up. Must-fail: any list without the session cancels the start and deletes its sandbox.
    func testAnotherComputersListNeverGivesThisDevicesStartUp() async throws {
        let claimed = try wire("claimed")
        let answers = [
            "claim_move": MoveState(
                moveID: "m", stage: .claimed, sessionUID: claimed.sessionUID, root: "/Users/me/.codeconnect", cwd: "/w/local-ai"),
            "cancel_move": MoveState(moveID: "m", stage: .cancelled),
        ]
        let said = Said()
        let flow = flow(said, starting: held, answers: answers)
        // Home's list from before the claim: another of its sessions.
        let earlier = try JSONDecoder().decode(SessionSummary.self, from: Data(#"""
            {"session_uid":"01K1B3XQ8ZC0DE5FGH7JKMS1A9","session_id":"01K1B3XQ8ZC0DE5FGH7JKMS1A9","cwd":"/w/other",
             "project_label":"other","lifecycle":"live","link":"attached","last_seq":3,"created_at":"2026-12-14T10:00:00Z",
             "updated_at":"2026-12-14T10:00:00Z","blocked_on":[],"agent":"claude"}
            """#.utf8))
        let starting = device(listing: earlier)
        starting.starts = [flow]
        flow.begin()
        await settle(flow, until: { $0.step == .configuring })
        starting.reconcileSandboxes()
        try XCTUnwrap(starting.models.first).connection.injectForTesting(.sessions([earlier]))
        starting.reconcileSandboxes()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(flow.outcome, .running, "home has not named the session yet")
        XCTAssertFalse(said.said.contains("home cancel_move"))
        flow.cancel()
    }

    /// **A Cancel on another device gives the start up once** (C5). The device starting it, stopped by it, gives
    /// the start up at home and deletes the sandbox, unless home no longer knows the move and the provider no longer has
    /// the sandbox: another device's Cancel took it and deleted it. A sandbox still there goes, whoever gave the move up.
    /// The other device deletes only when home tells it its Cancel gave the start up: never once the session has moved.
    /// Must-fail: the device starting it deletes the sandbox again after the other device's Cancel deleted it.
    func testACancelOnAnotherDeviceDeletesTheSandboxOnce() async throws {
        let claimed = MoveState(moveID: "m", stage: .claimed, sessionUID: "UID1", root: "/Users/me/.codeconnect", cwd: "/w/local-ai")
        let there = [SandboxListing(id: "sbx-1", name: "cc-UID1", state: "running")]
        for (answer, rows, deletes) in [
            (MoveState(moveID: "m", stage: .cancelled), there, true), (MoveState(moveID: "m", stage: .unknown), [], false),
            (MoveState(moveID: "m", stage: .unknown), there, true),
        ] {
            let log = SandboxRemoveTests.Log()
            var provider = SandboxRemoveTests.Provider(log: log)
            provider.rows = rows
            provider.startFailure = CancellationError()
            let move = SandboxMove(
                provider: .e2b, client: provider, records: .init(save: { _ in }, remove: { log.add("record removed \($0)") }),
                budget: SandboxBudget(used: 0)
            ) { message in
                let type = (try JSONSerialization.jsonObject(with: JSONEncoder().encode(message)) as? [String: Any])?["type"] as? String
                return type == "claim_move" ? claimed : type == "cancel_move" ? answer : MoveState(moveID: "m", stage: .unknown)
            }
            _ = try? await move.out(
                session: nil, start: SandboxStart(cwd: "/w/local-ai", agent: "claude"), place: "E2B", size: SandboxSize(),
                homeName: "Studio")
            XCTAssertEqual(log.steps.contains("record removed UID1"), deletes, "home said \(answer.stage), \(rows.count) listed")
        }

        let record = SandboxRecord(provider: .e2b, id: "sbx-1", size: SandboxSize(), sessionID: "UID1", home: "Studio", secret: "s")
        let tooLate = MoveState(moveID: "m", stage: .claimed, sessionUID: "UID1", reason: "Too late to cancel")
        for (answer, deletes) in [
            (MoveState(moveID: "m", stage: .cancelled), true), (MoveState(moveID: "m", stage: .unknown), false), (tooLate, false),
        ] {
            let log = SandboxMoveTests.Log()
            let removed = Said()
            let move = SandboxMove(
                provider: .e2b, client: SandboxMoveTests.Provider(log: log),
                records: .init(save: { _ in }, remove: { _ in removed.add("record removed") })
            ) { _ in answer }
            try? await move.cancel(moveID: "m", direction: .out, record: record)
            XCTAssertEqual(removed.said.contains("record removed"), deletes, "home said \(answer.stage)")
        }
    }

    /// **A refusal at home is the failure, in home's words, and nothing is made.**
    func testAHomeThatRefusesFailsTheStartInItsWords() async {
        let said = Said()
        let refused = MoveState(moveID: "m", stage: .failed, reason: "Not with OpenCode yet.")
        let flow = flow(said, answers: ["claim_move": refused])
        flow.begin()
        await settle(flow)
        XCTAssertEqual(flow.outcome, .failed("Not with OpenCode yet."))
        XCTAssertFalse(said.said.contains("record kept"))
    }

    /// **A session that cannot be opened after the move fails in the words of what stopped it.**
    func testASessionThatCannotBeOpenedFails() async {
        struct Stopped: LocalizedError { var errorDescription: String? { "The sandbox did not finish starting in time." } }
        let said = Said()
        let flow = flow(said, opening: { throw Stopped() })
        flow.begin()
        await settle(flow)
        XCTAssertEqual(flow.outcome, .failed("The sandbox did not finish starting in time."))
        XCTAssertEqual(flow.step, .opening)
    }

    /// **The words of the page.**
    func testTheWords() {
        XCTAssertEqual(SandboxStartWords.headline(.making, agent: .claude, folder: "local-ai"), "Making the sandbox")
        XCTAssertEqual(SandboxStartWords.headline(.configuring, agent: .codex, folder: "local-ai"), "Configuring Codex")
        XCTAssertEqual(SandboxStartWords.headline(.sending, agent: .claude, folder: "local-ai"), "Sending local-ai")
        XCTAssertEqual(StartAskWords.keyMissing(.e2b, on: .iPhone), "E2B’s key isn’t on this iPhone")
        XCTAssertEqual(StartAskWords.comingHome, "Finished · coming home")
    }

    /// **The release the app supplies carries the installer and versions of `ops/sandbox`**, so a first start can build
    /// E2B's template and Daytona and Vercel can install ccd.
    func testTheAppReleaseCarriesTheInstallerAndVersions() throws {
        let release = SandboxRelease.app()
        XCTAssertTrue(String(decoding: release.installer, as: UTF8.self).hasPrefix("#!/bin/bash"))
        XCTAssertTrue(String(decoding: release.versions, as: UTF8.self).contains("NODE_VERSION="))
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let cargo = try String(contentsOf: root.appendingPathComponent("mac/Cargo.toml"), encoding: .utf8)
        let workspace = try XCTUnwrap(cargo.split(separator: "\n").first { $0.hasPrefix("version = ") }?.split(separator: "\"")[1])
        XCTAssertEqual(release.version, String(workspace))
        XCTAssertEqual(release.image, "ghcr.io/faisalmumtaz89/codeconnect/sandbox:\(workspace)")
        let ops = root.appendingPathComponent("ops/sandbox")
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

/// Moving a session out of its computer, home again, and the sandboxes an agent's started sessions are made in (C8, C9,
/// C11): the same engine as a start, claimed for the session and shown as the rows of its own timeline.
extension SandboxStartTests {
    private static let record = SandboxRecord(
        provider: .e2b, id: "sbx-1", size: SandboxSize(), sessionID: "UID1", home: "lumen5090", secret: "s3cret",
        root: "/Users/me/.codeconnect")

    final class Claims: @unchecked Sendable {
        private let lock = NSLock()
        private var _all: [ClientMessage] = []
        var all: [ClientMessage] { lock.withLock { _all } }
        func add(_ message: ClientMessage) { lock.withLock { _all.append(message) } }
    }

    /// **A move out claims the session it moves, not a start** (C9): home is told the session's id and no folder, the steps
    /// read as a move's, and the flow ends with the sandbox open. Must-fail: a flow that claims as a start sends no session.
    func testAMoveOutIsClaimedForTheSessionAndReadsAsAMove() async {
        let said = Said()
        let claims = Claims()
        let flow = flow(said, job: .moveOut(session: "UID1"), sees: { claims.add($0) })
        flow.begin()
        await settle(flow)
        XCTAssertEqual(flow.outcome, .opened(session: "UID1"))
        guard case .claimMove(_, let direction, let session, let start, let place)? = claims.all.first else {
            return XCTFail("\(claims.all)")
        }
        XCTAssertEqual([direction == .out, session == "UID1", start == nil, place == "E2B"], [true, true, true, true])
        XCTAssertEqual(flow.kind, .moveOut)
        XCTAssertEqual(flow.lines[2].text, "Sent the code and Claude’s conversation")
        XCTAssertEqual(flow.lines.map(\.mark), [.done, .done, .done, .done])
        XCTAssertTrue(flow.lines.allSatisfy { $0.took != nil })
        XCTAssertFalse(flow.canCancel)
    }

    /// **A move can be given up until home has the code, and no later** (C9): the sandbox is deleted and the session stays.
    func testAMoveCanBeCancelledOnlyBeforeHomeHasTheCode() async {
        let said = Said()
        let flow = flow(said, starting: held, job: .moveOut(session: "UID1"))
        flow.begin()
        await settle(flow, until: { $0.step == .configuring })
        XCTAssertTrue(flow.canCancel)
        flow.cancel()
        await settle(flow)
        XCTAssertEqual(flow.outcome, .cancelled)
        XCTAssertFalse(flow.canCancel)
        XCTAssertTrue(said.said.contains("home cancel_move"), "\(said.said)")
    }

    /// **Coming home is one step the person waits for, then the sandbox is let go** (C11): no Cancel.
    func testAMoveHomeIsOneStepThenTheSandboxIsLetGo() async throws {
        let back = try JSONDecoder().decode(MoveState.self, from: Data(#"""
            {"type":"move_state","move_id":"m","stage":"home","usage":{"month":"2026-12","vcpu_ms":0}}
            """#.utf8))
        let claimed = MoveState(moveID: "m", stage: .claimed, sessionUID: "UID1", root: "/r", cwd: "/w/local-ai")
        let said = Said()
        let flow = flow(said, answers: ["claim_move": claimed, "run_move": back], job: .moveHome(Self.record))
        XCTAssertEqual(flow.lines.map(\.mark), [.running, .waiting])
        XCTAssertFalse(flow.canCancel)
        flow.begin()
        await settle(flow)
        XCTAssertEqual(flow.outcome, .opened(session: "UID1"))
        XCTAssertEqual(flow.lines.map(\.text), ["Brought back the code and Claude’s conversation", "Deleted the sandbox"])
        XCTAssertEqual(said.said, ["home claim_move", "home run_move", "record removed", "open UID1"])
    }

    /// **A move home that stops short is given up at home, and the session stays in its sandbox** (C11): the notice is the
    /// step's own words.
    func testAMoveHomeThatStopsShortIsGivenUp() async {
        let said = Said()
        let held = MoveState(moveID: "m", stage: .claimed, reason: "the sandbox did not answer in time")
        let claimed = MoveState(moveID: "m", stage: .claimed, sessionUID: "UID1", root: "/r", cwd: "/w/local-ai")
        let flow = flow(
            said,
            answers: ["claim_move": claimed, "run_move": held, "get_move": held, "cancel_move": MoveState(moveID: "m", stage: .cancelled)],
            job: .moveHome(Self.record))
        flow.begin()
        await settle(flow)
        XCTAssertEqual(flow.outcome, .failed("the sandbox did not answer in time"))
        XCTAssertTrue(said.said.contains("home cancel_move"), "\(said.said)")
        XCTAssertFalse(said.said.contains("open UID1"))
    }

    /// **A child's row is answered once its sandbox exists, and its brief goes in once it opens** (C6, C9): the agent's call
    /// never waits for the move.
    func testAChildAnswersItsRowThenOpensWithItsBrief() async {
        let said = Said()
        let child = StartedChild(index: 1, moveID: "m", sessionUID: "UID1", cwd: "/w/local-ai-2", agent: "claude", place: "E2B",
                                 size: .object(["cpuCount": .int(4)]))
        let flow = flow(
            said,
            job: .child(child, requestID: "start-1", say: { message in
                if case .childSandbox(let request, let index, let reason) = message { said.add("say \(request)#\(index) \(reason ?? "made")") }
            }))
        XCTAssertEqual(flow.size, SandboxSize(cpus: 4))
        flow.begin()
        await settle(flow)
        XCTAssertEqual(flow.outcome, .opened(session: "UID1"))
        XCTAssertEqual(said.said, ["home claim_move", "record kept", "say start-1#1 made", "home run_move", "open UID1"])
        XCTAssertEqual(flow.lines[0].text, "E2B made a sandbox · 4 vCPU · 4 GB")
    }

    /// **A child whose sandbox cannot be made is answered in the provider's words** (S3-a): the call is not left waiting.
    func testAChildWhoseClientCannotBeMadeIsAnsweredInWords() async {
        struct NoKey: LocalizedError { var errorDescription: String? { "E2B’s key isn’t on this Mac" } }
        let said = Said()
        let child = StartedChild(index: 0, moveID: "m", sessionUID: "UID1", cwd: "/w", agent: "claude", place: "E2B")
        let say: @Sendable (ClientMessage) async throws -> Void = { message in
            if case .childSandbox(_, let index, let reason) = message { said.add("say #\(index) \(reason ?? "made")") }
        }
        let failing = SandboxFlow(
            provider: .e2b, agent: .claude, folder: "w", home: "lumen5090", message: "go",
            doing: .init(client: { throw NoKey() }, home: { _ in MoveState(moveID: "m", stage: .unknown) },
                         job: .child(child, requestID: "r", say: say), open: { _, _ in }))
        failing.begin()
        await settle(failing)
        XCTAssertEqual(failing.outcome, .failed("E2B’s key isn’t on this Mac"))
        XCTAssertEqual(said.said, ["say #0 E2B’s key isn’t on this Mac"])
    }

    /// **The cards and rows say what the boards say** (C8, C9, C11), with the stashes left in a sandbox named only when there are.
    /// A start in a sandbox: its agent picks its own default, so Default there carries none of this computer's model:
    /// no description, no efforts, and a search for that model does not find it. A model named is as listed, and at
    /// home Default is home's own.
    func testASandboxStartsDefaultCarriesNoneOfHomesModel() {
        let service = Keychain.service
        Keychain.service = nil
        defer { Keychain.service = service }
        let model = AppModel()
        model.starter.receive(projects: [], agents: PickerFixture.agents)
        let context = StartContext(model: model)
        let home = context.modelChoices.first { $0.agent == .claude && $0.isDefault }
        XCTAssertEqual(home?.detail, "Opus 5.5 · Best for everyday, complex tasks")
        XCTAssertFalse(home?.efforts.isEmpty ?? true)
        let sandbox = context.modelChoices(inSandbox: true)
        let there = sandbox.first { $0.agent == .claude && $0.isDefault }
        XCTAssertEqual(there?.model, "default")
        XCTAssertNil(there?.detail)
        XCTAssertEqual(there?.rowDetail, "Claude Code’s own choice", "its row says so on the Mac and the iPhone alike")
        XCTAssertEqual(there?.efforts, [])
        XCTAssertEqual(context.defaultChoice(for: nil, inSandbox: true), there)
        XCTAssertEqual(sandbox.filter { !$0.isDefault }, context.modelChoices.filter { !$0.isDefault })
        let found = ModelFilter.groups(sandbox, query: "Opus 5.5").flatMap(\.choices)
        XCTAssertFalse(found.contains { $0.isDefault }, "searching Opus 5.5 finds \(found.map(\.label))")
        XCTAssertTrue(found.contains { $0.model == "opus" })
    }

    func testTheMoveWords() {
        let out = SandboxMoveWords.moveOutAsk(
            title: "Fuzz the request parser", provider: "E2B", home: "lumen5090", agent: .claude, working: false, device: .mac)
        XCTAssertEqual(out.title, "Move “Fuzz the request parser” to E2B?")
        XCTAssertEqual(out.items.map(\.words), [
            "Sends the code, uncommitted changes included", "Claude carries on there without asking",
            "Uses the Claude account it has on lumen5090", "2 vCPU · 4 GB; keeps working with this Mac closed"])
        XCTAssertEqual(out.note, "Files git ignores, like .env, stay on lumen5090; anything running in the background stops.")
        XCTAssertEqual([out.cancel, out.confirm], ["Cancel", "Move"])
        let working = SandboxMoveWords.moveOutAsk(
            title: "t", provider: "E2B", home: "h", agent: .codex, working: true, device: .iPhone)
        XCTAssertEqual(working.items.first?.words, "Codex finishes its turn first")
        XCTAssertTrue(working.items.last?.words.hasSuffix("this iPhone closed") == true)

        func home(_ stashes: Int, mode: String? = "Ask before edits") -> AskWords {
            SandboxMoveWords.moveHomeAsk(
                title: "Load-test the router", home: "lumen5090", agent: .claude, mode: mode, working: false,
                ran: SandboxMoveWords.ranInAll(vcpuMS: 5_400_000, cpus: 2), stashes: stashes)
        }
        XCTAssertEqual(home(0).title, "Move “Load-test the router” to lumen5090?")
        XCTAssertEqual(home(0).items.map(\.words), [
            "Brings back all the code and Claude’s conversation", "Claude carries on there in Ask before edits",
            "Deletes the sandbox"])
        XCTAssertEqual(home(0, mode: nil).items[1].words, "Claude carries on there in its mode from home")
        XCTAssertEqual(home(0).note, "It ran 45m, 1.5 vCPU-hours in all. Files git ignores that were made there, like results/, are deleted with it.")
        XCTAssertEqual(home(1).note, "It ran 45m, 1.5 vCPU-hours in all. Files git ignores that were made there, like results/, and 1 stash made there, are deleted with it.")
        XCTAssertTrue(home(3).note.contains("and 3 stashes made there,"))
        XCTAssertEqual(SandboxMoveWords.duration(1.6), "1.6s")
        XCTAssertEqual(SandboxMoveWords.duration(41), "41s")
        XCTAssertEqual(SandboxMoveWords.duration(123), "2m 3s")
    }

    /// **A session waits in its reply box only while it is between places** (C9): the words name where it goes, and a
    /// finished, cancelled or failed flow says nothing.
    func testTheReplyWaitsOnlyWhileTheMoveRuns() {
        let machines = Machines()
        let flow = SandboxFlow.fixture(step: .configuring, job: .moveOut(session: "UID1"))
        machines.flows["UID1"] = flow
        XCTAssertEqual(machines.sandboxWait(for: "UID1"), "Moving to E2B. You can reply once it’s there.")
        XCTAssertNil(machines.sandboxWait(for: "UID2"))
        let done = SandboxFlow.fixture(step: .opening, outcome: .opened(session: "UID1"), job: .moveOut(session: "UID1"))
        machines.flows["UID1"] = done
        XCTAssertNil(machines.sandboxWait(for: "UID1"))
        let home = SandboxFlow.fixture(step: .sending, job: .moveHome(Self.record))
        machines.flows["UID1"] = home
        XCTAssertEqual(machines.sandboxWait(for: "UID1"), "Moving to lumen5090. You can reply once it’s there.")
        let child = StartedChild(index: 1, moveID: "m", sessionUID: "UID1", cwd: "/w/local-ai", agent: "claude", place: "E2B")
        machines.flows["UID1"] = .fixture(step: .making, job: .child(child, requestID: "r", say: { _ in }))
        XCTAssertEqual(machines.sandboxWait(for: "UID1"), "Starting in E2B. You can reply once it’s there.", "an agent's start")
    }

    private final class Sent: @unchecked Sendable {
        private let lock = NSLock()
        private var _frames: [ClientMessage] = []
        var frames: [ClientMessage] { lock.withLock { _frames } }
        func add(_ frame: ClientMessage) { lock.withLock { _frames.append(frame) } }
    }

    /// The model of a sandbox's link, live, and what it sends.
    private func sandboxModel() -> (AppModel, Sent) {
        let model = AppModel(sandboxSession: "UID1", pairing: PairingStore(ephemeral: true))
        let sent = Sent()
        model.connection.sendStub = { sent.add($0) }
        model.connection.simulateConnectedForTesting()
        addTeardownBlock { model.leave() }
        return (model, sent)
    }

    private func startFrame(_ sent: Sent) async -> ClientMessage? {
        for _ in 0..<200 {
            if let frame = sent.frames.first(where: { if case .startSession = $0 { true } else { false } }) { return frame }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return nil
    }

    /// **A session begun in a sandbox is started there as a computer starts one, with the model and effort the form
    /// chose.** The sandbox's agent starts only on a `start_session` its own daemon is sent, in the folder at home's
    /// path, and the start is told the folder is trusted. Must-fail: a first message sent as `send_text` is refused by
    /// the sandbox ("unknown session"), and carries neither the model nor the effort.
    func testASandboxStartCarriesTheFormsModelAndEffort() async throws {
        let (model, sent) = sandboxModel()
        let started = Task { try await model.startInSandbox(folder: "/w/local-ai", agent: .codex, message: "Fix it", model: "gpt-6", effort: "high") }
        guard case .startSession(let id, let path, let agent, let prompt, _, let chosen, let trust, _, let effort, _, _)? = await startFrame(sent)
        else { return XCTFail("no start_session was sent: \(sent.frames)") }
        XCTAssertEqual([path, agent, prompt, chosen, effort], ["/w/local-ai", "codex", "Fix it", "gpt-6", "high"])
        XCTAssertEqual(trust, .trusted)
        model.connection.injectForTesting(.startSessionResult(requestID: id, outcome: .started(sessionUID: "UID1")))
        try await started.value
    }

    /// **A start the sandbox refuses fails the flow in the sandbox's words.**
    func testASandboxStartTheSandboxRefusesFailsInItsWords() async throws {
        let (model, sent) = sandboxModel()
        let started = Task { try await model.startInSandbox(folder: "/w/local-ai", agent: .claude, message: "", model: nil, effort: nil) }
        guard case .startSession(let id, _, _, _, _, let chosen, _, _, let effort, _, _)? = await startFrame(sent)
        else { return XCTFail("no start_session was sent") }
        XCTAssertNil(chosen)
        XCTAssertNil(effort)
        model.connection.injectForTesting(.startSessionResult(requestID: id, outcome: .failed(.launchFailed, detail: "Claude Code is not signed in.")))
        do {
            try await started.value
            XCTFail("a refused start opened")
        } catch let failure as SandboxMove.Failure {
            XCTAssertEqual(failure, .refused("Claude Code is not signed in."))
        }
    }

    /// **A start the sandbox did not answer is not sent again.** The flow reports the failure, so a reconnect must not
    /// start the agent and run the first message after it. Must-fail: the request stays eligible for the resend a
    /// reconnect makes.
    func testASandboxStartThatTimedOutIsNotSentAgain() async throws {
        let (model, sent) = sandboxModel()
        do {
            try await model.startInSandbox(folder: "/w/local-ai", agent: .claude, message: "Fix it", model: nil, effort: nil, seconds: 1)
            XCTFail("a start nobody answered opened")
        } catch {
            guard case .timeout? = error as? SandboxError else { return XCTFail("\(error)") }
        }
        let requestID = try XCTUnwrap(sent.frames.compactMap { frame -> String? in
            if case .startSession(let id, _, _, _, _, _, _, _, _, _, _) = frame { id } else { nil }
        }.first)
        XCTAssertEqual(model.starter.starts[requestID]?.retryStopped, true)
    }
}
