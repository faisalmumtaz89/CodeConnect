import Foundation

/// Ending a session that is in a sandbox (minor 97).
///
/// End is a return and then an end, in that order, never a bare stop on the sandbox: home stops the sandbox's working
/// turn at once, takes the work home, and only then are the agents signed out and the sandbox deleted. Work that can
/// never come home does not hold the end: when the provider no longer has the sandbox, or the person has been told
/// "Work only in the sandbox is lost" (home's folder or repository is gone), home takes the session back as it froze at
/// move-out and the sandbox is deleted. A provider that is down, or a failure that is not one of those, ends nothing:
/// it throws, the record stays, and nothing is deleted.
extension SandboxMove {
    public enum Ended: Equatable, Sendable {
        /// The work came home, the agents were signed out and the sandbox is deleted.
        case home
        /// What only the sandbox held is lost, in these words; the sandbox is deleted.
        case lostWork(String)
    }

    /// End the session `record` names. `withoutHome` is the person's answer to a move that failed in words that say
    /// the work cannot come home, after the card with the row "Work only in the sandbox is lost".
    public func end(_ record: SandboxRecord, withoutHome: Bool = false,
                    moveID: String = SandboxMove.newID()) async throws -> Ended {
        guard record.project == client.project else { throw SandboxError.invalidResponse }
        var why: String?
        if withoutHome {
            why = "Work only in the sandbox is lost."
        } else {
            do {
                try await home(record, moveID: moveID, interrupt: true)
                return .home
            } catch SandboxError.gone(let provider) {
                why = SandboxError.gone(provider).localizedDescription
            }
        }
        let said = try await self.home(.loseMove(moveID: moveID, session: record.sessionID))
        guard said.stage == .home else {
            throw Failure.refused(said.reason ?? "The session's home did not take it back.")
        }
        // A sandbox the provider no longer has has nobody to sign out; any other is signed out before it is deleted.
        if (try? await existing(record)) != nil {
            signedOut(await SandboxSignOut.run(client: client, id: record.id, box: nil))
        }
        await delete(record)
        return .lostWork(why ?? "Work only in the sandbox is lost.")
    }
}
