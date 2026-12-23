import Foundation

/// The device's side of moving a session between its home and a sandbox (minor 94).
///
/// Home's daemon runs every move; the device makes or wakes the sandbox, which only it can, and hands home the
/// sandbox's address, the provider's headers and the secret, which home keeps in memory for the move. A move is
/// claimed at home before any sandbox is made, so a second device hears "already moving". The sandbox's daemon keeps
/// home's state root and the session's folder at home's paths, which the device makes for it first. Nothing is
/// deleted before home's record names the other place: a sandbox a session left is deleted only once home has taken
/// it back, and one a move out made is deleted when home says the session stayed. An answer lost on the way is
/// settled by asking home where the move stands, never by assuming.
public struct SandboxMove: Sendable {
    /// Says a message to the session's home and returns the move's state that answers it: for `runMove`, the stage
    /// the move ends at (`moved`, `home`, `failed`), or `claimed` with the words of a move stopped short.
    public typealias Home = @Sendable (ClientMessage) async throws -> MoveState

    public enum Failure: LocalizedError, Equatable {
        /// Home refused, or the move failed, in its words; the session is where it was and nothing is left behind.
        case refused(String)
        /// The move holds at home and the sandbox is kept: `run` it again, or `cancel` it. A move out is cancelled by `out`.
        case stoppedShort(moveID: String, reason: String)

        public var errorDescription: String? {
            switch self {
            case .refused(let reason), .stoppedShort(_, let reason): return reason
            }
        }
    }

    /// Where the device keeps a sandbox's record: the synced store, which every device of the person reads.
    public struct Records: Sendable {
        let save: @Sendable (SandboxRecord) throws -> Void
        let remove: @Sendable (String) throws -> Void

        public init(save: @escaping @Sendable (SandboxRecord) throws -> Void,
                    remove: @escaping @Sendable (String) throws -> Void) {
            self.save = save
            self.remove = remove
        }

        public static let synced = Records(save: { try SandboxRecords.save($0) },
                                           remove: { try SandboxRecords.remove($0) })
    }

    let provider: SandboxProvider
    let client: any SandboxClient
    let budget: SandboxBudget
    let home: Home
    let records: Records
    /// Told what each sign-out before a delete came to (minor 96): one line when it was not confirmed.
    let signedOut: @Sendable (SandboxSignOut.Result) -> Void

    public init(provider: SandboxProvider, client: any SandboxClient, records: Records = .synced,
                budget: SandboxBudget? = nil, signedOut: @escaping @Sendable (SandboxSignOut.Result) -> Void = { _ in },
                home: @escaping Home) {
        self.signedOut = signedOut
        self.budget = budget ?? .current(for: provider)
        self.provider = provider
        self.client = client
        self.records = records
        self.home = home
    }

    /// A new move id: letters, digits and dashes, as home takes one.
    public static func newID() -> String { UUID().uuidString.lowercased() }
    static func homeID(_ uid: String) -> String { "home-" + uid }

    /// Move `session` out to a new sandbox of `size`, or begin `start` in one, named `place` at home. The record of
    /// the sandbox, kept in the synced store before anything is sent; its secret never leaves the device but to home
    /// and the sandbox.
    /// `made` runs once the sandbox exists and its record is kept, before anything is installed in it or signed in
    /// (minor 100): a session an agent started answers its call there, never waiting for the person.
    /// `signIn` runs once the sandbox's daemon is up, before the move: it signs the agent in (minor 96) and throws
    /// when the person cancels or it fails, which gives up the move and deletes the sandbox, the session left at home;
    /// a Cancel on another device that home took first deleted the sandbox already.
    public func out(session: String?, start: SandboxStart? = nil, place: String, size: SandboxSize, homeName: String?,
                    moveID: String = SandboxMove.newID(),
                    made: @Sendable () async -> Void = {},
                    signIn: @Sendable (ActiveSandbox, SandboxRecord) async throws -> Void = { _, _ in }) async throws -> SandboxRecord {
        guard budget.seconds(cpus: size.cpus) > 0 else {
            throw Failure.refused("The monthly cap has been reached.")
        }
        let claimed = try await home(.claimMove(moveID: moveID, direction: .out, session: session, start: start,
                                                place: place))
        guard claimed.stage == .claimed, let uid = claimed.sessionUID, let root = claimed.root, let cwd = claimed.cwd else {
            throw Failure.refused(claimed.reason ?? "The session's home did not take the move.")
        }
        let secret = Self.secret()
        let box: ActiveSandbox
        do {
            box = try await client.make(name: SandboxRecord.name(uid), sessionID: uid, secret: secret, size: size)
        } catch {
            _ = try? await home(.cancelMove(moveID: moveID))
            throw error
        }
        let record = SandboxRecord(provider: provider, id: box.id, project: client.project, size: size, sessionID: uid,
                                   home: homeName, secret: secret, root: root)
        do {
            try records.save(record)
            await made()
            _ = try await client.command(Self.paths(root: root, folder: cwd), in: box)
            try await client.startCCD(in: box, sessionID: uid, secret: secret, root: root)
            try await signIn(box, record)
        } catch {
            // A Cancel can be the task's own cancelling, which fails every await in it: the give-up is a task of its own.
            // One home no longer knows was given up by another device's Cancel, which deletes the sandbox: only one the
            // provider still has goes here.
            await Task {
                let said = try? await home(.cancelMove(moveID: moveID))
                var gone = false
                if said?.stage == .unknown { gone = await !stillThere(record) }
                if !gone { await discard(record, box: box) }
            }.value
            throw error
        }
        do {
            try await run(moveID: moveID, direction: .out, record: record, box: box)
        } catch Failure.stoppedShort(_, let reason) {
            // No one runs a move out again: given up, so the session stays at home and the sandbox goes.
            await Task { try? await cancel(moveID: moveID, direction: .out, record: record) }.value
            throw Failure.refused(reason)
        }
        return record
    }

    /// Bring the session `record` names home from its sandbox; the sandbox is deleted once home has taken it.
    ///
    /// The turn the sandbox is in is stopped at once, not waited for, when the sandbox was
    /// paused: a turn a pause froze cannot go on. A sandbox the provider no longer has is `gone`.
    public func home(_ record: SandboxRecord, moveID: String = SandboxMove.newID()) async throws {
        let listed = try await existing(record)
        if let workspace = record.workspaceCWD {
            let (uid, id) = (record.sessionID, Self.homeID(record.sessionID))
            let box = try await client.wake(record.id)
            let reach = SandboxReach(address: box.address, headers: box.headers, secret: record.secret)
            let transfer = record.agentComputerID != record.folderComputerID
            if transfer {
                let frozen = try await home(.workspaceControl(id, uid, "freeze"))
                if frozen.stage != .released {
                    guard frozen.stage == .frozen, let count = frozen.parts, let digest = frozen.digest else {
                        throw Failure.refused(frozen.reason ?? FleetWords.refusedPlainly)
                    }
                    for i in 0..<count {
                        guard let data = try await home(.fetchMove(id, i)).data else { throw SandboxError.invalidResponse }
                        let step = try await home(.stageMove(id, uid, i, count, digest, data))
                        guard step.stage == .staging || step.stage == .staged else { throw Failure.refused(step.reason ?? FleetWords.refusedPlainly) }
                    }
                }
            }
            let landed = try await home(.workspaceMove(moveID: id, sessionUID: uid, direction: .home, cwd: "",
                                                       workspaceCWD: workspace, reach: reach))
            guard landed.stage == .home else {
                if transfer && landed.stage == .failed { _ = try await home(.workspaceControl(id, uid, "resume")) }
                throw Failure.refused(landed.reason ?? FleetWords.refusedPlainly)
            }
            if transfer {
                let release = try await home(.workspaceControl(id, uid, "release"))
                guard release.stage == .released else { throw Failure.refused(release.reason ?? FleetWords.refusedPlainly) }
            }
            if let usage = landed.usage { try SandboxBudget.record(month: usage.month, vcpuMS: usage.vcpu_ms, for: record) }
            await delete(record)
            return
        }
        let claimed = try await home(.claimMove(moveID: moveID, direction: .home, session: record.sessionID, start: nil,
                                                place: ""))
        guard claimed.stage == .claimed else {
            throw Failure.refused(claimed.reason ?? "The session's home did not take the move.")
        }
        let box: ActiveSandbox
        do {
            box = try await client.wake(record.id)
        } catch {
            // A claim that could not be given up holds at home: the move is named so it is run again or given up.
            guard (try? await home(.cancelMove(moveID: moveID))) != nil else {
                throw Failure.stoppedShort(moveID: moveID, reason: error.localizedDescription)
            }
            throw gone(error)
        }
        try await run(moveID: moveID, direction: .home, record: record, box: box,
                      interrupt: provider.paused(listed.state))
    }

    /// The provider's listing of the sandbox `record` names; `gone` when it has none.
    func existing(_ record: SandboxRecord) async throws -> SandboxListing {
        let rows: [SandboxListing]
        do { rows = try await client.list() } catch { throw gone(error) }
        guard record.project == client.project else { throw SandboxError.invalidResponse }
        guard let row = rows.first(where: { $0.id == record.id }) else {
            // Another sandbox under the session's name is this device's record being out of date, not the sandbox gone.
            if rows.contains(where: { $0.name == record.name }) {
                throw Failure.refused("This device's record of the sandbox is out of date.")
            }
            throw SandboxError.gone(provider)
        }
        return row
    }

    /// Whether the provider still has the sandbox `record` names: false only when it says it no longer has it.
    func stillThere(_ record: SandboxRecord) async -> Bool {
        do {
            _ = try await existing(record)
            return true
        } catch {
            if case SandboxError.gone = error { return false }
            return true
        }
    }

    /// `error`, or `gone` when the provider says 404.
    func gone(_ error: Error) -> Error {
        (error as? SandboxError)?.isNotFound == true ? SandboxError.gone(provider) : error
    }

    /// Run, or carry on, the claimed move `moveID` in `direction` with the sandbox `record` names, woken as `box`. A
    /// move out that failed leaves the session home and its sandbox is deleted; a move home that failed leaves the
    /// session in its sandbox, kept.
    public func run(moveID: String, direction: MoveDirection, record: SandboxRecord, box: ActiveSandbox,
                    interrupt: Bool = false) async throws {
        // Refresh before handing home the address. The provider can clamp even a successful refresh.
        let deadline: Date
        do {
            deadline = try await client.deadline(box)
        } catch {
            throw Failure.stoppedShort(moveID: moveID, reason: error.localizedDescription)
        }
        // A transfer request has three attempts of 330 seconds each.
        guard deadline.timeIntervalSinceNow >= 3 * 330 else {
            throw Failure.stoppedShort(moveID: moveID, reason: "Too little time to transfer the session. Pause and wake the sandbox first.")
        }
        let timer = SandboxTimer(record: record, box: box, deadline: deadline,
                                 budget: direction == .out ? budget : nil)
        let refresh = Task {
            while !Task.isCancelled {
                try await Task.sleep(for: .seconds(60))
                try await client.setTimer(box)
            }
        }
        defer { refresh.cancel() }
        let ran: MoveState
        do {
            ran = try await home(.runMove(moveID: moveID, address: box.address, headers: box.headers, secret: record.secret,
                                          timer: timer, interrupt: interrupt))
        } catch {
            ran = try await home(.getMove(moveID: moveID))
        }
        switch ran.stage {
        case .moved:
            return
        case .home:
            guard let usage = ran.usage else { throw SandboxError.invalidResponse }
            try SandboxBudget.record(month: usage.month, vcpuMS: usage.vcpu_ms, for: record)
            await discard(record, box: box)
        case .failed, .cancelled:
            if direction == .out { await discard(record, box: box) }
            throw Failure.refused(ran.reason ?? "The move failed; the session is where it was.")
        default:
            throw Failure.stoppedShort(moveID: moveID, reason: ran.reason ?? "The move stopped before it finished.")
        }
    }

    /// Give up the move `moveID` in `direction` before the session changes place: a sandbox made for a move out is
    /// deleted.
    public func cancel(moveID: String, direction: MoveDirection, record: SandboxRecord) async throws {
        let said = try await home(.cancelMove(moveID: moveID))
        guard said.stage == .cancelled else {
            throw Failure.stoppedShort(moveID: moveID, reason: said.reason ?? "The move could not be cancelled.")
        }
        if direction == .out { await discard(record, box: nil) }
    }

    /// Signs the agents out, bounded, then deletes: a sign-out that fails or is unconfirmed is said and never stops the
    /// delete.
    func discard(_ record: SandboxRecord, box: ActiveSandbox?) async {
        signedOut(await SandboxSignOut.run(client: client, id: record.id, box: box))
        await delete(record)
    }

    /// Deletes the sandbox and forgets its record. One the provider no longer has is deleted already. Any other failure
    /// leaves the record, so the sandbox is found and deleted later ([`SandboxCleanup`]).
    func delete(_ record: SandboxRecord) async {
        do {
            do { try await client.delete(record.id) } catch where (error as? SandboxError)?.isNotFound == true {}
            try records.remove(record.sessionID)
        } catch {}
    }

    /// Home's state root and the folder its session's code lands beside, made in the sandbox for its account, and any
    /// daemon the sandbox started before its session had its paths stopped.
    static func paths(root: String, folder: String) -> String {
        let parent = (folder as NSString).deletingLastPathComponent
        return """
        set -e
        for d in \(Shell.quoted(root)) \(Shell.quoted(parent)); do
          sudo mkdir -p "$d" && sudo chown "$(id -u):$(id -g)" "$d"
        done
        if pid=$(pgrep -x ccd); then kill $pid; while kill -0 $pid 2>/dev/null; do sleep 0.1; done; fi
        """
    }

    static func secret() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        for i in bytes.indices { bytes[i] = UInt8.random(in: 0...255) }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}
