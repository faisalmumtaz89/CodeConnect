import Foundation

/// The Mac's session list (Release 8, S14a–h): the sessions pinned to the top, then the rest kept together by project,
/// by computer, by status or as one list, each group showing what is live and up to three rows in all, the rest behind
/// "N more". The iPhone keeps `FleetGroup`.
///
/// A project is one repository: the one GitHub remote, on every computer; without one, its main checkout on one
/// computer. Without the daemon's repository fact (an older ccd, or before it was read) it is the session's folder, or
/// for a session in a worktree of its own (`<folder>/.claude/worktrees/<name>`) the folder the worktree belongs to.
/// A session another started (`started_by`) is a sub-session: it sits under the session that started it.
public struct SessionList: Sendable, Equatable {
    /// What keeps the list's sessions together: their project (the default), their computer, their status, or nothing.
    public enum Grouping: String, Sendable, CaseIterable {
        case project, computer, status, none
    }

    /// What orders the groups and the sessions inside them, newest first.
    public enum Sort: String, Sendable, CaseIterable {
        case latestActivity, created
    }

    /// The groups of Group by Status, in their order.
    public enum Bucket: String, Sendable, CaseIterable {
        case needsYou, running, done
    }

    /// Where the open session stood when it was opened: it stays there while it is open, whatever its state becomes.
    public struct Held: Sendable, Equatable {
        public let session: String
        public let grouping: Grouping
        public let group: String
        public let groupIndex: Int
        public let index: Int
        /// A sub-session's place among its parent's.
        public let childIndex: Int?

        public init(
            session: String, grouping: Grouping, group: String, groupIndex: Int, index: Int, childIndex: Int? = nil
        ) {
            self.session = session
            self.grouping = grouping
            self.group = group
            self.groupIndex = groupIndex
            self.index = index
            self.childIndex = childIndex
        }
    }

    /// A row of the list: a session, and the sub-sessions it started.
    public struct Entry: Sendable, Equatable, Identifiable {
        public let row: FleetRow
        public var id: String { row.id }
        /// Its sub-sessions in the list, newest first: their count is a folded parent's, and they are drawn under it
        /// when it is open.
        public let children: [FleetRow]
        /// Its sub-sessions are unfolded (folded is the default; always unfolded in search's results).
        public let open: Bool
        /// The row whose mark it shows: folded, the most urgent of it and its sub-sessions that need the person (itself
        /// on a tie), else itself.
        public let markOf: FleetRow
        /// Shown only because a sub-session of it is (search, the computer filter or Hide): drawn greyed.
        public let greyed: Bool
        /// It, or one of its sub-sessions, needs the person.
        public let needsYou: Bool
    }

    public struct Group: Sendable, Equatable, Identifiable {
        /// Its project's key, its computer's machine id, its bucket's name, or "all" for Group by None.
        public let id: String
        /// Its project's name (no two alike), its computer's everyday name, its status label, or "" for None.
        public let name: String
        /// Group by Status: its bucket.
        public let bucket: Bucket?
        /// How many sessions it holds, sub-sessions included: the status label's count.
        public let count: Int
        /// What it shows: live rows first, then finished ones, each newest first.
        public let entries: [Entry]
        /// The rows not yet shown: "N more in <group> ›".
        public let more: Int
        /// It has been revealed: "Show fewer" stays.
        public let showsFewer: Bool
    }

    /// Pin to Top's sessions, in the order pinned. Never while searching.
    public let pinned: [Entry]
    public let groups: [Group]
    /// Every ended session in a worktree of its own that needs nothing, under the computer filter: what the Sessions
    /// menu's Archive N Ended Sessions offers.
    public let archivable: [FleetRow]
    /// While searching, how many sessions match: "N found".
    public let found: Int?
    private let archivableProjects: [String]

    /// How many finished rows a reveal adds.
    public static let page = 25
    /// How many rows a group shows before "N more", live ones never cut.
    public static let rows = 3

    /// `rows` (archived ones left out) narrowed to `computer` (a machine id) where one is chosen, except what needs the
    /// person; `pinned` session ids, first first; a `hidden` project key's sessions only while one needs the person or
    /// is open; `revealed`, how many reveals each group has had; `opened`, the parents whose sub-sessions are unfolded;
    /// `held`, the open session's place. A `search` (trimmed, not empty) lists instead every session on `computer`, or
    /// on every computer, archived ones too, whose title holds it in any case or accent, by project, with nothing
    /// pinned, hidden or cut.
    public init(
        _ rows: [FleetRow], grouping: Grouping = .project, sort: Sort = .latestActivity, computer: String? = nil,
        pinned: [String] = [], hidden: Set<String> = [], revealed: [String: Int] = [:], opened: Set<String> = [],
        held: Held? = nil, search: String = "", homeStatus: Bool = false
    ) {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let searching = !query.isEmpty
        let grouping = searching ? .project : grouping
        let held = searching || held?.grouping != grouping ? nil : held
        let open = held?.session
        let pool = searching ? rows : rows.filter { !$0.summary.archived }
        let project = Self.keys(pool)
        let every = Dictionary(pool.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        let shown = { (row: FleetRow) -> Bool in
            if searching {
                return (computer == nil || row.machineID == computer) && row.title.localizedStandardContains(query)
            }
            let kept = Self.needsYou(row) || row.id == open
            return (kept || computer == nil || row.machineID == computer) && (kept || !hidden.contains(project[row.id]!))
        }
        let date = { (row: FleetRow) -> Date in sort == .created ? row.summary.createdDate : row.lastActive }
        let newest = { (a: FleetRow, b: FleetRow) -> Bool in
            date(a) != date(b) ? date(a) > date(b) : a.id < b.id
        }

        // Each session under the session at the top of what started it; a pinned one is a row of its own.
        let pinnedIDs = searching ? [] : Set(pinned)
        var children: [String: [FleetRow]] = [:]
        var roots: [FleetRow] = []
        for row in pool {
            var root = row
            var seen: Set<String> = [row.id]
            while !pinnedIDs.contains(root.id), let parent = root.summary.startedBy.flatMap({ every[$0.sessionUID] }),
                seen.insert(parent.id).inserted
            {
                root = parent
            }
            if root.id == row.id { roots.append(row) } else { children[root.id, default: []].append(row) }
        }
        var entries: [String: (entry: Entry, latest: Date)] = [:]
        for root in roots {
            var kids = (children[root.id] ?? []).filter(shown).sorted(by: newest)
            if let place = held?.childIndex, let at = kids.firstIndex(where: { $0.id == open }) {
                let kid = kids.remove(at: at)
                kids.insert(kid, at: min(place, kids.count))
            }
            let visible = shown(root)
            guard visible || !kids.isEmpty else { continue }
            // Search's results are what matched: a parent shows the sub-sessions it is there for.
            let unfolded = searching || opened.contains(root.id)
            if homeStatus {
                entries[root.id] = (Entry(row: root, children: kids, open: unfolded, markOf: root,
                    greyed: false, needsYou: Self.needsYou(root)), date(root))
                for child in kids where Self.bucket(child) != Self.bucket(root) {
                    entries[child.id] = (Entry(row: child, children: [], open: false, markOf: child,
                        greyed: false, needsYou: Self.needsYou(child)), date(child))
                }
                continue
            }
            let waiting = ((visible ? [root] : []) + kids).filter(Self.needsYou)
            let urgent = waiting.min { a, b in
                if Self.rank(a) != Self.rank(b) { return Self.rank(a) < Self.rank(b) }
                if (a.id == root.id) != (b.id == root.id) { return a.id == root.id }
                return newest(a, b)
            }
            let entry = Entry(
                row: root, children: kids, open: unfolded, markOf: unfolded ? root : urgent ?? root, greyed: !visible,
                needsYou: urgent != nil)
            entries[root.id] = (entry, ([root] + kids).map(date).max()!)
        }

        var pins: [Entry] = []
        if !searching {
            for id in pinned where entries[id] != nil && !pins.contains(where: { $0.id == id }) {
                pins.append(entries.removeValue(forKey: id)!.entry)
            }
        }

        let holds = { (entry: Entry) in entry.id == open || entry.children.contains { $0.id == open } }
        func section(of entry: Entry) -> Bucket { homeStatus ? Self.bucket(entry.row) : Self.bucket(entry) }
        var keyed: [String: [(entry: Entry, latest: Date)]] = [:]
        for item in entries.values {
            let key: String
            if let held, !held.group.isEmpty, holds(item.entry) {
                key = held.group
            } else {
                switch grouping {
                case .project: key = project[item.entry.id]!
                case .computer: key = item.entry.row.machineID ?? ""
                case .status: key = section(of: item.entry).rawValue
                case .none: key = "all"
                }
            }
            keyed[key, default: []].append(item)
        }

        let sorted = keyed.mapValues { items in
            items.sorted { a, b in a.latest != b.latest ? a.latest > b.latest : a.entry.id < b.entry.id }
        }
        // A project is named by its newest session, whatever order the rows came in.
        let names = Self.names(sorted.map { ($0.key, $0.value[0].entry.row) })
        var built: [(group: Group, latest: Date)] = []
        for (key, items) in sorted {
            let ordered = items.map(\.entry)
            let live = ordered.filter { section(of: $0) != .done }
            let finished = ordered.filter { section(of: $0) == .done }
            let reveals = revealed[key] ?? 0
            let base = searching ? finished.count : grouping == .none ? Self.page : max(0, Self.rows - live.count)
            let cut = min(finished.count, base + reveals * Self.page)
            var drawn = live + finished.prefix(cut)
            var more = finished.count - cut
            if let late = finished.dropFirst(cut).first(where: holds) {
                drawn.append(late)
                more -= 1
            }
            if let held, held.group == key, let at = drawn.firstIndex(where: holds) {
                let entry = drawn.remove(at: at)
                drawn.insert(entry, at: min(held.index, drawn.count))
            }
            let bucket = grouping == .status ? Bucket(rawValue: key) : nil
            let name: String
            switch grouping {
            case .project: name = names[key] ?? ""
            case .computer: name = Self.everydayName(items[0].entry.row.machineName ?? "")
            case .status: name = bucket.map(RunListWords.bucket) ?? ""
            case .none: name = ""
            }
            built.append((
                Group(
                    id: key, name: name, bucket: bucket,
                    count: homeStatus ? ordered.count : ordered.reduce(0) { $0 + ($1.greyed ? 0 : 1) + $1.children.count },
                    entries: drawn, more: more, showsFewer: !searching && reveals > 0),
                items.map(\.latest).max()!))
        }
        built.sort { a, b in
            if grouping == .status {
                return Bucket.allCases.firstIndex(of: a.group.bucket!)! < Bucket.allCases.firstIndex(of: b.group.bucket!)!
            }
            return a.latest != b.latest ? a.latest > b.latest : a.group.id < b.group.id
        }
        var groups = built.map(\.group)
        if let held, let at = groups.firstIndex(where: { $0.id == held.group }) {
            let group = groups.remove(at: at)
            groups.insert(group, at: min(held.groupIndex, groups.count))
        }

        let archivable = rows.filter {
            !$0.summary.archived && (computer == nil || $0.machineID == computer) && $0.status == .ended
                && !Self.needsYou($0) && $0.summary.inWorktree
        }
        let keys = Self.keys(rows.filter { !$0.summary.archived })
        self.pinned = pins
        self.groups = groups
        self.archivable = archivable
        self.archivableProjects = archivable.map { keys[$0.id]! }
        self.found = searching ? pool.count(where: shown) : nil
    }

    /// A project's share of `archivable`: what a session's right-click offers as Archive N Ended Sessions.
    public func archivable(project: String) -> [FleetRow] {
        zip(archivable, archivableProjects).filter { $0.1 == project }.map(\.0)
    }

    /// Where `session` stands in the list, for `held` when it is opened. One the list does not draw (from search: an
    /// earlier session, a hidden project's) is held without a place: a list built with that shows it where an open
    /// session goes, after what is revealed, and its `hold` then gives the place to keep.
    public func hold(_ session: String, grouping: Grouping) -> Held {
        for (groupIndex, group) in groups.enumerated() {
            if let index = group.entries.firstIndex(where: { $0.id == session || $0.children.contains { $0.id == session } }) {
                return Held(
                    session: session, grouping: grouping, group: group.id, groupIndex: groupIndex, index: index,
                    childIndex: group.entries[index].children.firstIndex { $0.id == session })
            }
        }
        return Held(session: session, grouping: grouping, group: "", groupIndex: 0, index: 0)
    }

    // MARK: Rules

    /// One rule for what needs the person: a card or a question, a failure, an idle session with no first message, a
    /// session at its usage limit.
    public static func needsYou(_ row: FleetRow) -> Bool {
        [.blocked, .failed, .idle].contains(row.status) || row.summary.atLimit
    }

    /// Needs you; running (running, stopping); done (done, ended).
    public static func bucket(_ row: FleetRow) -> Bucket {
        if needsYou(row) { return .needsYou }
        return [.running, .stopping].contains(row.status) ? .running : .done
    }

    /// A row's bucket: a parent's is needs you while a sub-session needs the person, and running while one runs.
    static func bucket(_ entry: Entry) -> Bucket {
        if entry.needsYou { return .needsYou }
        let members = (entry.greyed ? [] : [entry.row]) + entry.children
        return members.contains { bucket($0) == .running } ? .running : .done
    }

    /// Waiting, then failed or at its limit, then idle: which of a folded parent and its sub-sessions lends it its mark.
    static func rank(_ row: FleetRow) -> Int {
        if row.status == .blocked { return 0 }
        if row.summary.atLimit || row.status == .failed { return 1 }
        return 2
    }

    /// A computer's name as the list's rows say it: without a leading owner's "<word>'s " (straight or curly).
    public static func everydayName(_ name: String) -> String {
        guard let space = name.firstIndex(of: " ") else { return name }
        let owner = name[..<space]
        guard owner.count > 2, owner.hasSuffix("'s") || owner.hasSuffix("’s") else { return name }
        let rest = name[space...].trimmingCharacters(in: .whitespaces)
        return rest.isEmpty ? name : rest
    }

    // MARK: Projects

    /// A session's own project: its repository's GitHub remote, the same on every computer; else its computer and the
    /// folder it belongs to.
    public static func key(_ row: FleetRow) -> String {
        if let remote = row.summary.repo?.remote { return "\u{1F}\(remote)" }
        return "\(row.machineID ?? "")\u{1F}\(home(row))"
    }

    /// Every session's project: its own, except that a session without the repository fact joins the project with a
    /// remote whose main checkout is its folder on its computer, so an upgrade or a session not yet read splits none.
    public static func keys(_ rows: [FleetRow]) -> [String: String] {
        var remotes: [String: String] = [:]
        for row in rows {
            guard let repo = row.summary.repo, repo.remote != nil else { continue }
            remotes["\(row.machineID ?? "")\u{1F}\(repo.mainPath)"] = key(row)
        }
        var keys: [String: String] = [:]
        for row in rows {
            let own = key(row)
            keys[row.id] = row.summary.repo == nil ? remotes[own] ?? own : own
        }
        return keys
    }

    /// The folder a session belongs to: its repository's main checkout, else its own folder (`folder`).
    public static func home(_ row: FleetRow) -> String { row.summary.repo?.mainPath ?? folder(row.summary.cwd) }

    /// The folder a session belongs to: its own, or for a worktree of its own (`<folder>/.claude/worktrees/<name>`,
    /// that last) the folder that holds the worktree.
    static func folder(_ cwd: String) -> String {
        var path = cwd
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        if parts.count >= 4, parts[parts.count - 3] == ".claude", parts[parts.count - 2] == "worktrees",
            !parts[parts.count - 1].isEmpty, parts[parts.count - 1] != ".", parts[parts.count - 1] != ".."
        {
            let kept = parts.dropLast(3).joined(separator: "/")
            return kept.isEmpty ? "/" : kept
        }
        return path
    }

    /// Words drawn on one line: nothing that breaks or reorders it.
    static func oneLine(_ text: String) -> String {
        text.displaySafe
            .filter { !$0.isNewline && !$0.unicodeScalars.contains { $0.properties.generalCategory == .control } }
            .trimmingCharacters(in: .whitespaces)
    }

    /// A folder's name as the list shows it: its last component on one line.
    static func name(_ folder: String) -> String {
        let shown = oneLine(folder.split(separator: "/").last.map(String.init) ?? "")
        return shown.isEmpty || shown == "." || shown == ".." ? RunLabel.unknown.project : shown
    }

    /// A session's project by the name of the folder it belongs to (`home`), less what tells two of one name apart.
    public static func projectName(_ row: FleetRow) -> String { name(home(row)) }

    /// Each project's name, no two alike. Two with one name say what tells each apart: its computer when no other of
    /// that name is on it, else the folder it is in; a name that still repeats is numbered in the order of the keys.
    static func names(_ projects: [(key: String, row: FleetRow)]) -> [String: String] {
        let named = projects.map { (key: $0.key, row: $0.row, name: projectName($0.row)) }
        var out: [String: String] = [:]
        for alike in Dictionary(grouping: named, by: \.name).values {
            guard alike.count > 1 else {
                out[alike[0].key] = alike[0].name
                continue
            }
            let perComputer = Dictionary(grouping: alike, by: { $0.row.machineID ?? "" }).mapValues(\.count)
            for entry in alike {
                let computer = oneLine(entry.row.machineName ?? "")
                if perComputer[entry.row.machineID ?? ""] == 1, !computer.isEmpty {
                    out[entry.key] = "\(entry.name) · \(computer)"
                } else {
                    let parent = (home(entry.row) as NSString).deletingLastPathComponent
                    out[entry.key] = "\(entry.name) · \(oneLine(FleetGroup.shellPath(parent)))"
                }
            }
        }
        for keys in Dictionary(grouping: out.keys, by: { out[$0]! }).values where keys.count > 1 {
            for (number, key) in keys.sorted().enumerated() { out[key] = "\(out[key]!) · \(number + 1)" }
        }
        return out
    }
}
