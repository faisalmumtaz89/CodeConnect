import AppKit
import CodeConnectKit
import SwiftUI

/// The agent's words as Kit splits them: each run of prose, headings and lists between code blocks and tables one
/// selectable text held to a reading width (`ReplyText`), fenced code kept exactly, and tables across the pane.
struct Prose: View {
    let text: String
    let isInterrupted: Bool
    var textColor: Color = Theme.text
    var recipient: String?
    /// The session's folder when it runs on this Mac (`replyFolder`): file links open from there.
    @Environment(\.replyFolder) private var folder

    /// The longest a line of prose runs (about 85 characters), so a wide pane still reads as a column. Tables and code
    /// take the pane.
    static var measure: CGFloat { Theme.size(640) }
    static let size = CGFloat(TypographyPreferences.defaultReadingSize)
    /// Between the words and a quote, a rule, a table or a code block.
    static var gap: CGFloat { Theme.size(14) }
    /// The line box of every paragraph and list item, in whole points so the lines stand evenly: 21 at size 13.
    static func line(_ size: CGFloat) -> CGFloat { (size * 1.6).rounded() }
    /// The room added between Inter's letters, which are tall for their spacing.
    static func tracking(_ size: CGFloat) -> CGFloat { size * 0.01 }

    /// What a reply is drawn as: the words between code blocks and tables as one text, and each of those.
    enum Flow {
        case words([AgentProse.Segment])
        case quote(String)
        case rule
        case code(String)
        case table(MarkdownTable)

        static func of(_ segments: [AgentProse.Segment]) -> [Flow] {
            var flows: [Flow] = [], words: [AgentProse.Segment] = []
            func flush() {
                if !words.isEmpty { flows.append(.words(words)); words.removeAll() }
            }
            for segment in segments {
                switch segment {
                case .code(let code):
                    flush()
                    flows.append(.code(code))
                case .table(let table):
                    flush()
                    flows.append(.table(table))
                case .prose(let text):
                    var paragraph: [Substring] = []
                    var quote: [Substring] = []
                    func finishParagraph() {
                        let text = paragraph.joined(separator: "\n")
                        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { words.append(.prose(text)) }
                        paragraph.removeAll()
                    }
                    func finishQuote() {
                        if !quote.isEmpty {
                            flows.append(.quote(quote.joined(separator: "\n")))
                            quote.removeAll()
                        }
                    }
                    for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
                        if let mark = line.prefixMatch(of: /^ {0,3}>[ \t]?/) {
                            finishParagraph()
                            flush()
                            quote.append(line[mark.range.upperBound...])
                        } else {
                            finishQuote()
                            if line.wholeMatch(of: /^ {0,3}(?:(?:-[ \t]*){3,}|(?:\*[ \t]*){3,}|(?:_[ \t]*){3,})$/) != nil {
                                finishParagraph()
                                flush()
                                flows.append(.rule)
                            } else {
                                paragraph.append(line)
                            }
                        }
                    }
                    finishQuote()
                    finishParagraph()
                case .heading, .list:
                    words.append(segment)
                }
            }
            flush()
            return flows
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Self.gap) {
            ForEach(Array(Flow.of(AgentProse.segments(text)).enumerated()), id: \.offset) { _, flow in
                switch flow {
                case .words(let segments):
                    let words = Self.flow(segments, fileLinks: folder != nil, color: textColor)
                    ReplyText(string: words, folder: folder, recipient: recipient)
                        .frame(maxWidth: Self.measure, alignment: .leading)
                case .rule:
                    Rectangle().fill(Theme.hairline).frame(height: 1).accessibilityHidden(true)
                case .quote(let quote):
                    Prose(text: quote, isInterrupted: false, textColor: Theme.text2, recipient: recipient)
                        .padding(.leading, Theme.size(10))
                        .overlay(alignment: .leading) { Rectangle().fill(Theme.strongRule).frame(width: Theme.size(2)) }
                case .code(let code):
                    CodeBlock(text: code)
                case .table(let table):
                    TableBlock(table: table).textSelection(.enabled)
                }
            }
            if isInterrupted {
                Text(SessionWords.interrupted).font(Theme.ui(12)).foregroundStyle(Theme.text3)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Each paragraph has a full line box, including its last line, and stands `top` below the one before it.
    @MainActor
    static func flow(_ segments: [AgentProse.Segment], fileLinks: Bool, color: Color = Theme.text) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let layout = NSLayoutManager()
        func add(_ words: NSAttributedString, face: NSFont, style: NSMutableParagraphStyle, top: CGFloat) {
            guard words.length > 0 else { return }
            let follows = out.length > 0
            if follows {
                out.append(NSAttributedString(string: "\n", attributes: [.font: face]))
            }
            let paragraph = NSMutableAttributedString(attributedString: words)
            let range = NSRange(location: 0, length: paragraph.length)
            style.minimumLineHeight = line(face.pointSize)
            paragraph.addAttribute(.paragraphStyle, value: style.copy(), range: range)
            // TextKit adds leading above the baseline. Share it between the two sides of the glyphs.
            let lift = max(0, style.minimumLineHeight - layout.defaultLineHeight(for: face)) / 2
            paragraph.addAttribute(.baselineOffset, value: lift, range: range)
            if follows {
                style.paragraphSpacingBefore = Theme.size(top)
                let first = (paragraph.string as NSString).paragraphRange(for: NSRange(location: 0, length: 0))
                paragraph.addAttribute(.paragraphStyle, value: style.copy(), range: first)
            }
            out.append(paragraph)
        }
        for segment in segments {
            switch segment {
            case .prose(let words):
                let paragraphs = trimmingBlankEdges(words).split(separator: /\n(?:[ \t]*\n)+/)
                for words in paragraphs {
                    add(inline(String(words), size: size, fileLinks: fileLinks, color: color), face: font(size),
                        style: NSMutableParagraphStyle(), top: 10)
                }
            case .heading(let words):
                add(inline(words, size: 14, weight: .semibold, fileLinks: fileLinks, color: color), face: font(14, .semibold),
                    style: NSMutableParagraphStyle(), top: 12)
            case .list(let list):
                let markers = list.items.map { $0.glyph ?? ($0.marker == .task(done: true) ? "☑" : "☐") }
                // One step for the whole list, as wide as its widest marker needs: "10." stands clear of its words too.
                let widest = markers.map { ($0 as NSString).size(withAttributes: [.font: font(size)]).width }.max() ?? 0
                let step = max(Theme.size(18), ceil(widest + Theme.size(5)))
                var depth: Int?
                for (item, marker) in zip(list.items, markers) {
                    let indent = CGFloat(item.depth) * step
                    let line = NSMutableAttributedString(
                        string: marker + "\t", attributes: [.font: font(size), .foregroundColor: NSColor(Theme.text3)])
                    line.append(inline(item.text, size: size, fileLinks: fileLinks, color: color))
                    let style = NSMutableParagraphStyle()
                    style.firstLineHeadIndent = indent
                    style.headIndent = indent + step
                    style.tabStops = [NSTextTab(textAlignment: .left, location: style.headIndent)]
                    // Items stand close; a list, and one inside it, stands off as a paragraph does.
                    add(line, face: font(size), style: style, top: item.depth == depth ? 3 : 10)
                    depth = item.depth
                }
            case .code, .table:
                break
            }
        }
        return out
    }

    /// The reading face at `size`, offset by the reader's Reading size, as `Theme.reading`.
    @MainActor
    static func font(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont {
        Theme.uiFont(max(10, size + Theme.typography.readingDelta), weight)
    }

    /// Kit's inline Markdown in AppKit's attributes: bold, italic, `code` in the code face a step smaller on a faint
    /// ground, struck text, and links (drawn by the text's `linkTextAttributes`).
    @MainActor
    static func inline(
        _ words: String, size: CGFloat, weight: NSFont.Weight = .regular, fileLinks: Bool, color: Color
    ) -> NSAttributedString {
        let string = AgentProse.inline(words, fileLinks: fileLinks)
        let out = NSMutableAttributedString()
        var previousWasCode = false
        func padEnd() {
            guard out.length > 0 else { return }
            let last = (out.string as NSString).rangeOfComposedCharacterSequence(at: out.length - 1)
            out.addAttribute(.kern, value: Theme.size(3), range: last)
        }
        for run in string.runs {
            let intent = run.inlinePresentationIntent ?? []
            var face = font(size, intent.contains(.stronglyEmphasized) ? .semibold : weight)
            if intent.contains(.emphasized) { face = NSFontManager.shared.convert(face, toHaveTrait: .italicFontMask) }
            var attributes: [NSAttributedString.Key: Any] = [
                .font: face, .foregroundColor: NSColor(color), .kern: tracking(face.pointSize),
            ]
            let isCode = intent.contains(.code)
            if isCode != previousWasCode { padEnd() }
            previousWasCode = isCode
            if isCode {
                attributes[.font] = Theme.monoFont(max(9, size - 1.5 + Theme.typography.codeDelta))
                attributes[.kern] = nil
                attributes[ReplyLayout.codeGround] = NSColor(Theme.codeGround)
            }
            if intent.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if let link = run.link { attributes[.link] = link }
            out.append(NSAttributedString(string: String(string[run.range].characters), attributes: attributes))
        }
        if previousWasCode { padEnd() }
        return out
    }

    /// A prose run without the blank lines at its two ends: the gap between blocks is the stack's, never a blank line
    /// drawn on top of it. Kit never emits a run that is only whitespace.
    static func trimmingBlankEdges(_ words: String) -> String {
        var lines = words.split(separator: "\n", omittingEmptySubsequences: false)
        while let first = lines.first, first.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeFirst() }
        while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeLast() }
        return lines.joined(separator: "\n")
    }

    /// Kit's inline Markdown as the Mac sets it beside text of `size`: `code` in the code face a step smaller on a
    /// faint ground, so it sits in the line; a link underlined in the active link colour.
    @MainActor
    static func inline(_ words: String, size: CGFloat) -> AttributedString {
        var string = AgentProse.inline(words)
        for run in string.runs {
            if run[AttributeScopes.FoundationAttributes.InlinePresentationIntentAttribute.self]?.contains(.code) == true {
                string[run.range][AttributeScopes.SwiftUIAttributes.FontAttribute.self] = Theme.code(size - 1.5)
                string[run.range][AttributeScopes.SwiftUIAttributes.BackgroundColorAttribute.self] = Theme.codeGround
            }
            if run[AttributeScopes.FoundationAttributes.LinkAttribute.self] != nil {
                string[run.range][AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = Theme.link
                string[run.range][AttributeScopes.SwiftUIAttributes.UnderlineStyleAttribute.self] = .single
            }
        }
        return string
    }
}

/// Text that must keep its lines: code, a command's output, a tool's input. Drawn `displaySafe`, as the prose around
/// it is: the characters that reorder a line would otherwise draw different code from what the bytes say. Its Copy
/// takes the text as it came, not as drawn.
struct CodeBlock: View {
    let text: String

    var body: some View {
        Text(text.displaySafe)
            .font(Theme.code(12))
            .foregroundStyle(Theme.text)
            .lineSpacing(Theme.size(2))
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .padding([.vertical, .leading], Theme.size(12))
            .padding(.trailing, CopyButton.slot)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.code, in: RoundedRectangle(cornerRadius: Theme.size(8)))
            .overlay(RoundedRectangle(cornerRadius: Theme.size(8)).strokeBorder(Theme.hairline))
            .overlay(alignment: .trailing) { CopyButton(text: text, id: "conversation.code.copy") }
    }
}

/// A table across the pane: a bold header, a rule under it and a quiet one under every row, each cell at its row's
/// first line. A column whose cells are all short is set at its own width and the long ones share the rest; a table
/// that cannot fit the pane that way pans sideways inside itself, each long cell capped (Kit's `WidthCap`), with its
/// scroll bar shown. The wheel's vertical turns over it scroll the conversation (`PanningTable`).
private struct TableBlock: View {
    let table: MarkdownTable
    @Environment(\.replyFolder) private var folder

    static let size: CGFloat = 12.5
    /// A column whose longest cell is this many characters or fewer is set at its own width.
    static let short = 24
    /// The least a long column needs before the table pans instead: about 25 characters a line.
    static var longMinimum: CGFloat { Theme.size(160) }
    /// The widest a long cell grows in a table that pans.
    static var cellCap: CGFloat { Theme.size(360) }
    static var padding: CGFloat { Theme.size(12) }

    var body: some View {
        // The first that fits: short columns at their own widths, the long ones sharing the pane; else the table at
        // its own width, panning.
        ViewThatFits(in: .horizontal) {
            grid(sized: true)
                .frame(minWidth: needed, idealWidth: needed, maxWidth: .infinity, alignment: .leading)
            PanningTable(
                content: grid(sized: false).fixedSize(),
                isDark: AppearanceStore.shared.activeIsDark,
                increasedContrast: AppearanceStore.shared.effectiveIncreasedContrast
            )
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(AgentProse.tableSummary(table))
    }

    private func column(_ index: Int) -> [String] {
        [table.headers[index]] + table.rows.map { $0[index] }
    }

    private func plain(_ cell: String) -> String { String(AgentProse.inline(cell).characters) }

    private var shortColumns: Set<Int> {
        Set(table.headers.indices.filter { column($0).allSatisfy { plain($0).count <= Self.short } })
    }

    /// The width the table needs to fit without panning: short columns at their widest cell, long ones at their
    /// minimum, and the padding between.
    private var needed: CGFloat {
        let short = shortColumns
        return table.headers.indices.reduce(0) { sum, index in
            let width = short.contains(index) ? column(index).map(Self.width).max() ?? 0 : Self.longMinimum
            return sum + width + (index == 0 ? 0 : Self.padding) + Self.padding
        }
    }

    /// A cell's width on one line, each run in the face it draws in (`code` in the code face), at the header's weight
    /// so the estimate errs wide.
    @MainActor
    private static func width(_ cell: String) -> CGFloat {
        ceil(Prose.inline(cell, size: size, weight: .semibold, fileLinks: false, color: Theme.text).size().width)
    }

    private func grid(sized: Bool) -> some View {
        let short = shortColumns
        return Grid(alignment: .topLeading, horizontalSpacing: 0, verticalSpacing: 0) {
            GridRow {
                ForEach(table.headers.indices, id: \.self) { index in
                    cell(table.headers[index], column: index, header: true, short: short, sized: sized)
                        .gridColumnAlignment(Self.alignment(table.alignments[index]))
                }
            }
            rule(strong: true)
            ForEach(table.rows.indices, id: \.self) { row in
                if row > 0 { rule(strong: false) }
                GridRow {
                    ForEach(table.rows[row].indices, id: \.self) { index in
                        cell(table.rows[row][index], column: index, header: false, short: short, sized: sized)
                    }
                }
            }
        }
    }

    private func rule(strong: Bool) -> some View {
        Rectangle().fill(strong ? Theme.strongRule : Theme.hairline).frame(height: 1).gridCellUnsizedAxes(.horizontal)
    }

    private func cell(
        _ words: String, column: Int, header: Bool, short: Set<Int>, sized: Bool
    ) -> some View {
        let content = Prose.inline(words, size: Self.size, weight: header ? .semibold : .regular,
                                   fileLinks: folder != nil, color: Theme.text)
        let style = NSMutableParagraphStyle()
        style.lineSpacing = Theme.size(3.5)
        style.alignment = Self.textAlignment(table.alignments[column])
        let string = NSMutableAttributedString(attributedString: content)
        string.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: string.length))
        let text = ReplyText(string: string, folder: folder, idealWidth: ceil(content.size().width))
        return Group {
            if short.contains(column) {
                text.fixedSize(horizontal: true, vertical: false)
            } else if sized {
                text.fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: Alignment(horizontal: Self.alignment(table.alignments[column]), vertical: .top))
            } else {
                WidthCap(cap: Self.cellCap) { text.fixedSize(horizontal: false, vertical: true) }
            }
        }
        .padding(.vertical, Theme.size(7))
        .padding(.leading, column == 0 ? 0 : Self.padding)
        .padding(.trailing, Self.padding)
    }

    static func alignment(_ alignment: MarkdownTable.Alignment) -> HorizontalAlignment {
        switch alignment {
        case .leading: .leading
        case .center: .center
        case .trailing: .trailing
        }
    }

    static func textAlignment(_ alignment: MarkdownTable.Alignment) -> NSTextAlignment {
        switch alignment {
        case .leading: .left
        case .center: .center
        case .trailing: .right
        }
    }
}

/// A table too wide for the pane, panning inside an AppKit scroll view with its horizontal scroll bar always shown.
/// Its height is the table's own (the hosting view's fitting height at the table's width) plus the bar's, so the
/// conversation measures the row from the grid, never from the scroll view's frame.
private struct PanningTable<Content: View>: NSViewRepresentable {
    let content: Content
    let isDark: Bool
    let increasedContrast: Bool

    final class Coordinator {
        var lastAppearance: (isDark: Bool, increasedContrast: Bool)?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WheelPassingScrollView {
        let scroll = WheelPassingScrollView()
        scroll.hasHorizontalScroller = true
        scroll.hasVerticalScroller = false
        scroll.scrollerStyle = .legacy
        scroll.autohidesScrollers = false
        scroll.verticalScrollElasticity = .none
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.appearance = NSAppearance(named: Theme.appearanceName(isDark: isDark, increasedContrast: increasedContrast))
        let host = NSHostingView(rootView: ThemeRoot(content: content))
        host.setFrameSize(host.fittingSize)
        scroll.documentView = host
        context.coordinator.lastAppearance = (isDark, increasedContrast)
        return scroll
    }

    func updateNSView(_ scroll: WheelPassingScrollView, context: Context) {
        if context.coordinator.lastAppearance?.isDark != isDark
            || context.coordinator.lastAppearance?.increasedContrast != increasedContrast
        {
            context.coordinator.lastAppearance = (isDark, increasedContrast)
            scroll.appearance = NSAppearance(named: Theme.appearanceName(isDark: isDark, increasedContrast: increasedContrast))
        }
        guard let host = scroll.documentView as? NSHostingView<ThemeRoot<Content>> else { return }
        host.rootView = ThemeRoot(content: content)
        host.setFrameSize(host.fittingSize)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView scroll: WheelPassingScrollView, context: Context) -> CGSize? {
        guard let host = scroll.documentView as? NSHostingView<ThemeRoot<Content>> else { return nil }
        let table = host.fittingSize
        let bar = NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
        return CGSize(width: min(proposal.width ?? table.width, table.width), height: table.height + bar)
    }
}

/// A scroll view that pans sideways and hands a wheel's mostly-vertical turns to the views around it, so the
/// conversation under the pointer keeps scrolling. A trackpad gesture's direction is decided once, on its first event
/// that moves, and the gesture and its momentum all go that way, so neither scroll view sees half a gesture; a wheel
/// click, which has no phase, is judged on its own.
final class WheelPassingScrollView: NSScrollView {
    /// Whether the gesture under way goes to the conversation; nil until its first event that moves.
    private var passesGesture: Bool?

    override func scrollWheel(with event: NSEvent) {
        let dx = abs(event.scrollingDeltaX)
        let dy = abs(event.scrollingDeltaY)
        let phased = event.phase != [] || event.momentumPhase != []
        if event.phase == .mayBegin || event.phase == .began { passesGesture = nil }
        if phased, passesGesture == nil, dx > 0 || dy > 0 {
            passesGesture = dy > dx
        }
        let passes = phased ? passesGesture ?? (dy > dx) : dy > dx
        if passes {
            nextResponder?.scrollWheel(with: event)
        } else {
            super.scrollWheel(with: event)
        }
    }
}
