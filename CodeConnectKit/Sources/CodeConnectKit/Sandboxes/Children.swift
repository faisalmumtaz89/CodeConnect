import Foundation

/// Sessions an agent starts in sandboxes (minor 100): the device's side.
///
/// The device that answers a `sessions_start` card makes each child's sandbox. Home has already made the child's
/// branch and worktree and claimed its move; the device answers each row as soon as its sandbox exists or the provider
/// refuses it, so the agent's call never waits for a person, and only then signs the agent in, sends the code and
/// starts the child there. A child comes home when its turn finished: the device says so, and the first device online
/// moves it, which files its report at home.
public struct SandboxChildren: Sendable {
    let move: SandboxMove
    /// Says a message to the computer that holds the card.
    let say: @Sendable (ClientMessage) async throws -> Void

    public init(move: SandboxMove, say: @escaping @Sendable (ClientMessage) async throws -> Void) {
        self.move = move
        self.say = say
    }

    /// Make `child`'s sandbox, answering its row of the card `requestID`, sign the agent in with `signIn`, move the
    /// child's code out, and `start` the child's agent in the sandbox. A row that cannot be made is answered in the
    /// provider's words and the error is thrown; a sign-in the person cancels gives up the move after the row was
    /// answered made, and home files nothing for it.
    public func begin(_ child: StartedChild, requestID: String, homeName: String?,
                      signIn: @Sendable (ActiveSandbox, SandboxRecord) async throws -> Void,
                      start: @Sendable (SandboxRecord) async throws -> Void) async throws -> SandboxRecord {
        let row = Answered(say: say, requestID: requestID, index: child.index)
        do {
            guard SandboxProvider(place: child.place) == move.provider else {
                throw SandboxMove.Failure.refused("\(child.place) is not the provider this device makes sandboxes on.")
            }
            let size = try SandboxSize(provider: move.provider, terms: child.size)
            let record = try await move.out(session: nil, start: SandboxStart(cwd: child.cwd, agent: child.agent),
                                            place: child.place, size: size, homeName: homeName, moveID: child.moveID,
                                            made: { await row.answer(nil) }, signIn: signIn)
            try await start(record)
            return record
        } catch {
            await row.answer(error.localizedDescription)
            throw error
        }
    }

    /// The started session `record` names finished its turn: tell home it is coming home and bring it. Whichever
    /// device is online first does this; a second finds the move claimed.
    public func comeHome(_ record: SandboxRecord) async throws {
        try await say(.childFinished(session: record.sessionID))
        try await move.home(record)
    }

    /// Whether a turn's end, as its event files it, is a child finishing its assignment, not a turn the person
    /// stopped or one that failed (a usage limit fails its turn).
    public static func finished(turnComplete payload: JSONValue) -> Bool {
        guard case .object(let fields) = payload else { return false }
        if case .string("interrupted")? = fields["status"] { return false }
        if case .string("failed")? = fields["status"] { return false }
        if case .string(let reason)? = fields["terminal_reason"], reason.hasPrefix("aborted") { return false }
        if let failed = fields["failed"], failed != .null { return false }
        if case .bool(true)? = fields["is_error"] { return false }
        return true
    }

    /// End each of the main session's `children` that is in a sandbox, in order: returned home, signed out, deleted.
    /// A child with no sandbox record is not one of these. One that cannot end throws nothing here: the outcome is
    /// said for each.
    public func end(children: [String]) async -> [String: Result<SandboxMove.Ended, Error>] {
        var ended: [String: Result<SandboxMove.Ended, Error>] = [:]
        for child in children {
            guard let record = try? SandboxRecords.load(child) else { continue }
            do { ended[child] = .success(try await move.end(record)) } catch { ended[child] = .failure(error) }
        }
        return ended
    }

    /// A row answered once.
    private final class Answered: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        let say: @Sendable (ClientMessage) async throws -> Void
        let requestID: String
        let index: Int

        init(say: @escaping @Sendable (ClientMessage) async throws -> Void, requestID: String, index: Int) {
            self.say = say
            self.requestID = requestID
            self.index = index
        }

        func answer(_ reason: String?) async {
            let first = lock.withLock { () -> Bool in
                defer { done = true }
                return !done
            }
            if first { try? await say(.childSandbox(requestID: requestID, index: index, reason: reason)) }
        }
    }
}

extension SandboxProvider {
    /// The provider a place names, as home names it in a move ("E2B").
    public init?(place: String) {
        guard let provider = Self.allCases.first(where: { $0.displayName == place }) else { return nil }
        self = provider
    }
}

extension SandboxSize {
    /// The size a `sessions_start` row names in its provider's own terms: e2b `cpuCount` and `memoryMB`; daytona
    /// `cpu`, and `memory` and `disk` in GB; vercel `vcpus`. A term left out is the default size's; one the provider
    /// has no word for, or a number that is not a whole count of at least 1, is refused in words.
    public init(provider: SandboxProvider, terms: JSONValue?) throws {
        let own: [SandboxProvider: [String]] = [.e2b: ["cpuCount", "memoryMB"], .daytona: ["cpu", "memory", "disk"],
                                                .vercel: ["vcpus"]]
        guard let terms else { self.init(); return }
        guard case .object(let fields) = terms else {
            throw SandboxMove.Failure.refused("A size is an object of \(provider.displayName)’s own terms.")
        }
        let known = own[provider] ?? []
        var counts: [String: Int] = [:]
        for (name, value) in fields {
            guard known.contains(name) else {
                throw SandboxMove.Failure.refused(
                    "\(provider.displayName) has no size term “\(name)”. Its terms are \(known.joined(separator: ", ")).")
            }
            guard case .int(let count) = value, count >= 1 else {
                throw SandboxMove.Failure.refused("\(provider.displayName)’s “\(name)” is a whole number of at least 1.")
            }
            counts[name] = Int(count)
        }
        let standard = SandboxSize()
        switch provider {
        case .e2b:
            self.init(cpus: counts["cpuCount"] ?? standard.cpus, memoryMB: counts["memoryMB"] ?? standard.memoryMB)
        case .daytona:
            self.init(cpus: counts["cpu"] ?? standard.cpus, memoryMB: (counts["memory"] ?? standard.memoryMB / 1024) * 1024,
                      diskGB: counts["disk"] ?? standard.diskGB)
        case .vercel:
            self.init(cpus: counts["vcpus"] ?? standard.cpus)
        }
    }
}
