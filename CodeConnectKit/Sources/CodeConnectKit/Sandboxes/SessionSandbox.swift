import Foundation

extension SessionSummary {
    var returningWorkspace: Bool {
        isCopy && place?.moving == .home && place?.moveID == SandboxMove.homeID(sessionKey)
    }

    /// The sandbox provider the session runs in, as it names itself ("E2B"); nil while it runs at home.
    public var sandboxProvider: String? {
        guard let at = place?.at, at != "home" else { return nil }
        return at
    }
}

/// What a session's sandbox block says and offers (board C7), in the words both apps say it in: in a sandbox, where it
/// runs and the way home; on a computer, the way to the Default provider. Sessions that go on only: live, or
/// relaunched by their next message.
public struct SessionSandbox: Equatable, Sendable {
    public struct Move: Equatable, Sendable {
        public let title: String
        /// Why the move cannot be made now, or nil.
        public let unavailable: String?
    }

    /// Where the session runs and its size, "E2B · 2 vCPU · 4 GB"; nil on a computer.
    public let size: String?
    /// How long the sandbox has run and its vCPU-hours so far, in the past while it is paused; nil on a computer.
    public let ran: String?
    public let move: Move

    /// The block of `row`, which `home` computer is the home of, at `homeMinor` and `homeOffline`. `record` is the
    /// sandbox the session is in, `paused` whether it is paused, and `vcpuMS` its use this month; `chosen` is the
    /// provider a move out uses. Nil for a session that cannot go on, and for one on a computer when no provider is added.
    public static func of(
        _ summary: SessionSummary, home: String, homeMinor: UInt32, homeOffline: Bool, startedOpen: Bool,
        record: SandboxRecord?, paused: Bool, vcpuMS: UInt64, chosen: SandboxProvider?
    ) -> SessionSandbox? {
        guard summary.returningWorkspace || summary.lifecycle == .live || summary.relaunchesOnMessage, !summary.archived else { return nil }
        let reason = unavailable(summary, home: home, homeMinor: homeMinor, homeOffline: homeOffline, startedOpen: startedOpen)
        if let provider = summary.sandboxProvider {
            let size = record?.size ?? SandboxSize()
            let home = record?.folderComputerID == nil ? home : record?.home ?? home
            return SessionSandbox(
                size: SandboxSessionWords.size(provider, size),
                ran: SandboxSessionWords.ran(vcpuMS: vcpuMS, cpus: size.cpus, paused: paused),
                move: Move(title: SandboxSessionWords.moveTo(home), unavailable: homeOffline ? SandboxSessionWords.offline(home) : nil))
        }
        guard let chosen else { return nil }
        return SessionSandbox(size: nil, ran: nil, move: Move(title: SandboxSessionWords.moveTo(chosen.displayName), unavailable: reason))
    }

    private static func unavailable(
        _ summary: SessionSummary, home: String, homeMinor: UInt32, homeOffline: Bool, startedOpen: Bool
    ) -> String? {
        if homeOffline { return SandboxSessionWords.offline(home) }
        if homeMinor < Wire.sandboxStartMinor { return StartSandboxWords.olderHome(home) }
        if summary.startedBy != nil || startedOpen { return SandboxSessionWords.startedSession }
        if summary.gitBranch == nil { return StartSandboxWords.needsBranch }
        if summary.agent != .claude, summary.agent != .codex { return StartSandboxWords.notWith(summary.agent.displayName) }
        return nil
    }
}

/// What a session in a sandbox says about it: its row, header, menu and terminal.
public enum SandboxSessionWords {
    public static func moveTo(_ place: String) -> String { "Move to \(place)" }
    public static func offline(_ computer: String) -> String { "\(computer) is offline" }
    public static let startedSession = "Choose a sandbox when it’s started"

    /// "E2B · 2 vCPU · 4 GB".
    public static func size(_ provider: String, _ size: SandboxSize) -> String { "\(provider) · \(figures(size))" }

    /// "2 vCPU · 4 GB".
    public static func figures(_ size: SandboxSize) -> String {
        let memory = size.memoryMB % 1024 == 0 ? "\(size.memoryMB / 1024) GB" : "\(size.memoryMB) MB"
        return "\(size.cpus) vCPU · \(memory)"
    }

    /// "38m" or "1h 5m": the time a sandbox ran, from the vCPU time a month's reading holds over the vCPUs it ran on.
    public static func ranTime(vcpuMS: UInt64, cpus: Int) -> String {
        let minutes = Int(vcpuMS / UInt64(max(cpus, 1)) / 60_000)
        return minutes < 60 ? "\(minutes)m" : minutes % 60 == 0 ? "\(minutes / 60)h" : "\(minutes / 60)h \(minutes % 60)m"
    }

    /// "1.3": vCPU-hours, "0" below a twentieth.
    public static func vcpuHours(_ vcpuMS: UInt64) -> String {
        let hours = Double(vcpuMS) / 3_600_000
        return hours < 0.05 ? "0" : String(format: "%.1f", hours)
    }

    /// "Running 38m · 1.3 vCPU-hours so far"; while the sandbox is paused, what it ran, "Ran 38m · 1.3 vCPU-hours", as the
    /// Move card's "It ran 45m".
    public static func ran(vcpuMS: UInt64, cpus: Int, paused: Bool) -> String {
        let used = "\(ranTime(vcpuMS: vcpuMS, cpus: cpus)) · \(vcpuHours(vcpuMS)) vCPU-hours"
        return paused ? "Ran \(used)" : "Running \(used) so far"
    }
}

extension SandboxBudget {
    /// The vCPU time, in milliseconds, this month's last reading holds for the sandbox `record` names.
    public func vcpuMS(of record: SandboxRecord) -> UInt64 { observed(record.id) }
}

extension Machines {
    /// The sandbox block of `row`'s menu, from what this device holds: the session's home computer, the record and use
    /// of its sandbox, the sessions it started, and the Default provider.
    @MainActor
    public func sandboxBlock(for row: FleetRow, providers: SandboxProviders) -> SessionSandbox? {
        let home = model(for: row.machineID)
        let record = row.summary.sandboxProvider == nil ? nil : (try? SandboxRecords.load(row.summary.sessionUID)) ?? nil
        let startedOpen = fleet.contains {
            $0.summary.startedBy?.sessionUID == row.summary.sessionUID && [.starting, .live].contains($0.summary.lifecycle)
        }
        #if DEBUG
            // `-CC_FIXTURE_SANDBOXES YES`: a render holds no record, the synced keychain being the person's, so a session in
            // a sandbox reads 45m on 2 vCPUs.
            let rendered: UInt64? = record == nil && UserDefaults.standard.bool(forKey: "CC_FIXTURE_SANDBOXES") ? 5_400_000 : nil
        #else
            let rendered: UInt64? = nil
        #endif
        return SessionSandbox.of(
            row.summary, home: home?.machineName ?? "your computer", homeMinor: home?.connection.profile.protocolMinor ?? 0,
            homeOffline: home?.linkOffline == true || record?.folderComputerID.map { self.model(daemonID: $0)?.linkOffline != false } == true, startedOpen: startedOpen, record: record,
            paused: standing(session: row.id)?.paused == true,
            vcpuMS: rendered ?? record.map { SandboxBudget.current(for: $0.provider).vcpuMS(of: $0) } ?? 0,
            chosen: providers.rows.first { $0.isDefault && $0.added }?.provider)
    }
}
