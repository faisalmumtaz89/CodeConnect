import Foundation

/// What an opened tool call shows: its diff with new line numbers, created lines, command output, read lines,
/// matches, results, request (one line of compact JSON) and result, a subagent's answer, a plan's steps, or its error;
/// the footer beside them; and its raw input.
///
/// Built by an app when a call is opened (`ToolDetail(tool)`), once per opened call, and held there: no `ToolItem` or
/// `ToolLine` holds one, so nothing is parsed while calls are built, folded or drawn. The text is `displaySafe`, split
/// at its own lines, and every line is cut at `maxLineLength` (the apps fade it, never wrap it).
///
/// A failed command shows its error and its exit code, not its command, which is on the call's line.
///
/// A value whose source is not exact is left out: a call cut short has no body derived from the cut part, a result
/// the computer sent no details for draws no line numbers, and a diff of another shape than a hunk is not read.
public struct ToolDetail: Sendable, Hashable {
    public struct Line: Sendable, Hashable {
        public enum Kind: Sendable, Hashable {
            /// A diff's unchanged line, and its added and removed ones.
            case context, added, removed
            /// A line of text: output, a read file's line, an answer, an error.
            case plain
            /// A line of a command, which the app draws after "$" (one command of several lines is several lines).
            case command
            /// A label above a block ("Request", "Result"), a file of a change of several, or a result's title.
            case heading
            /// A web result's address.
            case link
            /// A step of a plan, with where it stands.
            case step(Step)
        }

        public enum Step: Sendable, Hashable {
            case done, running, open

            /// What VoiceOver says before the step's words.
            public var spoken: String {
                switch self {
                case .done: "Done"
                case .running: "In progress"
                case .open: "Not done"
                }
            }
        }

        public let kind: Kind
        /// The line's number in the file as it is after the call: nil for a removed line and where none is proven.
        public let number: Int?
        public let text: String
    }

    /// A line longer than this is cut for display: nothing past it is readable, and it keeps the work per line fixed.
    public static let maxLineLength = 2_000
    /// Two texts together longer than this (bytes) draw no diff when only their text is known: they are drawn as
    /// removed lines then added lines with no alignment, which past this size is two whole files, not an edit.
    public static let maxFallbackDiffBytes = 32 * 1024

    public static let requestTitle = "Request"
    public static let resultTitle = "Result"

    /// Every line of the body.
    public let all: [Line]
    /// The first `FoldWords.lineLimit` lines, which an opened call draws before "Show N more lines".
    public let body: [Line]
    /// The footer beside the body: the folder (a search's as "in Sources/"), with "new file" for a created file or the
    /// exit code of a command.
    public let footer: String?
    /// A command's or subagent's time, as the line says it.
    public let time: String?
    /// The call's input as pretty JSON, drawn last; nil when it has none, and when it was cut short.
    public let rawInput: String?
    /// The call or its result was cut short by the computer: the app says so (`SessionWords.cutShort`).
    public let isCutShort: Bool

    /// How many lines the body holds past the first `FoldWords.lineLimit`; nil when it holds no more than that.
    public var remaining: Int? { all.count > body.count ? all.count - body.count : nil }

    public var showMore: String? { remaining.map(SessionWords.showMoreLines) }

    public init(_ tool: ToolItem) {
        let line = ToolLine(tool)
        var lines: [Line] = []
        var notes: [String] = []
        if line.state == .failed, line.kind != .command {
            lines = Self.text(tool.output)
        } else {
            switch line.kind {
            case .edit: lines = Self.edit(tool)
            case .create:
                lines = Self.created(tool)
                notes.append("new file")
            case .command:
                if line.state != .failed, !tool.isTruncated, case .text(let command)? = line.target {
                    lines = Self.text(command, as: .command)
                }
                lines += Self.text(tool.output)
                if let exit = tool.details?.exitCode { notes.append("exit \(exit)") }
            case .read: lines = Self.read(tool)
            case .webSearch: lines = Self.results(tool) ?? Self.text(tool.output)
            case .mcp: lines = Self.exchange(tool)
            case .subagent: lines = Self.answer(tool.output)
            case .search, .list, .fetch, .other: lines = Self.text(tool.output)
            case .plan: lines = Self.steps(tool)
            }
        }
        all = lines
        body = Array(lines.prefix(FoldWords.lineLimit))
        let footerParts = [line.kind == .command ? Self.cwd(tool) : Self.folder(of: line)].compactMap { $0 } + notes
        footer = footerParts.isEmpty ? nil : footerParts.joined(separator: " \u{00B7} ")
        time = line.kind == .command ? line.time : tool.details?.subagentMS.flatMap { Format.duration(ms: $0) }
        rawInput = tool.isTruncated ? nil : tool.input.flatMap { $0.isNull ? nil : Self.cut($0.prettyJSONString) }
        isCutShort = tool.isCutShort
    }

    // MARK: Per kind

    private static func edit(_ tool: ToolItem) -> [Line] {
        if tool.name == "file change" { return codexChanges(tool) }
        if let patch = tool.details?.patch, !patch.isEmpty, let lines = patchLines(patch) { return lines }
        if let diffs = tool.details?.diffs, !diffs.isEmpty { return replacements(diffs) }
        guard !tool.isTruncated, let old = tool.input?["old_string"]?.stringValue,
            let new = tool.input?["new_string"]?.stringValue
        else { return [] }
        return replacement(old: old, new: new) ?? []
    }

    private static func created(_ tool: ToolItem) -> [Line] {
        if tool.name == "file change" { return codexChanges(tool) }
        if let diff = tool.details?.diffs.first { return numberedAdded(diff.newText) }
        return tool.isTruncated ? [] : numberedAdded(tool.input?["content"]?.stringValue)
    }

    /// A file's lines with their numbers where Claude gave them (`N`, a tab, the text on every line), else without.
    private static func read(_ tool: ToolItem) -> [Line] {
        let lines = text(tool.output)
        guard tool.source != .codex, tool.source != .acp, !lines.isEmpty else { return lines }
        let numbered = lines.map { line -> Line? in
            guard let tab = line.text.firstIndex(of: "\t"), let number = Int(line.text[..<tab]) else { return nil }
            return Line(kind: .plain, number: number, text: String(line.text[line.text.index(after: tab)...]))
        }
        return numbered.contains { $0 == nil } ? lines : numbered.compactMap { $0 }
    }

    private static func exchange(_ tool: ToolItem) -> [Line] {
        var lines: [Line] = []
        if !tool.isTruncated, let input = tool.input, !input.isNull {
            lines = [Line(kind: .heading, number: nil, text: requestTitle)] + text(input.compactJSONString)
        }
        let result = text(tool.output)
        if !result.isEmpty { lines += [Line(kind: .heading, number: nil, text: resultTitle)] + result }
        return lines
    }

    /// A plan's steps, each one line with where it stands.
    private static func steps(_ tool: ToolItem) -> [Line] {
        (ToolLine.planSteps(of: tool) ?? []).map { Line(kind: .step($0.step), number: nil, text: cut($0.text).oneLine) }
    }

    /// A web search's results (title, address) where its input carries them.
    private static func results(_ tool: ToolItem) -> [Line]? {
        guard !tool.isTruncated, let results = tool.input?["results"]?.arrayValue else { return nil }
        let lines = results.flatMap { result -> [Line] in
            guard let title = result["title"]?.stringValue, let url = result["url"]?.stringValue else { return [] }
            return text(title, as: .heading) + text(url, as: .link)
        }
        return lines.isEmpty ? nil : lines
    }

    /// A subagent's answer: Claude hands it back inside a frame that says it is the subagent's words, with every line
    /// of the report indented two spaces. Text without that frame is shown as it is.
    private static func answer(_ output: String?) -> [Line] {
        guard let output else { return [] }
        let frame = "The report follows:\n"
        guard output.hasPrefix("[Subagent hand-back]"), let end = output.range(of: frame) else { return text(output) }
        return text(String(output[end.upperBound...])).map { line in
            line.text.hasPrefix("  ") ? Line(kind: .plain, number: nil, text: String(line.text.dropFirst(2))) : line
        }
    }

    // MARK: Diffs

    /// Claude's patch through the diff parser Kit already has, which numbers each line from its hunk's `newStart`. A
    /// hunk that holds other lines than it declares, or that the parser does not read whole, is not drawn.
    private static func patchLines(_ patch: [ToolResultDetails.Hunk]) -> [Line]? {
        guard patch.allSatisfy(declaresItsLines) else { return nil }
        var diff = "diff --git a/f b/f\n--- a/f\n+++ b/f\n"
        for hunk in patch {
            diff += "@@ -\(hunk.oldStart),\(hunk.oldLines) +\(hunk.newStart),\(hunk.newLines) @@\n"
            diff += hunk.lines.joined(separator: "\n") + "\n"
        }
        let lines = UnifiedDiff.parse(diff).files.first?.hunks.flatMap(\.lines) ?? []
        return lines.count == patch.reduce(0) { $0 + $1.lines.count } ? diffLines(lines) : nil
    }

    private static func declaresItsLines(_ hunk: ToolResultDetails.Hunk) -> Bool {
        var old = 0
        var new = 0
        for line in hunk.lines {
            switch line.first {
            case "+": new += 1
            case "-": old += 1
            case "\\": break
            default:
                old += 1
                new += 1
            }
        }
        return old == hunk.oldLines && new == hunk.newLines
    }

    /// Each file of a Codex change, as its diff parses; a diff that is not a hunk is not drawn. Several files are each
    /// named by a heading.
    private static func codexChanges(_ tool: ToolItem) -> [Line] {
        guard !tool.isTruncated else { return [] }
        let changes = CodexCard.changes(in: tool.input)
        return changes.flatMap { change -> [Line] in
            guard change.diff.hasPrefix("@@"), let file = CodexCard.parsedDiff(for: change) else { return [] }
            return (changes.count > 1 ? text(change.path, as: .heading) : []) + diffLines(file.hunks.flatMap(\.lines))
        }
    }

    private static func diffLines(_ lines: [UnifiedDiff.Line]) -> [Line] {
        lines.compactMap { line in
            switch line.kind {
            case .context: Line(kind: .context, number: line.newNumber, text: cut(line.text))
            case .addition: Line(kind: .added, number: line.newNumber, text: cut(line.text))
            case .deletion: Line(kind: .removed, number: nil, text: cut(line.text))
            case .note: nil
            }
        }
    }

    /// ACP's diffs when no minimal diff is known: each file's old text removed, then its new text added.
    private static func replacements(_ diffs: [ToolResultDetails.Diff]) -> [Line] {
        diffs.flatMap { diff -> [Line] in
            let lines = replacement(old: diff.oldText ?? "", new: diff.newText) ?? []
            return (diffs.count > 1 ? text(diff.path, as: .heading) : []) + lines
        }
    }

    private static func replacement(old: String, new: String) -> [Line]? {
        guard old.utf8.count + new.utf8.count <= maxFallbackDiffBytes else { return nil }
        return text(old, as: .removed) + text(new, as: .added)
    }

    private static func numberedAdded(_ content: String?) -> [Line] {
        text(content, as: .added).enumerated().map { Line(kind: .added, number: $0.offset + 1, text: $0.element.text) }
    }

    // MARK: Text

    /// Each line of `text` (a final newline ends the last line; it does not start another), cut and `displaySafe`.
    /// Split on the newline scalar, since `\r\n` is one `Character`.
    private static func text(_ text: String?, as kind: Line.Kind = .plain) -> [Line] {
        guard let text, !text.isEmpty else { return [] }
        var rows = text.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false)
        if rows.last?.isEmpty == true { rows.removeLast() }
        return rows.map { row in
            Line(kind: kind, number: nil, text: cut(row.last == "\r" ? row.dropLast() : row))
        }
    }

    private static func cut<Scalars: Collection>(_ scalars: Scalars) -> String where Scalars.Element == Unicode.Scalar {
        String(String.UnicodeScalarView(scalars.prefix(maxLineLength))).displaySafe
    }

    private static func cut(_ text: String) -> String {
        let rows = text.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false)
        return rows.map { cut($0) }.joined(separator: "\n")
    }

    // MARK: Footer

    /// Where the call worked: a file's folder, or "in <folder>" for a search of one.
    private static func folder(of line: ToolLine) -> String? {
        switch line.target {
        case .file(let folder, _)? where !folder.isEmpty: return folder
        case .query(_, let folder?)? where !folder.isEmpty: return "in \(folder)"
        default: return nil
        }
    }

    /// The folder a command was given to work in, ending in "/" as a file's folder does.
    private static func cwd(_ tool: ToolItem) -> String? {
        guard let cwd = tool.input?["cwd"]?.stringValue?.displaySafe, !cwd.isEmpty else { return nil }
        return cwd.hasSuffix("/") ? cwd : cwd + "/"
    }
}
