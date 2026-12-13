import CodeConnectKit
import SwiftUI

// What an opened call shows under its line on the Mac. Kit builds the lines, the footer and the raw input once, when the
// call is opened (`ToolDetail`, held by `RowOpenings`); these views only draw them.

/// An opened call's detail: its lines in a box on the detail ground, indented 20, then its footer with "Raw input ›"
/// last. Code is never wrapped; a line too long for the box fades over its last 24 pt, so the lines cannot be selected
/// (selectable text ends in an ellipsis where it is cut); only a subagent's answer, which wraps, can. The first 40 lines
/// are drawn, then "Show N more lines", which draws the rest in place. "Raw input ›" draws the call's input in place of
/// the lines.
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
                    Text(words).font(Theme.ui(11)).foregroundStyle(Ink.t3).lineLimit(1)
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
        VStack(alignment: .leading, spacing: 0) {
            ForEach(shown.indices, id: \.self) { index in
                CodeText(Text(String(shown[index])), color: Ink.t2)
                    .frame(height: Theme.size(17)).padding(.horizontal, Theme.size(12))
            }
        }
        if lines.count > shown.count {
            MoreLines(words: SessionWords.showMoreLines(lines.count - shown.count), id: id) {
                reveal()
                openings.allLines = true
            }
        }
    }
}

/// One line of code or output in the mono face, on one line, faded over its last 24 pt where the box cuts it.
private struct CodeText: View {
    let text: Text
    let color: Color

    init(_ text: Text, color: Color) {
        self.text = text
        self.color = color
    }

    var body: some View {
        Fading(clearEnd: 0) { text.font(Theme.mono(11.5)).foregroundStyle(color) }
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
            ForEach(lines.indices, id: \.self) { index in
                row(lines[index], gutter: gutter, inResult: result.map { index > $0 } ?? true)
                    .padding(.top, gap(before: index))
            }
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

    @ViewBuilder private func row(_ line: ToolDetail.Line, gutter: Bool, inResult: Bool) -> some View {
        switch line.kind {
        case .heading where call.kind == .webSearch:
            Text(line.text).font(Theme.ui(12)).foregroundStyle(Ink.link).lineLimit(1)
                .padding(.horizontal, Theme.size(12))
        case .heading:
            Text(line.text).font(Theme.ui(11)).foregroundStyle(Ink.t3).lineLimit(1)
                .padding(.horizontal, Theme.size(12)).padding(.bottom, Theme.size(4))
        case .link:
            Text(line.text).font(Theme.mono(11)).foregroundStyle(Ink.t3).lineLimit(1)
                .padding(.horizontal, Theme.size(12)).padding(.bottom, Theme.size(6))
        case .plain where call.kind == .subagent:
            Text(line.text).font(Theme.ui(12.5)).foregroundStyle(Ink.t1).lineSpacing(Theme.size(2.5))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Theme.size(12))
                .textSelection(.enabled)
        case .step(let step):
            PlanStep(step: step, text: line.text)
        case .command:
            CodeText(Text("$ ").foregroundStyle(Ink.t3) + Text(line.text).foregroundStyle(Ink.t1), color: Ink.t1)
                .frame(height: Theme.size(17)).padding(.horizontal, Theme.size(12))
        default:
            codeRow(line, gutter: gutter, inResult: inResult)
        }
    }

    /// A diff's, a read's or an output's line: its new line number and +/- mark when the lines are numbered, on the
    /// fill an added or removed line has.
    private func codeRow(_ line: ToolDetail.Line, gutter: Bool, inResult: Bool) -> some View {
        HStack(spacing: Theme.size(10)) {
            if gutter {
                Text(line.number.map(String.init) ?? "").font(Theme.mono(11.5)).foregroundStyle(Ink.t3)
                    .frame(minWidth: Theme.size(24), alignment: .trailing).fixedSize()
                Text(mark(line.kind)).font(Theme.mono(11.5)).foregroundStyle(line.kind == .added ? Ink.green : Ink.red)
                    .frame(width: Theme.size(8))
            }
            content(line, inResult: inResult)
        }
        .padding(.horizontal, Theme.size(12))
        .frame(maxWidth: .infinity, minHeight: Theme.size(17), maxHeight: Theme.size(17), alignment: .leading)
        .background(fill(line.kind), in: Rectangle())
    }

    @ViewBuilder private func content(_ line: ToolDetail.Line, inResult: Bool) -> some View {
        if let match = Self.match(line.text), call.kind == .search, call.state != .failed {
            CodeText(Text(match.location).foregroundStyle(Ink.link) + Text("  " + match.text).foregroundStyle(Ink.t2), color: Ink.t2)
        } else {
            CodeText(Text(line.text), color: color(line.kind, inResult: inResult))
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
