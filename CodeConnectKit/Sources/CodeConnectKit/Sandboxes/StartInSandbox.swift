import Foundation

extension Machines {
    /// A session begun in `provider`'s sandbox on the key this device holds, its home the computer `context` stands for.
    /// Throws, in words, when this device has no key for the provider.
    @MainActor
    public func sandboxStart(
        _ provider: SandboxProvider, on context: StartContext, folder: StartProject, agent: StartAgent, message: String,
        model: String? = nil, effort: String? = nil, release: SandboxRelease = .app()
    ) throws -> SandboxFlow {
        guard let key = SandboxRecords.key(for: provider) else {
            throw SandboxMove.Failure.refused(StartAskWords.keyMissing(provider))
        }
        let home = context.model.connection
        let flow = SandboxFlow(
            provider: provider, agent: agent, folder: folder.name, home: context.machineName, message: message,
            doing: .init(
                client: { try await provider.client(key: key, release: release, project: SandboxRecords.project(for: provider)) },
                home: { try await home.move($0) }, job: .start(SandboxStart(cwd: folder.path, agent: agent.rawValue, prompt: message)),
                link: { SandboxDaemonLink(client: $0) },
                open: { [weak self] record, client in
                    try await self?.openStarted(
                        record, client: client, folder: folder.path, agent: agent, message: message, model: model, effort: effort)
                }))
        starts.append(flow)
        return flow
    }

    /// The session `record` names is in its sandbox: this device holds the sandbox's link, which is live once this returns.
    @MainActor
    @discardableResult
    func openLinked(_ record: SandboxRecord, client: any SandboxClient) async throws -> AppModel {
        let uid = record.sessionID
        for _ in 0..<150 where !models.contains(where: { $0.lists(uid) }) { try await Task.sleep(for: .milliseconds(200)) }
        guard let held = holdSandbox(session: uid) else { throw SandboxError.timeout }
        held.connection.startSandbox(record, client: client, wake: false)
        for _ in 0..<600 where !held.connection.phase.isConnected { try await Task.sleep(for: .milliseconds(100)) }
        guard held.connection.phase.isConnected else { throw SandboxError.timeout }
        return held
    }

    /// A session begun in the sandbox `record` names: its link is held and its agent started there, in `folder` as at home,
    /// with the model and effort chosen and `message` as its first message.
    @MainActor
    func openStarted(
        _ record: SandboxRecord, client: any SandboxClient, folder: String, agent: StartAgent, message: String,
        model: String?, effort: String?
    ) async throws {
        let held = try await openLinked(record, client: client)
        try await held.startInSandbox(folder: folder, agent: agent, message: message, model: model, effort: effort)
    }
}

extension AppModel {
    /// Starts the agent of the session this sandbox serves, as a computer starts one: the folder, the agent, the model
    /// and effort chosen and the first message. The sandbox answers it under the session's own uid and asks nothing of
    /// the person; the folder is the one the person is sending, so it is trusted. Throws, in words, when it did not start,
    /// and when the sandbox did not answer in `seconds`, after which the request is no longer sent.
    @MainActor
    func startInSandbox(
        folder: String, agent: StartAgent, message: String, model: String?, effort: String?, seconds: Int = 100
    ) async throws {
        let project = StartProject(
            path: folder, name: (folder as NSString).lastPathComponent, lastUsed: .now, lastAgent: nil, gitBranch: nil, exists: true)
        let requestID = startSession(project, agent: agent, model: model, effort: effort, prompt: message, trust: .trusted)
        for _ in 0..<(seconds * 10) {
            switch starter.starts[requestID]?.outcome {
            case .started?: return
            case .failed(_, let detail)?: throw SandboxMove.Failure.refused(detail)
            case .needsTrust?: throw SandboxMove.Failure.refused("The sandbox did not take the folder.")
            case nil: try await Task.sleep(for: .milliseconds(100))
            }
        }
        starter.stopRetrying(requestID)
        throw SandboxError.timeout
    }
}
