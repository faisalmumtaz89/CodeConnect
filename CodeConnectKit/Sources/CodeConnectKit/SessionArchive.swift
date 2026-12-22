import Foundation

/// Whether a session can be archived, from its repository as its computer read it just now, by the computer's own rule
/// (`ChangesWords.archivable`), so the computer refuses none for what the app could see.
public enum SessionArchive: Sendable, Equatable {
    /// It goes, only while `branch` is at `headOID`.
    public struct Target: Sendable, Equatable {
        public let key: String
        public let branch: String
        public let headOID: String
    }

    case goes(Target)
    /// It stays: its title and why.
    case stays(String)

    public init(_ row: FleetRow, git: RunGit) {
        if git.changed.files > 0 || !git.changed.complete {
            self = .stays(FleetWords.staysUncommitted(row.title))
        } else if git.base == nil {
            self = .stays(FleetWords.staysNoBase(row.title))
        } else if ChangesWords.archivable(git, inWorktree: row.summary.inWorktree), let branch = git.branch,
            let head = git.headOID
        {
            self = .goes(Target(key: row.id, branch: branch, headOID: head))
        } else {
            self = .stays(FleetWords.staysOffBase(row.title))
        }
    }
}
