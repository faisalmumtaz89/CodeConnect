import Foundation

extension Machines {
    /// A session begun in `provider`'s sandbox on the key this device holds, its home the computer `context` stands for.
    /// Throws, in words, when this device has no key for the provider.
    @MainActor
    public func sandboxStart(
        _ provider: SandboxProvider, on context: StartContext, folder: StartProject, agent: StartAgent, message: String,
        release: SandboxRelease = .app()
    ) throws -> SandboxFlow {
        guard let key = SandboxRecords.key(for: provider) else {
            throw SandboxMove.Failure.refused(StartAskWords.keyMissing(provider))
        }
        let home = context.model.connection
        let flow = SandboxFlow(
            provider: provider, agent: agent, folder: folder.name, home: context.machineName, message: message,
            doing: .init(
                client: { try await provider.client(key: key, release: release, project: SandboxRecords.project(for: provider)) },
                home: { try await home.move($0) }, job: .start(SandboxStart(cwd: folder.path, agent: agent.rawValue)),
                link: { SandboxDaemonLink(client: $0) },
                open: { [weak self] record, client in try await self?.openStarted(record, client: client, message: message) }))
        starts.append(flow)
        return flow
    }

    /// The session `record` names is in its sandbox: this device holds the sandbox's link and sends the first message,
    /// which starts the agent there.
    @MainActor
    func openStarted(_ record: SandboxRecord, client: any SandboxClient, message: String) async throws {
        let uid = record.sessionID
        for _ in 0..<150 where !models.contains(where: { $0.lists(uid) }) { try await Task.sleep(for: .milliseconds(200)) }
        guard let model = holdSandbox(session: uid) else { throw SandboxError.timeout }
        model.connection.startSandbox(record, client: client, wake: false)
        for _ in 0..<600 where !model.connection.phase.isConnected { try await Task.sleep(for: .milliseconds(100)) }
        guard model.connection.phase.isConnected else { throw SandboxError.timeout }
        for _ in 0..<150 where !model.lists(uid) { try await Task.sleep(for: .milliseconds(200)) }
        guard !message.isEmpty else { return }
        switch await model.send(text: message, to: uid) {
        case .sent, .alreadyApplied: return
        case .refused(let words), .failed(let words), .indeterminate(let words): throw SandboxMove.Failure.refused(words)
        }
    }
}
