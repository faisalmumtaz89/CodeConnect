import Foundation

/// Where home reaches a sandbox (minor 99): its address, the provider's headers that reach it and its secret. Made for
/// one request and handed to home with it; never logged and never kept.
public struct SandboxReach: Sendable {
    public let address: URL
    public let headers: [String: String]
    public let secret: String

    public init(address: URL, headers: [String: String], secret: String) {
        self.address = address
        self.headers = headers
        self.secret = secret
    }
}

/// The GitHub side of a session in a sandbox, which the sandbox has no account for: its home reads the pull request,
/// its checks and `gh`'s state, and does Create PR, Push and Merge, from the code it fetches from the sandbox (minor
/// 99). Home needs the sandbox's address and secret for each request, which this device makes from the provider and
/// the record of the sandbox it keeps, and the session's epoch, which home's own listing names.
@MainActor
public struct SandboxGithub {
    /// The sandbox's address, headers and secret, or nil when it is paused and `wake` is false: a read never wakes it,
    /// an action does.
    let reach: (_ wake: Bool) async throws -> SandboxReach?
    /// The epoch home's listing names for the session; nil when home is older than minor 100, which cannot be asked.
    let epoch: () -> UInt64?
    let read: (_ epoch: UInt64, _ reach: SandboxReach) async throws -> RunGitReply
    let act: (_ epoch: UInt64, _ reach: SandboxReach, _ action: SandboxGithubAction, _ requestID: String) async throws
        -> GitActionResult
    /// The session's home computer, by name, and whether this device's link to it is down.
    let home: () -> (name: String, offline: Bool)

    /// Home can be asked.
    var available: Bool { epoch() != nil }

    /// Home's read of the session's GitHub; nil when it cannot be asked now (home too old, the sandbox paused).
    func repository() async throws -> RunGit? {
        guard let epoch = epoch(), let reach = try await reach(false) else { return nil }
        return try await read(epoch, reach).git
    }

    func perform(_ action: SandboxGithubAction, requestID: String) async throws -> GitActionResult {
        guard let epoch = epoch() else {
            throw SandboxMove.Failure.refused(ChangesWords.actionRefused(code: "bad_request", detail: nil))
        }
        guard let reach = try await reach(true) else { throw SandboxError.invalidResponse }
        return try await act(epoch, reach, action, requestID)
    }

    /// The sandbox of the session `session`, reached with the key and record this device keeps for it.
    static func reach(session: String, wake: Bool, release: SandboxRelease = .app()) async throws -> SandboxReach? {
        guard let record = try SandboxRecords.load(session) else {
            throw SandboxMove.Failure.refused(SandboxGithubWords.noRecord)
        }
        guard let key = SandboxRecords.key(for: record.provider) else {
            throw SandboxMove.Failure.refused(StartAskWords.keyMissing(record.provider))
        }
        let client = try await record.provider.client(key: key, release: release, project: record.project)
        return try await reach(record, through: client, wake: wake)
    }

    static func reach(_ record: SandboxRecord, through client: any SandboxClient, wake: Bool) async throws -> SandboxReach? {
        guard record.project == client.project else { throw SandboxError.invalidResponse }
        guard let listed = try await client.list().first(where: { $0.id == record.id }) else {
            throw SandboxError.gone(record.provider)
        }
        if !wake, record.provider.paused(listed.state) { return nil }
        let box = try await client.wake(record.id)
        // Woken: the time it was last paused for being quiet is over.
        try? SandboxRecords.keep(quietAt: nil, of: record)
        return SandboxReach(address: box.address, headers: box.headers, secret: record.secret)
    }
}

public enum SandboxGithubWords {
    public static let noRecord = "This device has no record of the session’s sandbox."
}
