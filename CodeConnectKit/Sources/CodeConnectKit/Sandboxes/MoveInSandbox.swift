import Foundation

extension Machines {
    /// The provider's client on the key this device holds; throws, in words, when it holds none.
    static func providerClient(_ provider: SandboxProvider, release: SandboxRelease = .app()) async throws -> any SandboxClient {
        guard let key = SandboxRecords.key(for: provider) else {
            throw SandboxMove.Failure.refused(StartAskWords.keyMissing(provider))
        }
        return try await provider.client(key: key, release: release, project: SandboxRecords.project(for: provider))
    }

    // MARK: Moving a session

    /// The Move card of `row`'s menu item (C8 out of a computer, C11 home from a sandbox), from what this device holds: the
    /// Default provider, the sandbox's use, and the stashes left in it. Nil when nothing is to be asked.
    @MainActor
    public func moveAsk(for row: FleetRow, providers: SandboxProviders) async -> AskWords? {
        #if DEBUG
            if let words = fixtureMoveAsk(for: row) { return words }
        #endif
        guard let agent = StartAgent(rawValue: row.summary.agent.rawValue), let homeModel = model(for: row.machineID),
            let home = homeModel.machineName
        else { return nil }
        let working = row.status == .running
        if row.summary.sandboxProvider != nil {
            let record = (try? SandboxRecords.load(row.id)) ?? nil
            var stashes: Int?
            if let record { stashes = await self.stashes(in: record, folder: record.workspaceCWD ?? row.summary.cwd) }
            let modes = StartContext(model: homeModel).modes(agent) + (row.summary.menus?.modes ?? [])
            return SandboxMoveWords.moveHomeAsk(
                title: row.title, home: record?.folderComputerID == nil ? home : record?.home ?? home, agent: agent,
                mode: SandboxMoveWords.homeMode(homeModel.summary(for: row.id), modes: modes), working: working,
                ran: record.map {
                    SandboxMoveWords.ranInAll(vcpuMS: SandboxBudget.current(for: $0.provider).vcpuMS(of: $0), cpus: $0.size.cpus)
                }, stashes: stashes, workspace: record?.workspaceCWD != nil)
        }
        guard let provider = providers.rows.first(where: { $0.isDefault && $0.added })?.provider else { return nil }
        return SandboxMoveWords.moveOutAsk(
            title: row.title, provider: provider.displayName, home: home, agent: agent, working: working)
    }

    /// Move `row` where its menu item names: out to the Default provider, or home. The steps land in the session's
    /// timeline (`flows`) and the person approves the agent's sign-in there. Throws, in words, before anything is made.
    @MainActor
    @discardableResult
    public func move(_ row: FleetRow, providers: SandboxProviders) throws -> SandboxFlow {
        guard flows[row.id]?.outcome != .running else {
            throw SandboxMove.Failure.refused("This session is already moving.")
        }
        guard let agent = StartAgent(rawValue: row.summary.agent.rawValue), let home = model(for: row.machineID) else {
            throw SandboxMove.Failure.refused("This session’s computer is not connected.")
        }
        let flow: SandboxFlow
        if row.summary.sandboxProvider != nil {
            guard let record = try SandboxRecords.load(row.id) else {
                throw SandboxMove.Failure.refused(SandboxMoveWords.noKeyToSandbox)
            }
            let folder: AppModel
            if let id = record.folderComputerID {
                guard let linked = model(daemonID: id), !linked.linkOffline else {
                    throw SandboxMove.Failure.refused(SandboxSessionWords.offline(record.home ?? "your computer"))
                }
                folder = linked
            } else { folder = home }
            flow = SandboxFlow(
                provider: record.provider, agent: agent, folder: row.label.project, home: folder.machineName ?? "your computer",
                message: "",
                doing: .init(
                    client: { try await Machines.providerClient(record.provider) },
                    home: { frame in
                        switch frame {
                        case .workspaceControl, .fetchMove: return try await home.connection.move(frame)
                        default: return try await folder.connection.move(frame)
                        }
                    }, job: .moveHome(record),
                    link: { SandboxDaemonLink(client: $0) },
                    open: { [weak self] record, _ in
                        if folder !== home { home.refreshFleet() }
                        await self?.handedHome(record.sessionID, to: folder)
                    }))
        } else {
            guard let provider = providers.rows.first(where: { $0.isDefault && $0.added })?.provider else {
                throw SandboxMove.Failure.refused("No sandbox provider is added.")
            }
            guard SandboxRecords.key(for: provider) != nil else {
                throw SandboxMove.Failure.refused(StartAskWords.keyMissing(provider))
            }
            flow = SandboxFlow(
                provider: provider, agent: agent, folder: row.label.project, home: home.machineName ?? "your computer", message: "",
                doing: .init(
                    client: { try await Machines.providerClient(provider) },
                    home: { try await home.connection.move($0) }, job: .moveOut(session: row.id),
                    link: { SandboxDaemonLink(client: $0) },
                    open: { [weak self] record, client in try await self?.openLinked(record, client: client) }))
        }
        flows[row.id] = flow
        flow.begin()
        return flow
    }

    /// The flow's notice was read: its rows go.
    public func dismissFlow(session: String) { flows[session] = nil }

    /// How many stashes the sandbox `record` holds for the repository at `folder`: asked of a sandbox that is awake, never
    /// of one that is paused, which it would wake; nil when it cannot be asked.
    @MainActor
    func stashes(in record: SandboxRecord, folder: String) async -> Int? {
        guard let client = try? await Self.providerClient(record.provider), let rows = try? await client.list(),
            let row = rows.first(where: { $0.id == record.id }), !record.provider.paused(row.state),
            let box = try? await client.wake(record.id),
            let out = try? await client.command("git -C \(Shell.quoted(folder)) stash list | wc -l", in: box)
        else { return nil }
        return Int(out.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    // MARK: Sessions already in a sandbox

    /// The records of the sandboxes this device is to hold a link to: those of the sessions a computer lists as a copy a
    /// sandbox writes, or as starting in one on another device (`startsElsewhere`), that this device has a record for and
    /// holds no link to, and whose move is not under way (its flow links it). While a start of this device's does not know
    /// its session yet, any start home lists may be that one, and none is linked.
    func sandboxesToLink(record: (String) -> SandboxRecord? = { (try? SandboxRecords.load($0)) ?? nil }) -> [SandboxRecord] {
        let ownUnknown = starts.contains { $0.outcome == .running && $0.session == nil }
        return models.flatMap(\.fleet).compactMap { row in
            guard row.summary.sandboxProvider != nil, row.summary.isCopy || row.summary.place?.moving == nil || startsElsewhere(row.id) && !ownUnknown,
                !sandboxes.contains(where: { $0.sandboxSession == row.id }), !linking.contains(row.id),
                flows[row.id]?.outcome != .running
            else { return nil }
            return record(row.id)
        }
    }

    /// The session `key` is starting in a sandbox: its computer still writes it, starting, on its way out to one. The
    /// device starting it starts the sandbox's daemon; every link held to it only attaches.
    func startUnderWay(_ key: String) -> Bool {
        guard let summary = models.lazy.compactMap({ $0.summary(for: key) }).first else { return false }
        return !summary.isCopy && summary.lifecycle == .starting && summary.place?.moving == .out && summary.sandboxProvider != nil
    }

    /// The session `key` is starting in a sandbox and another device starts it: no start of this device's is its.
    func startsElsewhere(_ key: String) -> Bool { startUnderWay(key) && !starts.contains { $0.session == key } }

    /// The sessions whose sandbox this device holds a link to and that its daemon no longer writes nor sends home: they
    /// came home. And those no computer lists any more, a start given up, or whose computer writes them with no sandbox,
    /// home again or a start that failed; and those whose record names another sandbox now, a later trip's.
    func sandboxesToDrop(record: (String) -> SandboxRecord? = { (try? SandboxRecords.load($0)) ?? nil }) -> [String] {
        sandboxes.compactMap { model in
            guard let uid = model.sandboxSession else { return nil }
            let cameHome = model.lists(uid) && !model.writes(uid) && !model.sends(uid)
            if models.contains(where: { $0.summary(for: uid)?.returningWorkspace == true }) { return nil }
            let homeHasIt = models.contains { $0.writes(uid) && ($0.summary(for: uid) ?? $0.shownSummary(for: uid))?.sandboxProvider == nil }
            let left = model.sandboxID.map { id in record(uid).map { $0.id != id } ?? false } ?? false
            return cameHome || homeHasIt || left || !models.contains(where: { $0.lists(uid) }) ? uid : nil
        }
    }

    /// Holds the link to the sandbox of every session a computer lists as in one that this device has a record for, and lets
    /// go of the sandbox of a session that came home.
    @MainActor
    func reconcileSandboxes() {
        // A start of this device's whose session its home listed and lists no longer was given up on another device,
        // which home took: its sign-in waits on no one. Only home ever lists the session; another computer's list, or
        // home's before it names the session, says nothing of the start.
        for flow in starts where flow.outcome == .running {
            if let uid = flow.session, models.contains(where: { $0.leftTheList.contains(uid) }) { flow.cancel() }
        }
        for uid in sandboxesToDrop() { dropSandbox(session: uid) }
        for record in sandboxesToLink() {
            let uid = record.sessionID
            linking.insert(uid)
            Task {
                defer { linking.remove(uid) }
                guard let client = try? await Self.providerClient(record.provider), let model = holdSandbox(session: uid, sandboxID: record.id, record: record) else { return }
                model.connection.startSandbox(record, client: client, wake: false, attachOnly: { [weak self] in
                    self?.startUnderWay(uid) == true
                })
            }
        }
    }

    /// The key of `provider` was replaced: each link held to one of its sandboxes carries the old key, so it is let go and
    /// held again with the new.
    func renewSandboxes(of provider: SandboxProvider) {
        for row in models.flatMap(\.fleet) where row.summary.sandboxProvider.flatMap(SandboxProvider.init(place:)) == provider {
            dropSandbox(session: row.id, keepingItsList: true)
        }
        reconcileSandboxes()
    }

    /// A provider's cap changed: each link paused at the cap looks at its budget again.
    func capChanged(of provider: SandboxProvider) {
        for model in sandboxes { model.connection.capChanged(provider) }
    }

    // MARK: Sessions an agent started

    /// The sandboxes the card `requestID` asked for, one per child: this device makes each with its key, answers its row at
    /// once and signs its agent in in the child's own timeline (C9), then the child starts with its brief. A row this device
    /// cannot make is answered in words so the agent's call does not wait.
    @MainActor
    func begin(_ children: [StartedChild], of requestID: String, from model: AppModel) {
        for child in children where flows[child.sessionUID] == nil {
            guard let provider = SandboxProvider(place: child.place), let agent = StartAgent(rawValue: child.agent),
                let row = model.startRows[requestID]?[safe: child.index]
            else {
                Task {
                    try? await model.connection.childSandbox(
                        requestID: requestID, index: child.index, reason: "This device could not make the sandbox.")
                }
                continue
            }
            let flow = SandboxFlow(
                provider: provider, agent: agent, folder: (child.cwd as NSString).lastPathComponent,
                home: model.machineName ?? "your computer", message: row.brief,
                doing: .init(
                    client: { try await Machines.providerClient(provider) },
                    home: { try await model.connection.move($0) },
                    job: .child(child, requestID: requestID, say: { try await model.connection.send($0) }),
                    link: { SandboxDaemonLink(client: $0) },
                    open: { [weak self] record, client in
                        try await self?.openStarted(
                            record, client: client, folder: child.cwd, agent: agent, message: row.brief, model: row.model,
                            effort: row.effort)
                    }))
            flows[child.sessionUID] = flow
            flow.begin()
        }
    }

    /// A child finished its turn in its sandbox: home is told, and the session comes home, by this device if it is the first
    /// to ask.
    @MainActor
    func childFinished(_ uid: String) {
        guard flows[uid]?.outcome != .running, let row = fleet.first(where: { $0.id == uid }), let home = model(for: row.machineID),
            let record = (try? SandboxRecords.load(uid)) ?? nil, let agent = StartAgent(rawValue: row.summary.agent.rawValue)
        else { return }
        let flow = SandboxFlow(
            provider: record.provider, agent: agent, folder: row.label.project, home: home.machineName ?? "your computer",
            message: "",
            doing: .init(
                client: { try await Machines.providerClient(record.provider) },
                home: { try await home.connection.move($0) }, job: .moveHome(record), link: { SandboxDaemonLink(client: $0) },
                open: { [weak self] record, _ in await self?.handedHome(record.sessionID, to: home) }))
        flows[uid] = flow
        Task {
            try? await home.connection.childFinished(session: uid)
            flow.begin()
        }
    }
}

extension Array {
    fileprivate subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}

#if DEBUG
    extension Machines {
        /// `-CC_MOVE_ASK out|home|stash`: that Move card, from a fixture's figures, for a render.
        func fixtureMoveAsk(for row: FleetRow) -> AskWords? {
            guard let kind = UserDefaults.standard.string(forKey: "CC_MOVE_ASK") else { return nil }
            return kind == "out"
                ? SandboxMoveWords.moveOutAsk(title: row.title, provider: "E2B", home: "lumen5090", agent: .claude, working: false)
                : SandboxMoveWords.moveHomeAsk(
                    title: row.title, home: "lumen5090", agent: .claude, mode: "Ask before edits", working: false,
                    ran: SandboxMoveWords.ranInAll(vcpuMS: 5_400_000, cpus: 2), stashes: kind == "stash" ? 1 : 0)
        }

        /// `-CC_SANDBOX_MOVE claude|codex|sending|home|again|folded|failed|start` with `-CC_SANDBOX_MOVE_SESSION <key>`: that session
        /// shown at that point of a move, or (`start`) of this device's start of it, for the renders; nothing is made.
        func applyFixtureMove() {
            let defaults = UserDefaults.standard
            guard let state = defaults.string(forKey: "CC_SANDBOX_MOVE"), let key = defaults.string(forKey: "CC_SANDBOX_MOVE_SESSION")
            else { return }
            let record = SandboxRecord(provider: .e2b, id: "fixture", size: SandboxSize(), sessionID: key, home: "lumen5090", secret: "")
            let took: [SandboxFlow.Step: TimeInterval] = [.making: 1.6, .configuring: 2.4]
            let claude = SandboxSignInState(
                agent: "claude", step: .waiting, link: URL(string: "https://claude.ai/oauth/authorize?x=1")!, needsCode: true)
            let codex = SandboxSignInState(
                agent: "codex", step: .waiting, link: URL(string: "https://auth.openai.com/codex/device")!, userCode: "AB12-CD34",
                secondsLeft: 899)
            let out = SandboxFlow.Job.moveOut(session: key)
            if state == "start" {
                starts = [.fixture(step: .signingIn, signIn: claude, took: took, session: key)]
                return
            }
            flows[key] = switch state {
            case "codex": .fixture(agent: .codex, step: .signingIn, signIn: codex, job: out, took: took)
            case "sending": .fixture(step: .sending, email: "fm@example.test", job: out, took: took)
            case "home": .fixture(step: .sending, job: .moveHome(record))
            case "again": .fixture(step: .signingIn, signIn: claude, job: .signInAgain(record))
            case "folded": .fixture(step: .opening, outcome: .opened(session: key), job: out)
            case "failed": .fixture(step: .sending, outcome: .failed("E2B did not answer in time."), job: out)
            default: .fixture(step: .signingIn, signIn: claude, job: out, took: took)
            }
        }
    }
#endif
