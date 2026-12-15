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
    @MainActor
    func sweepOrphans(after model: AppModel) {
        starts.removeAll { $0.outcome != .running }
        let generation = model.connection.generation
        guard model.connection.phase.isConnected, sweptOn[ObjectIdentifier(model)] != generation, starts.isEmpty,
            !flows.values.contains(where: { $0.outcome == .running })
        else { return }
        sweptOn[ObjectIdentifier(model)] = generation
        Task {
            for (provider, client) in await sweepClients() {
                let move = SandboxMove(provider: provider, client: client) { [weak self] message in
                    guard case .cancelMove(let moveID) = message, let home = await self?.computer(claiming: moveID) else {
                        throw ConnectionError.notConnected
                    }
                    return try await home.connection.move(message)
                }
                let cleanup = SandboxCleanup(move: move, hasRecord: hasRecord) { [weak self] uid in
                    await self?.standing(of: uid) ?? .unknown
                }
                _ = try? await cleanup.sweep()
            }
        }
    }

    /// What the lists the connected computers sent say of the session: unknown when none names it, and away when they
    /// disagree.
    @MainActor
    func standing(of uid: String) -> SandboxCleanup.Standing {
        let said = models.compactMap { $0.liveSummaries.first { $0.sessionKey == uid } }.map { SandboxCleanup.Standing($0.place) }
        guard let first = said.first else { return .unknown }
        return said.allSatisfy { $0 == first } ? first : .away
    }

    /// The connected computer whose list names the move `moveID` as claimed.
    @MainActor
    func computer(claiming moveID: String) -> AppModel? {
        models.first { $0.liveSummaries.contains { $0.place?.moveID == moveID } }
    }
}
