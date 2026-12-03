import Foundation

/// The Mac's list's counts: a computer's sessions in the head's menu. The list itself is `SessionList`.
public enum RunList {
    /// How many sessions `computer` has, or every computer when nil, that have not ended (one stopped at its usage
    /// limit has not): its count in the head's menu.
    public static func activeCount(_ rows: [FleetRow], on computer: String?) -> Int {
        rows.count { (computer == nil || $0.machineID == computer) && ($0.status != .ended || $0.summary.atLimit) }
    }
}

/// The run list's own words.
public enum RunListWords {
    /// A count of runs, the word following the count.
    public static func runs(_ count: Int) -> String { count == 1 ? "1 session" : "\(count) sessions" }

    /// What needs the person, on every computer: the list's first row, and a project header's count.
    public static func needYou(_ count: Int) -> String { count == 1 ? "1 needs you" : "\(count) need you" }

    /// A project's ended sessions not yet shown, and the way to fold the shown ones back.
    public static func earlier(_ count: Int) -> String { "\(count) earlier ›" }
    public static let showFewer = "Show fewer"

    /// A project's header menu, and the head menu's way back to a hidden project.
    public static let newSessionHere = "New Session Here"
    public static func pin(_ pinned: Bool) -> String { pinned ? "Unpin" : "Pin to Top" }
    public static let collapseOthers = "Collapse Other Projects"
    public static func hide(_ hidden: Bool) -> String { hidden ? "Unhide Project" : "Hide Project" }
    public static let hiddenProjects = "Hidden Projects"

    /// The list's headings: Pinned, while anything is pinned, then Sessions.
    public static let pinned = "Pinned"
    public static let sessions = "Sessions"

    /// Group by Status's labels.
    public static func bucket(_ bucket: SessionList.Bucket) -> String {
        switch bucket {
        case .needsYou: return "Needs you"
        case .running: return "Running"
        case .done: return "Done"
        }
    }

    /// A group's rows not yet shown: "N more in <project> ›", or under Group by Computer "N more on <computer> ›".
    public static func more(_ count: Int, in group: String) -> String { "\(count) more in \(group) ›" }
    public static func more(_ count: Int, on computer: String) -> String { "\(count) more on \(computer) ›" }
    /// Group by None's: one list, nothing to name.
    public static func more(_ count: Int) -> String { "\(count) more ›" }

    /// The Sessions ⋯ menu.
    public static let groupBy = "Group by"
    public static func grouping(_ grouping: SessionList.Grouping) -> String {
        switch grouping {
        case .project: return "Project"
        case .computer: return "Computer"
        case .status: return "Status"
        case .none: return "None"
        }
    }
    /// Group by None's note in the menu.
    public static let noneNote = "newest first"
    public static let sortBy = "Sort by"
    public static func sort(_ sort: SessionList.Sort) -> String {
        switch sort {
        case .latestActivity: return "Latest activity"
        case .created: return "Created"
        }
    }
    public static let showHiddenProjects = "Hidden Projects…"

    /// A session's right-click, for its project.
    public static func newSession(in project: String) -> String { "New Session in \(project)" }
    public static func hide(project: String) -> String { "Hide \(project)" }

    /// Search's field and its count.
    public static let search = "Search"
    public static func found(_ count: Int) -> String { "\(count) found" }
    /// Under search's results: what it looks through.
    public static let searchCovers = "Titles, in every project, archived sessions included."

    /// The list with nothing in it while it is narrowed to one computer.
    public static func noneOn(_ computer: String) -> String { "None on \(computer)" }

    /// The first row's note while the list is narrowed to one computer: it still counts every computer's sessions.
    public static let allComputers = "all computers"

    /// The head menu's first row, every computer's runs.
    public static let allTitle = "All computers"

    /// A computer not reached, in words (D1).
    public static let offline = "· Offline"
    /// After a session's computer on its row's second line, while that computer is not reached.
    public static let rowOffline = "· offline"

    /// An offline computer's line: when it was last reached (D4), else how many runs wait for it, else nothing.
    public static func offlineLine(lastSeen: Date?, waiting: Int, now: Date, calendar: Calendar = .current) -> String? {
        if let lastSeen { return "Last seen \(Format.clock(lastSeen, now: now, calendar: calendar))" }
        return waiting > 0 ? runs(waiting) : nil
    }
}
