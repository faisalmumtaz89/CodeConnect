import Foundation

/// The Mac's session list by project (Release 2): every session under its project, the projects in the order the
/// person should look at them, and the one count of what needs them. The iPhone keeps `FleetGroup`.
///
/// A project is one repository: the one GitHub remote, on every computer; without one, its main checkout on one
/// computer. Without the daemon's repository fact (an older ccd, or before it was read) it is the session's folder, or
/// for a session in a worktree of its own (`<folder>/.claude/worktrees/<name>`) the folder the worktree belongs to.
/// Its name is that folder's. A session another started (`started_by`) sits under it, the two placed as one.
public struct ProjectList: Sendable, Equatable {
    /// Where the open session stood when it was opened: it stays there, and its project too, while it is open,
    /// whatever its state becomes and whatever the list narrows to.
    public struct Held: Sendable, Equatable {
        public let session: String
        public let projectIndex: Int
        public let rowIndex: Int
        /// It had ended when it was opened: it keeps its place among the ended sessions shown.
        public let ended: Bool
        /// The row its unit began at: its first main's, for a started session; its own otherwise.
        public let start: Int

        public init(session: String, projectIndex: Int, rowIndex: Int, ended: Bool = false, start: Int? = nil) {
            self.session = session
            self.projectIndex = projectIndex
            self.rowIndex = rowIndex
            self.ended = ended
            self.start = start ?? rowIndex
        }
    }

    public struct Project: Sendable, Equatable, Identifiable {
        /// Its key: what Pin, Hide and a reveal are kept by.
        public let id: String
        /// Its folder's name; with its computer, or its parent folder, when another project in the list has it.
        public let name: String
        /// How many of its sessions need the person.
        public let needsYou: Int
        /// How many sessions it has in the list (archived ones are not).
        public let sessions: Int
        /// The sessions it shows: what needs you, what works, what is done, then the ended ones revealed.
        public let rows: [FleetRow]
        /// Its ended sessions not yet shown: "N earlier ›".
        public let earlier: Int
        /// Its ended sessions in worktrees of their own, which need nothing: what Archive N Ended Sessions… offers.
        public let archivable: [FleetRow]
        public let pinned: Bool
        /// Hidden, and shown only because something in it needs the person, or because its session is open.
        public let hidden: Bool
        /// Where a new session in it starts: the computer the list is narrowed to when it has a session there, else the
        /// computer of its latest session, and the project's folder on that computer.
        public let machineID: String?
        public let folder: String
        /// The mains shown only because Only these or Search keeps a session they started: drawn greyed, counted
        /// nowhere.
        public let greyed: Set<String>

        /// The rows the arrows, Return and Select All take: all but a greyed main.
        public var steps: [FleetRow] { rows.filter { !greyed.contains($0.id) } }
    }

    /// What needs the person, on every computer, whatever else the list does: the list's first answer.
    public let needsYou: Int
    /// "Only these" in effect: asked for, and something needs the person.
    public let onlyNeedsYou: Bool
    public let projects: [Project]
    /// The projects "Only these" leaves out, by name, in name order.
    public let quiet: [String]
    /// While searching, how many sessions match: "N found".
    public let found: Int?

    /// How many ended sessions a reveal adds.
    public static let page = 25

    /// One rule for what needs the person, for the count, Only these and a hidden project's return: a card or a
    /// question, a failure, an idle session with no first message, a session at its usage limit.
    public static func needsYou(_ row: FleetRow) -> Bool {
        [.blocked, .failed, .idle].contains(row.status) || row.summary.atLimit
    }

    /// `rows` narrowed to `computer` (a machine id) where one is chosen, except what needs the person; with
    /// `onlyNeedsYou`, only that. `pinned` (keys, first first) lead; a `hidden` key stays out unless it needs the
    /// person; `revealed` is how many reveals each project has had; `deck` the waiting sessions' keys in the Deck's
    /// order (`Deck.sort`: most urgent card, then oldest); `held` the open session's place. A `search` (trimmed, not
    /// empty) lists instead every session on `computer`, or on every computer, archived ones too, whose shown title holds
    /// it in any case or accent, each project with all its matches, whatever Only these, Hide and reveals say.
    public init(
        _ rows: [FleetRow], computer: String? = nil, onlyNeedsYou: Bool = false, pinned: [String] = [],
        hidden: Set<String> = [], revealed: [String: Int] = [:], deck: [String] = [], held: Held? = nil,
        search: String = ""
    ) {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let searching = !query.isEmpty
        // Search keeps no session's place: its results stand in their own order.
        let held = searching ? nil : held
        let listed = rows.filter { !$0.summary.archived }
        needsYou = listed.count(where: Self.needsYou)
        self.onlyNeedsYou = onlyNeedsYou && needsYou > 0 && !searching
        let only = self.onlyNeedsYou
        let open = held?.session
        let project = Self.keys(searching ? rows : listed)
        let shown = searching
            ? rows.filter { (computer == nil || $0.machineID == computer) && $0.title.localizedStandardContains(query) }
            : listed.filter { Self.needsYou($0) || computer == nil || $0.machineID == computer || $0.id == open }
        found = searching ? shown.count : nil
        let every = Dictionary((searching ? rows : listed).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var place: [String: Int] = [:]
        for (index, key) in deck.enumerated() where place[key] == nil { place[key] = index }

        // What a project is, whatever the list narrows to: every listed session counts towards its size and activity.
        var whole: [String: (sessions: Int, latest: Date)] = [:]
        for row in searching ? shown : listed {
            let entry = whole[project[row.id]!, default: (0, .distantPast)]
            whole[project[row.id]!] = (entry.sessions + 1, max(entry.latest, row.lastActive))
        }

        var order: [String] = []
        var groups: [String: [FleetRow]] = [:]
        for row in shown {
            let key = project[row.id]!
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(row)
        }

        // Each project as it will be drawn, with what orders it, before names: a project Hide keeps out is not in
        // the list, so it does not lend another its suffix.
        struct Built {
            var key: String
            var first: FleetRow
            /// Where a new session in it starts.
            var start: FleetRow
            var rows: [FleetRow]
            var need: Int
            var sessions: Int
            var earlier: Int
            var archivable: [FleetRow]
            var hidden: Bool
            var greyed: Set<String>
            var quiet: Bool
            /// The most urgent rank among what needs you; within it a card's place in the Deck (cards not yet in it
            /// after those that are), then the oldest activity.
            var urgency: (rank: Int, deck: Int, since: Double)
            var latest: Date
        }
        var built: [Built] = []
        for key in order {
            let all = groups[key]!
            let need = all.count(where: Self.needsYou)
            let isHidden = hidden.contains(key) && !searching
            let holds = all.contains { $0.id == open }
            if isHidden && need == 0 && !holds { continue }
            // A hidden project shown only for its open session shows that session alone.
            let kept = all.filter {
                (only || isHidden && need == 0) ? Self.needsYou($0) || $0.id == open : true
            }
            // A session another started sits under it, and what it started under it in turn: each tree is one unit,
            // placed by its most urgent member, every session once, after its main, the sessions one main started in
            // the order of their most urgent member. Where Only these or Search keeps a started session and not its
            // main, the main stays above it, greyed.
            let keptIDs = Set(kept.map(\.id))
            let greyed = Set(kept.compactMap { $0.summary.startedBy?.sessionUID }.filter { project[$0] == key })
                .subtracting(keptIDs)
            let shownIDs = keptIDs.union(greyed)
            var claimed: [String: Int] = [:]
            var roots: [(id: String, best: FleetRow)] = []
            var children: [String: [String]] = [:]
            var mainOf: [String: String] = [:]
            for (walk, row) in kept.sorted(by: Self.before).enumerated() {
                var id = row.id
                while claimed[id] == nil {
                    claimed[id] = walk
                    guard let main = every[id]?.summary.startedBy?.sessionUID, shownIDs.contains(main), claimed[main] != walk
                    else {
                        roots.append((id, row))
                        break
                    }
                    children[main, default: []].append(id)
                    mainOf[id] = main
                    id = main
                }
            }
            func tree(_ root: String) -> [FleetRow] {
                var rows: [FleetRow] = []
                var pending = [root]
                while let id = pending.popLast() {
                    rows.append(every[id]!)
                    pending.append(contentsOf: (children[id] ?? []).reversed())
                }
                return rows
            }
            // The open session as far from its first main as it was, or as near as it can be, with what it started:
            // each session on the way to it, from the first main down, placed among what its main started where the
            // open session can still reach the nearest row it can reach to that one, the nearest such place to its own.
            if let held, held.rowIndex > held.start, mainOf[held.session] != nil {
                var path = [held.session]
                while let main = mainOf[path[0]] { path.insert(main, at: 0) }
                let target = held.rowIndex - held.start
                let others = (1..<path.count).map { depth in children[path[depth - 1]]!.filter { $0 != path[depth] } }
                // Where each session on the path can begin below its main, and where the open session can then be.
                let starts = others.map { $0.reduce(into: [1]) { $0.append($0.last! + tree($1).count) } }
                var reach: [Set<Int>] = [[0]]
                for depth in stride(from: path.count - 1, to: 0, by: -1) {
                    reach.insert(Set(starts[depth - 1].flatMap { start in reach[0].map { start + $0 } }), at: 0)
                }
                var row = 0
                for depth in 1..<path.count {
                    let own = children[path[depth - 1]]!.firstIndex(of: path[depth])!
                    let miss = { (at: Int) in reach[depth].map { abs(row + starts[depth - 1][at] + $0 - target) }.min()! }
                    let index = starts[depth - 1].indices.min { (miss($0), abs($0 - own)) < (miss($1), abs($1 - own)) }!
                    children[path[depth - 1]] = others[depth - 1][..<index] + [path[depth]] + others[depth - 1][index...]
                    row += starts[depth - 1][index]
                }
            }
            let live = roots.filter { Self.rank($0.best) < Self.endedRank }.map { tree($0.id) }
            let ended = roots.filter { Self.rank($0.best) == Self.endedRank }.map { tree($0.id) }
            let holdsOpen = { (unit: [FleetRow]) in unit.contains { $0.id == open } }
            let reveals = revealed[key] ?? 0
            let reveal = searching ? ended.count : min(ended.count, (live.isEmpty ? 1 + reveals : reveals) * Self.page)
            var shownUnits = live + ended.prefix(reveal)
            var earlier = ended.dropFirst(reveal).joined().count
            // A session that ended while it was open stays shown, after what is revealed, and takes no place in a reveal;
            // one opened ended keeps its place, and stays shown should a reveal fold back over it.
            if let opened = ended.first(where: holdsOpen), held?.ended == false || !shownUnits.contains(where: holdsOpen) {
                let others = ended.filter { !holdsOpen($0) }
                let page = min(others.count, reveal)
                shownUnits = live + others.prefix(page) + [opened]
                earlier = others.dropFirst(page).joined().count
            }
            // The open session keeps its place: its unit, whole, where it began.
            if let held, let at = shownUnits.firstIndex(where: holdsOpen) {
                let unit = shownUnits.remove(at: at)
                var index = 0, start = 0
                while index < shownUnits.count, start < held.start {
                    start += shownUnits[index].count
                    index += 1
                }
                shownUnits.insert(unit, at: index)
            }
            let rows = Array(shownUnits.joined())
            let waiting = all.filter(Self.needsYou)
            let best = waiting.map(Self.rank).min() ?? Int.max
            let tier = waiting.filter { Self.rank($0) == best }
            let urgency = (
                rank: best, deck: tier.map { place[$0.id] ?? Int.max }.min() ?? Int.max,
                since: tier.map(\.lastActive.timeIntervalSinceReferenceDate).min() ?? .infinity)
            let latest = { (rows: [FleetRow]) in rows.max { $0.lastActive < $1.lastActive } }
            let start = computer.flatMap { id in latest(all.filter { $0.machineID == id }) } ?? latest(all)!
            built.append(Built(
                key: key, first: all.first!, start: start, rows: rows, need: need, sessions: whole[key]!.sessions,
                earlier: earlier,
                archivable: all.filter { $0.status == .ended && !Self.needsYou($0) && $0.summary.inWorktree && !$0.summary.archived },
                hidden: isHidden, greyed: greyed, quiet: rows.isEmpty, urgency: urgency, latest: whole[key]!.latest))
        }

        let names = Self.names(built.map { ($0.key, $0.first) })
        let pins = Dictionary(pinned.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        built.sort { a, b in
            let pa = pins[a.key] ?? Int.max, pb = pins[b.key] ?? Int.max
            if pa != pb { return pa < pb }
            if (a.need > 0) != (b.need > 0) { return a.need > 0 }
            if a.need > 0, a.urgency != b.urgency { return a.urgency < b.urgency }
            if a.latest != b.latest { return a.latest > b.latest }
            return a.key < b.key
        }
        var projects = built.filter { !$0.quiet }.map { entry in
            Project(
                id: entry.key, name: names[entry.key]!, needsYou: entry.need, sessions: entry.sessions,
                rows: entry.rows, earlier: entry.earlier, archivable: entry.archivable, pinned: pins[entry.key] != nil, hidden: entry.hidden,
                machineID: entry.start.machineID, folder: Self.home(entry.start), greyed: entry.greyed)
        }
        if let held, let at = projects.firstIndex(where: { $0.rows.contains { $0.id == held.session } }) {
            let project = projects.remove(at: at)
            projects.insert(project, at: min(held.projectIndex, projects.count))
        }
        self.projects = projects
        quiet = built.filter(\.quiet).map { names[$0.key]! }.sorted()
    }

    // MARK: Order within a project

    /// Waiting, then failed or at its limit, idle, working, done (unseen first), ended.
    static func rank(_ row: FleetRow) -> Int {
        if row.status == .blocked { return 0 }
        if row.summary.atLimit { return 1 }
        switch row.status {
        case .blocked: return 0
        case .failed: return 1
        case .idle: return 2
        case .running, .stopping: return 3
        case .doneUnreviewed: return 4
        case .done: return 5
        case .ended: return endedRank
        }
    }

    static let endedRank = 6

    /// By rank, newest first within one.
    static func before(_ a: FleetRow, _ b: FleetRow) -> Bool {
        let ra = rank(a), rb = rank(b)
        if ra != rb { return ra < rb }
        if a.lastActive != b.lastActive { return a.lastActive > b.lastActive }
        return a.id < b.id
    }

    // MARK: Projects

    /// A session's own project: its repository's GitHub remote, the same on every computer; else its computer and the
    /// folder it belongs to.
    static func key(_ row: FleetRow) -> String {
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

    /// A session's project by the name its group has in the list, less what tells two of one name apart: the name of
    /// the folder it belongs to (`home`).
    public static func projectName(_ row: FleetRow) -> String { name(home(row)) }

    /// Each project's name. Two with one name say what tells each apart: its computer when no other of that name is
    /// on it, else the folder it is in.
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
        return out
    }
}
