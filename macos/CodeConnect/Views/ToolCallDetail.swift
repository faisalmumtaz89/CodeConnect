import CodeConnectKit
import SwiftUI

// What an opened call shows under its line on the Mac. Kit builds the lines, the footer and the raw input once, when the
// call is opened (`ToolDetail`, held by `RowOpenings`); these views only draw them.

/// An opened call's detail: its lines in a box on the detail ground, indented 20, then its footer with "Raw input ›"
/// last. Code is never wrapped; a line too long for the box fades over its last 24 pt, and a drag selects and ⌘C copies
/// it whole (`CodeLines`). The first 40 lines are drawn, then "Show N more lines", which draws the rest in place. "Raw
/// input ›" draws the call's input in place of the lines.
struct CallDetail: View {
    let line: ToolLine
    let detail: ToolDetail
    let id: String
    let openings: RowOpenings
    @Environment(\.conversationTail) private var tail

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.size(8))
        VStack(alignment: .leading, spacing: 0) {
            if openings.raw, let raw = detail.rawInput {
                RawInput(text: raw, id: id, openings: openings, reveal: reveal)
            } else {
                if !detail.all.isEmpty {
                    DetailLines(lines: openings.allLines ? detail.all : detail.body, call: line)
                    if let more = detail.showMore, !openings.allLines {
                        MoreLines(words: more, id: id) { reveal(); openings.allLines = true }
                    }
                }
                if detail.isCutShort {
                    Text(SessionWords.cutShort).font(Theme.ui(11.5)).foregroundStyle(Ink.t3)
                        .padding(.horizontal, Theme.size(12)).padding(.top, Theme.size(8))
                }
                footer
            }
        }
        .padding(.vertical, Theme.size(10))
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Ink.ground, in: shape)
        .overlay(shape.strokeBorder(Ink.hair, lineWidth: 1))
        .clipShape(shape)
        .padding(.top, Theme.size(2)).padding(.bottom, Theme.size(8)).padding(.leading, Theme.size(20))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("session.tool.detail.\(id)")
    }

    /// The folder, exit code or status the line does not say, a subagent's time, and "Raw input ›" last; a hair above
    /// it when lines stand above.
    @ViewBuilder private var footer: some View {
        let words = [detail.footer, line.kind == .subagent ? detail.time : nil].compactMap { $0 }.joined(separator: " \u{00B7} ")
        if !words.isEmpty || detail.rawInput != nil {
            VStack(alignment: .leading, spacing: 0) {
                if hasLines { Ink.hair.frame(height: 1).padding(.horizontal, Theme.size(12)).padding(.top, Theme.size(8)) }
                HStack(spacing: Theme.size(10)) {
                    Text(words).font(Theme.ui(11)).foregroundStyle(Ink.t3).lineLimit(1).textSelection(.enabled)
                    Spacer(minLength: 0)
                    if detail.rawInput != nil {
                        Button { reveal(); openings.raw = true } label: {
                            Text("Raw input \u{203A}").font(Theme.ui(11)).foregroundStyle(Ink.t2)
                        }
                        .buttonStyle(.plain)
                        .pointerStyle(.link)
                        .accessibilityLabel("Raw input")
                        .accessibilityIdentifier("session.tool.raw.\(id)")
                    }
                }
                .padding(.horizontal, Theme.size(12))
                .padding(.top, hasLines ? Theme.size(8) : 0)
            }
        }
    }

    private var hasLines: Bool { !detail.all.isEmpty || detail.isCutShort }

    /// The reader chose to read more: the column stops following before the row grows.
    private func reveal() { tail?.leave() }
}

/// The control under the first 40 lines that draws the rest.
private struct MoreLines: View {
    let words: String
    let id: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text("\(words) \u{2193}").font(Theme.ui(11)).foregroundStyle(Ink.t2)
        }
        .buttonStyle(.plain)
        .pointerStyle(.link)
        .accessibilityLabel(words)
        .accessibilityIdentifier("session.tool.more.\(id)")
        .padding(.horizontal, Theme.size(12)).padding(.top, Theme.size(6))
    }
}

/// A call's input as JSON, under its own heading, capped as the lines are.
private struct RawInput: View {
    let text: String
    let id: String
    let openings: RowOpenings
    let reveal: () -> Void

    var body: some View {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        let shown = openings.allLines ? lines[...] : lines.prefix(FoldWords.lineLimit)
        Text("Raw input").font(Theme.ui(11)).foregroundStyle(Ink.t3)
            .padding(.horizontal, Theme.size(12)).padding(.bottom, Theme.size(4))
        CodeLines(
            rows: shown.map { CodeRow(spoken: String($0), plain: String($0), text: Text(String($0)), color: Ink.t2) },
            gutter: false)
        if lines.count > shown.count {
            MoreLines(words: SessionWords.showMoreLines(lines.count - shown.count), id: id) {
                reveal()
                openings.allLines = true
            }
        }
    }
}

/// One line of code or output as `CodeLines` draws it: its new line number and +/- mark when the lines are numbered, its
/// text in `color`, on the fill an added or removed line has.
private struct CodeRow {
    var number: Int?
    var mark = ""
    var markColor = Color.clear
    /// What VoiceOver reads, "Added: " or "Removed: " before a changed line's text, and `plain` what a copy holds.
    let spoken: String
    let plain: String
    let text: Text
    let color: Color
    var fill = Color.clear
}

/// A run of code or output lines drawn as one view of 17 pt lines instead of one view each, which a few thousand lines
/// would take seconds to lay out: never wrapped, and faded over the last 24 pt where the box cuts a line. VoiceOver reads
/// the lines as one text. A drag selects them and ⌘C copies them whole, as the lines were sent (`SelectableLines`).
private struct CodeLines: View {
    let rows: [CodeRow]
    let gutter: Bool

    private let height = Theme.size(17)
    private let edge = Theme.size(12)

    /// The number column is as wide as its widest number, so every line's text starts at one x.
    private var numberWidth: CGFloat {
        let widest = rows.compactMap(\.number).max().map { String($0).count } ?? 0
        let digit = NSAttributedString(string: "0", attributes: [.font: Theme.monoFont(11.5)]).size().width
        return max(Theme.size(24), CGFloat(widest) * digit)
    }

    /// Where a line's text starts: after the number and the mark when the lines are numbered.
    private var textLeft: CGFloat {
        gutter ? edge + numberWidth + Theme.size(10) + Theme.size(8) + Theme.size(10) : edge
    }

    var body: some View {
        let numberWidth = numberWidth, left = textLeft
        Canvas { context, size in
            for (index, row) in rows.enumerated() {
                let top = CGFloat(index) * height, middle = top + height / 2
                context.fill(Path(CGRect(x: 0, y: top, width: size.width, height: height)), with: .color(row.fill))
                if gutter {
                    context.draw(
                        context.resolve(Text(row.number.map(String.init) ?? "").font(Theme.mono(11.5)).foregroundStyle(Ink.t3)),
                        at: CGPoint(x: edge + numberWidth, y: middle), anchor: .trailing)
                    context.draw(
                        context.resolve(Text(row.mark).font(Theme.mono(11.5)).foregroundStyle(row.markColor)),
                        at: CGPoint(x: edge + numberWidth + Theme.size(10) + Theme.size(4), y: middle), anchor: .center)
                }
                let line = context.resolve(row.text.font(Theme.mono(11.5)).foregroundStyle(row.color))
                let room = CGRect(x: left, y: top, width: max(0, size.width - edge - left), height: height)
                if line.measure(in: CGSize(width: .infinity, height: height)).width > room.width + 0.5 {
                    context.drawLayer { layer in
                        layer.clip(to: Path(room))
                        layer.clipToLayer { mask in
                            mask.fill(Path(room), with: .linearGradient(
                                Gradient(stops: fadeStops(room: room.width, clearEnd: 0)),
                                startPoint: CGPoint(x: room.minX, y: 0), endPoint: CGPoint(x: room.maxX, y: 0)))
                        }
                        layer.draw(line, at: CGPoint(x: left, y: middle), anchor: .leading)
                    }
                } else {
                    context.draw(line, at: CGPoint(x: left, y: middle), anchor: .leading)
                }
            }
        }
        .allowsHitTesting(false)
        .background { SelectableLines(text: rows.map(\.plain).joined(separator: "\n"), left: left, lineHeight: height) }
        .frame(height: height * CGFloat(rows.count))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(rows.map(\.spoken).joined(separator: "\n"))
    }
}

/// The text of a run of lines under the canvas that draws it, for a drag to select and ⌘C to copy: the canvas fades a long
/// line where the box cuts it, so this holds the line whole and draws only the selection. Its lines are `lineHeight` tall,
/// never wrapped, and start at `left`, where the canvas draws its own; the box clips what lies past its edge.
private struct SelectableLines: NSViewRepresentable {
    let text: String
    let left: CGFloat
    let lineHeight: CGFloat

    func makeNSView(context: Context) -> NSTextView {
        let view = NSTextView(frame: .zero)
        view.isEditable = false
        view.isSelectable = true
        view.drawsBackground = false
        view.isHorizontallyResizable = false
        view.isVerticallyResizable = false
        view.clipsToBounds = true
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = false
        view.textContainer?.size = NSSize(width: 1_000_000, height: CGFloat.greatestFiniteMagnitude)
        view.setAccessibilityElement(false)
        return view
    }

    func updateNSView(_ view: NSTextView, context: Context) {
        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = lineHeight
        style.maximumLineHeight = lineHeight
        style.lineBreakMode = .byClipping
        let attributes: [NSAttributedString.Key: Any] = [
            .font: Theme.monoFont(11.5), .foregroundColor: NSColor.clear, .paragraphStyle: style,
        ]
        if view.string != text { view.textStorage?.setAttributedString(NSAttributedString(string: text, attributes: attributes)) }
        view.textContainerInset = NSSize(width: left, height: 0)
    }
}

/// One step of a plan: a check once done, the turning arc while in progress, an open circle before; a done step's words in
/// the second text colour, the others in the first.
private struct PlanStep: View {
    let step: ToolDetail.Line.Step
    let text: String

    var body: some View {
        HStack(spacing: Theme.size(8)) {
            mark.frame(width: Theme.size(12), height: Theme.size(12))
            Fading { Text(text).font(Theme.ui(12.5)).foregroundStyle(step == .done ? Ink.t2 : Ink.t1) }
        }
        .padding(.horizontal, Theme.size(12))
        .frame(maxWidth: .infinity, minHeight: Theme.size(23), maxHeight: Theme.size(23), alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(step.spoken), \(text)")
    }

    @ViewBuilder private var mark: some View {
        switch step {
        case .done: Image(systemName: "checkmark").font(.system(size: Theme.size(9), weight: .semibold)).foregroundStyle(Ink.t3)
        case .running: Spinner(size: Theme.size(12))
        case .open: Circle().strokeBorder(Ink.t3, lineWidth: Theme.size(1.3))
        }
    }
}

/// A call's lines, in the order and with the gaps its kind reads best in.
private struct DetailLines: View {
    let lines: [ToolDetail.Line]
    let call: ToolLine

    var body: some View {
        let gutter = lines.contains { $0.number != nil || [.context, .added, .removed].contains($0.kind) }
        let result = lines.firstIndex { $0.kind == .heading && $0.text == ToolDetail.resultTitle }
        VStack(alignment: .leading, spacing: 0) {
            ForEach(runs, id: \.lowerBound) { run in
                if isCode(lines[run.lowerBound]) {
                    CodeLines(rows: run.map { position in codeRow(lines[position], inResult: result.map { position > $0 } ?? true) }, gutter: gutter)
                        .padding(.top, gap(before: run.lowerBound))
                } else {
                    row(lines[run.lowerBound])
                        .padding(.top, gap(before: run.lowerBound))
                }
            }
        }
    }

    /// The lines in the order drawn: every run of code lines as one range, any other line alone.
    private var runs: [Range<Int>] {
        var runs: [Range<Int>] = []
        var start = 0
        while start < lines.count {
            var end = start + 1
            if isCode(lines[start]) {
                while end < lines.count, isCode(lines[end]) { end += 1 }
            }
            runs.append(start..<end)
            start = end
        }
        return runs
    }

    /// Whether the line is drawn as a line of code or output, as `row` does by default.
    private func isCode(_ line: ToolDetail.Line) -> Bool {
        switch line.kind {
        case .heading, .link, .step, .command: false
        case .plain: call.kind != .subagent
        default: true
        }
    }

    /// The space a line keeps from the one above: a command's output from its command, a heading from the block above.
    private func gap(before index: Int) -> CGFloat {
        guard index > 0 else { return 0 }
        switch (lines[index - 1].kind, lines[index].kind) {
        case (.command, .plain): return Theme.size(4)
        case (.link, .heading): return Theme.size(6)
        case (_, .heading): return Theme.size(8)
        default: return 0
        }
    }

    /// A line drawn on its own: a heading, a web address, a plan step, a command, or a subagent's answer (the one text that
    /// wraps). Every other line is code or output, drawn as a run by `CodeLines`.
    @ViewBuilder private func row(_ line: ToolDetail.Line) -> some View {
        switch line.kind {
        case .heading where call.kind == .webSearch:
            Text(line.text).font(Theme.ui(12)).foregroundStyle(Ink.link).lineLimit(1)
                .padding(.horizontal, Theme.size(12))
                .textSelection(.enabled)
        case .heading:
            Text(line.text).font(Theme.ui(11)).foregroundStyle(Ink.t3).lineLimit(1)
                .padding(.horizontal, Theme.size(12)).padding(.bottom, Theme.size(4))
        case .link:
            Text(line.text).font(Theme.mono(11)).foregroundStyle(Ink.t3).lineLimit(1)
                .padding(.horizontal, Theme.size(12)).padding(.bottom, Theme.size(6))
                .textSelection(.enabled)
        case .plain, .context, .added, .removed:
            Text(line.text).font(Theme.ui(12.5)).foregroundStyle(Ink.t1).lineSpacing(Theme.size(2.5))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Theme.size(12))
                .textSelection(.enabled)
        case .step(let step):
            PlanStep(step: step, text: line.text)
        case .command:
            CodeLines(
                rows: [CodeRow(
                    spoken: line.text, plain: "$ " + line.text,
                    text: Text("$ ").foregroundStyle(Ink.t3) + Text(line.text).foregroundStyle(Ink.t1), color: Ink.t1)],
                gutter: false)
        }
    }

    private func codeRow(_ line: ToolDetail.Line, inResult: Bool) -> CodeRow {
        let text: Text, color: Color, plain: String
        if let match = Self.match(line.text), call.kind == .search, call.state != .failed {
            text = Text(match.location).foregroundStyle(Ink.link) + Text("  " + match.text).foregroundStyle(Ink.t2)
            plain = match.location + "  " + match.text
            color = Ink.t2
        } else {
            text = Text(line.text)
            plain = line.text
            color = self.color(line.kind, inResult: inResult)
        }
        return CodeRow(
            number: line.number, mark: mark(line.kind), markColor: line.kind == .added ? Ink.green : Ink.red,
            spoken: spoken(line), plain: plain, text: text, color: color, fill: fill(line.kind))
    }

    /// The line as a screen reader says it, as a diff's line is said (`DiffLine`): whether it was added or removed, then
    /// its text.
    private func spoken(_ line: ToolDetail.Line) -> String {
        switch line.kind {
        case .added: "Added: \(line.text)"
        case .removed: "Removed: \(line.text)"
        default: line.text
        }
    }

    private func color(_ kind: ToolDetail.Line.Kind, inResult: Bool) -> Color {
        if call.state == .failed { return Ink.red }
        switch kind {
        case .context, .added, .removed: return Ink.t1
        default:
            switch call.kind {
            case .read: return Ink.t1
            case .mcp: return inResult ? Ink.t1 : Ink.t2
            default: return Ink.t2
            }
        }
    }

    private func mark(_ kind: ToolDetail.Line.Kind) -> String {
        switch kind {
        case .added: "+"
        case .removed: "-"
        default: ""
        }
    }

    private func fill(_ kind: ToolDetail.Line.Kind) -> Color {
        switch kind {
        case .added: Ink.addFill
        case .removed: Ink.deleteFill
        default: .clear
        }
    }

    /// A search hit "path:line:text" as its place and its text; any other shape is drawn as it is.
    private static func match(_ text: String) -> (location: String, text: String)? {
        let parts = text.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3, !parts[0].isEmpty, !parts[0].contains(" "), Int(parts[1]) != nil else { return nil }
        return ("\(parts[0]):\(parts[1])", parts[2].trimmingCharacters(in: .whitespaces))
    }
}
