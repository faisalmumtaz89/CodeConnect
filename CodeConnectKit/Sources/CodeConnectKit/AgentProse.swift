import Foundation
import UniformTypeIdentifiers

/// A pipe table, parsed — headers, per-column alignment, and rows that are
/// all exactly `headers.count` wide, because the parser refuses ragged rows
/// rather than padding or silently discarding a cell the agent wrote.
public struct MarkdownTable: Equatable {
    /// From the delimiter row's colons. `.leading` is also the no-colon
    /// default; on a phone there is no distinct "default" rendering to keep.
    public enum Alignment: Equatable {
        case leading
        case center
        case trailing
    }

    /// Raw inline markdown — a renderer parses these like any prose.
    public let headers: [String]
    /// One per column; count always equals `headers.count`.
    public let alignments: [Alignment]
    /// Body rows, each exactly `headers.count` cells. Empty for a table that
    /// is only a header and its delimiter.
    public let rows: [[String]]
    /// The source lines, verbatim, for anything that needs what was written
    /// rather than what was parsed.
    let raw: String
}

/// A Markdown list as an agent writes it: bullets, numbers or task boxes, nested by indentation.
public struct AgentList: Equatable {
    public enum Marker: Equatable {
        case bullet
        /// The number as written, with its `.` or `)`.
        case ordered(String)
        case task(done: Bool)
    }

    public struct Item: Equatable {
        /// 0 for the outermost items, one more for each level of nesting.
        public let depth: Int
        public let marker: Marker
        /// The item's words, inline Markdown, continuation lines joined by a space.
        public let text: String

        /// What both apps draw before the words: a bullet that changes with depth, or the number as written; nil for
        /// a task, which draws its box.
        public var glyph: String? {
            switch marker {
            // U+25AA has an emoji form, drawn as a shaded square larger than the text: U+FE0E asks for the text glyph.
            case .bullet: ["•", "◦", "▪\u{FE0E}"][min(depth, 2)]
            case .ordered(let number): number
            case .task: nil
            }
        }
    }

    public let items: [Item]
    /// The lines as written, for the collapsed preview.
    let raw: [String]
}

/// Turning an agent's markdown into what a phone timeline can honestly render.
///
/// The ceiling is deliberate: **inline styling, fenced code, headings, pipe
/// tables and lists**, nothing more. Bold, italics, inline code and links are
/// what agents actually use in running prose; fences carry the one thing that
/// must never be reflowed; a table is the one structure whose meaning *is* its
/// geometry — `| pass | 3 |` reflowed into prose stops saying which number
/// belongs to which word; a nested list's meaning is its indentation, which
/// proportional type does not keep. Anything else stays readable as the
/// literal text the agent wrote.
public enum AgentProse {

    public enum Segment: Equatable {
        case prose(String)
        /// A fenced block's body, exactly as written; the fence lines and the
        /// optional language tag are the wrapper, not the content.
        case code(String)
        /// A heading line's text, markers stripped. One case for all six
        /// levels: a phone timeline gets one heading style, and a size ladder
        /// per `#` count would be typography for a document this is not.
        case heading(String)
        /// A GFM-shaped pipe table. Parsed here — cells, alignments, widths —
        /// so rendering and VoiceOver read structure, not delimiter art.
        case table(MarkdownTable)
        /// A bulleted, numbered or task list, its nesting kept.
        case list(AgentList)
    }

    /// Split on fence *delimiter lines* only: a line consisting of ``` with an
    /// optional language tag. A fence that never closes is not treated as a
    /// fence at all — the remainder renders as the literal text it is, because
    /// guessing at what an unterminated block "meant" is how content vanishes.
    /// Precedence outside a fence: heading, then table candidate, then prose.
    public static func segments(_ text: String) -> [Segment] {
        // CRLF is one grapheme to Swift: split on "\n" alone never divides a
        // CRLF message, and the whole text used to sail through as one prose
        // lump — measured, not theorized. Both terminators divide lines.
        let lines = text.split(
            omittingEmptySubsequences: false,
            whereSeparator: { $0 == "\n" || $0 == "\r\n" }
        ).map(String.init)
        var prose: [String] = []
        var out: [Segment] = []
        /// The open fence's body — and its *original delimiter line*, kept so
        /// an unclosed fence can fall back to exactly the text the agent
        /// wrote, language tag and all, in one uninterrupted prose run.
        var fence: (opener: String, body: [String])?
        /// Whether the next line sits on a block boundary: the start of the
        /// message, or just after a blank line, a heading, or a closed fence.
        /// A table header is recognized only there. The false positives this
        /// exists to exclude are pipe-bearing lines inside hard-wrapped prose;
        /// a heading or fence above a candidate is a block edge, not prose,
        /// and `### Results` directly over a table is how agents write them.
        var atBoundary = true

        func flushProse() {
            let joined = prose.joined(separator: "\n")
            if !joined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                out.append(.prose(joined))
            }
            prose = []
        }

        var index = 0
        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if fenceDelimiter(trimmed) {
                if let open = fence {
                    // Only a *close* commits anything: the prose before the
                    // fence flushes here, so an unclosed fence leaves it
                    // joined with the fence text as the single verbatim run
                    // it originally was.
                    flushProse()
                    out.append(.code(open.body.joined(separator: "\n")))
                    fence = nil
                    atBoundary = true
                } else {
                    fence = (opener: line, body: [])
                    atBoundary = false
                }
            } else if fence != nil {
                fence!.body.append(line)
            } else if let heading = headingText(trimmed) {
                // Its own segment, so the markers never reach a renderer. Only
                // outside fences: a `# comment` inside code is code.
                flushProse()
                out.append(.heading(heading))
                atBoundary = true
            } else if atBoundary, let (table, consumed) = parseTable(in: lines, from: index) {
                flushProse()
                out.append(.table(table))
                index += consumed
                atBoundary = false
                continue
            } else if listItem(line) != nil {
                flushProse()
                let (list, consumed) = parseList(in: lines, from: index)
                out.append(.list(list))
                index += consumed
                // As the item lines were before lists were parsed: a pipe line straight under a list is not a table.
                atBoundary = false
                continue
            } else {
                prose.append(line)
                atBoundary = line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            index += 1
        }
        if let open = fence {
            prose.append(open.opener)
            prose.append(contentsOf: open.body)
        }
        flushProse()
        return out
    }

    // MARK: - List grammar

    /// A list item line: optional indentation, `-`, `*`, `+` or a number with `.` or `)` (at most nine digits), at
    /// least one space, then words; `[ ]` or `[x]` after the marker makes it a task. A thematic break (`- - -`,
    /// `* * *`) is not an item. Indentation counts a tab as four spaces.
    static func listItem(_ line: String) -> (indent: Int, marker: AgentList.Marker, text: String)? {
        let expanded = line.replacingOccurrences(of: "\t", with: "    ")
        let indent = expanded.prefix(while: { $0 == " " }).count
        let content = expanded.dropFirst(indent).trimmingCharacters(in: .whitespaces)
        if content.count >= 3, content.allSatisfy({ "-*_ ".contains($0) }),
            Set(content.filter { $0 != " " }).count == 1
        {
            return nil
        }
        guard let match = content.firstMatch(of: #/^([-*+]|[0-9]{1,9}[.)])[ ]+(.+)$/#) else { return nil }
        let words = String(match.output.2)
        let symbol = String(match.output.1)
        if symbol.first?.isNumber == false, let task = words.firstMatch(of: #/^\[([ xX])\][ ]+(.+)$/#) {
            return (indent, .task(done: task.output.1 != " "), String(task.output.2))
        }
        return (indent, symbol.first?.isNumber == true ? .ordered(symbol) : .bullet, words)
    }

    /// The list starting at `start`: items, the lines indented under an item (its continuation), and a blank line
    /// followed by another item. It ends at a fence, a heading, any other line not indented under an item, or a blank
    /// line not followed by an item. Depth comes from indentation: deeper than the item above opens a level, back to
    /// an earlier indentation closes the levels inside it.
    private static func parseList(in lines: [String], from start: Int) -> (AgentList, Int) {
        var items: [AgentList.Item] = []
        var indents: [Int] = []
        var raw: [String] = []
        var index = start
        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                guard index + 1 < lines.count, listItem(lines[index + 1]) != nil else { break }
                raw.append(line)
                index += 1
                continue
            }
            if beginsAnotherBlock(line) { break }
            if let item = listItem(line) {
                while let last = indents.last, item.indent < last { indents.removeLast() }
                if let last = indents.last, item.indent > last {
                    indents.append(item.indent)
                } else if indents.isEmpty {
                    indents.append(item.indent)
                }
                items.append(AgentList.Item(depth: indents.count - 1, marker: item.marker, text: item.text))
            } else if let last = items.last, line.prefix(while: { $0 == " " || $0 == "\t" }).count >= 2 {
                items[items.count - 1] = AgentList.Item(
                    depth: last.depth, marker: last.marker, text: last.text + " " + trimmed)
            } else {
                break
            }
            raw.append(line)
            index += 1
        }
        return (AgentList(items: items, raw: raw), index - start)
    }

    // MARK: - Table grammar

    /// A conservative subset of GitHub's pipe tables:
    ///
    ///     table         := header newline delimiter (newline bodyRow)*
    ///     delimiterCell := ":"? "---"… ":"?      (three hyphens minimum)
    ///
    /// The header needs at least two columns, one of them non-empty, and a
    /// delimiter row of exactly the same width on the next line — `a | b` on
    /// its own is prose. Body rows must match the header's width exactly; the
    /// first blank, non-row, or wrong-width line ends the table *unconsumed*,
    /// so it and everything after it segment normally. Stricter than GFM,
    /// which pads short rows and drops excess cells — this product never
    /// silently discards a cell the agent wrote.
    private static func parseTable(
        in lines: [String], from start: Int
    ) -> (MarkdownTable, Int)? {
        guard start + 1 < lines.count,
            let headers = tableRowCells(lines[start]),
            headers.count >= 2,
            headers.contains(where: { !$0.isEmpty }),
            let alignments = delimiterAlignments(lines[start + 1]),
            alignments.count == headers.count
        else { return nil }

        var rows: [[String]] = []
        var next = start + 2
        while next < lines.count,
            !beginsAnotherBlock(lines[next]),
            let cells = tableRowCells(lines[next]),
            cells.count == headers.count
        {
            rows.append(cells)
            next += 1
        }
        let table = MarkdownTable(
            headers: headers,
            alignments: alignments,
            rows: rows,
            raw: lines[start..<next].joined(separator: "\n"))
        return (table, next - start)
    }

    /// A fence *delimiter line*: ``` plus an optional info string, no further
    /// backticks. One definition, used by the segment loop and the table
    /// body scan alike — precedence claims mean nothing if the two disagree.
    private static func fenceDelimiter(_ trimmed: String) -> Bool {
        trimmed.hasPrefix("```") && !trimmed.dropFirst(3).contains("`")
    }

    /// Whether a line opens a different block and therefore ends a table's
    /// body scan, unconsumed. A fence opener with a pipe in its info string
    /// (` ```swift | metadata `) or a heading with a pipe in its text
    /// (`# Result | Detail`) can be exactly wide enough to impersonate a
    /// body row — and block starts outrank table rows here exactly as they
    /// do in the segment loop, or the fence after them silently loses its
    /// code rendering.
    private static func beginsAnotherBlock(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return fenceDelimiter(trimmed) || headingText(trimmed) != nil
    }

    /// One row line into trimmed cells; nil when the line cannot be a row at
    /// all — blank, tab-indented, indented four or more spaces (that is
    /// indented code), or bearing no unescaped pipe.
    ///
    /// Splitting follows GFM: at most one unescaped outer pipe comes off each
    /// end — leading and trailing independently optional — then unescaped
    /// pipes divide cells. A pipe is escaped when an odd-length run of
    /// backslashes precedes it; that holds inside code spans too, where GFM
    /// likewise requires `\|`. Cells are trimmed of spaces and tabs and
    /// otherwise preserved exactly, escapes included — the inline renderer is
    /// what turns `\|` back into `|`.
    private static func tableRowCells(_ rawLine: String) -> [String]? {
        var line = rawLine
        if line.hasSuffix("\r") { line.removeLast() }
        var indent = 0
        for character in line {
            if character == " " { indent += 1 } else if character == "\t" {
                return nil
            } else {
                break
            }
        }
        guard indent <= 3 else { return nil }
        let content = line.trimmingCharacters(in: .whitespaces)
        guard !content.isEmpty, content.contains("|") else { return nil }

        let characters = Array(content)
        var boundaries: [Int] = []
        var backslashes = 0
        for (position, character) in characters.enumerated() {
            if character == "\\" {
                backslashes += 1
                continue
            }
            if character == "|", backslashes.isMultiple(of: 2) {
                boundaries.append(position)
            }
            backslashes = 0
        }
        guard !boundaries.isEmpty else { return nil }

        var lower = 0
        var upper = characters.count
        if boundaries.first == 0 {
            lower = 1
            boundaries.removeFirst()
        }
        if let last = boundaries.last, last == characters.count - 1, last >= lower {
            upper = last
            boundaries.removeLast()
        }
        var cells: [String] = []
        var cursor = lower
        for boundary in boundaries {
            cells.append(String(characters[cursor..<boundary]))
            cursor = boundary + 1
        }
        cells.append(String(characters[cursor..<upper]))
        return cells.map { $0.trimmingCharacters(in: .whitespaces) }
    }

    /// The delimiter row's cells as alignments; nil when any cell is not
    /// `:---:`-shaped. Three hyphens minimum, per GitHub's own authoring
    /// documentation — one or two stay prose.
    private static func delimiterAlignments(_ line: String) -> [MarkdownTable.Alignment]? {
        guard let cells = tableRowCells(line) else { return nil }
        var alignments: [MarkdownTable.Alignment] = []
        for cell in cells {
            var dashes = Substring(cell)
            let leadingColon = dashes.hasPrefix(":")
            if leadingColon { dashes.removeFirst() }
            let trailingColon = dashes.hasSuffix(":")
            if trailingColon { dashes.removeLast() }
            guard dashes.count >= 3, dashes.allSatisfy({ $0 == "-" }) else { return nil }
            switch (leadingColon, trailingColon) {
            case (true, true): alignments.append(.center)
            case (false, true): alignments.append(.trailing)
            case (true, false), (false, false): alignments.append(.leading)
            }
        }
        return alignments
    }

    /// `## Title` -> `Title`; nil when the line is not a heading. CommonMark's
    /// shape: one to six `#`, then whitespace — `#nospace` and seven hashes are
    /// literal text and stay that way.
    private static func headingText(_ trimmed: String) -> String? {
        let hashes = trimmed.prefix(while: { $0 == "#" })
        guard (1...6).contains(hashes.count) else { return nil }
        let rest = trimmed.dropFirst(hashes.count)
        guard let first = rest.first, first == " " || first == "\t" else { return nil }
        let text = rest.trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : text
    }

    /// The collapsed preview's source: the same text with heading markers
    /// stripped (outside fences), so the four-line preview shows "How it's
    /// useful" and not "## How it's useful" — the artifact, smaller. A table
    /// becomes its one semantic line for the same reason: four lines of pipe
    /// art say nothing, "Table: Command, Status — 4 rows" says what arrived.
    public static func previewSource(_ text: String) -> String {
        segments(text)
            .map { segment in
                switch segment {
                // **Blank lines are dropped from prose, and only prose.** The
                // preview has four lines to spend and a blank one spends a
                // quarter of them on nothing — and, because the clamp reserves
                // all four either way, a preview ending on a blank line draws
                // an empty line of space above the expander that the expanded
                // state does not have. The gap either side of that control
                // measures the same in both states (12pt); this is what made
                // one of them look larger. Paragraph breaks are the
                // expansion's job, where there is room for them to mean
                // something.
                //
                // Code is left exactly as it is: its blank lines separate
                // statements and its leading whitespace *is* the structure.
                // Never empties: `segments` only emits a prose run that has
                // non-whitespace in it, so at least one line always survives.
                case .prose(let prose): return droppingBlankLines(prose)
                case .heading(let heading): return heading
                case .code(let code): return code
                case .table(let table): return tablePreviewLine(table)
                // As written, as before lists were parsed: the preview's lines are the message's own.
                case .list(let list): return droppingBlankLines(list.raw.joined(separator: "\n"))
                }
            }
            .joined(separator: "\n")
    }

    /// A prose run without the blank lines at its two ends: the gap between blocks is the stack's, never a blank line
    /// drawn on top of it. `segments` never emits a run that is only whitespace.
    public static func trimmingBlankEdges(_ words: String) -> String {
        var lines = words.split(separator: "\n", omittingEmptySubsequences: false)
        while let first = lines.first, first.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeFirst() }
        while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeLast() }
        return lines.joined(separator: "\n")
    }

    /// Lines that are not whitespace-only, unchanged. Trimming is the *test*,
    /// never applied to what is returned — a preview that re-indented what it
    /// quoted would be showing something the message does not say.
    private static func droppingBlankLines(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            .joined(separator: "\n")
    }

    // MARK: - Table summaries

    /// `Table, 4 rows: Command, Description, Status`: the collapsed
    /// preview's stand-in for the table itself.
    static func tablePreviewLine(_ table: MarkdownTable) -> String {
        "Table, " + rowCountPhrase(table.rows.count) + ": " + table.headers.map(plainCell).joined(separator: ", ")
    }

    /// `Table, 3 columns, 4 rows.` — the VoiceOver container label.
    public static func tableSummary(_ table: MarkdownTable) -> String {
        "Table, \(table.headers.count) columns, \(rowCountPhrase(table.rows.count))."
    }

    /// `Columns: Command, Description, Status.` — the VoiceOver header stop.
    public static func tableColumnsLabel(_ table: MarkdownTable) -> String {
        "Columns: " + table.headers.map(plainCell).joined(separator: ", ") + "."
    }

    /// `Row 1. Command: git status. Description: Lists changed files.` — one
    /// VoiceOver stop per row, each cell paired with its column so a wide row
    /// stays comprehensible without sight of the grid.
    public static func tableRowLabel(_ table: MarkdownTable, row: Int) -> String {
        let pairs = zip(table.headers, table.rows[row]).map { header, cell in
            "\(plainCell(header)): \(plainCell(cell))."
        }
        return (["Row \(row + 1)."] + pairs).joined(separator: " ")
    }

    private static func rowCountPhrase(_ count: Int) -> String {
        count == 1 ? "1 row" : "\(count) rows"
    }

    /// A cell as speech and previews should say it: inline markdown resolved
    /// to its characters — `**Ready**` says Ready, `\|` says a pipe — and an
    /// empty cell says so instead of vanishing into silence.
    private static func plainCell(_ cell: String) -> String {
        let plain = String(inline(cell).characters)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return plain.isEmpty ? "empty" : plain
    }

    /// Inline markdown, whitespace preserved — `**bold**` becomes bold instead
    /// of asterisks, line breaks and list markers survive as written. Malformed
    /// markdown falls back to the literal text; rendering something is always
    /// better than throwing about it.
    ///
    /// `displaySafe` on what the markdown *reads as*, run by run with each
    /// run's attributes kept: `&#x202e;` holds no override until it is parsed,
    /// and then it is one.
    ///
    /// A link stays a link only when it has somewhere to go (`AgentLink.target`): the web's always, a file's only with
    /// `fileLinks`, where the session's files are on this device. Any other link reads as its words.
    public static func inline(_ text: String, fileLinks: Bool = false) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace)
        let safe = neutralizeLoneTildes(text)
        // `[1]: https://…` at the very start of a text is a link definition to Apple's parser, which draws nothing for
        // it. Under a line break it is words, so one stands in front while it is parsed.
        var parsed =
            (try? AttributedString(markdown: "\n" + safe, options: options)) ?? AttributedString("\n" + text)
        parsed.characters.removeFirst()
        var shown = AttributedString()
        for run in parsed.runs {
            var piece = AttributedString(String(parsed[run.range].characters).displaySafe)
            piece.setAttributes(run.attributes)
            if let link = run[AttributeScopes.FoundationAttributes.LinkAttribute.self],
               AgentLink.target(link, fileLinks: fileLinks) == nil {
                piece[AttributeScopes.FoundationAttributes.LinkAttribute.self] = nil
            }
            shown += piece
        }
        return shown
    }

    /// Escape the tildes that mean "approximately" so they cannot mean
    /// "delete this".
    ///
    /// Measured on a real message: `~60 seconds` at one end and `~$25–40` two
    /// paragraphs later — Apple's parser paired the two lone tildes as
    /// `~strikethrough~` and struck 1,790 characters between them. The rules,
    /// each load-bearing:
    ///   * a `~` with another `~` beside it is left alone — `~~text~~` is the
    ///     legitimate strikethrough an agent occasionally means;
    ///   * anything inside a backtick span is untouched. Inline code is where
    ///     `~/.codeconnect` lives, and an escape there renders as a literal
    ///     backslash in the path. Spans are matched by *run length*, per
    ///     CommonMark: `` `a` `` opens with one backtick, ``` ``x`` ``` with
    ///     two, and only an equal run closes;
    ///   * a `~` already escaped stays singly escaped.
    static func neutralizeLoneTildes(_ text: String) -> String {
        var out = String()
        out.reserveCapacity(text.count + 8)
        let chars = Array(text)
        var i = 0
        var codeFenceRun = 0
        while i < chars.count {
            let c = chars[i]
            if c == "`" {
                var run = 0
                while i + run < chars.count, chars[i + run] == "`" { run += 1 }
                if codeFenceRun == 0 {
                    codeFenceRun = run
                } else if run == codeFenceRun {
                    codeFenceRun = 0
                }
                out.append(String(repeating: "`", count: run))
                i += run
                continue
            }
            if c == "~", codeFenceRun == 0 {
                let prev = i > 0 ? chars[i - 1] : " "
                let next = i + 1 < chars.count ? chars[i + 1] : " "
                if prev != "~", next != "~", prev != "\\" {
                    out.append("\\~")
                    i += 1
                    continue
                }
            }
            out.append(c)
            i += 1
        }
        return out
    }
}

/// Where a link in an agent's words goes: a web page, or a file of the session's by its path as written (relative to
/// the session's folder, or absolute), without its `#fragment`.
public enum AgentLink: Equatable {
    case web(URL)
    case file(String)

    /// `http`/`https` is the web; with `fileLinks`, no scheme or `file` is a file. Nil for anything else.
    public static func target(_ url: URL, fileLinks: Bool) -> AgentLink? {
        switch url.scheme?.lowercased() {
        case "http", "https": return .web(url)
        case nil, "file": return fileLinks && !url.path.isEmpty ? .file(url.path) : nil
        default: return nil
        }
    }

    /// What a click on a file link does, decided when it is clicked.
    public enum Click: Equatable {
        /// In its default app, or a folder in the file browser.
        case open
        /// Shown in the file browser, never opened: whatever it is, it is not run.
        case reveal
        /// Gone since the agent wrote it.
        case missing
    }

    /// Text that is not a script, HTML or XML (pages that run scripts where they open) and not executable, a PDF, an
    /// image, or a folder that is not a package opens; everything else, scripts, web pages, executables, apps,
    /// installers, disk images, aliases and types the system does not know, is revealed.
    public static func click(
        exists: Bool, isDirectory: Bool, isPackage: Bool, isExecutable: Bool, type: UTType?
    ) -> Click {
        guard exists else { return .missing }
        if isDirectory { return isPackage ? .reveal : .open }
        guard !isExecutable, let type else { return .reveal }
        if type.conforms(to: .text) {
            return type.conforms(to: .script) || type.conforms(to: .html) || type.conforms(to: .xml) ? .reveal : .open
        }
        return type.conforms(to: .pdf) || type.conforms(to: .image) ? .open : .reveal
    }
}
