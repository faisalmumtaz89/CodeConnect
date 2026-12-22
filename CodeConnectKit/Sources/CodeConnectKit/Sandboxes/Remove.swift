import Foundation

/// Removing a session that is in a sandbox: the sandbox goes with what only it holds, and its home keeps no session.
extension SandboxMove {
    /// Delete the sandbox `record` names, have its session's home take the session back as it left, and forget the record,
    /// in that order, so a removal that stops part way is asked again. A sandbox that is awake is signed out first; a
    /// paused one is never woken for it. One the provider no longer has is deleted already; any other failure throws in its
    /// cause's words and keeps the session, its sandbox and the record.
    public func remove(_ record: SandboxRecord, moveID: String = SandboxMove.newID()) async throws {
        do {
            let listed = try await existing(record)
            if !provider.paused(listed.state) {
                signedOut(await SandboxSignOut.run(client: client, id: record.id, box: nil))
            }
            try await client.delete(record.id)
        } catch {
            if case SandboxError.gone = gone(error) {} else { throw error }
        }
        let said = try await home(.loseMove(moveID: moveID, session: record.sessionID))
        guard said.stage == .home else {
            throw Failure.refused(said.reason ?? "The session's home did not take it back.")
        }
        try records.remove(record.sessionID)
    }
}

extension Machines {
    /// Whether Remove is offered on `row`: on any session whose computer removes sessions, and on one in a sandbox while
    /// that computer is away too, with why it waits (`removeBlocked`).
    public func canRemove(_ row: FleetRow) -> Bool {
        row.summary.sandboxProvider != nil || model(for: row.machineID)?.daemonProfile.removesSessions == true
    }

    /// Why `row` cannot be removed now, or nil: this device is moving or starting it, or, in a sandbox, its home is
    /// offline, which keeps the session. A move another device began is given up first (`remove`).
    public func removeBlocked(_ row: FleetRow) -> String? {
        if canRemoveStart(row) { return nil }
        if flows[row.id]?.outcome == .running || startUnderWay(row.id) { return SandboxMoveWords.isMoving }
        guard row.summary.sandboxProvider != nil, let home = model(for: row.machineID), home.linkOffline else { return nil }
        return SandboxSessionWords.offline(home.machineName ?? "your computer")
    }

    /// Whether removing `row` gives up a start another device began, whose claim home still holds: no sign-in of it is
    /// under way on this device, whose Cancel stands beside it, no flow of this device's makes it (a child an agent
    /// started), and no start of this device's that may be it yet.
    func canRemoveStart(_ row: FleetRow) -> Bool {
        startsElsewhere(row.id) && startSignIn(session: row.id) == nil && flows[row.id]?.outcome != .running
            && !starts.contains { $0.outcome == .running && $0.session == nil }
    }

    /// What Remove asks of `row`, once.
    public func removeAsk(for row: FleetRow) -> RemoveAsk {
        removeAsk(for: row, record: { (try? SandboxRecords.load($0)) ?? nil })
    }

    func removeAsk(for row: FleetRow, record: (String) -> SandboxRecord?) -> RemoveAsk {
        let agent = row.summary.agent.displayName
        // A turn held on a card stops with it too.
        let working = [.running, .blocked].contains(row.status)
        guard let place = row.summary.sandboxProvider else {
            return RemoveAsk(
                row: row, words: FleetWords.removeAsk(row.label.project, agent: agent, working: working),
                sandbox: nil, start: false)
        }
        if canRemoveStart(row) {
            return RemoveAsk(
                row: row, words: SandboxMoveWords.removeStartAsk(title: row.title, agent: agent, place: place),
                sandbox: nil, start: true)
        }
        return RemoveAsk(
            row: row,
            words: SandboxMoveWords.removeAsk(
                title: row.title, agent: agent, home: model(for: row.machineID)?.machineName ?? "your computer",
                working: working),
            sandbox: record(row.id)?.id, start: false)
    }

    /// Remove the session as its card asked: why it was not removed, or nil. A start's card only ever gives the start up; a
    /// session in a sandbox goes with its sandbox (`SandboxMove.remove`), then from its home; any other goes from its
    /// computer. A move another device began is given up first, or its computer says the session is moving.
    public func remove(_ ask: RemoveAsk) async -> String? {
        await remove(
            ask, record: { (try? SandboxRecords.load($0)) ?? nil },
            move: { SandboxMove(provider: $0.provider, client: try await Self.providerClient($0.provider), home: $1) })
    }

    func remove(
        _ ask: RemoveAsk, record: (String) -> SandboxRecord?,
        move: (SandboxRecord, @escaping SandboxMove.Home) async throws -> SandboxMove
    ) async -> String? {
        guard let home = model(for: ask.row.machineID) else { return FleetWords.removalRefused(nil) }
        // The card may have stood open while the session moved on.
        let row = fleet.first { $0.id == ask.row.id } ?? ask.row
        do {
            if ask.start {
                try await giveUpMove(of: ask.row, from: home, record: record, move: move)
                return nil
            }
            if let blocked = removeBlocked(row) { return "\(blocked)." }
            // The card named what goes from where the session was.
            guard row.summary.sandboxProvider == ask.row.summary.sandboxProvider else { return SandboxMoveWords.movedSince }
            // Nor does it reach a sandbox made since, or one this device had no record of as it opened.
            let held = row.summary.sandboxProvider == nil ? nil : record(row.id)
            if let held, held.id != ask.sandbox { return SandboxMoveWords.movedSince }
            // Home gives a move up until the session changes place.
            if let place = row.summary.place, place.here ? place.moving == .out : place.moving == .home {
                try await giveUpMove(of: row, from: home, record: record, move: move)
            }
            if row.summary.sandboxProvider != nil {
                guard let held else { return SandboxMoveWords.noKeyToSandbox }
                try await move(held) { try await home.connection.move($0) }.remove(held)
                await handedHome(row.id, to: home)
            }
        } catch {
            return error.localizedDescription
        }
        return FleetWords.removalRefused(await home.removeSession(row.summary))
    }

    /// Its home gives `row`'s move up, which removes a session that was starting, and the sandbox made for a move out is
    /// signed out and deleted when this device holds its record and the provider answers, as a Cancel on its sign-in does.
    /// Throws, in home's words, when home did not give it up.
    private func giveUpMove(
        of row: FleetRow, from home: AppModel, record: (String) -> SandboxRecord?,
        move: (SandboxRecord, @escaping SandboxMove.Home) async throws -> SandboxMove
    ) async throws {
        guard let place = row.summary.place, let moveID = place.moveID else { return }
        let ask: SandboxMove.Home = { try await home.connection.move($0) }
        if place.moving == .out, let record = record(row.id), let move = try? await move(record, ask) {
            try await move.cancel(moveID: moveID, direction: .out, record: record)
        } else {
            let said = try await ask(.cancelMove(moveID: moveID))
            guard said.stage == .cancelled else { throw SandboxMove.Failure.refused(said.reason ?? FleetWords.refusedPlainly) }
        }
        home.refreshFleet()
    }
}

/// Remove's question about `row`, as it was opened: `sandbox`, the sandbox it deletes, as this device's record named it;
/// `start`, that it only gives up a start another device began.
public struct RemoveAsk: Sendable {
    public let row: FleetRow
    public let words: AskWords
    let sandbox: String?
    let start: Bool
}

extension SandboxMoveWords {
    /// The Remove card of a session in a sandbox: the sandbox goes with it, and with it the work that has not come home,
    /// which Move keeps.
    public static func removeAsk(title: String, agent: String, home: String, working: Bool) -> AskWords {
        AskWords(
            title: "Remove “\(title)”?",
            items: (working ? [.init(mark: "stop", words: "\(agent) stops")] : []) + [
                .init(mark: "trash", words: "Deletes the sandbox"),
                .init(mark: "exclamationmark.triangle", words: "Work that hasn’t come home is lost"),
            ],
            note: "Move to \(home) keeps it.", cancel: "Cancel", confirm: "Remove")
    }

    /// The Remove card of a start another device began that has not reached its sandbox: the start is given up, and nothing
    /// ran there.
    public static func removeStartAsk(title: String, agent: String, place: String) -> AskWords {
        AskWords(
            title: "Remove “\(title)”?",
            items: [.init(mark: "stop", words: "\(agent) won’t start in \(place)")],
            note: "Nothing ran there, so nothing is lost.", cancel: "Cancel", confirm: "Remove")
    }

    static let isMoving = "This session is moving"
    static let movedSince = "This session has moved since you asked, so it stays."
    static var noKeyToSandbox: String { "This \(HostDevice.current.name) holds no key to the sandbox the session is in." }
}
