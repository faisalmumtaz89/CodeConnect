import Foundation

/// What Start says about sandboxes, in the words both apps say it in.
public enum StartSandboxWords {
    public static let group = SandboxWords.group
    public static let setUp = "Set Up Sandboxes"
    /// Where a session runs: its home computer or a sandbox.
    public static let place = "Place"
    public static let settings = "Sandbox Settings"
    /// The size a start and a move use; the agents size what they start themselves.
    public static let size = "2 vCPU · 4 GB"
    public static let needsBranch = "Needs a git branch with a commit"
    public static let noFiles = "A session in a sandbox can’t take files yet."

    public static func notWith(_ agent: StartAgent) -> String { notWith(agent.displayName) }
    public static func notWith(_ name: String) -> String { "Not with \(name) yet" }

    public static func olderHome(_ computer: String) -> String {
        "\(computer) has an older CodeConnect that cannot start a session in a sandbox. Update CodeConnect on it, then try again."
    }

    /// Under the rows: what will happen to the folder, and what the sandbox does once the agent is signed in.
    public static func line(folder: String?, home: String, agent: StartAgent?, device: HostDevice = .current) -> String {
        let agent = agent?.shortName ?? "the agent"
        return "Sends \(folder ?? "the folder") from \(home); once you approve \(agent)’s sign-in there, it works without "
            + "asking and keeps going with this \(device.name) closed. Files git ignores, like .env, stay on \(home)."
    }
}

/// The Sandboxes rows of Start's computer menu: each provider the person added, the Default first, with why one cannot
/// be chosen for this folder and agent. A sandbox is a destination, never a computer: the chosen computer stays the
/// session's home (SR9).
public struct StartSandboxes: Equatable, Sendable {
    public struct Row: Identifiable, Equatable, Sendable {
        public let provider: SandboxProvider
        public let isDefault: Bool
        /// Why this row cannot be chosen now, or nil.
        public let unavailable: String?
        public var id: SandboxProvider { provider }
        public var name: String { provider.listName }
        public var size: String { StartSandboxWords.size }
    }

    /// Empty when no provider is added: the menu then has one row, Set Up Sandboxes.
    public let rows: [Row]
    public let line: String

    public static let none = StartSandboxes(rows: [], line: "")

    public func row(_ provider: SandboxProvider?) -> Row? { rows.first { $0.provider == provider } }

    /// `git` is what the home computer said of the folder's repository: nil until it has said, `.some(nil)` for a folder
    /// outside one. A branch is needed; whether it has a commit is home's to refuse when it takes the move.
    static func offer(
        providers: [SandboxProviders.Row], home: String, homeMinor: UInt32, folder: StartProject?, git: StartGit??,
        agent: StartAgent?
    ) -> StartSandboxes {
        let reason: String?
        if homeMinor < Wire.sandboxStartMinor {
            reason = StartSandboxWords.olderHome(home)
        } else if let folder, let git, git?.checkout(at: folder.path)?.branch == nil {
            reason = StartSandboxWords.needsBranch
        } else if let agent, agent != .claude, agent != .codex {
            reason = StartSandboxWords.notWith(agent)
        } else {
            reason = nil
        }
        let rows = providers.filter(\.added)
            .sorted { ($0.isDefault ? 0 : 1, $0.provider.listName) < ($1.isDefault ? 0 : 1, $1.provider.listName) }
            .map { Row(provider: $0.provider, isDefault: $0.isDefault, unavailable: reason) }
        return StartSandboxes(rows: rows, line: StartSandboxWords.line(folder: folder?.name, home: home, agent: agent))
    }
}

extension StartContext {
    /// The Sandboxes this computer, as home, offers for `folder` and `agent`.
    @MainActor
    public func sandboxes(folder: StartProject?, agent: StartAgent?, providers: SandboxProviders) -> StartSandboxes {
        var minor = model.connection.profile.protocolMinor
        #if DEBUG
            // `-CC_FIXTURE_SANDBOX_HOME YES`: the fixture computer stands for a home that takes sandboxes.
            if UserDefaults.standard.bool(forKey: "CC_FIXTURE_SANDBOX_HOME") { minor = max(minor, Wire.sandboxStartMinor) }
        #endif
        return StartSandboxes.offer(
            providers: providers.rows, home: machineName, homeMinor: minor, folder: folder,
            git: folder.map { git($0.path) } ?? nil, agent: agent)
    }
}
