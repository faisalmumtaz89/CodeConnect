import Foundation

/// A parsed `git diff` — files, hunks, lines, and the runs of unchanged context
/// that are worth hiding until asked for.
///
/// Written against what `git -C <cwd> diff HEAD` actually emits rather than
/// against the unified-diff grammar in the abstract, because the daemon runs
/// exactly that command. Anything unrecognised is preserved verbatim in
/// `preamble`/`trailing` instead of being dropped: the contract also appends
/// untracked file names, and silently swallowing them would make the diff claim
/// a completeness it does not have.
public struct UnifiedDiff: Sendable, Hashable {
    public var files: [FileDiff]
    /// Lines before the first `diff --git`.
    public var preamble: [String]
    /// Lines after the last hunk that belong to no file — where the untracked
    /// names land.
    public var trailing: [String]

    /// Blank lines do not count as content: splitting a trailing newline always
    /// produces one empty element, and "the tree is clean" must not depend on
    /// whether git ended its output with a newline.
    public var isEmpty: Bool {
        files.isEmpty && !(preamble + trailing).contains { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }
    public var additions: Int { files.reduce(0) { $0 + $1.additions } }
    public var deletions: Int { files.reduce(0) { $0 + $1.deletions } }

    /// How many lines of context to keep visible on each side of a change.
    static let contextLines = 3

    /// The lines of `preamble` and `trailing` as a person reads them. ccd appends the untracked files after the diff
    /// as a header, `# 2 untracked file(s), not shown as a diff:`, then one `#   <path>` line per file
    /// (`mac/ccd/src/git.rs`). The header is not drawn, since the rows it announces say it; each name under it is its
    /// path with the word a file header gives its kind. Any other line stays as it is, with no word.
    public static func reported(_ lines: [String]) -> [(text: String, label: String?)] {
        var underHeader = false
        var rows: [(text: String, label: String?)] = []
        for line in lines {
            if isUntrackedHeader(line) {
                underHeader = true
            } else if underHeader, line.hasPrefix(untrackedIndent) {
                rows.append((String(line.dropFirst(untrackedIndent.count)), "untracked"))
            } else {
                underHeader = false
                rows.append((line, nil))
            }
        }
        return rows
    }

    /// `# <n> untracked file(s), not shown as a diff:`, as ccd writes it.
    private static func isUntrackedHeader(_ line: String) -> Bool {
        guard line.hasPrefix("# "), line.hasSuffix(" untracked file(s), not shown as a diff:") else { return false }
        let count = line.dropFirst(2).prefix { $0 != " " }
        return !count.isEmpty && count.allSatisfy(\.isNumber)
    }

    /// What ccd puts before each untracked name.
    private static let untrackedIndent = "#   "

    // MARK: - Model

    public struct FileDiff: Sendable, Hashable, Identifiable {
        public enum Status: Sendable, Hashable {
            case added, deleted, modified, renamed, binary

            public var symbol: String {
                switch self {
                case .added: return "plus"
                case .deleted: return "minus"
                case .modified: return "pencil-simple"
                case .renamed: return "arrow-right"
                case .binary: return "file-dashed"
                }
            }

            public var label: String {
                switch self {
                case .added: return "added"
                case .deleted: return "deleted"
                case .modified: return "modified"
                case .renamed: return "renamed"
                case .binary: return "binary"
                }
            }
        }

        public var id: String
        public var oldPath: String?
        public var newPath: String?
        public var status: Status
        public var hunks: [Hunk]
        /// `Binary files … differ`, mode changes, and anything else git said
        /// about the file that is not a hunk.
        public var notes: [String]

        public init(
            id: String, oldPath: String? = nil, newPath: String? = nil, status: Status, hunks: [Hunk],
            notes: [String]
        ) {
            self.id = id
            self.oldPath = oldPath
            self.newPath = newPath
            self.status = status
            self.hunks = hunks
            self.notes = notes
        }

        public var displayPath: String {
            if status == .renamed, let oldPath, let newPath { return "\(oldPath) → \(newPath)" }
            return newPath ?? oldPath ?? id
        }

        /// Just the file name, for a chip that has to fit on a phone.
        public var shortName: String {
            let path = status == .deleted ? (oldPath ?? id) : (newPath ?? oldPath ?? id)
            return (path as NSString).lastPathComponent
        }

        public var additions: Int {
            hunks.reduce(0) { $0 + $1.lines.reduce(0) { $0 + ($1.kind == .addition ? 1 : 0) } }
        }
        public var deletions: Int {
            hunks.reduce(0) { $0 + $1.lines.reduce(0) { $0 + ($1.kind == .deletion ? 1 : 0) } }
        }
    }

    public struct Hunk: Sendable, Hashable, Identifiable {
        public var id: String
        /// The `@@ … @@` line verbatim, including any section heading git added.
        public var header: String
        var oldStart: Int
        var newStart: Int
        public var lines: [Line]
        /// The hunk split into runs that are shown and runs that are folded.
        public var segments: [Segment]

        /// The hunk as a diff says it, its header and every line under its mark: what Copy Hunk copies.
        public var text: String {
            ([header] + lines.map { line in
                let text = line.endsInCarriageReturn ? line.text + "\r" : line.text
                switch line.kind {
                case .addition: return "+\(text)"
                case .deletion: return "-\(text)"
                case .context: return " \(text)"
                case .note: return text
                }
            }).joined(separator: "\n")
        }
    }

    public struct Line: Sendable, Hashable, Identifiable {
        public enum Kind: Sendable, Hashable {
            case context, addition, deletion
            /// `\ No newline at end of file` — a fact about the file, not a line
            /// of it.
            case note
        }

        public var id: Int
        public var kind: Kind
        public var text: String
        public var oldNumber: Int?
        public var newNumber: Int?
        /// The file line ends `\r\n`. The carriage return is kept out of `text`, which draws it as a second line, and
        /// put back in `Hunk.text`, so Copy Hunk keeps the line's ending as git wrote it.
        public var endsInCarriageReturn: Bool

        public init(
            id: Int, kind: Kind, text: String, oldNumber: Int? = nil, newNumber: Int? = nil,
            endsInCarriageReturn: Bool = false
        ) {
            self.id = id
            self.kind = kind
            self.text = text
            self.oldNumber = oldNumber
            self.newNumber = newNumber
            self.endsInCarriageReturn = endsInCarriageReturn
        }
    }

    /// A run of hunk lines, either shown or folded away.
    public enum Segment: Sendable, Hashable, Identifiable {
        case shown(id: Int, lines: [Line])
        case folded(id: Int, lines: [Line])

        public var id: Int {
            switch self {
            case .shown(let id, _), .folded(let id, _): return id
            }
        }

        public var lines: [Line] {
            switch self {
            case .shown(_, let lines), .folded(_, let lines): return lines
            }
        }

        public var isFolded: Bool {
            if case .folded = self { return true }
            return false
        }
    }

    // MARK: - Parsing

    public static func parse(_ text: String) -> UnifiedDiff {
        var files: [FileDiff] = []
        var preamble: [String] = []
        var trailing: [String] = []

        var current: FileDiff?
        var gitHeader = ""
        var hunk: Hunk?
        var lineID = 0
        var oldNumber = 0
        var newNumber = 0
        var oldRemaining = 0
        var newRemaining = 0

        func closeHunk() {
            guard var open = hunk else { return }
            open.segments = fold(open.lines)
            current?.hunks.append(open)
            hunk = nil
        }

        func closeFile() {
            closeHunk()
            if let file = current { files.append(file) }
            current = nil
        }

        // Split on the newline scalar: a Swift `Character` holds `\r\n` as one, so splitting on Characters never
        // ends a CRLF line.
        for raw in text.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            // Inside a hunk, the declared counts — not a guess about prefixes —
            // decide where the hunk ends. Trailing content that happens to start
            // with a space or a plus would otherwise be eaten as diff body. Git
            // writes `\ No newline at end of file` after the line it describes,
            // so the marker for a hunk's last line arrives once both counts are
            // spent and still belongs to the hunk.
            if hunk != nil, oldRemaining > 0 || newRemaining > 0 || raw.hasPrefix("\\") {
                if let line = hunkLine(
                    raw, id: lineID, oldNumber: &oldNumber, newNumber: &newNumber,
                    oldRemaining: &oldRemaining, newRemaining: &newRemaining)
                {
                    lineID += 1
                    hunk?.lines.append(line)
                    continue
                }
                // Malformed body: stop trusting the counts rather than
                // mis-numbering everything after it.
                closeHunk()
            } else if hunk != nil {
                closeHunk()
            }

            if raw.hasPrefix("diff --git ") {
                closeFile()
                gitHeader = raw
                let paths = gitHeaderPaths(raw)
                current = FileDiff(
                    id: paths.new ?? paths.old ?? raw, oldPath: paths.old, newPath: paths.new,
                    status: .modified, hunks: [], notes: [])
                continue
            }

            if current == nil {
                // `git diff` output that is not introduced by `diff --git`
                // (untracked names, a daemon note) is kept verbatim.
                if files.isEmpty {
                    preamble.append(raw)
                } else {
                    trailing.append(raw)
                }
                continue
            }

            if raw.hasPrefix("@@") {
                closeHunk()
                guard let parsed = parseHunkHeader(raw) else {
                    current?.notes.append(raw)
                    continue
                }
                oldNumber = parsed.oldStart
                newNumber = parsed.newStart
                oldRemaining = parsed.oldCount
                newRemaining = parsed.newCount
                hunk = Hunk(
                    id: "\(current?.id ?? "")#\(parsed.oldStart)-\(parsed.newStart)-\(files.count)",
                    header: raw, oldStart: parsed.oldStart, newStart: parsed.newStart, lines: [],
                    segments: [])
                // A zero-line hunk is legal (a pure deletion of everything);
                // close it immediately so it is not left waiting for body.
                if oldRemaining == 0 && newRemaining == 0 { closeHunk() }
                continue
            }

            // Git emits a file's metadata *before* its hunks, never after. So a
            // line that is neither a new file header nor a hunk header, arriving
            // once this file already has hunks, does not belong to the file at
            // all — it is what the daemon appended after the diff, which is
            // where the untracked names live. Filing it as a file note would
            // hide them.
            if current?.hunks.isEmpty == false {
                closeFile()
                if files.isEmpty {
                    preamble.append(raw)
                } else {
                    trailing.append(raw)
                }
                continue
            }

            applyFileHeader(raw, gitHeader: gitHeader, to: &current)
        }

        closeFile()
        return UnifiedDiff(files: files, preamble: preamble, trailing: trailing)
    }

    // MARK: Header handling

    private static func applyFileHeader(_ raw: String, gitHeader: String, to file: inout FileDiff?) {
        guard var current = file else { return }
        defer { file = current }

        if raw.hasPrefix("--- ") {
            current.oldPath = strippedPath(String(raw.dropFirst(4)))
            if current.oldPath == nil { current.status = .added }
            return
        }
        if raw.hasPrefix("+++ ") {
            current.newPath = strippedPath(String(raw.dropFirst(4)))
            if current.newPath == nil { current.status = .deleted }
            return
        }
        if raw.hasPrefix("new file mode") {
            current.status = .added
            return
        }
        if raw.hasPrefix("deleted file mode") {
            current.status = .deleted
            return
        }
        if raw.hasPrefix("rename ") || raw.hasPrefix("copy ") {
            let kind = raw.hasPrefix("rename ") ? "rename" : "copy"
            let from = "\(kind) from "
            let to = "\(kind) to "
            if raw.utf8.starts(with: to.utf8), let previous = current.notes.last, previous.utf8.starts(with: from.utf8) {
                let old = String(previous.unicodeScalars.dropFirst(from.count))
                let prefix = "diff --git a/\(old) b/"
                if gitHeader.utf8.starts(with: prefix.utf8) {
                    let new = String(decoding: gitHeader.utf8.dropFirst(prefix.utf8.count), as: UTF8.self)
                    current.oldPath = old
                    current.newPath = new
                    current.id = new
                }
            }
            if kind == "rename" { current.status = .renamed }
            current.notes.append(raw)
            return
        }
        if raw.hasPrefix("Binary files ") || raw.hasPrefix("GIT binary patch") {
            current.status = .binary
            current.notes.append(raw)
            return
        }
        if raw.hasPrefix("index ") || raw.isEmpty { return }
        if raw.hasPrefix("old mode") || raw.hasPrefix("new mode")
            || raw.hasPrefix("similarity index") || raw.hasPrefix("dissimilarity index")
        {
            current.notes.append(raw)
            return
        }
        current.notes.append(raw)
    }

    /// `--- a/path` / `+++ b/path`; `/dev/null` means the file did not exist on
    /// that side.
    private static func strippedPath(_ value: String) -> String? {
        let path = value.utf8.prefix { $0 != UInt8(ascii: "\t") }
        if path.elementsEqual("/dev/null".utf8) { return nil }
        let name = path.starts(with: "a/".utf8) || path.starts(with: "b/".utf8) ? path.dropFirst(2) : path
        return name.isEmpty ? nil : String(decoding: name, as: UTF8.self)
    }

    /// An unchanged name appears twice, separated at the midpoint of the two prefixed paths. For a rename or copy,
    /// the complete source name in the extended headers locates the destination even if its own line was cut short.
    private static func gitHeaderPaths(_ raw: String) -> (old: String?, new: String?) {
        let body = String(raw.dropFirst("diff --git ".count))
        let bytes = body.utf8
        let middle = bytes.count / 2
        let left = bytes.prefix(middle)
        let right = bytes.dropFirst(middle)
        if left.starts(with: "a/".utf8), right.starts(with: " b/".utf8),
            left.dropFirst(2).elementsEqual(right.dropFirst(3))
        {
            let path = String(decoding: left.dropFirst(2), as: UTF8.self)
            return (path, path)
        }
        guard let separator = body.range(of: " b/") else {
            return (strippedPath(body), strippedPath(body))
        }
        let old = String(body[body.startIndex..<separator.lowerBound])
        let new = String(body[separator.lowerBound...].dropFirst())
        return (strippedPath(old), strippedPath(new))
    }

    private static func parseHunkHeader(_ raw: String) -> (
        oldStart: Int, oldCount: Int, newStart: Int, newCount: Int
    )? {
        // @@ -oldStart,oldCount +newStart,newCount @@ optional heading
        guard raw.hasPrefix("@@ "), let close = raw.range(of: " @@") else { return nil }
        let ranges = raw[raw.index(raw.startIndex, offsetBy: 3)..<close.lowerBound]
        let parts = ranges.split(separator: " ")
        guard parts.count >= 2, parts[0].hasPrefix("-"), parts[1].hasPrefix("+") else { return nil }
        guard let old = parseRange(parts[0].dropFirst()), let new = parseRange(parts[1].dropFirst())
        else { return nil }
        return (old.start, old.count, new.start, new.count)
    }

    private static func parseRange(_ value: Substring) -> (start: Int, count: Int)? {
        let pieces = value.split(separator: ",")
        guard let start = Int(pieces[0]) else { return nil }
        // A missing count means exactly one line, per the unified-diff format.
        let count = pieces.count > 1 ? (Int(pieces[1]) ?? 1) : 1
        return (start, count)
    }

    private static func hunkLine(
        _ raw: String, id: Int, oldNumber: inout Int, newNumber: inout Int,
        oldRemaining: inout Int, newRemaining: inout Int
    ) -> Line? {
        if raw.hasPrefix("\\") {
            return Line(id: id, kind: .note, text: raw, oldNumber: nil, newNumber: nil)
        }
        // An empty line inside a hunk is a context line whose single space was
        // stripped somewhere in transit. Accepting it keeps a diff readable that
        // would otherwise stop dead at the first blank line.
        // The marker is one scalar. As a Character it would take in a combining mark that begins the line's content.
        let marker = raw.unicodeScalars.first ?? " "
        var body = raw.unicodeScalars.dropFirst()
        let endsInCarriageReturn = body.last == "\r"
        if endsInCarriageReturn { body = body.dropLast() }
        let text = String(body)
        switch marker {
        case " ":
            guard oldRemaining > 0, newRemaining > 0 else { return nil }
            let line = Line(
                id: id, kind: .context, text: text, oldNumber: oldNumber, newNumber: newNumber,
                endsInCarriageReturn: endsInCarriageReturn)
            oldNumber += 1
            newNumber += 1
            oldRemaining -= 1
            newRemaining -= 1
            return line
        case "+":
            guard newRemaining > 0 else { return nil }
            let line = Line(
                id: id, kind: .addition, text: text, oldNumber: nil, newNumber: newNumber,
                endsInCarriageReturn: endsInCarriageReturn)
            newNumber += 1
            newRemaining -= 1
            return line
        case "-":
            guard oldRemaining > 0 else { return nil }
            let line = Line(
                id: id, kind: .deletion, text: text, oldNumber: oldNumber, newNumber: nil,
                endsInCarriageReturn: endsInCarriageReturn)
            oldNumber += 1
            oldRemaining -= 1
            return line
        default:
            return nil
        }
    }

    // MARK: Folding

    /// Split a hunk into shown and folded runs.
    ///
    /// A run of unchanged lines longer than the context that surrounds it is
    /// folded to a single tappable row. Runs at the edges of a hunk keep context
    /// only on their inward side — the three lines nearest the change are the
    /// ones worth reading.
    static func fold(_ lines: [Line], context: Int = contextLines) -> [Segment] {
        guard !lines.isEmpty else { return [] }
        var segments: [Segment] = []
        var nextID = 0
        var index = 0

        func append(_ run: [Line], folded: Bool) {
            guard !run.isEmpty else { return }
            segments.append(folded ? .folded(id: nextID, lines: run) : .shown(id: nextID, lines: run))
            nextID += 1
        }

        while index < lines.count {
            if lines[index].kind == .context {
                var end = index
                while end < lines.count, lines[end].kind == .context { end += 1 }
                let run = Array(lines[index..<end])
                let head = index == 0 ? 0 : context
                let tail = end == lines.count ? 0 : context
                if run.count > head + tail + 1 {
                    append(Array(run.prefix(head)), folded: false)
                    append(Array(run.dropFirst(head).dropLast(tail)), folded: true)
                    append(Array(run.suffix(tail)), folded: false)
                } else {
                    append(run, folded: false)
                }
                index = end
            } else {
                var end = index
                while end < lines.count, lines[end].kind != .context { end += 1 }
                append(Array(lines[index..<end]), folded: false)
                index = end
            }
        }
        return segments
    }
}
