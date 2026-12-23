import Foundation

extension Machines {
    /// The providers this device holds a key to, each with its client; one whose client cannot be made is left out.
    static func keyedClients() async -> [(SandboxProvider, any SandboxClient)] {
        let release = SandboxRelease(version: "", image: "", installer: Data(), versions: Data())
        var clients: [(SandboxProvider, any SandboxClient)] = []
        for provider in SandboxProvider.allCases {
            guard let key = SandboxRecords.key(for: provider),
                let client = try? await provider.client(key: key, release: release, project: SandboxRecords.project(for: provider))
            else { continue }
            clients.append((provider, client))
        }
        return clients
    }

    /// Deletes the sandboxes no session needs (`SandboxCleanup`), once on each link a computer's daemon makes, as soon as
    /// the list it sends on it says where the sessions are. Not while this device is making a sandbox, whose session
    /// the list does not name until it is claimed; the next list tries again.
    /// The sweep never gives up a claim: one left by a device that stopped for good before it finished stays, and its
    /// sandbox with it, until the person removes the session.
    @MainActor
    func sweepOrphans(after model: AppModel) {
        starts.removeAll { $0.outcome != .running }
        let generation = model.connection.generation
        guard model.connection.phase.isConnected, sweptOn[ObjectIdentifier(model)] != generation, starts.isEmpty,
            !flows.values.contains(where: { $0.outcome == .running })
        else { return }
        sweptOn[ObjectIdentifier(model)] = generation
        guard !sweepScheduled else { return }
        sweepScheduled = true
        Task {
            sweepScheduled = false
            for (provider, client) in await sweepClients() {
                let move = SandboxMove(provider: provider, client: client) { _ in throw ConnectionError.notConnected }
                let cleanup = SandboxCleanup(move: move) { [weak self] uid in
                    await self?.standing(of: uid, record: try? SandboxRecords.load(uid)) ?? .unknown
                }
                _ = try? await cleanup.sweep()
            }
        }
    }

    /// What the connected computers say of the session in a list each wrote after this call: unknown when none that
    /// answers names it, and away when they disagree.
    @MainActor
    func standing(of uid: String, record: SandboxRecord?) async -> SandboxCleanup.Standing {
        var said: [SandboxCleanup.Standing] = []
        var frozen: AppModel?
        let agent = record?.agentComputerID
        var checked = agent == nil
        for model in models where await model.listedAnew() {
            if let agent, model === self.model(daemonID: agent) { checked = true }
            guard let summary = model.liveSummaries.first(where: { $0.sessionKey == uid }) else { continue }
            if summary.returningWorkspace { frozen = model } else { said.append(.init(summary.place)) }
        }
        guard checked else { return .unknown }
        if said.isEmpty {
            // Another device may still be copying the folder. The first ten characters of a session id sort by time.
            guard frozen == nil, agent != nil, record?.workspaceCWD != nil, uid.count == 26,
                uid.prefix(10) < SandboxFlow.sessionID(at: .now.addingTimeInterval(-3600)).prefix(10),
                let id = record?.folderComputerID, let folder = model(daemonID: id),
                let reply = try? await folder.connection.move(.workspaceControl(SandboxMove.newID(), uid, "forget")),
                reply.stage == .home
            else { return .unknown }
            return .workspaceHome
        }
        guard said.allSatisfy({ $0 == .atHome }) else { return .away }
        if let frozen {
            let reply = try? await frozen.connection.move(.workspaceControl(SandboxMove.homeID(uid), uid, "release"))
            guard reply?.stage == .released else { return .away }
            frozen.refreshFleet()
        }
        return frozen != nil || record?.workspaceCWD != nil ? .workspaceHome : .atHome
    }
}
