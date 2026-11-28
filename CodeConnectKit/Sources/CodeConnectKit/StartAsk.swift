import Foundation

/// **A session's ask to start other sessions** (`sessions_start`): the sessions it would start, each on its own branch,
/// and what Start does first — commit the main's changes on its branch, or start from that branch as it is.
///
/// Read from the card's structured `tool_input`. Nil for any other card, and for an ask whose shape this build cannot
/// read.
public struct StartAsk: Sendable, Hashable {
    public static let toolName = "sessions_start"

    /// One session to start, as the daemon sends it and as Start sends it back. `branch` is fixed when the card is
    /// raised; the rest may be edited.
    public struct Row: Codable, Sendable, Hashable {
        public var title: String
        public var agent: AgentKind
        public var model: String?
        public var effort: String?
        public var mode: String?
        public var brief: String
        public let branch: String

        public init(
            title: String, agent: AgentKind, model: String?, effort: String?, mode: String?, brief: String,
            branch: String
        ) {
            self.title = title
            self.agent = agent
            self.model = model
            self.effort = effort
            self.mode = mode
            self.brief = brief
            self.branch = branch
        }
    }

    /// What Start does to the main's branch before the sessions start.
    public enum Trail: Sendable, Hashable {
        /// Commits the main's `files` changed files on `branch` first.
        case commit(files: Int, branch: String)
        /// Starts from `branch` as it is.
        case from(branch: String)
    }

    public var rows: [Row]
    public let trail: Trail

    public init?(card: ApprovalCard) {
        guard card.toolName == Self.toolName,
            let rows = card.toolInput["sessions"]?.decoded([Row].self), !rows.isEmpty
        else { return nil }
        let trail = card.toolInput["trail"]
        if let commit = trail?["commit"], let files = commit["files"]?.intValue, let branch = commit["branch"]?.stringValue {
            self.trail = .commit(files: files, branch: branch)
        } else if let branch = trail?["from"]?.stringValue {
            self.trail = .from(branch: branch)
        } else {
            return nil
        }
        self.rows = rows
    }
}
