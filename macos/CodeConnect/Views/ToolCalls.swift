import AppKit
import CodeConnectKit
import SwiftUI

// A tool call as the Mac conversation draws it: one quiet line per call (`CallLine`), the run of calls folded into its
// sentence (`GroupLine`) with the row that widens its list (`WindowLine`). Kit decides every word, count and state
// (`ToolLine`, `ConversationRows`); these views only draw them.

/// The colours of every tool-call view, the boards' own; the app's themes do not tint these lines, only its dark or light
/// reaches them.
@MainActor enum Ink {
    private static func color(_ token: ToolCallToken) -> Color { token.color(isDark: Theme.palette.isDark) }
    static var t1: Color { color(ToolCallTokens.macText1) }
    static var t2: Color { color(ToolCallTokens.macText2) }
    static var t3: Color { color(ToolCallTokens.macText3) }
    static var link: Color { color(ToolCallTokens.link) }
    static var red: Color { color(ToolCallTokens.red) }
    static var green: Color { color(ToolCallTokens.green) }
    static var hair: Color { color(ToolCallTokens.detailHair) }
    static var ground: Color { color(ToolCallTokens.detailGround) }
    static var addFill: Color { color(ToolCallTokens.addFill) }
    static var deleteFill: Color { color(ToolCallTokens.deleteFill) }
    static var hover: Color { color(ToolCallTokens.hover) }
    static var pressed: Color { color(ToolCallTokens.pressed) }
}

/// Whether the pointer or the keyboard is on a line, which shows its chevron; set by `LineButtonStyle` for the label.
private extension EnvironmentValues {
    @Entry var lineIsActive = false
}

/// The look of every line that opens: a fill while the pointer is on it, a stronger one while pressed, a 2 pt ring in
/// the link colour while the keyboard is on it, and the pointing hand over the whole line.
private struct LineButtonStyle: ButtonStyle {
    var id: String

    func makeBody(configuration: Configuration) -> some View {
        Face(configuration: configuration, id: id)
    }

    private struct Face: View {
        let configuration: Configuration
        let id: String
        @State private var hovering = false
        @Environment(\.isFocused) private var isFocused

        var body: some View {
            let focused = isFocused || HoverButtonStyle.forcedState(id, "focused")
            let lit = hovering || HoverButtonStyle.forced(id)
            let pressed = configuration.isPressed || HoverButtonStyle.forcedState(id, "pressed")
            let plate = RoundedRectangle(cornerRadius: Theme.size(6))
            configuration.label
                .environment(\.lineIsActive, lit || focused)
                .background(pressed ? Ink.pressed : lit ? Ink.hover : .clear, in: plate)
                .overlay { if focused { plate.strokeBorder(Ink.link, lineWidth: Theme.size(ToolCallTokens.focusRingWidth)) } }
                .contentShape(plate)
                .onHover { hovering = $0 }
                .pointerStyle(.link)
        }
    }
}

// MARK: Marks and motion

/// The turning arc of a call at work: a quarter of a ring turning once each 0.9 s, drawn and moved by Core Animation so
/// the row is never redrawn for it, and gone with the row when it leaves the screen; a still half ring under Reduce
/// Motion.
struct Spinner: NSViewRepresentable {
    var size: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeNSView(context: Context) -> SpinnerView { SpinnerView() }

    func updateNSView(_ view: SpinnerView, context: Context) {
        view.set(color: NSColor(Ink.t2), line: Theme.size(1.6), still: reduceMotion)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: SpinnerView, context: Context) -> CGSize? {
        CGSize(width: size, height: size)
    }

    final class SpinnerView: NSView {
        private let track = CAShapeLayer()
        private let arc = CAShapeLayer()

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            for ring in [track, arc] {
                ring.fillColor = nil
                ring.lineCap = .round
                layer?.addSublayer(ring)
            }
        }

        required init?(coder: NSCoder) { nil }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func layout() {
            super.layout()
            let ring = bounds.insetBy(dx: bounds.width * 0.15, dy: bounds.height * 0.15)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for layer in [track, arc] {
                layer.frame = bounds
                layer.path = CGPath(ellipseIn: ring.offsetBy(dx: -bounds.minX, dy: -bounds.minY), transform: nil)
            }
            CATransaction.commit()
        }

        func set(color: NSColor, line: CGFloat, still: Bool) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            track.strokeColor = color.withAlphaComponent(0.25).cgColor
            arc.strokeColor = color.cgColor
            track.lineWidth = line
            arc.lineWidth = line
            arc.strokeEnd = still ? 0.5 : 0.25
            CATransaction.commit()
            if still {
                arc.removeAnimation(forKey: "turn")
            } else if arc.animation(forKey: "turn") == nil {
                let turn = CABasicAnimation(keyPath: "transform.rotation.z")
                turn.fromValue = 0
                turn.toValue = -2 * Double.pi
                turn.duration = 0.9
                turn.repeatCount = .infinity
                arc.add(turn, forKey: "turn")
            }
        }
    }
}

/// Words of the call at work, swept by the fleet's shimmer at the board's pace: one linear pass each 1.6 s while they
/// are on screen; with Reduce Motion they stay still, in the first text colour at weight 500. Words the line has no
/// room for fade over their last 24 pt.
private struct RunningWords: View {
    let text: String
    var font: Font
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ViewThatFits(in: .horizontal) {
            words
            words.frame(maxWidth: .infinity, alignment: .leading).clipped().mask(
                HStack(spacing: 0) {
                    Rectangle()
                    LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                        .frame(width: Theme.size(24))
                })
        }
    }

    private var words: some View {
        Shimmer(on: true, period: 1.6, linear: true, bright: Ink.t1) {
            Text(text).font(reduceMotion ? font.weight(.medium) : font).lineLimit(1).fixedSize()
        } base: {
            Ink.t2
        }
    }
}

/// A running call's time so far, "0:04": the one view of its line that draws the clock, once a second while it is on
/// screen, so a tick redraws these digits and nothing else. VoiceOver is told the time when the line is read, not each
/// second (`SpokenLabel`).
private struct LineTimer: View {
    let since: Date
    @State private var onScreen = false

    var body: some View {
        Group {
            if onScreen {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text(ToolLine.timer(since: since, now: context.date))
                }
            } else {
                Text(ToolLine.timer(since: since, now: .now))
            }
        }
        .font(Theme.mono(11))
        .foregroundStyle(Ink.t3)
        .monospacedDigit()
        .lineLimit(1)
        .onAppear { onScreen = true }
        .onDisappear { onScreen = false }
        .accessibilityHidden(true)
    }
}

/// What VoiceOver reads for a line (`ToolLine.spoken`), as of the moment it is read: a running line's label follows the
/// clock once a second, on a timeline of its own that sets the label and draws nothing; any other line's is made once.
private struct SpokenLabel: ViewModifier {
    let line: ToolLine

    func body(content: Content) -> some View {
        TimelineView(EverySecond(running: timed)) { context in
            content.accessibilityLabel(line.spoken(now: context.date))
        }
    }

    /// It runs, since a known time.
    private var timed: Bool {
        if case .running(_?) = line.state { true } else { false }
    }

    /// Now, then once a second while the line runs with a time to tell.
    private struct EverySecond: TimelineSchedule {
        let running: Bool

        func entries(from start: Date, mode: TimelineScheduleMode) -> AnyIterator<Date> {
            var next: Date? = start
            return AnyIterator {
                defer { next = running ? next?.addingTimeInterval(1) : nil }
                return next
            }
        }
    }
}

/// The fixed slot at a line's right edge, so costs and timers keep one edge whether or not a chevron shows.
private struct ChevronSlot: View {
    var symbol: String?
    @Environment(\.lineIsActive) private var active

    var body: some View {
        Image(systemName: symbol ?? "chevron.right")
            .font(.system(size: Theme.size(8.5), weight: .semibold))
            .foregroundStyle(Ink.t3)
            .opacity(symbol == nil || !active && !isOpen ? 0 : 1)
            .frame(width: Theme.size(10))
            .accessibilityHidden(true)
    }

    private var isOpen: Bool { symbol == "chevron.down" }
}

// MARK: Call line

private extension ToolLine.Kind {
    var symbol: String {
        switch self {
        case .read: "doc"
        case .search: "magnifyingglass"
        case .list: "folder"
        case .command: "terminal"
        case .edit: "pencil"
        case .create: "doc.badge.plus"
        case .webSearch: "globe"
        case .fetch: "arrow.down.to.line"
        case .mcp: "powerplug"
        case .subagent: "arrow.triangle.branch"
        case .plan: "checklist"
        case .other: "wrench"
        }
    }
}

/// What stands in the line's icon slot: the kind's icon once done, a red cross, a stop mark, a no-entry mark or a dash
/// for a call that did not simply finish, the spinner while it runs.
private struct CallMark: View {
    let line: ToolLine

    var body: some View {
        Group {
            switch line.state {
            case .running: Spinner(size: Theme.size(13))
            case .failed: mark("xmark", color: Ink.red)
            case .stopped: mark("square", size: 8)
            case .denied: mark("nosign")
            case .noResult: mark("minus")
            case .done: mark(line.kind.symbol)
            }
        }
        .frame(width: Theme.size(13), height: Theme.size(13))
        .accessibilityHidden(true)
    }

    private func mark(_ name: String, color: Color = Ink.t3, size: CGFloat = 11) -> some View {
        Image(systemName: name).font(.system(size: Theme.size(size), weight: .regular)).foregroundStyle(color)
    }
}

/// A call's target as its kind draws it: a file's folder in the third colour trimmed from its front, its name in the
/// link colour whole while the folder has room; a command or a query in the first; a web page's address in the link
/// colour; an integration's name and its tool.
private struct CallTarget: View {
    let line: ToolLine

    var body: some View {
        switch line.target {
        case .file(let folder, let name)?:
            if !folder.isEmpty {
                Fading(start: true) { Text(leftToRight(folder)).font(Theme.mono(11.5)).foregroundStyle(Ink.t3) }
                    .layoutPriority(-1)
            }
            Fading { Text(leftToRight(name)).font(Theme.mono(11.5)).foregroundStyle(Ink.link) }
        case .text(let text)?:
            switch line.kind {
            case .fetch: mono(text, Ink.link)
            case .webSearch: mono("\u{201C}\(text)\u{201D}", Ink.t1)
            case .subagent: Fading { Text("\u{201C}\(text.oneLine)\u{201D}").font(Theme.ui(12.5)).foregroundStyle(Ink.t1) }
            default: mono(text, Ink.t1)
            }
        case .query(let query, let folder)?:
            mono("\u{201C}\(query)\u{201D}", Ink.t1)
            if let folder {
                Text("in").font(Theme.ui(12.5)).foregroundStyle(Ink.t2).fixedSize()
                Fading(start: true) { Text(folder).font(Theme.mono(11.5)).foregroundStyle(Ink.t3) }
            }
        case .mcp(let server, let tool)?:
            Text(server).font(Theme.ui(12.5)).foregroundStyle(Ink.t1).fixedSize()
            Text("\u{00B7}").foregroundStyle(Ink.t3).fixedSize()
            mono(tool, Ink.t1)
        case nil:
            EmptyView()
        }
    }

    /// A path reads left to right whatever script its names are in: a right-to-left name keeps its extension after it.
    private func leftToRight(_ path: String) -> String { "\u{2066}\(path)\u{2069}" }

    private func mono(_ text: String, _ color: Color) -> some View {
        Fading { Text(text.oneLine).font(Theme.mono(11.5)).foregroundStyle(color) }
    }
}

/// What a line shows at its edge: the time so far while it runs, then the call's cost; a failure's word in red then its
/// time; the other states' words with their time, as Kit reads them.
private struct CallEdge: View {
    let line: ToolLine

    var body: some View {
        switch line.state {
        case .running(let since?):
            LineTimer(since: since)
        case .running(nil):
            EmptyView()
        case .failed:
            Text(line.stateWord ?? "").font(Theme.ui(11, .semibold)).foregroundStyle(Ink.red).fixedSize()
            if let time = line.time { measure(time) }
        case .done where !line.allowed:
            if line.addedWords != nil || line.removedWords != nil {
                if let added = line.addedWords { measure(added, Ink.green) }
                if let removed = line.removedWords { measure(removed, Ink.red) }
            } else if let cost = line.cost {
                measure(cost)
            }
        case .done, .stopped, .denied, .noResult:
            if let edge = line.edge { Text(edge).font(Theme.ui(11)).foregroundStyle(Ink.t3).fixedSize() }
        }
    }

    private func measure(_ text: String, _ color: Color = Ink.t3) -> some View {
        Text(text).font(Theme.mono(11)).foregroundStyle(color).fixedSize()
    }
}

/// One call's line, 24 pt tall: its mark, verb, target and edge, and the fixed chevron slot.
private struct CallFace: View {
    let line: ToolLine
    /// Open or closed when the call has something to open; nil when it has not.
    let open: Bool?

    var body: some View {
        HStack(spacing: Theme.size(7)) {
            CallMark(line: line)
            if case .running = line.state {
                RunningWords(text: line.verb, font: Theme.ui(12.5))
            } else {
                Text(line.verb).font(Theme.ui(12.5)).foregroundStyle(Ink.t2).lineLimit(1).fixedSize()
            }
            CallTarget(line: line)
            Spacer(minLength: Theme.size(6))
            CallEdge(line: line)
            ChevronSlot(symbol: open.map { $0 ? "chevron.down" : "chevron.right" })
        }
        .padding(.horizontal, Theme.size(8))
        .frame(height: Theme.size(24))
        .opacity(line.state == .denied || line.state == .noResult ? 0.75 : 1)
    }
}

/// A tool call as one line. One with what it was sent or what came back opens, in place, to its detail (`CallDetail`).
struct CallLine: View {
    let tool: ToolItem
    let id: String
    /// The session's sandbox is paused or waking, so a call at work runs nothing (`ToolLine`).
    let paused: Bool
    @State private var own = RowOpenings()
    @Environment(RowOpenings.self) private var openings: RowOpenings?
    @Environment(\.conversationTail) private var tail
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown: Bool

    init(tool: ToolItem, id: String, paused: Bool = false) {
        self.tool = tool
        self.id = id
        self.paused = paused
        _shown = State(initialValue: !ToolLine(tool).isArriving(now: .now))
    }

    private var state: RowOpenings { openings ?? own }
    private var open: Bool { state.tool }

    /// What it was sent, what came back, or that the computer cut it short: something to open.
    private var opens: Bool { tool.input?.isNull == false || tool.output?.isEmpty == false || tool.isCutShort }

    var body: some View {
        let line = ToolLine(tool, paused: paused)
        VStack(alignment: .leading, spacing: 0) {
            if opens {
                Button { toggle() } label: { CallFace(line: line, open: open) }
                    .buttonStyle(LineButtonStyle(id: "session.tool.\(id)"))
                    .accessibilityValue(SessionWords.disclosure(open: open))
                    .accessibilityIdentifier("session.tool.\(id)")
                    .modifier(SpokenLabel(line: line))
                if open { CallDetail(line: line, detail: state.detail(for: tool), id: id, openings: state) }
            } else {
                CallFace(line: line, open: nil)
                    .accessibilityElement(children: .ignore)
                    .accessibilityIdentifier("session.tool.\(id)")
                    .modifier(SpokenLabel(line: line))
            }
        }
        .opacity(shown ? 1 : 0)
        .onAppear {
            guard !shown else { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: ToolLine.fadeIn)) { shown = true }
        }
    }

    /// Opening the row is choosing to read it: the follow hears first, before the row grows.
    private func toggle() {
        if open {
            state.closeTool()
        } else {
            tail?.leave()
            state.tool = true
        }
    }
}

// MARK: Group line

/// A run of calls as its sentence: "Read 9 files, searched 2 times, ran 3 commands, and edited 5 files", ", 1 failed" in
/// red after it, a chevron before it that points down while the calls are listed. While the run works, the sentence is
/// in the present tense, a spinner takes the chevron's place, its latest call is named after a dot and its time so far
/// stands at the cost edge.
struct GroupLine: View {
    let group: ConversationRows.ToolRun
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: Theme.size(7)) {
                Group {
                    if group.isLive {
                        Spinner(size: Theme.size(13))
                    } else {
                        Image(systemName: group.isOpen ? "chevron.down" : "chevron.right")
                            .font(.system(size: Theme.size(9), weight: .semibold))
                            .foregroundStyle(Ink.t3)
                    }
                }
                .frame(width: Theme.size(13))
                .accessibilityHidden(true)
                Fading { sentence }
                if group.isLive, let latest = group.tools.last, let name = ToolLine(latest).named {
                    Text("\u{00B7}").font(Theme.ui(12.5)).foregroundStyle(Ink.t3).fixedSize()
                    RunningWords(text: name.oneLine, font: Theme.mono(11.5))
                }
                Spacer(minLength: Theme.size(6))
                if group.isLive, let since = group.since { LineTimer(since: since) }
                Color.clear.frame(width: Theme.size(10), height: 1)
            }
            .padding(.horizontal, Theme.size(8))
            .frame(height: Theme.size(24))
        }
        .buttonStyle(LineButtonStyle(id: "session.group.\(group.place)"))
        .accessibilityLabel(group.spoken)
        .accessibilityValue(SessionWords.disclosure(open: group.isOpen))
        .accessibilityIdentifier("session.group.\(group.place)")
    }

    private var sentence: Text {
        let words = Text(group.words).font(Theme.ui(12.5)).foregroundColor(Ink.t2)
        guard let failed = group.failedWords else { return words }
        return words + Text(", \(failed)").font(Theme.ui(12.5, .medium)).foregroundColor(Ink.red)
    }
}

/// The row of an open run that lists more calls than its window: "Show all 19 calls", then "Show fewer" in the same
/// place.
struct WindowLine: View {
    let window: ConversationRows.Window
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: Theme.size(6)) {
                Image(systemName: window.expands ? "chevron.up" : "chevron.down")
                    .font(.system(size: Theme.size(9), weight: .semibold))
                    .foregroundStyle(Ink.t3)
                    .accessibilityHidden(true)
                Text(window.words).font(Theme.ui(12)).foregroundStyle(Ink.t2).lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Theme.size(8))
            .frame(height: Theme.size(22))
        }
        .buttonStyle(LineButtonStyle(id: "session.group.\(window.place)"))
        .accessibilityLabel(window.words)
        .accessibilityIdentifier("session.group.\(window.place)")
    }
}

/// The calls of an open run stand indented 20, along a 1 pt guide.
struct GroupGuide: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(.leading, Theme.size(20))
            .overlay(alignment: .leading) {
                Rectangle().fill(Ink.hair).frame(width: 1).padding(.leading, Theme.size(18))
            }
    }
}
