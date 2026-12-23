import Foundation

/// Where the agent of a session started in a sandbox runs, for every agent: asked at each start, in the sandbox itself, or
/// on one of the person's computers, from which only its commands and file edits go to the sandbox.
public enum AgentPlace: Hashable, Codable, Sendable, Identifiable {
    case ask, sandbox
    case computer(String, String)

    func start(for agent: StartAgent, computers: [Self]) -> Self {
        guard agent == .claude || agent == .codex else { return .sandbox }
        guard case .computer = self else { return self }
        return computers.first { $0.id == id } ?? .ask
    }

    public func current(in computers: [Self]) -> Self {
        computers.first { $0.id == id } ?? self
    }

    public var id: String {
        switch self {
        case .ask: "ask"
        case .sandbox: "sandbox"
        case .computer(let id, _): "computer." + id
        }
    }
}

/// The words both apps ask and set it with.
public enum AgentPlaceWords {
    public static let group = "Where agents run"
    public static let groupLine =
        "Commands and file changes always happen in the sandbox."
    public static let row = "Default"

    public static func title(_ place: AgentPlace) -> String {
        switch place {
        case .ask: "Ask me"
        case .sandbox: "In the sandbox"
        case .computer(_, let name): name
        }
    }

    /// The row's line, the same whatever is chosen: each choice says what it means in the menu.
    public static let line = "Where an agent runs when you start it in a sandbox."

    /// Under each choice in the setting's menu.
    public static func detail(_ place: AgentPlace) -> String {
        switch place {
        case .ask: "You choose at each start"
        case .sandbox: "Sign in once per sandbox. Works while your computers sleep"
        case .computer: "Uses its sign-in, MCP servers and hooks. Keep it awake"
        }
    }

    public static func question(_ agent: String) -> String { "Where should \(agent) run?" }
    public static func body(_ provider: String) -> String {
        "Commands and file changes always happen in the \(provider) sandbox."
    }
    public static func detail(_ place: AgentPlace, agent: String) -> String {
        if case .computer = place { return "Uses its sign-in, MCP servers and hooks. Keep it awake" }
        return "Sign in to \(agent) there. Works while your computers sleep"
    }
    public static let footnote = "Set a default in Settings › Integrations."
}

extension StartContext {
    var daemonID: String? { model.connection.helloAck?.machineID ?? model.machine?.daemonID }

    func computerProblem(_ agent: StartAgent, folder: StartContext) -> String? {
        if !model.connection.phase.isConnected { return SandboxSessionWords.offline(machineName) }
        if !folder.model.connection.phase.isConnected { return SandboxSessionWords.offline(folder.machineName) }
        if folder.model.connection.profile.protocolMinor < Wire.workspaceMinor { return StartSandboxWords.olderHome(folder.machineName) }
        if model.connection.profile.protocolMinor < Wire.workspaceMinor { return StartSandboxWords.olderHome(machineName) }
        switch models(agent) {
        case .checking: return checkingModels
        case .missing(let why), .signedOut(let why): return why
        case .choices: return nil
        }
    }
}

extension Machines {
    public var agentComputers: [AgentPlace] {
        startContexts.compactMap { context in
            guard context.model.connection.phase.isConnected, let id = context.daemonID else { return nil }
            return .computer(id, context.machineName)
        }
    }

    public func computer(_ place: AgentPlace) -> StartContext? {
        guard case .computer(let id, _) = place else { return nil }
        return startContexts.first { $0.daemonID == id && $0.model.connection.phase.isConnected }
    }

    public func answers(_ saved: AgentPlace, on folder: StartContext, for agent: StartAgent) -> [(place: AgentPlace, problem: String?)] {
        var choices = agentComputers
        if case .computer = saved, computer(saved) == nil { choices.append(saved) }
        return choices.map { place in
            guard let host = computer(place) else { return (place, SandboxSessionWords.offline(AgentPlaceWords.title(place))) }
            return (place, host.computerProblem(agent, folder: folder))
        }
    }
}
