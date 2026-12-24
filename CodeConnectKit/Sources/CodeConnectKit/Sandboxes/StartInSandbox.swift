import Foundation

/// The page the iPhone shows once its start sheet has gone: the ordinary start just sent from it, else an earlier start
/// in a sandbox that still holds its page (`SandboxFlow.holdsStartPage`).
public enum StartPage: Equatable, Sendable {
    case sent(requestID: String), sandbox, none

    @MainActor
    public init(sent: String?, sandbox: SandboxFlow?) {
        if let sent { self = .sent(requestID: sent) } else if sandbox?.holdsStartPage == true { self = .sandbox } else { self = .none }
    }
}

extension Machines {
    /// A session begun in `provider`'s sandbox on the key this device holds, its home the computer `context` stands for.
    /// Nil asks where the agent should run, before a start is kept or anything is made.
    @MainActor
    public func sandboxStart(
        _ provider: SandboxProvider, on context: StartContext, folder: StartProject, agent: StartAgent, message: String,
        model: String? = nil, effort: String? = nil, place preference: AgentPlace, release: SandboxRelease = .app()
    ) throws -> SandboxFlow? {
        let place = preference.start(for: agent, computers: agentComputers)
        guard place != .ask else { return nil }
        guard let key = SandboxRecords.key(for: provider) else {
            throw SandboxMove.Failure.refused(StartAskWords.keyMissing(provider))
        }
        let home = context.model.connection
        let start = SandboxStart(cwd: folder.path, agent: agent.rawValue, prompt: message, model: model)
        let job: SandboxFlow.Job
        let host = computer(place)
        if case .computer(let id, let name) = place {
            guard let host, let folderID = context.daemonID else { throw SandboxMove.Failure.refused(SandboxSessionWords.offline(name)) }
            job = .computer(start, folderID: folderID, agentID: id, model: model, effort: effort)
        } else { job = .start(start) }
        let flow = SandboxFlow(
            provider: provider, agent: agent, folder: folder.name, home: context.machineName, message: message,
            doing: .init(
                client: {
                    if let host, let problem = await host.computerProblem(agent, folder: context) {
                        throw SandboxMove.Failure.refused(problem)
                    }
                    return try await provider.client(key: key, release: release, project: SandboxRecords.project(for: provider))
                },
                home: { frame in
                    if case .sandboxReach = frame, let host {
                        do { return try await host.model.connection.move(frame) }
                        catch { await host.model.refreshFleet(); throw error }
                    }
                    return try await home.move(frame)
                }, job: job,
                open: { [weak self] record, client in
                    guard let self else { throw CancellationError() }
                    if let host {
                        let uid = record.sessionID
                        host.model.refreshFleet()
                        try await self.openLinked(record, client: client)
                        guard !message.isEmpty else { return }
                        switch await host.model.send(text: message, to: uid) {
                        case .sent, .alreadyApplied: return
                        case .refused(let why), .failed(let why), .indeterminate(let why): throw SandboxMove.Failure.refused(why)
                        }
                    }
                    try await self.openStarted(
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
        guard let held = holdSandbox(session: uid, sandboxID: record.id, record: record) else { throw SandboxError.timeout }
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
