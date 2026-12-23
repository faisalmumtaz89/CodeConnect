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
        func begin(agent: String, again: Bool) async throws {
            said.add("link begin \(agent)" + (again ? " again" : ""))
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
        answers: [String: MoveState]? = nil, job: SandboxFlow.Job = .start(SandboxStart(cwd: "/w/local-ai", agent: "claude")),
        sees: @escaping @Sendable (ClientMessage) -> Void = { _ in }
    ) -> (SandboxFlow, SandboxFlow.Doing, Link) {
        let link = Link(said, script: script)
        let claimed = MoveState(moveID: "m", stage: .claimed, sessionUID: "UID1", root: "/Users/me/.codeconnect", cwd: "/w/local-ai")
        let answers = answers ?? ["claim_move": claimed, "run_move": MoveState(moveID: "m", stage: .moved),
                                  "cancel_move": MoveState(moveID: "m", stage: .cancelled)]
        let log = SandboxMoveTests.Log()
        let doing = SandboxFlow.Doing(
            client: { SandboxMoveTests.Provider(log: log) },
            home: { message in
                sees(message)
                let type = try (JSONSerialization.jsonObject(with: JSONEncoder().encode(message)) as! [String: Any])["type"] as! String
                said.add("home " + type)
                return answers[type] ?? MoveState(moveID: "m", stage: .unknown)
            },
            records: .init(save: { _ in said.add("record kept") }, remove: { _ in said.add("record removed") }),
            job: job,
            link: { _ in link },
            open: { record, _ in
                said.add("open \(record.sessionID)")
                try await opening()
            })
        let flow = SandboxFlow(
            provider: .e2b, agent: .claude, folder: "local-ai", home: "lumen5090", message: "go", doing: doing)
        return (flow, doing, link)
    }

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
            job: .computer(SandboxStart(cwd: "/w/local-ai", agent: "claude"), folderID: "F", agentID: "A", model: "sonnet", effort: "high",
                           remove: { _ in log.add("remove"); return fail != "stillRunning" }),
            link: { _ in XCTFail("sandbox sign-in"); return Link(Said(), script: []) },
            open: { _, _ in
                log.add("open")
                if fail == "unknown" { throw SandboxMove.Failure.stoppedShort(moveID: "m", reason: "unknown") }
                if fail == "open" || fail == "stillRunning" { throw SandboxMove.Failure.refused("refused") }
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
            XCTAssertFalse(flow.lines.contains { $0.id == .signingIn })
            XCTAssertEqual(log.steps.suffix(3), ["send", "reach", "open"])
            let record = try XCTUnwrap(log.kept.values.first)
            XCTAssertTrue(log.steps.contains("make ccw-" + record.sessionID))
            XCTAssertEqual(flow.outcome, .opened(session: record.sessionID))
            XCTAssertEqual(record.folderComputerID, "F")
            XCTAssertEqual(record.agentComputerID, "A")
            XCTAssertNotNil(record.sessionID.range(of: "^[0-7][0-9A-HJKMNP-TV-Z]{25}$", options: .regularExpression))
        }
    }

    func testComputerStartKeepsAnUnansweredStartOrMessage() async {
        for failure in ["offline", "unknown", "stillRunning"] {
            let log = SandboxMoveTests.Log()
            let flow = computerFlow(log, fail: failure)
            flow.begin()
            await settle(flow)
            guard case .failed = flow.outcome else { return XCTFail(failure) }
            XCTAssertEqual(log.kept.count, 1, failure)
            XCTAssertFalse(log.steps.contains("forget") || log.steps.contains("delete sbx-1"), failure)
            XCTAssertEqual(log.steps.contains("remove"), failure == "stillRunning")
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
    }

    func testAComputerStartRollsBackEveryHandoffFailure() async {
        for step in ["send", "reach", "open"] {
            let log = SandboxMoveTests.Log()
            let flow = computerFlow(log, fail: step)
            flow.begin()
            await settle(flow)
            XCTAssertEqual(flow.outcome, .failed("refused"))
            XCTAssertTrue(log.steps.contains("forget"), step)
            XCTAssertTrue(log.steps.contains("delete sbx-1"), step)
            XCTAssertTrue(log.kept.isEmpty)
            XCTAssertEqual(log.steps.contains("remove"), step == "open")
            XCTAssertFalse(log.steps.contains("claim"))
        }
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

    /// **A start waiting on its sign-in needs the person on its session's row too** (C5): the start knows its session once
    /// its sandbox is recorded, and the row home lists for it (`claimed` in `sandbox-start-wire.json`, as ccd emits it)
    /// waits on the person until the sign-in is approved. Must-fail: a start's flow is no session's until it opens, so its
    /// row reads Running while the sign-in waits.
    func testAStartWaitingOnItsSignInNeedsThePersonOnItsRow() async throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../fixtures/wire/sandbox-start-wire.json")
        let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        let claimed = try JSONDecoder().decode(
            SessionSummary.self, from: JSONSerialization.data(withJSONObject: try XCTUnwrap(wire["claimed"])))
        let said = Said()
        let answers = [
            "claim_move": MoveState(
                moveID: "m", stage: .claimed, sessionUID: claimed.sessionUID, root: "/Users/me/.codeconnect", cwd: "/w/local-ai"),
            "cancel_move": MoveState(moveID: "m", stage: .cancelled),
        ]
        let (flow, _, _) = flow(said, script: [SandboxSignInState(agent: "claude", step: .waiting, needsCode: true)], answers: answers)
        let model = AppModel()
        model.connection.simulateConnectedForTesting()
        model.connection.simulateCapabilitiesForTesting(
            Capabilities(canApproveReliably: true, sendText: true, extra: ["session_uid": .bool(true)]), minor: Wire.sandboxStartMinor)
        model.connection.injectForTesting(.sessions([claimed]))
        let machines = Machines(holding: model)
        machines.starts.append(flow)
        XCTAssertEqual(machines.fleet.first { $0.id == claimed.sessionUID }?.status, .running, "before its sign-in")
        flow.begin()
        await settle(flow, until: { $0.signIn != nil })
        XCTAssertEqual(flow.session, claimed.sessionUID)
        XCTAssertEqual(machines.fleet.first { $0.id == claimed.sessionUID }?.status, .blocked, "its sign-in waits on the person")
        flow.cancel()
        await settle(flow)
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

    @MainActor final class Frames {
        var frames: [ClientMessage] = []
        func has(_ type: String) -> Bool {
            frames.contains {
                (try? JSONSerialization.jsonObject(with: JSONEncoder().encode($0)) as? [String: Any])?["type"] as? String == type
            }
        }
    }

    /// **Every device sees the start's one pending sign-in, and only the device starting it provisions** (PB-9, C5). Two
    /// devices, home listing the start (`claimed`, as ccd emits it), each way round: the one starting it draws the step on
    /// its start page and holds no second link; the other links to the sandbox only to attach, waits on the person on its
    /// row, and draws the same step from what the sandbox says, its code going to the sandbox's prompt and its Cancel
    /// ending the sign-in there. Must-fail: 0.19.71 links no start, so the other device's row reads Running with no step.
    func testEveryDeviceSeesTheStartsSignInAndOnlyItsStarterProvisions() async throws {
        let claimed = try wire("claimed")
        let key = claimed.sessionUID
        let record = SandboxRecord(provider: .e2b, id: "sbx-1", size: SandboxSize(), sessionID: key, home: "Studio", secret: "s")
        let waiting = SandboxSignInState(
            agent: "claude", step: .waiting, link: URL(string: "https://claude.ai/oauth/authorize?x=1")!, needsCode: true)
        let answers = [
            "claim_move": MoveState(moveID: "m", stage: .claimed, sessionUID: key, root: "/Users/me/.codeconnect", cwd: "/w/local-ai"),
            "cancel_move": MoveState(moveID: "m", stage: .cancelled),
        ]
        let devices = [device(listing: claimed), device(listing: claimed)]
        for (starting, watching) in [(devices[0], devices[1]), (devices[1], devices[0])] {
            let (flow, _, _) = flow(Said(), script: [waiting], answers: answers)
            starting.starts = [flow]
            XCTAssertEqual(starting.sandboxesToLink(record: { _ in record }), [], "its own start may be any start")
            flow.begin()
            await settle(flow, until: { $0.signIn != nil })
            XCTAssertEqual(starting.sandboxesToLink(record: { _ in record }), [], "the device starting it holds no second link")
            XCTAssertNil(starting.startSignIn(session: key, record: { _ in record }), "its start page shows the step")
            XCTAssertEqual(starting.sandboxWait(for: key), "Starting in E2B. You can reply once it’s there.", "its reply waits too")
            XCTAssertEqual(starting.fleet.first { $0.id == key }?.status, .blocked)

            XCTAssertEqual(watching.sandboxesToLink(record: { _ in record }), [record], "another device attaches to it")
            let held = try XCTUnwrap(watching.holdSandbox(session: key))
            let sent = Frames()
            held.connection.simulateConnectedForTesting()
            held.connection.sendStub = { sent.frames.append($0) }
            held.connection.injectForTesting(.sandboxSignIn(waiting))
            XCTAssertEqual(watching.fleet.first { $0.id == key }?.status, .blocked, "it waits on the person there too")
            XCTAssertEqual(watching.sandboxPrompt(session: key), "Starting in E2B. You can reply once it’s there.", "its reply box")
            XCTAssertEqual(watching.sandboxWait(for: key), "Starting in E2B. You can reply once it’s there.", "a reply waits")
            held.connection.simulateDisconnectForTesting()
            XCTAssertNil(watching.startSignIn(session: key, record: { _ in record }), "its link dropped, it says nothing")
            held.connection.simulateConnectedForTesting()
            held.connection.injectForTesting(.sandboxSignIn(waiting))
            let step = try XCTUnwrap(watching.startSignIn(session: key, record: { _ in record }), "the sandbox tells it again")
            XCTAssertEqual(step.signIn, waiting)
            step.submit(code: "q7N2xR8fLm4k93TwZp6Hc2#c41e9a")
            step.cancel()
            for _ in 0..<200 where !(sent.has("sandbox_sign_in_code") && sent.has("cancel_sandbox_sign_in")) {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertTrue(sent.has("sandbox_sign_in_code"), "the code goes to the sandbox's prompt")
            XCTAssertTrue(sent.has("cancel_sandbox_sign_in"), "Cancel ends the sign-in there")
            held.connection.injectForTesting(.sandboxSignIn(SandboxSignInState(agent: "claude", step: .cancelled)))
            XCTAssertNil(watching.standing(session: key), "a cancelled start's sign-in stands for nothing")
            XCTAssertNotEqual(watching.fleet.first { $0.id == key }?.status, .blocked)

            flow.cancel()
            await settle(flow)
            starting.starts = []
            watching.dropSandbox(session: key)
        }

        // A start whose move failed: home writes its ended row with no sandbox, and the link to the sandbox goes.
        let watching = devices[1]
        _ = try XCTUnwrap(watching.holdSandbox(session: key))
        let failed = try wire("failed")
        try XCTUnwrap(watching.models.first).connection.injectForTesting(.sessions([failed]))
        XCTAssertEqual(watching.sandboxesToDrop(), [failed.sessionUID])
    }

    /// **A start waits in its reply box from its first step, and is not Working while its sign-in waits on the person**
    /// (C5, C9): home lists the start (`claimed`, as ccd emits it); a device that holds no link to its sandbox yet says
    /// the session is starting there, and draws Working; once the sign-in waits on the person, Working
    /// gives way to the step, as the row says. Must-fail: cbc8f4fa takes a reply until the sign-in, and spins Working
    /// beside the step.
    func testAStartWaitsInItsReplyBoxAndIsNotWorkingWhileItsSignInWaits() throws {
        let claimed = try wire("claimed")
        let key = claimed.sessionUID
        let machines = device(listing: claimed)
        let home = try XCTUnwrap(machines.models.first)
        XCTAssertEqual(machines.sandboxWait(for: key), "Starting in E2B. You can reply once it’s there.", "a reply waits")
        XCTAssertEqual(machines.sandboxPrompt(session: key), "Starting in E2B. You can reply once it’s there.", "its reply box")
        XCTAssertNotNil(machines.workingLine(session: key, in: home), "the start is under way")

        let held = try XCTUnwrap(machines.holdSandbox(session: key))
        held.connection.simulateConnectedForTesting()
        held.connection.injectForTesting(.sandboxSignIn(SandboxSignInState(
            agent: "claude", step: .waiting, link: URL(string: "https://claude.ai/oauth/authorize?x=1")!, needsCode: true)))
        XCTAssertEqual(machines.fleet.first { $0.id == key }?.status, .blocked, "its row waits on the person")
        XCTAssertNil(machines.workingLine(session: key, in: home), "so its conversation is not Working")
        XCTAssertEqual(machines.sandboxWait(for: key), "Starting in E2B. You can reply once it’s there.", "a reply still waits")
    }

    func testAnOrdinaryStartTakesThePageFromAnEarlierSandboxStart() {
        for outcome in [SandboxFlow.Outcome.running, .failed("no"), .opened(session: "UID1"), .cancelled] {
            let earlier = SandboxFlow.fixture(step: .signingIn, outcome: outcome)
            XCTAssertEqual(StartPage(sent: "r1", sandbox: earlier), .sent(requestID: "r1"), "\(outcome)")
        }
    }

    func testOnlyAStartStillRunningOrFailedKeepsItsPage() {
        func page(_ outcome: SandboxFlow.Outcome) -> StartPage {
            StartPage(sent: nil, sandbox: .fixture(step: .signingIn, outcome: outcome))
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

    /// A device starting the session home lists as claimed, its start at Claude's sign-in.
    private func startingAtSignIn() async throws -> (Machines, SandboxFlow, String) {
        let claimed = try wire("claimed")
        let key = claimed.sessionUID
        let answers = [
            "claim_move": MoveState(moveID: "m", stage: .claimed, sessionUID: key, root: "/Users/me/.codeconnect", cwd: "/w/local-ai"),
            "cancel_move": MoveState(moveID: "m", stage: .cancelled),
        ]
        let (flow, _, _) = flow(Said(), script: [SandboxSignInState(agent: "claude", step: .waiting, needsCode: true)], answers: answers)
        let starting = device(listing: claimed)
        starting.starts = [flow]
        flow.begin()
        await settle(flow, until: { $0.signIn != nil })
        return (starting, flow, key)
    }

    /// **A session this device is starting shows its sign-in on its own page too**: its row waits on the person and its
    /// reply box on the start, so the page they open to has the step that ends the wait, as a move's session does. The
    /// page shows the start only while it runs.
    func testASessionThisDeviceIsStartingShowsItsSignInOnItsOwnPage() async throws {
        let (starting, flow, key) = try await startingAtSignIn()
        XCTAssertEqual(starting.fleet.first { $0.id == key }?.status, .blocked, "its row waits on the person")
        XCTAssertEqual(starting.sandboxPrompt(session: key), "Starting in E2B. You can reply once it’s there.", "its reply box")
        XCTAssertTrue(starting.flow(session: key) === flow, "its page has the start")
        XCTAssertEqual(starting.flow(session: key)?.needsYou, true, "with the step to sign in at")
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
                job: .start(SandboxStart(cwd: "/w/local-ai", agent: "claude")),
                link: { _ in fatalError("no sandbox was made") }, open: { _, _ in }))
        flow.begin()
        await settle(flow)
        XCTAssertEqual(flow.session, "UID1", "claimed, though no sandbox was made or recorded")
    }

    /// **A start's page says it is starting**, never that the session moves from, or stays on, the computer.
    func testAStartOnItsSessionsPageSaysItIsStarting() async throws {
        let (starting, flow, key) = try await startingAtSignIn()
        XCTAssertEqual(SandboxMoveWords.header(try XCTUnwrap(starting.flow(session: key))), "Starting in E2B")
        XCTAssertEqual(SandboxMoveWords.folded(flow), "Started in E2B")
        XCTAssertEqual(SandboxMoveWords.failed(flow, "No room."), "Couldn’t start in E2B · No room.")
        flow.cancel()
        await settle(flow)
    }

    /// **A session this device is starting is not Working while its sign-in waits on the person**, as its row says.
    func testAStartThisDeviceMakesIsNotWorkingWhileItsSignInWaits() async throws {
        let (starting, flow, key) = try await startingAtSignIn()
        let home = try XCTUnwrap(starting.models.first)
        XCTAssertNil(starting.workingLine(session: key, in: home), "not Working beside the step")
        XCTAssertTrue(starting.sandboxAsks(session: key), "nor empty: the step stands on its page")
        flow.cancel()
        await settle(flow)
        XCTAssertNotNil(starting.workingLine(session: key, in: home), "Working again once nothing waits on the person")
    }

    /// **A start given up on another device stops here** (C5). When home no longer lists the session this device is
    /// starting, another device's Cancel took it: the start's flow gives up, even with a sign-in that failed, which the
    /// sandbox no longer says anything about, or a link that missed it. Must-fail: the flow waits at its sign-in for ever.
    func testAStartGivenUpOnAnotherDeviceStopsHere() async throws {
        let claimed = try wire("claimed")
        let failed = SandboxSignInState(agent: "claude", step: .failed, message: "That code wasn’t accepted.")
        let answers = [
            "claim_move": MoveState(
                moveID: "m", stage: .claimed, sessionUID: claimed.sessionUID, root: "/Users/me/.codeconnect", cwd: "/w/local-ai"),
            "cancel_move": MoveState(moveID: "m", stage: .unknown),
        ]
        let (flow, _, _) = flow(Said(), script: [failed], answers: answers)
        let starting = device(listing: claimed)
        starting.starts = [flow]
        flow.begin()
        await settle(flow, until: { $0.signIn != nil })
        try XCTUnwrap(starting.models.first).connection.injectForTesting(.sessions([]))
        starting.reconcileSandboxes()
        await settle(flow)
        XCTAssertEqual(flow.outcome, .cancelled)
    }

    /// **Another computer's list never gives this device's start up** (C5). With two computers paired, the other one's
    /// list can come after home's claim and before home lists the session: the start waits at its sign-in as before, and
    /// so it does while home's own list does not name the session yet. Only home's list, once it has named the session
    /// and names it no longer, gives the start up. Must-fail: any list without the session cancels the start and
    /// deletes its sandbox.
    func testAnotherComputersListNeverGivesThisDevicesStartUp() async throws {
        let claimed = try wire("claimed")
        let waiting = SandboxSignInState(agent: "claude", step: .waiting, needsCode: true)
        let answers = [
            "claim_move": MoveState(
                moveID: "m", stage: .claimed, sessionUID: claimed.sessionUID, root: "/Users/me/.codeconnect", cwd: "/w/local-ai"),
            "cancel_move": MoveState(moveID: "m", stage: .cancelled),
        ]
        let said = Said()
        let (flow, _, _) = flow(said, script: [waiting], answers: answers)
        // Home's list from before the claim: another of its sessions.
        let earlier = try JSONDecoder().decode(SessionSummary.self, from: Data(#"""
            {"session_uid":"01K1B3XQ8ZC0DE5FGH7JKMS1A9","session_id":"01K1B3XQ8ZC0DE5FGH7JKMS1A9","cwd":"/w/other",
             "project_label":"other","lifecycle":"live","link":"attached","last_seq":3,"created_at":"2026-12-14T10:00:00Z",
             "updated_at":"2026-12-14T10:00:00Z","blocked_on":[],"agent":"claude"}
            """#.utf8))
        let starting = device(listing: earlier)
        starting.starts = [flow]
        flow.begin()
        await settle(flow, until: { $0.signIn != nil })
        starting.reconcileSandboxes()
        try XCTUnwrap(starting.models.first).connection.injectForTesting(.sessions([earlier]))
        starting.reconcileSandboxes()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(flow.outcome, .running, "home has not named the session yet")
        XCTAssertFalse(said.said.contains("home cancel_move"))
    }

    /// A sandbox whose daemon has not answered yet, `paused` or running, that says what a link asks of it.
    struct Unanswered: SandboxClient {
        let said: Said
        var paused = false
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
            said.add("command")
            if script.hasPrefix("ccd --version") { return "ccd 0.19.70" }
            throw SandboxError.timeout
        }
        func startCCD(in box: ActiveSandbox, sessionID: String, secret: String, root: String?) async throws { said.add("start ccd") }
        func list() async throws -> [SandboxListing] { [SandboxListing(id: "sbx-1", name: "cc-UID1", state: paused ? "paused" : "running")] }
        func delete(_ id: String) async throws {}
    }

    /// **A link that only attaches never starts, updates or wakes the sandbox's daemon** (one owner of the sandbox: the
    /// device starting the session). It finds the sandbox and dials it, and a daemon not answering yet is dialled again
    /// later; a paused sandbox it leaves paused. A link of the device that may start the daemon does. Must-fail: a link that
    /// attaches as any other link starts the daemon a second time, beside the device starting it.
    func testALinkThatOnlyAttachesNeverStartsUpdatesOrWakesTheDaemon() async throws {
        let record = SandboxRecord(provider: .e2b, id: "sbx-1", size: SandboxSize(), sessionID: "UID1", home: "Studio", secret: "s")
        for attachOnly in [true, false] {
            let said = Said()
            let link = SandboxLink(
                client: Unanswered(said: said), record: record, budget: { SandboxBudget(used: 0) }, attachOnly: { attachOnly })
            let address = try? await link.open(wake: false)
            if attachOnly {
                XCTAssertEqual(said.said, ["wake"], "it only finds the running sandbox's address")
                XCTAssertNotNil(address, "and dials it")
            } else {
                XCTAssertTrue(said.said.contains("start ccd"), "\(said.said)")
            }
        }
        let said = Said()
        let paused = SandboxLink(
            client: Unanswered(said: said, paused: true), record: record, budget: { SandboxBudget(used: 0) }, attachOnly: { true })
        let opened = try await paused.open(wake: false)
        XCTAssertNil(opened)
        XCTAssertEqual(said.said, [], "a paused sandbox stays paused")
    }

    /// **A Cancel on another device gives the start up once** (C5). The device starting it, its sign-in cancelled, gives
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
            let move = SandboxMove(
                provider: .e2b, client: provider, records: .init(save: { _ in }, remove: { log.add("record removed \($0)") }),
                budget: SandboxBudget(used: 0)
            ) { message in
                let type = (try JSONSerialization.jsonObject(with: JSONEncoder().encode(message)) as? [String: Any])?["type"] as? String
                return type == "claim_move" ? claimed : type == "cancel_move" ? answer : MoveState(moveID: "m", stage: .unknown)
            }
            _ = try? await move.out(
                session: nil, start: SandboxStart(cwd: "/w/local-ai", agent: "claude"), place: "E2B", size: SandboxSize(),
                homeName: "Studio", signIn: { _, _ in throw CancellationError() })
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
        XCTAssertEqual(SandboxStartWords.claudeBefore + SandboxStartWords.claudeLink + SandboxStartWords.claudeAfter,
                       "Open claude.ai to sign in, then paste the code it shows here.")
        XCTAssertEqual(SandboxStartWords.codexOpen("auth.openai.com/codex/device", code: "AB12-CD34"),
                       "Open auth.openai.com/codex/device and enter AB12-CD34.")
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
    private static let signedIn = [SandboxSignInState(agent: "claude", step: .signedIn, email: "fm@example.test")]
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
        let (flow, _, _) = flow(said, script: Self.signedIn, job: .moveOut(session: "UID1"), sees: { claims.add($0) })
        flow.begin()
        await settle(flow)
        XCTAssertEqual(flow.outcome, .opened(session: "UID1"))
        guard case .claimMove(_, let direction, let session, let start, let place)? = claims.all.first else {
            return XCTFail("\(claims.all)")
        }
        XCTAssertEqual([direction == .out, session == "UID1", start == nil, place == "E2B"], [true, true, true, true])
        XCTAssertEqual(flow.kind, .moveOut)
        XCTAssertEqual(flow.lines[3].text, "Sent the code and Claude’s conversation")
        XCTAssertEqual(flow.lines.map(\.mark), [.done, .done, .done, .done, .done])
        XCTAssertTrue(flow.lines.allSatisfy { $0.took != nil })
        XCTAssertFalse(flow.canCancel)
    }

    /// **A move can be given up until home has the code, and no later** (C9): the sandbox is deleted and the session stays.
    func testAMoveCanBeCancelledOnlyBeforeHomeHasTheCode() async {
        let said = Said()
        let (flow, _, _) = flow(
            said, script: [SandboxSignInState(agent: "claude", step: .waiting, needsCode: true)], job: .moveOut(session: "UID1"))
        flow.begin()
        await settle(flow, until: { $0.signIn != nil })
        XCTAssertTrue(flow.canCancel)
        XCTAssertTrue(flow.needsYou)
        flow.cancel()
        await settle(flow)
        XCTAssertEqual(flow.outcome, .cancelled)
        XCTAssertFalse(flow.needsYou)
        XCTAssertTrue(said.said.contains("home cancel_move"), "\(said.said)")
    }

    /// **Coming home is one step the person waits for, then the sandbox is let go** (C11): no sign-in, no Cancel.
    func testAMoveHomeIsOneStepThenTheSandboxIsLetGo() async throws {
        let back = try JSONDecoder().decode(MoveState.self, from: Data(#"""
            {"type":"move_state","move_id":"m","stage":"home","usage":{"month":"2026-12","vcpu_ms":0}}
            """#.utf8))
        let claimed = MoveState(moveID: "m", stage: .claimed, sessionUID: "UID1", root: "/r", cwd: "/w/local-ai")
        let said = Said()
        let (flow, _, link) = flow(
            said, script: [], answers: ["claim_move": claimed, "run_move": back], job: .moveHome(Self.record))
        XCTAssertEqual(flow.lines.map(\.mark), [.running, .waiting])
        XCTAssertFalse(flow.canCancel)
        flow.begin()
        await settle(flow)
        XCTAssertEqual(flow.outcome, .opened(session: "UID1"))
        XCTAssertEqual(flow.lines.map(\.text), ["Brought back the code and Claude’s conversation", "Signed Claude out and deleted the sandbox"])
        XCTAssertEqual(said.said, ["home claim_move", "home run_move", "record removed", "open UID1"])
        XCTAssertTrue(link.told.isEmpty)
    }

    /// **A move home that stops short is given up at home, and the session stays in its sandbox** (C11): the notice is the
    /// step's own words.
    func testAMoveHomeThatStopsShortIsGivenUp() async {
        let said = Said()
        let held = MoveState(moveID: "m", stage: .claimed, reason: "the sandbox did not answer in time")
        let claimed = MoveState(moveID: "m", stage: .claimed, sessionUID: "UID1", root: "/r", cwd: "/w/local-ai")
        let (flow, _, _) = flow(
            said, script: [],
            answers: ["claim_move": claimed, "run_move": held, "get_move": held, "cancel_move": MoveState(moveID: "m", stage: .cancelled)],
            job: .moveHome(Self.record))
        flow.begin()
        await settle(flow)
        XCTAssertEqual(flow.outcome, .failed("the sandbox did not answer in time"))
        XCTAssertTrue(said.said.contains("home cancel_move"), "\(said.said)")
        XCTAssertFalse(said.said.contains("open UID1"))
    }

    /// **A child's row is answered once its sandbox exists, before the person signs in, and its brief goes in once it opens**
    /// (C6, C9): the agent's call never waits for the sign-in.
    func testAChildAnswersItsRowThenSignsInThenOpensWithItsBrief() async {
        let said = Said()
        let child = StartedChild(index: 1, moveID: "m", sessionUID: "UID1", cwd: "/w/local-ai-2", agent: "claude", place: "E2B",
                                 size: .object(["cpuCount": .int(4)]))
        let (flow, _, _) = flow(
            said, script: Self.signedIn,
            job: .child(child, requestID: "start-1", say: { message in
                if case .childSandbox(let request, let index, let reason) = message { said.add("say \(request)#\(index) \(reason ?? "made")") }
            }))
        XCTAssertEqual(flow.size, SandboxSize(cpus: 4))
        flow.begin()
        await settle(flow)
        XCTAssertEqual(flow.outcome, .opened(session: "UID1"))
        XCTAssertEqual(said.said, ["home claim_move", "record kept", "say start-1#1 made", "link open UID1", "link begin claude", "link close",
                                   "home run_move", "open UID1"])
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
        let (_, _, link) = flow(said, script: [], job: .child(child, requestID: "r", say: say))
        let failing = SandboxFlow(
            provider: .e2b, agent: .claude, folder: "w", home: "lumen5090", message: "go",
            doing: .init(client: { throw NoKey() }, home: { _ in MoveState(moveID: "m", stage: .unknown) },
                         job: .child(child, requestID: "r", say: say), link: { _ in link }, open: { _, _ in }))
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
            "You approve Claude’s sign-in there once", "2 vCPU · 4 GB; keeps working with this Mac closed"])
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
            "Signs Claude out and deletes the sandbox"])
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
        let flow = SandboxFlow.fixture(step: .signingIn, job: .moveOut(session: "UID1"))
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
