import Foundation

/// The sandboxes a provider holds that no session needs (minor 97), and the count Remove <provider> waits on.
///
/// Sandboxes are made and deleted by devices, and the provider's own listing is the one inventory every device shares.
/// A device that connects reads it and asks each session's home what became of it, in a list home writes after the
/// listing came. A sandbox is deleted only once home says the session is at home with no claim of any kind; a claim,
/// whoever made it, leaves the sandbox, because a sandbox being made for a start or a move out exists before the
/// device making it has recorded it. One whose session a sandbox still writes, or home does not name, is left alone
/// too. A device that cannot read the listing, or a provider that errors, deletes nothing: the next device to connect
/// tries again. A claim left by a device that stopped for good before it finished stays, and so does its sandbox,
/// until the person removes the session.
public struct SandboxCleanup: Sendable {
    /// What a session's home says of it.
    public enum Standing: Equatable, Sendable {
        /// Home writes it, and no move is claimed or under way.
        case atHome
        /// Home has the workspace. The agent ran on a computer, so the sandbox has no sign-in to clear.
        case workspaceHome
        /// A sandbox writes it, or a move is claimed or under way.
        case away
        /// No computer that is connected lists it.
        case unknown

        /// A session a computer lists, by the place it reports.
        public init(_ place: SessionPlace?) {
            guard let place else { self = .atHome; return }
            self = place.at == "home" && place.here && place.moving == nil ? .atHome : .away
        }
    }

    let client: any SandboxClient
    let move: SandboxMove
    let standing: @Sendable (String) async -> Standing
    /// The sandbox the synced record of a session names.
    let recordedSandbox: @Sendable (String) -> String?

    public init(move: SandboxMove,
                recordedSandbox: @escaping @Sendable (String) -> String? = { (try? SandboxRecords.load($0))?.id },
                standing: @escaping @Sendable (String) async -> Standing) {
        self.client = move.client
        self.move = move
        self.recordedSandbox = recordedSandbox
        self.standing = standing
    }

    /// Every sandbox this provider holds that CodeConnect made, whatever state it is in: paused, failed, waiting to be
    /// deleted or never recorded. Remove <provider> is offered when this is empty.
    public func inventory() async throws -> [SandboxListing] {
        try await Self.inventory(of: client)
    }

    static func inventory(of client: any SandboxClient) async throws -> [SandboxListing] {
        try await client.list().filter { $0.sessionID != nil }
    }

    /// Delete what no session needs, and say what was.
    @discardableResult
    public func sweep() async throws -> [SandboxListing] {
        var deleted: [SandboxListing] = []
        for row in try await inventory() {
            guard let uid = row.sessionID else { continue }
            switch await standing(uid) {
            case .atHome: move.signedOut(await SandboxSignOut.run(client: client, id: row.id, box: nil))
            case .workspaceHome: break
            case .away, .unknown: continue
            }
            do {
                try await client.delete(row.id)
            } catch let error as SandboxError where error.isNotFound {
            } catch {
                continue
            }
            if recordedSandbox(uid) == row.id { try? move.records.remove(uid) }
            deleted.append(row)
        }
        return deleted
    }
}
