import Foundation

/// The sandboxes a provider holds that no session needs (minor 97), and the count Remove <provider> waits on.
///
/// Sandboxes are made and deleted by devices, and the provider's own listing is the one inventory every device shares.
/// A device that connects reads it and asks each session's home what became of it. A sandbox is deleted only once
/// home says the session is at home with no move under way, or that a move out is claimed that no device is making;
/// one whose session a sandbox still writes, or home does not name, is left alone. A device that cannot read the
/// listing, or a provider that errors, deletes nothing: the next device to connect tries again.
public struct SandboxCleanup: Sendable {
    /// What a session's home says of it.
    public enum Standing: Equatable, Sendable {
        /// Home writes it, no move is under way.
        case atHome
        /// A move out is claimed and not over, under this id.
        case claimed(moveID: String)
        /// A sandbox writes it, or its move home is under way.
        case away
        /// No computer that is connected lists it.
        case unknown

        /// A session a computer lists, by the place it reports.
        public init(_ place: SessionPlace?) {
            guard let place else { self = .atHome; return }
            switch (place.here, place.moving, place.moveID) {
            case (true, nil, _): self = .atHome
            case (true, .out, let id?): self = .claimed(moveID: id)
            default: self = .away
            }
        }
    }

    let client: any SandboxClient
    let move: SandboxMove
    let standing: @Sendable (String) async -> Standing
    let hasRecord: @Sendable (String) -> Bool

    public init(move: SandboxMove, hasRecord: @escaping @Sendable (String) -> Bool = { (try? SandboxRecords.load($0)) != nil },
                standing: @escaping @Sendable (String) async -> Standing) {
        self.client = move.client
        self.move = move
        self.hasRecord = hasRecord
        self.standing = standing
    }

    /// Every sandbox this provider holds that CodeConnect made, whatever state it is in: paused, failed, waiting to be
    /// deleted or never recorded. Remove <provider> is offered when this is empty.
    public func inventory() async throws -> [SandboxListing] {
        try await Self.inventory(of: client)
    }

    static func inventory(of client: any SandboxClient) async throws -> [SandboxListing] {
        try await client.list().filter { $0.name.hasPrefix("cc-") }
    }

    /// Delete what no session needs, and say what was. `making` holds the sessions this device is making a sandbox for.
    @discardableResult
    public func sweep(making: Set<String> = []) async throws -> [SandboxListing] {
        var deleted: [SandboxListing] = []
        for row in try await inventory() {
            let uid = String(row.name.dropFirst(3))
            switch await standing(uid) {
            case .atHome:
                break
            case .claimed(let moveID):
                // A claim whose sandbox no device is making: one this device is not making, and no record names. It is
                // given up before anything is deleted; one home says it could not give up (the move went on) is left.
                guard !making.contains(uid), !hasRecord(uid) else { continue }
                guard let said = try? await move.home(.cancelMove(moveID: moveID)), said.stage == .cancelled else { continue }
            case .away, .unknown:
                continue
            }
            move.signedOut(await SandboxSignOut.run(client: client, id: row.id, box: nil))
            do {
                try await client.delete(row.id)
            } catch let error as SandboxError where error.isNotFound {
            } catch {
                continue
            }
            try? move.records.remove(uid)
            deleted.append(row)
        }
        return deleted
    }
}
