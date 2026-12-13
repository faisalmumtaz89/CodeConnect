import CodeConnectKit
import SwiftUI

// What an opened call shows under its line on the iPhone. Kit builds the lines, the footer and the raw input once, when
// the call is opened (`ToolDetail`, held by its `CallLine`); these views only draw them, in the colours of
// `ToolCallTokens`.

/// The detail of the call a `CallLine` has opened, built when the call first draws open and again only when the call
/// itself changed.
@MainActor final class HeldDetail {
    private var held: (tool: ToolItem, detail: ToolDetail)?

    func detail(of tool: ToolItem) -> ToolDetail {
        if let held, held.tool == tool { return held.detail }
        let detail = ToolDetail(tool)
        held = (tool, detail)
        return detail
    }
}

/// An opened call's detail: its lines in a box on the detail ground, indented 24, then its footer with "Raw input ›"
/// last. Code is never wrapped; a line too long for the box fades over its last 24 pt, and the box scrolls nothing
/// sideways. The first 40 lines are drawn, then "Show N more lines ›", which opens them all in a full-screen sheet.
/// "Raw input ›" draws the call's input in place of the lines, capped the same way.
struct CallDetail: View {
    let line: ToolLine
    let detail: ToolDetail
    let id: String
    @Environment(\.colorScheme) private var scheme
    @Environment(\.tailWatch) private var tailWatch
    @State private var showsRaw = false
    @State private var showsSheet = false
    @ScaledMetric(relativeTo: .footnote) private var word: CGFloat = 13

    private var ink: Ink { Ink(isDark: scheme == .dark) }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12)
        VStack(alignment: .leading, spacing: 0) {
            if showsRaw, let raw = detail.rawInput {
                RawInput(text: raw, id: id) { showsSheet = true }
            } else {
                if !detail.body.isEmpty {
                    DetailLines(lines: detail.body, call: line, id: id, inSheet: false)
                    if let more = detail.showMore { ShowMoreLines(words: more, id: id) { showsSheet = true } }
                }
                if detail.isCutShort {
                    Text(SessionWords.cutShort).font(CC.type.footnote.font(ofSize: word)).foregroundStyle(ink.t3)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 12).padding(.top, 8)
                }
                footer
            }
        }
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ink.ground, in: shape)
        .overlay(shape.strokeBorder(ink.hair, lineWidth: 1))
        .clipShape(shape)
        .padding(.top, 2).padding(.bottom, 8).padding(.leading, 24)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("session.detail.\(id)")
        .sheet(isPresented: $showsSheet) {
            CallSheet(line: line, detail: detail, id: id, showsRaw: showsRaw).ccTallSheet()
        }
    }

    /// The folder, exit code or status the line does not say, a subagent's time, and "Raw input ›" last, under a hair
    /// when lines stand above.
    @ViewBuilder private var footer: some View {
        let words = [detail.footer, line.kind == .subagent ? detail.time : nil].compactMap { $0 }
            .joined(separator: " \u{00B7} ")
        if !words.isEmpty || detail.rawInput != nil {
            let hasLines = !detail.body.isEmpty || detail.isCutShort
            VStack(alignment: .leading, spacing: 0) {
                if hasLines { ink.hair.frame(height: 1).padding(.horizontal, 12).padding(.top, 8) }
                HStack(spacing: 10) {
                    Text(words).font(CC.type.footnote.font(ofSize: word)).foregroundStyle(ink.t3)
                        .ccFade()
                    Spacer(minLength: 0)
                    if detail.rawInput != nil {
                        Button {
                            CCHaptic.light.fire()
                            tailWatch?.open()
                            showsRaw = true
                        } label: {
                            Text("Raw input \u{203A}").font(CC.type.footnote.font(ofSize: word)).foregroundStyle(ink.t2)
                                .ccHitTarget(minWidth: 0)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Raw input")
                        .accessibilityIdentifier("session.detail.raw.\(id)")
                    }
                }
                .padding(.horizontal, 12)
            }
        }
    }
}

/// "Show N more lines ›", a control of its own under the lines it follows.
private struct ShowMoreLines: View {
    let words: String
    let id: String
    let open: () -> Void
    @Environment(\.colorScheme) private var scheme
    @ScaledMetric(relativeTo: .footnote) private var word: CGFloat = 13

    var body: some View {
        Button {
            CCHaptic.light.fire()
            open()
        } label: {
            Text("\(words) \u{203A}").font(CC.type.footnote.font(ofSize: word))
                .foregroundStyle(Ink(isDark: scheme == .dark).t2)
                .frame(minHeight: CC.size.hitTarget, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(words)
        .accessibilityIdentifier("session.detail.more.\(id)")
        .padding(.horizontal, 12)
    }
}

/// A call's input as JSON under its own heading: the first 40 lines, then "Show N more lines ›".
struct RawInput: View {
    let text: String
    let id: String
    let open: () -> Void
    @Environment(\.colorScheme) private var scheme
    @ScaledMetric(relativeTo: .footnote) private var word: CGFloat = 13

    private var ink: Ink { Ink(isDark: scheme == .dark) }

    var body: some View {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        VStack(alignment: .leading, spacing: 0) {
            Text("Raw input").font(CC.type.footnote.font(ofSize: word)).foregroundStyle(ink.t3)
                .padding(.horizontal, 12).padding(.bottom, 4)
            Text(lines.prefix(FoldWords.lineLimit).joined(separator: "\n"))
                .font(CC.type.footnote.monospaced().font(ofSize: 12.5)).foregroundStyle(ink.t2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .accessibilityIdentifier("session.detail.rawText.\(id)")
            if lines.count > FoldWords.lineLimit {
                ShowMoreLines(words: SessionWords.showMoreLines(lines.count - FoldWords.lineLimit), id: id, open: open)
            }
        }
    }
}

/// The full-screen sheet of "Show N more lines ›": every line of the call, or of its raw input when that is what the box
/// draws, never cut, scrolling both ways, under the file's name, its counts and "Done".
struct CallSheet: View {
    let line: ToolLine
    let detail: ToolDetail
    let id: String
    var showsRaw = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @ScaledMetric(relativeTo: .callout) private var title: CGFloat = 14
    @ScaledMetric(relativeTo: .footnote) private var counts: CGFloat = 13

    private var ink: Ink { Ink(isDark: scheme == .dark) }

    var body: some View {
        VStack(spacing: 0) {
            Capsule().fill(ink.t3.opacity(0.5)).frame(width: 36, height: 5).padding(.top, 6)
                .accessibilityHidden(true)
            header
            ink.hair.frame(height: 1)
            GeometryReader { box in
                ScrollView([.horizontal, .vertical]) {
                    Group {
                        if showsRaw, let raw = detail.rawInput {
                            Text(raw).font(CC.type.footnote.monospaced().font(ofSize: 12.5)).foregroundStyle(ink.t2)
                                .fixedSize().padding(.horizontal, 12)
                                .accessibilityIdentifier("session.detail.rawText.\(id)")
                        } else {
                            DetailLines(lines: detail.all, call: line, id: id, inSheet: true)
                        }
                    }
                    .padding(.vertical, 10)
                    .frame(minWidth: box.size.width, alignment: .leading)
                }
            }
            .background(Color(uiColor: .systemBackground))
            .accessibilityIdentifier("session.detail.sheet.lines.\(id)")
        }
        .background(Color(uiColor: .secondarySystemBackground))
        .presentationBackground(Color(uiColor: .secondarySystemBackground))
        .presentationDragIndicator(.hidden)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("session.detail.sheet.\(id)")
    }

    private var header: some View {
        HStack(spacing: 8) {
            Group {
                if case .file(_, let name)? = line.target {
                    Text("\u{2066}\(name)\u{2069}").foregroundStyle(ink.link)
                } else {
                    Text(line.named ?? line.verb).foregroundStyle(ink.t1)
                }
            }
            .font(CC.type.footnote.monospaced().font(ofSize: title)).ccFade()
            if let added = line.addedWords { Text(added).foregroundStyle(ink.green) }
            if let removed = line.removedWords { Text(removed).foregroundStyle(ink.red) }
            Spacer(minLength: 0)
            Button {
                dismiss()
            } label: {
                Text("Done").font(CC.type.callout.weight(.semibold).font(ofSize: 16)).foregroundStyle(ink.t1)
                    .ccHitTarget(minWidth: CC.size.hitTarget)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("session.detail.sheet.done")
        }
        .font(CC.type.footnote.monospaced().font(ofSize: counts))
        .padding(.horizontal, 14)
        .frame(minHeight: CC.size.hitTarget)
    }
}

/// A call's lines, in the order and with the gaps its kind reads best in. Inline, a line of code fades where the box
/// cuts it and a line of output wraps; in the sheet no line is cut or wrapped.
private struct DetailLines: View {
    let lines: [ToolDetail.Line]
    let call: ToolLine
    let id: String
    let inSheet: Bool
    @Environment(\.colorScheme) private var scheme
    @ScaledMetric(relativeTo: .footnote) private var code: CGFloat = 12.5
    @ScaledMetric(relativeTo: .footnote) private var height: CGFloat = 18
    @ScaledMetric(relativeTo: .callout) private var words: CGFloat = 14.5

    private var ink: Ink { Ink(isDark: scheme == .dark) }
    private var mono: Font { CC.type.footnote.monospaced().font(ofSize: code) }

    var body: some View {
        let gutter = gutterWidth
        let result = lines.firstIndex { $0.kind == .heading && $0.text == ToolDetail.resultTitle }
        VStack(alignment: .leading, spacing: 0) {
            ForEach(lines.indices, id: \.self) { index in
                row(lines[index], gutter: gutter, inResult: result.map { index > $0 } ?? (call.kind != .mcp))
                    .padding(.top, gap(before: index))
            }
        }
    }

    /// The width of the line numbers' column, from the widest number: 24 pt where two or three digits fit.
    private var gutterWidth: CGFloat? {
        guard lines.contains(where: { $0.number != nil || [.context, .added, .removed].contains($0.kind) }) else {
            return nil
        }
        let digits = lines.compactMap(\.number).map { String($0).count }.max() ?? 0
        return max(24, CGFloat(digits) * code * 0.602)
    }

    /// The space a line keeps from the one above: a command's output from its command, a heading from the block above.
    private func gap(before index: Int) -> CGFloat {
        guard index > 0 else { return 0 }
        switch (lines[index - 1].kind, lines[index].kind) {
        case (.command, .plain): return 4
        case (.link, .heading): return 6
        case (_, .heading): return 8
        default: return 0
        }
    }

    @ViewBuilder private func row(_ line: ToolDetail.Line, gutter: CGFloat?, inResult: Bool) -> some View {
        switch line.kind {
        case .heading where call.kind == .webSearch:
            Text(line.text).font(CC.type.callout.font(ofSize: words)).foregroundStyle(ink.link)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
        case .heading:
            Text(line.text).font(CC.type.footnote.font(ofSize: 13)).foregroundStyle(ink.t3)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12).padding(.bottom, 4)
        case .link:
            fitted(Text(line.text).font(CC.type.footnote.monospaced().font(ofSize: 13)).foregroundStyle(ink.t3))
                .padding(.horizontal, 12).padding(.bottom, 6)
        case .plain where call.kind == .subagent:
            Text(line.text).font(CC.type.callout.font(ofSize: 15)).foregroundStyle(ink.t1).lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
        case .step(let step):
            PlanStep(step: step, text: line.text)
        case .command:
            fitted(Text("$ ").foregroundStyle(ink.t3) + Text(line.text).foregroundStyle(ink.t1))
                .frame(minHeight: height).padding(.horizontal, 12)
        default:
            codeRow(line, gutter: gutter, inResult: inResult)
        }
    }

    /// A diff's, a read's or an output's line: its new line number and +/- mark when the lines are numbered, on the
    /// fill an added or removed line has, across the box.
    private func codeRow(_ line: ToolDetail.Line, gutter: CGFloat?, inResult: Bool) -> some View {
        HStack(alignment: .top, spacing: 10) {
            if let gutter {
                Text(line.number.map(String.init) ?? "").font(mono).foregroundStyle(ink.t3)
                    .frame(width: gutter, alignment: .trailing)
                Text(mark(line.kind)).font(mono).foregroundStyle(line.kind == .added ? ink.green : ink.red)
                    .frame(width: 8)
            }
            content(line, inResult: inResult)
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, minHeight: height, alignment: .leading)
        .background(fill(line.kind), in: Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken(line))
    }

    @ViewBuilder private func content(_ line: ToolDetail.Line, inResult: Bool) -> some View {
        if let match = Self.match(line.text), call.kind == .search, call.state != .failed {
            fitted(Text(match.location).foregroundStyle(ink.link) + Text("  " + match.text).foregroundStyle(ink.t2))
        } else if wraps(line, inResult: inResult) {
            Text(line.text).font(mono).foregroundStyle(color(line.kind, inResult: inResult))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            fitted(Text(line.text).foregroundStyle(color(line.kind, inResult: inResult)))
        }
    }

    /// One line of code in the mono face that never wraps: faded over its last 24 pt where the box cuts it, whole where
    /// the sheet scrolls it.
    @ViewBuilder private func fitted(_ text: Text) -> some View {
        if inSheet {
            text.font(mono).lineLimit(1).fixedSize()
        } else {
            text.font(mono).lineLimit(1).ccFade()
        }
    }

    /// Output, a failure's error, an answer and a fetched excerpt are words that wrap in the box, as the board draws
    /// them; code, matches and the lines of a file or a request fade instead.
    private func wraps(_ line: ToolDetail.Line, inResult: Bool) -> Bool {
        guard !inSheet, line.kind == .plain else { return false }
        if call.state == .failed { return true }
        switch call.kind {
        case .command, .fetch, .other, .list: return true
        case .mcp: return inResult
        default: return false
        }
    }

    private func color(_ kind: ToolDetail.Line.Kind, inResult: Bool) -> Color {
        if call.state == .failed { return ink.red }
        switch kind {
        case .context, .added, .removed: return ink.t1
        default:
            switch call.kind {
            case .read: return ink.t1
            case .mcp: return inResult ? ink.t1 : ink.t2
            default: return ink.t2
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
        case .added: ink.addFill
        case .removed: ink.deleteFill
        default: .clear
        }
    }

    /// What VoiceOver reads for a line: the words, with "Added" or "Removed" before a changed line so colour is never
    /// alone.
    private func spoken(_ line: ToolDetail.Line) -> String {
        switch line.kind {
        case .added: "Added, \(line.text)"
        case .removed: "Removed, \(line.text)"
        default: line.text
        }
    }

    /// A search hit "path:line:text" as its place and its text; any other shape is drawn as it is.
    private static func match(_ text: String) -> (location: String, text: String)? {
        let parts = text.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3, !parts[0].isEmpty, !parts[0].contains(" "), Int(parts[1]) != nil else { return nil }
        return ("\(parts[0]):\(parts[1])", parts[2].trimmingCharacters(in: .whitespaces))
    }
}

/// One step of a plan: a check once done, the turning arc while in progress, an open circle before it, then its words,
/// in the second text colour once done and the first otherwise.
struct PlanStep: View {
    let step: ToolDetail.Line.Step
    let text: String
    @Environment(\.colorScheme) private var scheme
    @ScaledMetric(relativeTo: .callout) private var size: CGFloat = 15

    private var ink: Ink { Ink(isDark: scheme == .dark) }

    var body: some View {
        HStack(spacing: 8) {
            mark.frame(width: size, height: size)
            Text(text).font(CC.type.callout.font(ofSize: size)).foregroundStyle(step == .done ? ink.t2 : ink.t1).ccFade()
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, minHeight: size + 9, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(step.spoken), \(text)")
    }

    @ViewBuilder private var mark: some View {
        switch step {
        case .done: Image(systemName: "checkmark").font(.system(size: size * 0.8, weight: .semibold)).foregroundStyle(ink.t3)
        case .running: Spinner(size: size, color: ink.t2)
        case .open: Circle().strokeBorder(ink.t3, lineWidth: 1.3).padding(1)
        }
    }
}
