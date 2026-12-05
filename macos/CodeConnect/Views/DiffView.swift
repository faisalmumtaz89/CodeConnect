import CodeConnectKit
import SwiftUI

/// One file's diff as Kit parses it (`UnifiedDiff.FileDiff`): its path and what happened to it, its lines added and
/// removed, then each hunk with added lines on green and removed ones on red, with old and new line numbers. Unchanged stretches Kit folds are one
/// line saying how many, which a click opens; this file's opened stretches stay open while it is shown, as the iPhone's
/// do. In a run's Changes tab each hunk's header carries the hunk's acts (`HunkActions`), as the iPhone's does. What it draws and speaks from the diff is `displaySafe`: a file's name, lines and hunk headers
/// come from the repository, and the characters that reorder a line would draw different code from what the bytes say.
struct FileDiffView: View {
    let file: UnifiedDiff.FileDiff
    /// The file as the wire named it, when that differs from the parsed header (a Codex card's change).
    var path: String?
    /// What the change is, when the wire said so (a Codex card's kind) rather than the parsed header.
    var status: UnifiedDiff.FileDiff.Status?
    /// The most diff lines to draw, counted as Kit's card budget counts them (every line of every hunk, folded or
    /// not, and never a hunk's header); the card counts the rest.
    var lineLimit: Int?
    /// Whether its lines show, where the list it stands in can fold it to its header (a run's Changes panel); with
    /// none, they always show (an approval card's diff).
    var expanded: Binding<Bool>?
    /// The daemon’s full file counts, including changes outside the captured patch.
    var listed: ChangedFile?
    /// The folded stretches opened here, by hunk and segment.
    @State private var opened: Set<String> = []
    /// What the hunks can do here: a run's Changes tab gives them; an approval card's diff has none.
    @Environment(HunkActions.self) private var actions: HunkActions?

    /// One drawn row: a hunk's header, a line, a folded stretch, or a note.
    private enum Row: Identifiable {
        case header(UnifiedDiff.Hunk, Int), line(UnifiedDiff.Line, Int), folded(count: Int, fold: String, Int)
        case note(String, Int)

        var id: Int {
            switch self {
            case .header(_, let id), .line(_, let id), .folded(_, _, let id), .note(_, let id): id
            }
        }
    }

    private var rows: [Row] {
        var rows: [Row] = []
        var left = lineLimit ?? Int.max
        for hunk in file.hunks where left > 0 {
            rows.append(.header(hunk, rows.count))
            for segment in hunk.segments where left > 0 {
                let fold = "\(hunk.id)#\(segment.id)"
                if segment.isFolded, !opened.contains(fold) {
                    rows.append(.folded(count: segment.lines.count, fold: fold, rows.count))
                    left -= segment.lines.count
                } else {
                    for line in segment.lines.prefix(left) { rows.append(.line(line, rows.count)) }
                    left -= min(left, segment.lines.count)
                }
            }
        }
        if left > 0 { for note in file.notes { rows.append(.note(note, rows.count)) } }
        return rows
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let expanded {
                let headerCorners = RectangleCornerRadii(
                    topLeading: 8, bottomLeading: expanded.wrappedValue ? 0 : 8,
                    bottomTrailing: expanded.wrappedValue ? 0 : 8, topTrailing: 8)
                Button { expanded.wrappedValue.toggle() } label: {
                    heading(mark: expanded.wrappedValue ? "chevron.down" : "chevron.right")
                        .contentShape(Rectangle())
                }
                .buttonStyle(.hover(corners: headerCorners, id: "changes.file.\(file.id).toggle"))
                .accessibilityIdentifier("changes.file.\(file.id).toggle")
            } else {
                heading(mark: "doc")
            }
            if expanded?.wrappedValue != false {
                Rectangle().fill(Theme.hairline).frame(height: 1)
                lines
            }
        }
        .padding(expanded == nil ? 0 : 1)
        .background(Theme.code, in: RoundedRectangle(cornerRadius: Theme.size(8)))
        .clipShape(RoundedRectangle(cornerRadius: Theme.size(8)))
        .overlay(RoundedRectangle(cornerRadius: Theme.size(8)).strokeBorder(Theme.hairline))
        #if DEBUG
            .onAppear {
                guard RenderWindow.foldsOpen else { return }
                for hunk in file.hunks {
                    for segment in hunk.segments where segment.isFolded { opened.insert("\(hunk.id)#\(segment.id)") }
                }
            }
        #endif
    }

    /// The file's path, what became of it and its lines, behind `mark`.
    private func heading(mark: String) -> some View {
        HStack(spacing: Theme.size(6)) {
            PanelGlyph(mark, size: mark == "doc" ? 11 : 8).foregroundStyle(Theme.text3).accessibilityHidden(true)
            Text((path ?? file.displayPath).displaySafe).font(Theme.mono(11.5)).fadingLine(start: true)
            if expanded == nil || (status ?? file.status) != .modified {
                Text((status ?? file.status).label).font(Theme.ui(11)).foregroundStyle(Theme.text3)
            }
            Spacer(minLength: Theme.size(8))
            LineDelta(added: listed?.added ?? UInt64(file.additions), removed: listed?.removed ?? UInt64(file.deletions))
        }
        .foregroundStyle(Theme.text2)
        .padding(.horizontal, Theme.size(12))
        .frame(height: Theme.size(expanded == nil ? 30 : 33))
        .background(expanded == nil ? .clear : Theme.text.opacity(0.02))
    }

    private var lines: some View {
        let rows = rows
        let lastNumber = rows.reduce(0) { highest, row in
            guard case .line(let line, _) = row else { return highest }
            return max(highest, line.oldNumber ?? 0, line.newNumber ?? 0)
        }
        let digits = max(4, String(lastNumber).count)
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(rows) { row in
                switch row {
                case .header(let hunk, _): header(hunk)
                case .line(let line, _):
                    if expanded == nil || line.kind != .context || !line.text.isEmpty {
                        DiffLine(line: line, digits: digits, inCard: expanded == nil)
                    }
                case .folded(let count, let fold, _): foldedRow(count: count, fold: fold)
                case .note(let text, _): quiet(text, mono: false)
                }
            }
        }
        .padding(.vertical, expanded == nil ? Theme.size(6) : 0)
        .textSelection(.enabled)
    }

    @ViewBuilder
    private func header(_ hunk: UnifiedDiff.Hunk) -> some View {
        if let actions {
            let id = HunkActions.id(file: file, hunk: hunk)
            HunkHeader(file: file, hunk: hunk, actions: actions)
            if actions.commenting == id { HunkCommentField(file: file, hunk: hunk, actions: actions) }
            if actions.sent == id {
                KitNote(text: ChangesWords.commentSent, tone: .success, id: "changes.comment.sent")
                    .padding(.horizontal, Theme.size(12))
                    .padding(.vertical, Theme.size(3))
            }
        } else {
            quiet(hunk.header, mono: true)
        }
    }

    private func foldedRow(count: Int, fold: String) -> some View {
        Button { opened.insert(fold) } label: {
            Text(ChangesWords.foldedLines(count)).font(Theme.mono(11)).foregroundStyle(Theme.text3)
                .padding(.horizontal, Theme.size(12))
                .padding(.vertical, Theme.size(3))
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.hover(radius: 0, id: "diff.fold"))
        .textSelection(.disabled)
        .accessibilityLabel(ChangesWords.foldedLinesSpoken(count))
        .accessibilityHint(ChangesWords.foldedLinesHint)
        .accessibilityIdentifier("diff.fold")
    }

    private func quiet(_ text: String, mono: Bool) -> some View {
        Text(text.displaySafe).font(mono ? Theme.code(11) : Theme.ui(11)).foregroundStyle(Theme.text3)
            .padding(.horizontal, Theme.size(12))
            .padding(.vertical, Theme.size(3))
    }
}

private struct DiffLine: View {
    let line: UnifiedDiff.Line
    let digits: Int
    let inCard: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: inCard ? Theme.size(8) : 0) {
            // A line number is a coordinate to look up, not a fact to read: the dimmest text, a point under the code.
            Text(verbatim: numbers).font(Theme.code(11).monospacedDigit()).foregroundStyle(Theme.text3)
                .fixedSize().accessibilityHidden(true)
            Text(mark).foregroundStyle(color).frame(width: Theme.size(inCard ? 8 : 26), alignment: inCard ? .leading : .center).accessibilityHidden(true)
            Text(verbatim: shown.isEmpty ? " " : shown).foregroundStyle(color)
                .lineSpacing(inCard ? 0 : Theme.size(5))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(Theme.code(inCard ? 12 : 11.5))
        .padding(.leading, Theme.size(12))
        .padding(.trailing, Theme.size(inCard ? 12 : 10))
        .padding(.vertical, Theme.size(inCard ? 1.5 : 2.5))
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(background, in: Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken)
    }

    private var shown: String { line.text.displaySafe }

    /// The line's old and new numbers, each right-aligned in at least four places, as the iPhone's gutter prints them; a side
    /// the line is not on is blank.
    private var numbers: String {
        func padded(_ number: Int?) -> String {
            let text = number.map(String.init) ?? ""
            return String(repeating: " ", count: max(0, digits - text.count)) + text
        }
        return "\(padded(line.oldNumber)) \(padded(line.newNumber))"
    }

    /// The line as a screen reader says it: whether it was added or removed, then its text.
    private var spoken: String {
        switch line.kind {
        case .addition: "Added: \(shown)"
        case .deletion: "Removed: \(shown)"
        case .context, .note: shown
        }
    }

    private var mark: String {
        switch line.kind {
        case .addition: "+"
        case .deletion: "−"
        case .context, .note: " "
        }
    }

    private var color: Color {
        switch line.kind {
        case .addition: Theme.palette.diffAddTextColor.color
        case .deletion: Theme.palette.diffRemoveTextColor.color
        case .context: Theme.text2
        case .note: Theme.text3
        }
    }

    private var background: Color {
        switch line.kind {
        case .addition: Theme.diffAddBg
        case .deletion: Theme.diffRemoveBg
        case .context, .note: .clear
        }
    }
}
