import Foundation

/// What a tool result says beyond its text, as the computer files it beside the text: Claude's `result_details`
/// (a write's kind, an edit's patch with its new line numbers, the lines a read gave, a subagent's calls and time),
/// an exit code (ACP, Codex), and ACP's `diffs`. None of it holds a file's text or a command's output, which the
/// call's `output` already is. A result the computer cut short carries none.
public struct ToolResultDetails: Sendable, Hashable {
    public enum Written: String, Sendable { case create, update }

    public struct Hunk: Sendable, Hashable {
        public var oldStart: Int
        public var oldLines: Int
        public var newStart: Int
        public var newLines: Int
        /// Each line with its leading space, `+` or `-`.
        public var lines: [String]
    }

    public struct Lines: Sendable, Hashable {
        public var numLines: Int?
        public var startLine: Int?
        public var totalLines: Int?
    }

    public struct Diff: Sendable, Hashable {
        public var path: String
        /// Nil for a file the call created.
        public var oldText: String?
        public var newText: String
    }

    public var written: Written?
    /// An edit's hunks; empty for a result without them, and for one whose hunks were not all read.
    public var patch: [Hunk] = []
    public var lines: Lines?
    public var subagentCalls: Int?
    public var subagentMS: Int?
    public var exitCode: Int?
    /// ACP's per-file diffs; empty for a result without them, and for one whose diffs were not all read.
    public var diffs: [Diff] = []

    /// What a result's payload carries of it: Claude's `result_details`, a top-level `exit_code` and ACP's `diffs`.
    /// Nil for a payload that carries none.
    init?(payload: JSONValue) {
        let claude = payload["result_details"]
        written = claude?["type"]?.stringValue.flatMap(Written.init)
        patch = Self.all(claude?["structuredPatch"]?.arrayValue, Self.hunk)
        if let file = claude?["file"] {
            let read = Lines(
                numLines: file["numLines"]?.intValue, startLine: file["startLine"]?.intValue,
                totalLines: file["totalLines"]?.intValue)
            lines = read == Lines() ? nil : read
        }
        subagentCalls = claude?["totalToolUseCount"]?.intValue
        subagentMS = claude?["totalDurationMs"]?.intValue
        exitCode = payload["exit_code"]?.intValue
        diffs = Self.all(payload["diffs"]?.arrayValue, Self.diff)
        if self == ToolResultDetails() { return nil }
    }

    private init() {}

    /// Every element read, or none: a list drawn short would read as the whole.
    private static func all<Element>(_ values: [JSONValue]?, _ read: (JSONValue) -> Element?) -> [Element] {
        let elements = (values ?? []).compactMap(read)
        return elements.count == values?.count ? elements : []
    }

    private static func hunk(_ value: JSONValue) -> Hunk? {
        guard let oldStart = value["oldStart"]?.intValue, let oldLines = value["oldLines"]?.intValue,
            let newStart = value["newStart"]?.intValue, let newLines = value["newLines"]?.intValue,
            let lines = value["lines"]?.arrayValue
        else { return nil }
        let text = lines.compactMap(\.stringValue)
        guard text.count == lines.count else { return nil }
        return Hunk(oldStart: oldStart, oldLines: oldLines, newStart: newStart, newLines: newLines, lines: text)
    }

    private static func diff(_ value: JSONValue) -> Diff? {
        guard let path = value["path"]?.stringValue, let new = value["new_text"]?.stringValue else { return nil }
        return Diff(path: path, oldText: value["old_text"]?.stringValue, newText: new)
    }
}
