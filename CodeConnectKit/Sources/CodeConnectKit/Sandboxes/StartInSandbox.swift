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

extension Machines {
    /// The sign-in a session starting in a sandbox waits on, as a device that does not start it shows it (C5): from this
    /// device's link to the sandbox, while another device starts the session (`startsElsewhere`) and its sign-in is under
    /// way. Nil otherwise: the device starting it shows the step on its start page.
    @MainActor
    public func startSignIn(
        session key: String, record: @escaping (String) -> SandboxRecord? = { (try? SandboxRecords.load($0)) ?? nil }
    ) -> SandboxStartSignIn? {
        #if DEBUG
            if let fixture = fixtureStartSignIn(session: key) { return fixture }
        #endif
        guard startsElsewhere(key), let held = sandboxes.first(where: { $0.sandboxSession == key }),
            let state = held.connection.sandboxSignIn, ![.signedIn, .cancelled].contains(state.step),
            let home = models.first(where: { $0.writes(key) }), let summary = home.summary(for: key),
            let moveID = summary.place?.moveID, let agent = StartAgent(rawValue: summary.agent.rawValue)
        else { return nil }
        return SandboxStartSignIn(agent: agent, link: held.connection) {
            guard let record = record(key), let client = try? await Machines.providerClient(record.provider) else { return }
            let move = SandboxMove(provider: record.provider, client: client) { try await home.connection.move($0) }
            try? await move.cancel(moveID: moveID, direction: .out, record: record)
        }
    }
}

/// A session another device is starting in a sandbox, at its agent's sign-in, as this device shows it (C5): read from
/// this device's link to the sandbox, which only attaches to it. A code goes to the sandbox's prompt and is not kept.
/// Cancel ends the sign-in, which the device starting the session hears and gives the start up by, and gives the start
/// up at its home: the device home tells it is cancelled deletes the sandbox, and after the session has moved nothing
/// is given up.
@MainActor
public struct SandboxStartSignIn: SandboxSignInApproval {
    public let agent: StartAgent
    let link: DaemonConnection
    /// Gives the start up at its home, and deletes the sandbox when home says this Cancel is the one that did.
    let giveUp: @MainActor () async -> Void

    public var signIn: SandboxSignInState? { link.sandboxSignIn }
    public func submit(code: String) { Task { try? await link.submitSandboxSignInCode(code) } }
    public func tryAgain() { Task { try? await link.startSandboxSignIn(agent: agent.rawValue) } }
    public func cancel() {
        Task {
            try? await link.cancelSandboxSignIn()
            await giveUp()
        }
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
