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
    public let secret: String
    /// The state root of the session's home, which its sandbox's daemon keeps (minor 94); none for a record made
    /// before moves.
    public let root: String?

    public var name: String { "cc-" + sessionID }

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

    /// The project CodeConnect made in the team a Vercel token reaches, made once when the key is added.
    public static func project(for provider: SandboxProvider) -> SandboxProject? {
        guard case .value(let data) = SyncedKeychain.entry("project." + provider.rawValue) else { return nil }
        return try? JSONDecoder().decode(SandboxProject.self, from: data)
    }

    static func setProject(_ project: SandboxProject, for provider: SandboxProvider) throws {
        try SyncedKeychain.set(JSONEncoder().encode(project), for: "project." + provider.rawValue)
    }
}
