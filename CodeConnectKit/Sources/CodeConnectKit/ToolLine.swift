import Foundation

/// One tool call's line, as both apps draw it: its kind, verb, target, cost and state, and how VoiceOver reads it.
/// Built from a `ToolItem` when the item changes; the live timer is not part of it (`timer(since:now:)`).
///
/// The cost slot is empty unless its source is exact: a count the computer sent with the result, a count of lines the
/// call itself carries, or a time it measured. A call or result the computer cut short is never counted.
public struct ToolLine: Sendable, Hashable {
    public enum Kind: Sendable, Hashable, CaseIterable {
        case read, search, list, command, edit, create, webSearch, fetch, mcp, subagent, plan, other

        public var settledVerb: String {
            switch self {
            case .read: "Read"
            case .search: "Searched"
            case .list: "Listed"
            case .command: "Ran"
            case .edit: "Edited"
            case .create: "Created"
            case .webSearch: "Searched the web"
            case .fetch: "Fetched"
            case .mcp, .other: "Used"
            case .subagent: "Ran a subagent"
            case .plan: "Updated the plan"
            }
        }

        public var liveVerb: String {
            switch self {
            case .read: "Reading"
            case .search: "Searching"
            case .list: "Listing"
            case .command: "Running"
            case .edit: "Editing"
            case .create: "Creating"
            case .webSearch: "Searching the web"
            case .fetch: "Fetching"
            case .mcp, .other: "Using"
            case .subagent: "Running a subagent"
            case .plan: "Updating the plan"
            }
        }

        /// A call that was never approved never ran, so no past tense says it did.
        public var deniedVerb: String {
            switch self {
            case .read: "Wanted to read"
            case .search: "Wanted to search"
            case .list: "Wanted to list"
            case .command: "Wanted to run"
            case .edit: "Wanted to edit"
            case .create: "Wanted to create"
            case .webSearch: "Wanted to search the web"
            case .fetch: "Wanted to fetch"
            case .mcp, .other: "Wanted to use"
            case .subagent: "Wanted to run a subagent"
            case .plan: "Wanted to update the plan"
            }
        }
    }

    public enum Target: Sendable, Hashable {
        /// A path split at its last "/": `folder` keeps its trailing slash (empty for a bare name), so
        /// `folder + name` is the path as sent.
        case file(folder: String, name: String)
        /// A command, a web query or URL, a subagent's description, or the name of a tool of no known kind.
        case text(String)
        /// A search's pattern, and the folder it searched when the call named one.
        case query(String, inFolder: String?)
        case mcp(server: String, tool: String)
    }

    public enum State: Sendable, Hashable {
        /// With when the call began, for the timer; nil where its start was not seen.
        case running(since: Date?)
        case done, failed, stopped, denied, noResult
    }

    fileprivate enum Measure: Sendable, Hashable {
        case lines(Int)
        case changed(added: Int, removed: Int)
        case added(Int)
        case calls(Int)
        case time(ms: Int)
        case steps(done: Int, of: Int)
    }

    public let kind: Kind
    public let target: Target?
    public let state: State
    private let measure: Measure?
    private let ms: Int?
    /// The call ran with the person's approval and finished well. A call that failed or was stopped reads as that, never
    /// as allowed.
    private let approved: Bool

    /// The call's edge is words, "Allowed · 0.2s", in place of its cost: it was approved and its cost is only its running
    /// time or nothing exact. A call that counts something (lines changed, lines read, calls made) keeps that count at its
    /// edge and says it was allowed only out loud.
    public var allowed: Bool {
        switch measure {
        case nil, .time?: approved
        default: false
        }
    }

    /// What a settled call shows at the line's edge: "7 lines", "+4 −2", "+22", "1 call", "3 of 5 done", or a command's
    /// or MCP call's time. Nil when its source is not exact.
    public var cost: String? { measure?.text }

    /// The line counts of a cost made of them, drawn apart from each other: "+4" and "\u{2212}2" for an edit, "+48" for a
    /// created file (no removed count). Nil for any other cost, and for an edge that is words.
    public var addedWords: String? {
        switch measure {
        case .changed(let added, _)?, .added(let added)?: allowed ? nil : "+\(added)"
        default: nil
        }
    }

    public var removedWords: String? {
        guard case .changed(_, let removed)? = measure, !allowed else { return nil }
        return "\u{2212}\(removed)"
    }

    /// How long a call that ran took: "2.3s". Nil when it was not measured, and for a call that never ran.
    public var time: String? { ms.flatMap(Format.duration(ms:)) }

    public var verb: String {
        switch state {
        case .running: kind.liveVerb
        case .denied: kind.deniedVerb
        case .done, .failed, .stopped, .noResult: kind.settledVerb
        }
    }

    /// The word a call that did not simply finish carries at its edge.
    public var stateWord: String? {
        switch state {
        case .running, .done: nil
        case .failed: "Failed"
        case .stopped: "Stopped"
        case .denied: "Denied"
        case .noResult: "No result"
        }
    }

    /// The line's edge once settled: its cost, or its state word with the time it ran, "Stopped · 4.1s". Nil while
    /// running, which the app draws as the timer.
    public var edge: String? {
        switch state {
        case .running: nil
        case .done: allowed ? ["Allowed", time].compactMap { $0 }.joined(separator: " \u{00B7} ") : cost
        case .failed, .stopped: [stateWord, time].compactMap { $0 }.joined(separator: " \u{00B7} ")
        case .denied, .noResult: stateWord
        }
    }

    public init(_ tool: ToolItem) {
        kind = Self.kind(of: tool)
        target = Self.target(of: tool, kind: kind)
        switch tool.status {
        case .running: state = .running(since: tool.startedAt)
        case .succeeded: state = .done
        case .failed: state = .failed
        case .interrupted: state = .stopped
        case .denied: state = .denied
        case .unresolved: state = .noResult
        }
        let measured = tool.measuredMS.flatMap { Format.duration(ms: $0) == nil ? nil : $0 }
        switch state {
        case .done, .failed, .stopped: ms = measured
        case .running, .denied, .noResult: ms = nil
        }
        measure = state == .done ? Self.measure(of: tool, kind: kind, ms: ms) : nil
        approved = state == .done && tool.approval?.verdict == .allowed
    }

    /// How long a new call's line takes to fade in, in seconds.
    public static let fadeIn: TimeInterval = 0.12

    /// Whether the call has only just begun, which an app draws as its line fading in over `fadeIn` instead of
    /// appearing: a call that is running and began within the last two seconds. A call that arrives already settled,
    /// as when the history loads, is not arriving.
    public func isArriving(now: Date) -> Bool {
        guard case .running(let since?) = state else { return false }
        return now.timeIntervalSince(since) < 2
    }

    /// The live timer's text, "0:04", "1:12", "1:02:03". The apps call it from one clock.
    public static func timer(since: Date, now: Date) -> String { SessionWords.clock(since: since, now: now) }

    /// What VoiceOver reads for the line: "Failed, ran npm test, 2.3 seconds", "Edited SidebarView.swift, 4 lines
    /// added, 2 removed", "Running, swift build, 7 seconds so far". `now` is the moment it is asked.
    public func spoken(now: Date) -> String {
        let action = spokenAction
        let lowered = action.prefix(1).lowercased() + action.dropFirst()
        let parts: [String?]
        switch state {
        case .running(let since):
            parts = [verb, spokenTarget, since.map { "\(Format.spokenDuration(now.timeIntervalSince($0))) so far" }]
        case .done:
            parts = allowed ? [action, "allowed", ms.map(Self.spokenTime)] : [action, measure?.spoken, approved ? "allowed" : nil]
        case .failed, .stopped: parts = [stateWord, lowered, ms.map(Self.spokenTime)]
        case .denied, .noResult: parts = [stateWord, lowered]
        }
        return parts.compactMap { $0 }.joined(separator: ", ")
    }

    /// The line's words out loud as it reads, with no state: "Ran npm test", "Running swift build", "Edited
    /// SidebarView.swift". A control's name, with `spokenState(now:)` as its value.
    public var spokenAction: String { [verb, spokenTarget].compactMap { $0 }.joined(separator: " ") }

    /// How the call stands, apart from its words: "Failed, 2.3 seconds", "4 lines added, 2 removed", "7 seconds so
    /// far", "Denied"; empty for a call settled with nothing to add. `now` is the moment it is asked.
    public func spokenState(now: Date) -> String {
        let parts: [String?]
        switch state {
        case .running(let since): parts = [since.map { "\(Format.spokenDuration(now.timeIntervalSince($0))) so far" }]
        case .done: parts = allowed ? ["allowed", ms.map(Self.spokenTime)] : [measure?.spoken, approved ? "allowed" : nil]
        case .failed, .stopped: parts = [stateWord, ms.map(Self.spokenTime)]
        case .denied, .noResult: parts = [stateWord]
        }
        return parts.compactMap { $0 }.joined(separator: ", ")
    }

    /// What the call is named by in one line of words, where a row names its latest call: a file's name, a command or a
    /// query as sent, "Linear · create_issue" for a tool of an integration. Nil for a call with no target.
    public var named: String? {
        if case .mcp(let server, let tool)? = target { return "\(server) \u{00B7} \(tool)" }
        return spokenTarget
    }

    private var spokenTarget: String? {
        switch target {
        case nil: nil
        case .file(_, let name)?: name
        case .text(let text)?: text
        case .query(let query, let folder?)?: "\(query) in \(folder)"
        case .query(let query, nil)?: query
        case .mcp(let server, let tool)?: "\(server), \(tool)"
        }
    }

    // MARK: Kind

    private static func kind(of tool: ToolItem) -> Kind {
        if tool.isFetch { return .fetch }
        return switch tool.category {
        case .read: .read
        case .search: .search
        case .list: .list
        case .command: .command
        case .edit: isCreate(tool) ? .create : .edit
        case .web: .webSearch
        case .mcp: .mcp
        case .agent: .subagent
        case .plan: .plan
        case .other: .other
        }
    }

    /// A write that made its file: Claude's `type: create` (a computer that sends none: the result's own words),
    /// Codex's change of kind `add`, an ACP call's one diff with no old text.
    private static func isCreate(_ tool: ToolItem) -> Bool {
        switch tool.name {
        case "Write":
            if let written = tool.details?.written { return written == .create }
            return tool.details == nil && tool.output?.hasPrefix("File created") == true
        case "file change":
            let changes = CodexCard.changes(in: tool.input)
            return changes.count == 1 && changes[0].kind == "add"
        default:
            let diffs = tool.details?.diffs ?? []
            return diffs.count == 1 && diffs[0].oldText == nil
        }
    }

    // MARK: Target

    private static func target(of tool: ToolItem, kind: Kind) -> Target? {
        let argument = tool.argument.flatMap { $0.isEmpty ? nil : $0 }
        let isCodexCommand = tool.name == "command"
        switch kind {
        case .read, .edit, .create:
            if isCodexCommand {
                let actions = commandActions(tool)
                if actions.count == 1, let path = actions[0]["path"]?.stringValue, !path.isEmpty {
                    return file(path.displaySafe)
                }
                return argument.map(Target.text)
            }
            if let diffs = tool.details?.diffs, diffs.count > 1 { return .text(plural(diffs.count, "file")) }
            guard let path = argument ?? tool.details?.diffs.first?.path.displaySafe else { return nil }
            if tool.name == "file change", CodexCard.changes(in: tool.input).count != 1 { return .text(path) }
            return file(path)
        case .command, .list:
            return commandText(tool, argument: argument).map(Target.text)
        case .search:
            if !isCodexCommand, let query = tool.input?.firstString("pattern", "query") {
                return .query(query.displaySafe, inFolder: tool.input?.firstString("path")?.displaySafe)
            }
            return commandText(tool, argument: argument).map(Target.text)
        case .webSearch, .fetch, .subagent:
            return argument.map(Target.text)
        case .mcp:
            let words = tool.name.dropFirst("mcp__".count)
            if tool.name.hasPrefix("mcp__"), let split = words.range(of: "__"), split.lowerBound != words.startIndex,
                split.upperBound != words.endIndex
            {
                return .mcp(
                    server: String(words[..<split.lowerBound]).displaySafe,
                    tool: String(words[split.upperBound...]).displaySafe)
            }
            return .text(tool.name.displaySafe)
        case .plan:
            return nil
        case .other:
            return .text(tool.name.displaySafe)
        }
    }

    private static func commandActions(_ tool: ToolItem) -> [JSONValue] {
        tool.input?["command_actions"]?.arrayValue ?? []
    }

    /// A Codex command with one parsed action shows the action's own command, not the shell wrapped around it; any
    /// other call, what it was sent.
    private static func commandText(_ tool: ToolItem, argument: String?) -> String? {
        let actions = tool.name == "command" ? commandActions(tool) : []
        if actions.count == 1, let inner = actions[0]["command"]?.stringValue, !inner.isEmpty { return inner.displaySafe }
        return argument
    }

    private static func file(_ path: String) -> Target {
        guard let slash = path.lastIndex(of: "/") else { return .file(folder: "", name: path) }
        let name = path[path.index(after: slash)...]
        if name.isEmpty { return .text(path) }
        return .file(folder: String(path[...slash]), name: String(name))
    }

    // MARK: Cost

    private static func measure(of tool: ToolItem, kind: Kind, ms: Int?) -> Measure? {
        switch kind {
        case .command, .mcp:
            return ms.map { .time(ms: $0) }
        case .read where !tool.isCutShort:
            if let count = tool.details?.lines?.numLines { return .lines(count) }
            guard let source = tool.source, source != .acp, let output = tool.output, !output.isEmpty else { return nil }
            return .lines(lineCount(output))
        case .edit where !tool.isCutShort:
            if tool.name == "file change" { return codexChange(tool, requiresAdd: false) }
            let lines = (tool.details?.patch ?? []).flatMap(\.lines)
            if lines.isEmpty { return nil }
            return .changed(
                added: lines.filter { $0.hasPrefix("+") }.count, removed: lines.filter { $0.hasPrefix("-") }.count)
        case .create where !tool.isCutShort:
            if tool.name == "file change" { return codexChange(tool, requiresAdd: true) }
            if let diff = tool.details?.diffs.first { return .added(lineCount(diff.newText)) }
            return tool.input?["content"]?.stringValue.map { .added(lineCount($0)) }
        case .subagent where !tool.isCutShort:
            return tool.details?.subagentCalls.map { .calls($0) }
        case .plan:
            return planSteps(of: tool).map { steps in .steps(done: steps.filter { $0.step == .done }.count, of: steps.count) }
        default:
            return nil
        }
    }

    /// The `+` and `-` lines of every change's diff, when each is a hunk the diff parser reads; a diff of any other
    /// shape (a new file's raw text) is not counted.
    private static func codexChange(_ tool: ToolItem, requiresAdd: Bool) -> Measure? {
        let changes = CodexCard.changes(in: tool.input)
        guard !changes.isEmpty, changes.allSatisfy({ $0.diff.hasPrefix("@@") }) else { return nil }
        let files = changes.compactMap(CodexCard.parsedDiff(for:))
        guard files.count == changes.count else { return nil }
        let added = files.reduce(0) { $0 + $1.additions }
        return requiresAdd ? .added(added) : .changed(added: added, removed: files.reduce(0) { $0 + $1.deletions })
    }

    /// The steps of a plan as Claude's todo list sends them, in order: `todos`, each with its `content` and its `status`
    /// (completed, in_progress or pending). Nil when the call was cut short, the list is missing or empty, or any step
    /// lacks its text or holds a status this build does not know: a count of some of the steps would be wrong.
    static func planSteps(of tool: ToolItem) -> [(text: String, step: ToolDetail.Line.Step)]? {
        guard !tool.isCutShort, let todos = tool.input?["todos"]?.arrayValue, !todos.isEmpty else { return nil }
        var steps: [(text: String, step: ToolDetail.Line.Step)] = []
        for todo in todos {
            guard let text = todo["content"]?.stringValue else { return nil }
            switch todo["status"]?.stringValue {
            case "completed": steps.append((text, .done))
            case "in_progress": steps.append((text, .running))
            case "pending": steps.append((text, .open))
            default: return nil
            }
        }
        return steps
    }

    /// The lines the detail draws: a final newline ends the last line, and `\r\n` ends one as `\n` does (split on the
    /// newline scalar, since `\r\n` is one `Character`).
    private static func lineCount(_ text: String) -> Int {
        var lines = text.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false)
        if lines.last?.isEmpty == true { lines.removeLast() }
        return lines.count
    }

    // MARK: Words

    fileprivate static func plural(_ count: Int, _ noun: String) -> String { "\(count) \(noun)\(count == 1 ? "" : "s")" }

    /// A time out loud: "2.3 seconds", "1 second", "3 minutes 4 seconds".
    fileprivate static func spokenTime(_ ms: Int) -> String {
        let tenths = (ms + 50) / 100
        if tenths < 600 {
            return tenths % 10 == 0 ? plural(tenths / 10, "second") : "\(tenths / 10).\(tenths % 10) seconds"
        }
        let seconds = (ms + 500) / 1000
        let minutes = plural(seconds / 60, "minute")
        return seconds % 60 == 0 ? minutes : "\(minutes) \(plural(seconds % 60, "second"))"
    }
}

extension ToolLine.Measure {
    fileprivate var text: String {
        switch self {
        case .lines(let count): ToolLine.plural(count, "line")
        case .changed(let added, let removed): "+\(added) \u{2212}\(removed)"
        case .added(let count): "+\(count)"
        case .calls(let count): ToolLine.plural(count, "call")
        case .time(let ms): Format.duration(ms: ms) ?? ""
        case .steps(let done, let count): "\(done) of \(count) done"
        }
    }

    fileprivate var spoken: String {
        switch self {
        case .lines, .calls, .steps: text
        case .changed(let added, let removed): "\(ToolLine.plural(added, "line")) added, \(removed) removed"
        case .added(let count): "\(ToolLine.plural(count, "line")) added"
        case .time(let ms): ToolLine.spokenTime(ms)
        }
    }
}
