import Foundation

public struct SandboxSize: Codable, Equatable, Sendable {
    public let cpus: Int
    public let memoryMB: Int
    public let diskGB: Int

    public init(cpus: Int = 2, memoryMB: Int = 4096, diskGB: Int = 10) {
        self.cpus = cpus
        self.memoryMB = memoryMB
        self.diskGB = diskGB
    }
}

public struct SandboxProject: Codable, Equatable, Sendable {
    public let team: String
    public let project: String
}

public struct SandboxRecord: Codable, Equatable, Sendable {
    public let provider: SandboxProvider
    public let id: String
    public let project: SandboxProject?
    public let size: SandboxSize
    public let sessionID: String
    public let home: String?
    /// Daemon identities for a computer-hosted session. Its folder and its agent may be on different computers.
    public var folderComputerID: String?
    public var agentComputerID: String?
    public var workspaceCWD: String?
    /// The folder its code came from, on that folder's computer.
    public var folderCWD: String?
    public let secret: String
    /// The state root of the session's home, which its sandbox's daemon keeps (minor 94); none for a record made
    /// before moves.
    public let root: String?
    /// When a device last paused the sandbox for being quiet (C10's "Paused after 5 quiet minutes · time"), for any
    /// device and the next launch to say; nil once it is woken or paused at the cap, and on a record made before.
    public var quietAt: Date?

    public var name: String { Self.name(sessionID, agentOnComputer: workspaceCWD != nil) }

    /// What this app names a session's sandbox. One whose agent runs on a computer is named apart: an app before 0.19.81
    /// reads such a session as at home, and deletes a sandbox named `cc-<session>` with the work in it.
    static func name(_ sessionID: String, agentOnComputer: Bool = false) -> String {
        (agentOnComputer ? "ccw-" : "cc-") + sessionID
    }

    public init(provider: SandboxProvider, id: String, project: SandboxProject? = nil,
                size: SandboxSize, sessionID: String, home: String?, secret: String, root: String? = nil) {
        self.provider = provider
        self.id = id
        self.project = project
        self.size = size
        self.sessionID = sessionID
        self.home = home
        self.secret = secret
        self.root = root
    }
}

public enum SandboxRecords {
    public static func save(_ record: SandboxRecord) throws {
        try SyncedKeychain.set(JSONEncoder().encode(record), for: "sandbox." + record.sessionID)
    }

    public static func load(_ sessionID: String) throws -> SandboxRecord? {
        guard case .value(let bytes) = SyncedKeychain.entry("sandbox." + sessionID) else { return nil }
        return try JSONDecoder().decode(SandboxRecord.self, from: bytes)
    }

    /// Keeps `quietAt` on the session's record while the record still names the sandbox `record` names.
    static func keep(quietAt: Date?, of record: SandboxRecord) throws {
        guard var current = try load(record.sessionID), current.id == record.id, current.quietAt != quietAt else { return }
        current.quietAt = quietAt
        try save(current)
    }

    public static func remove(_ sessionID: String) throws {
        try SyncedKeychain.remove("sandbox." + sessionID)
    }

    public static func key(for provider: SandboxProvider) -> String? {
        guard case .value(let data) = SyncedKeychain.entry("provider." + provider.rawValue) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public static func setKey(_ key: String?, for provider: SandboxProvider) throws {
        let account = "provider." + provider.rawValue
        if let key {
            try SyncedKeychain.set(Data(key.utf8), for: account)
        } else {
            try SyncedKeychain.remove(account)
        }
    }

    /// The provider moves use, once the person has chosen one; nil for none.
    public static func chosenProvider() -> SandboxProvider? {
        guard case .value(let data) = SyncedKeychain.entry("provider.default") else { return nil }
        return SandboxProvider(rawValue: String(decoding: data, as: UTF8.self))
    }

    public static func choose(_ provider: SandboxProvider?) throws {
        if let provider {
            try SyncedKeychain.set(Data(provider.rawValue.utf8), for: "provider.default")
        } else {
            try SyncedKeychain.remove("provider.default")
        }
    }

    /// Where the agents of sessions started in a sandbox run, once the person has chosen; nil until then.
    static func agentPlace() -> AgentPlace? {
        guard case .value(let data) = SyncedKeychain.entry("provider.agentPlace") else { return nil }
        return try? JSONDecoder().decode(AgentPlace.self, from: data)
    }

    static func setAgentPlace(_ place: AgentPlace) throws {
        try SyncedKeychain.set(JSONEncoder().encode(place), for: "provider.agentPlace")
    }

    /// The project CodeConnect made in the team a Vercel token reaches, made once when the key is added.
    public static func project(for provider: SandboxProvider) -> SandboxProject? {
        guard case .value(let data) = SyncedKeychain.entry("project." + provider.rawValue) else { return nil }
        return try? JSONDecoder().decode(SandboxProject.self, from: data)
    }

    static func setProject(_ project: SandboxProject, for provider: SandboxProvider) throws {
        try SyncedKeychain.set(JSONEncoder().encode(project), for: "project." + provider.rawValue)
    }
}
