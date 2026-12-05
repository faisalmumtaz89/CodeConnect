import Foundation

/// A main session's Archive and the sessions it started (r3-rules' "Ending and archiving"): the computer takes, with
/// the main, those already merged into its branch, through each one's own Archive; the card names the rest first, from
/// each one's repository as its computer read it just now.
public struct StartedArchive: Sendable, Equatable {
    /// Some started session goes with the main.
    public let going: [String]
    public var goes: Bool { !going.isEmpty }
    /// Each that stays, in the card's words: its title and why.
    public let staying: [String]

    /// `children`, the main's started sessions not archived; `gits`, each one's repository as read, absent where it
    /// could not be read. One working (a turn running or a card open) stays whatever its repository says.
    public init(_ children: [FleetRow], gits: [String: RunGit]) {
        var going: [String] = []
        var staying: [String] = []
        for row in children {
            if [.running, .stopping, .blocked].contains(row.status) {
                staying.append(StartedSessionWords.staysWorking(row.title))
            } else if let git = gits[row.id] {
                if ChangesWords.archivable(git, inWorktree: row.summary.inWorktree) {
                    going.append(row.title)
                } else if git.changed.files > 0 || !git.changed.complete {
                    staying.append(StartedSessionWords.staysUncommitted(row.title))
                } else if let ahead = git.ahead, ahead > 0 {
                    staying.append(StartedSessionWords.staysNotMerged(row.title, commits: Int(ahead)))
                } else {
                    staying.append(StartedSessionWords.staysUnarchivable(row.title))
                }
            } else {
                staying.append(StartedSessionWords.staysUnread(row.title))
            }
        }
        self.going = going
        self.staying = staying
    }
}
