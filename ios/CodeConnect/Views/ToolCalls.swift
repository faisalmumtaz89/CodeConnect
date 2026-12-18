import CodeConnectKit
import SwiftUI

// A tool call as the iPhone conversation draws it: one quiet 44-point line per call (`CallLine`), the run of calls
// folded into its sentence (`GroupLine`) with the row that widens its list (`WindowLine`). Kit decides every word, count
// and state (`ToolLine`, `ConversationRows`); these views only draw them, in the colours of `ToolCallTokens`.

/// What a call line tells the list about its own opening: whether the reader opened it, and how they open or close it.
struct CallOpening {
    var isOpen = false
    var toggle: () -> Void = {}
}

extension EnvironmentValues {
    @Entry var callOpening = CallOpening()
}

/// The inks of every tool-call view, the boards' own; the product is dark and the boards' light set is drawn by the
/// renders of the light boards.
struct Ink {
    let isDark: Bool

    private func color(_ token: ToolCallToken) -> Color { token.color(isDark: isDark) }
    var t1: Color { color(ToolCallTokens.iphoneText1) }
    var t2: Color { color(ToolCallTokens.iphoneText2) }
    var t3: Color { color(ToolCallTokens.iphoneText3) }
    var link: Color { color(ToolCallTokens.link) }
    var red: Color { color(ToolCallTokens.red) }
    var green: Color { color(ToolCallTokens.green) }
    var hair: Color { color(ToolCallTokens.detailHair) }
    var ground: Color { color(ToolCallTokens.detailGround) }
    var addFill: Color { color(ToolCallTokens.addFill) }
    var deleteFill: Color { color(ToolCallTokens.deleteFill) }
    var pressed: Color { color(ToolCallTokens.pressed) }
    var cardGround: Color { color(ToolCallTokens.iphoneCardGround) }
    var answerGround: Color { color(ToolCallTokens.iphoneAnswerGround) }
    var answerText: Color { color(ToolCallTokens.iphoneAnswerText) }
}

/// The sizes of a line's parts at the current Dynamic Type setting, from their size at the default one.
private struct Metrics {
    let verb: CGFloat
    let mono: CGFloat
    let icon: CGFloat
    let word: CGFloat

    /// Inter at the verb's size, Menlo at the target's and cost's, Inter at the state words'.
    func verbFont(_ weight: Font.Weight = .regular) -> Font { CC.type.callout.weight(weight).font(ofSize: verb) }
    var monoFont: Font { CC.type.footnote.monospaced().font(ofSize: mono) }
    func wordFont(_ weight: Font.Weight = .regular) -> Font { CC.type.footnote.weight(weight).font(ofSize: word) }
}

private struct Sizes: DynamicProperty {
    @ScaledMetric(relativeTo: .callout) private var verb: CGFloat = 15
    @ScaledMetric(relativeTo: .footnote) private var mono: CGFloat = 13
    @ScaledMetric(relativeTo: .callout) private var icon: CGFloat = 16
    @ScaledMetric(relativeTo: .footnote) private var word: CGFloat = 13

    var metrics: Metrics { Metrics(verb: verb, mono: mono, icon: icon, word: word) }
}

/// Motion stands still under Reduce Motion, and in a render that asks for it.
private enum Motion {
    static func still(_ reduceMotion: Bool) -> Bool {
        #if DEBUG
            return reduceMotion || ProcessInfo.processInfo.arguments.contains("-CC_REDUCE_MOTION")
        #else
            return reduceMotion
        #endif
    }

    /// A render's picture holds a moving mark mid-motion: a window that never stops changing is never photographed.
    static var isRendering: Bool {
        #if DEBUG
            return UserDefaults.standard.bool(forKey: "CC_RENDER_PROBE")
        #else
            return false
        #endif
    }
}

// MARK: Marks and motion

/// The turning arc of a call at work: a quarter of a ring turning once each 0.9 s while it is on screen, a still half
/// ring under Reduce Motion.
struct Spinner: View {
    let size: CGFloat
    let color: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var turning = false

    var body: some View {
        let still = Motion.still(reduceMotion)
        let line = size * 0.1
        ZStack {
            Circle().stroke(color.opacity(0.25), lineWidth: line)
            Circle()
                .trim(from: 0, to: still ? 0.5 : 0.25)
                .stroke(color, style: StrokeStyle(lineWidth: line, lineCap: .round))
                .rotationEffect(.degrees(still || !turning ? -90 : 270))
        }
        .padding(line / 2 + size * 0.15)
        .frame(width: size, height: size)
        .onAppear {
            guard !still, !Motion.isRendering else { return }
            withAnimation(.linear(duration: 0.9).repeatForever(autoreverses: false)) { turning = true }
        }
        .onDisappear { turning = false }
        .accessibilityHidden(true)
    }
}

/// Words of the call at work, swept by a bright band in one linear pass each 1.6 s while they are on screen; with
/// Reduce Motion they stay still, in the first text colour at weight 500.
private struct RunningWords: View {
    let text: String
    let base: Color
    let bright: Color
    let font: Font
    let stillFont: Font
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var phase: CGFloat = 0.4

    var body: some View {
        if Motion.still(reduceMotion) {
            Text(text).font(stillFont).foregroundStyle(bright).lineLimit(1).fixedSize()
        } else {
            let words = Text(text).font(font).lineLimit(1).fixedSize()
            words.foregroundStyle(base)
                .overlay {
                    GeometryReader { box in
                        LinearGradient(
                            stops: [
                                .init(color: .clear, location: 0), .init(color: bright, location: 0.5),
                                .init(color: .clear, location: 1),
                            ],
                            startPoint: .leading, endPoint: .trailing
                        )
                        .frame(width: box.size.width * 0.44)
                        .offset(x: (phase * 1.44 - 0.44) * box.size.width)
                    }
                    .mask { words }
                    .allowsHitTesting(false)
                }
                .onAppear {
                    guard !Motion.isRendering else { return }
                    phase = 0
                    withAnimation(.linear(duration: 1.6).repeatForever(autoreverses: false)) { phase = 1 }
                }
                .onDisappear { phase = 0.4 }
        }
    }
}

/// A running call's time so far, "0:04": the one view of its line that draws the clock, once a second while it is on
/// screen, on a schedule every timer shares, so a tick redraws these digits and nothing else. VoiceOver is told the
/// time when the line is read, not each second (`SpokenLabel`).
private struct LineTimer: View {
    let since: Date
    let font: Font
    let color: Color
    @State private var onScreen = false

    private static let schedule = PeriodicTimelineSchedule(from: Date(timeIntervalSinceReferenceDate: 0), by: 1)

    var body: some View {
        Group {
            if onScreen {
                TimelineView(Self.schedule) { context in Text(ToolLine.timer(since: since, now: context.date)) }
            } else {
                Text(ToolLine.timer(since: since, now: .now))
            }
        }
        .font(font)
        .foregroundStyle(color)
        .monospacedDigit()
        .lineLimit(1)
        .fixedSize()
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

/// A line's fill while it is pressed: the board's pressed token, on the line's own 10-point corners.
private struct PressedLine: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Face(configuration: configuration)
    }

    private struct Face: View {
        let configuration: Configuration
        @Environment(\.colorScheme) private var scheme

        var body: some View {
            configuration.label
                .background(
                    configuration.isPressed ? Ink(isDark: scheme == .dark).pressed : .clear,
                    in: RoundedRectangle(cornerRadius: 10))
                .contentShape(RoundedRectangle(cornerRadius: 10))
        }
    }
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
    let sizes: Metrics
    let ink: Ink

    var body: some View {
        Group {
            switch line.state {
            case .running: Spinner(size: sizes.icon, color: ink.t2)
            case .failed: mark("xmark", ink.red)
            case .stopped: mark("square", ink.t3, scale: 0.75)
            case .denied: mark("nosign", ink.t3)
            case .noResult: mark("minus", ink.t3)
            case .done: mark(line.kind.symbol, ink.t3)
            }
        }
        .frame(width: sizes.icon, height: sizes.icon)
        .accessibilityHidden(true)
    }

    private func mark(_ name: String, _ color: Color, scale: CGFloat = 0.9) -> some View {
        Image(systemName: name).font(.system(size: sizes.icon * scale, weight: .regular)).foregroundStyle(color)
    }
}

/// A call's target as its kind draws it, on the iPhone: a file by its name alone, in the link colour; a command, a
/// listed folder or a search's pattern in the first colour; a web page's address in the link colour; an integration's
/// name and its tool. What the line leaves out (a file's folder, a search's folder) is in the opened call's footer.
@MainActor private struct CallTarget {
    let line: ToolLine
    let sizes: Metrics
    let ink: Ink

    /// A path reads left to right whatever script its names are in: a right-to-left name keeps its extension after it.
    private func leftToRight(_ text: String) -> String { "\u{2066}\(text)\u{2069}" }

    /// The target as words, for a line that wraps (the accessibility sizes).
    var text: Text? {
        let mono = sizes.monoFont
        switch line.target {
        case .file(_, let name)?:
            return Text(leftToRight(name)).font(mono).foregroundStyle(ink.link)
        case .text(let text)?:
            switch line.kind {
            case .fetch: return Text(text.oneLine).font(mono).foregroundStyle(ink.link)
            case .webSearch: return Text("\u{201C}\(text.oneLine)\u{201D}").font(mono).foregroundStyle(ink.t1)
            case .subagent: return Text("\u{201C}\(text.oneLine)\u{201D}").font(sizes.verbFont()).foregroundStyle(ink.t1)
            default: return Text(text.oneLine).font(mono).foregroundStyle(ink.t1)
            }
        case .query(let query, _)?:
            return Text("\u{201C}\(query.oneLine)\u{201D}").font(mono).foregroundStyle(ink.t1)
        case .mcp(let server, let tool)?:
            return Text(server).font(sizes.verbFont()).foregroundStyle(ink.t1)
                + Text(" \u{00B7} ").foregroundStyle(ink.t3) + Text(tool.oneLine).font(mono).foregroundStyle(ink.t1)
        case nil:
            return nil
        }
    }
}

/// What a line shows at its edge: a failure's word in red then its time; the other states' words with their time, an
/// approval's with its time in the measures' face; the call's cost, its added and removed counts apart in green and red.
private struct CallEdge: View {
    let line: ToolLine
    let sizes: Metrics
    let ink: Ink

    var body: some View {
        switch line.state {
        case .running(let since?):
            LineTimer(since: since, font: sizes.monoFont, color: ink.t3)
        case .running(nil):
            EmptyView()
        case .failed:
            Text(line.stateWord ?? "").font(sizes.wordFont(.semibold)).foregroundStyle(ink.red).fixedSize()
            if let time = line.time { measure(time) }
        case .done where !line.allowed:
            if line.addedWords != nil || line.removedWords != nil {
                if let added = line.addedWords { measure(added, ink.green) }
                if let removed = line.removedWords { measure(removed, ink.red) }
            } else if let cost = line.cost {
                measure(cost)
            }
        case .done:
            if let edge = line.edge { measure(edge) }
        case .stopped, .denied, .noResult:
            if let edge = line.edge { Text(edge).font(sizes.wordFont()).foregroundStyle(ink.t3).fixedSize() }
        }
    }

    private func measure(_ text: String, _ color: Color? = nil) -> some View {
        Text(text).font(sizes.monoFont).foregroundStyle(color ?? ink.t3).fixedSize()
    }
}

/// One call's line, at least 44 points tall: its mark, verb, target and edge. At the accessibility sizes it takes two:
/// the verb and target, which wrap, then the edge.
private struct CallFace: View {
    let line: ToolLine
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize
    private let scale = Sizes()

    private var ink: Ink { Ink(isDark: scheme == .dark) }

    var body: some View {
        let ink = ink
        let sizes = scale.metrics
        let target = CallTarget(line: line, sizes: sizes, ink: ink)
        Group {
            if typeSize.isAccessibilitySize {
                HStack(alignment: .top, spacing: 9) {
                    CallMark(line: line, sizes: sizes, ink: ink).padding(.top, 2)
                    VStack(alignment: .leading, spacing: 2) {
                        words(target, sizes, ink)
                            .fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 9) { CallEdge(line: line, sizes: sizes, ink: ink) }
                    }
                    Spacer(minLength: 0)
                }
            } else {
                HStack(spacing: 9) {
                    CallMark(line: line, sizes: sizes, ink: ink)
                    if case .running = line.state {
                        RunningWords(
                            text: line.verb, base: ink.t2, bright: ink.t1, font: sizes.verbFont(.medium),
                            stillFont: sizes.verbFont(.medium))
                    } else {
                        Text(line.verb).font(sizes.verbFont()).foregroundStyle(ink.t2).lineLimit(1).fixedSize()
                    }
                    target.fading
                    Spacer(minLength: 6)
                    CallEdge(line: line, sizes: sizes, ink: ink)
                }
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, typeSize.isAccessibilitySize ? 8 : 0)
        .frame(minHeight: CC.size.hitTarget, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .opacity(line.state == .denied || line.state == .noResult ? 0.75 : 1)
        .contentShape(Rectangle())
    }

    /// The verb and the target as one text that wraps; the verb of a call at work stands still in the first colour at
    /// weight 500.
    private func words(_ target: CallTarget, _ sizes: Metrics, _ ink: Ink) -> Text {
        let verb: Text
        if case .running = line.state {
            verb = Text(line.verb).font(sizes.verbFont(.medium)).foregroundStyle(ink.t1)
        } else {
            verb = Text(line.verb).font(sizes.verbFont()).foregroundStyle(ink.t2)
        }
        guard let words = target.text else { return verb }
        return verb + Text(" ") + words
    }
}

private extension CallTarget {
    /// The target as its line draws it: one line that fades at its end rather than wrapping.
    @ViewBuilder var fading: some View {
        switch line.target {
        case .text(let text)? where line.kind == .subagent:
            Text("\u{201C}\(text.oneLine)\u{201D}").font(sizes.verbFont()).foregroundStyle(ink.t1).ccFade()
        case .mcp(let server, let tool)?:
            HStack(spacing: 6) {
                Text(server).font(sizes.verbFont()).foregroundStyle(ink.t1).fixedSize()
                Text("\u{00B7}").font(sizes.verbFont()).foregroundStyle(ink.t3).fixedSize()
                Text(tool.oneLine).font(sizes.monoFont).foregroundStyle(ink.t1).ccFade()
            }
        default:
            if let text { text.ccFade() }
        }
    }
}

/// A tool call as one line. One with what it was sent or what came back opens, in place, to show them.
struct CallLine: View {
    let tool: ToolItem
    let id: String
    /// The session's sandbox is paused or waking, so a call at work runs nothing (`ToolLine`).
    let paused: Bool
    @Environment(\.callOpening) private var opening
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var held = HeldDetail()
    @State private var shown: Bool

    init(tool: ToolItem, id: String, paused: Bool = false) {
        self.tool = tool
        self.id = id
        self.paused = paused
        _shown = State(initialValue: !ToolLine(tool).isArriving(now: .now))
    }

    /// What it was sent, what came back, or that the computer cut it short: something to open.
    private var opens: Bool {
        tool.input?.isNull == false || tool.output?.isEmpty == false || tool.isCutShort
    }

    var body: some View {
        let line = ToolLine(tool, paused: paused)
        VStack(alignment: .leading, spacing: CC.space.xs) {
            if opens {
                Button(action: opening.toggle) { CallFace(line: line) }
                    .buttonStyle(PressedLine())
                    .accessibilityValue(SessionWords.disclosure(open: opening.isOpen))
                    .accessibilityIdentifier("session.tool.\(id)")
                    .modifier(SpokenLabel(line: line))
                if opening.isOpen { CallDetail(line: line, detail: held.detail(of: tool), id: id) }
            } else {
                CallFace(line: line)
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
}

// MARK: Group line

/// A run of calls as its sentence: "Read 9 files, searched 2 times, ran 3 commands, and edited 5 files", ", 1 failed" in
/// red after it, a chevron before it that points down while the calls are listed. The sentence wraps to as many lines
/// as it needs. While the run works, the sentence is in the present tense, a spinner takes the chevron's place, its
/// latest call is named on a line of its own, and its time so far stands at the edge.
struct GroupLine: View {
    let group: ConversationRows.ToolRun
    let toggle: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize
    private let scale = Sizes()

    var body: some View {
        let ink = Ink(isDark: scheme == .dark)
        let sizes = scale.metrics
        Button(action: toggle) {
            HStack(spacing: 9) {
                Group {
                    if group.isLive {
                        Spinner(size: sizes.icon, color: ink.t2)
                    } else {
                        Image(systemName: group.isOpen ? "chevron.down" : "chevron.right")
                            .font(.system(size: sizes.icon * 0.75, weight: .semibold))
                            .foregroundStyle(ink.t3)
                    }
                }
                .frame(width: sizes.icon, height: sizes.icon)
                .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    sentence(ink, sizes).fixedSize(horizontal: false, vertical: true)
                    if group.isLive, let latest = group.tools.last, let name = ToolLine(latest).named {
                        RunningWords(
                            text: name.oneLine, base: ink.t2, bright: ink.t1, font: sizes.monoFont,
                            stillFont: sizes.monoFont)
                    }
                }
                Spacer(minLength: 6)
                if group.isLive, let since = group.since {
                    LineTimer(since: since, font: sizes.monoFont, color: ink.t3)
                }
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 8)
            .frame(minHeight: CC.size.hitTarget, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressedLine())
        .accessibilityLabel(group.spoken)
        .accessibilityValue(SessionWords.disclosure(open: group.isOpen))
        .accessibilityIdentifier("session.group.\(group.place)")
    }

    private func sentence(_ ink: Ink, _ sizes: Metrics) -> Text {
        let words = Text(group.words).font(sizes.verbFont()).foregroundStyle(ink.t2)
        guard let failed = group.failedWords else { return words }
        return words + Text(", \(failed)").font(sizes.verbFont(.medium)).foregroundStyle(ink.red)
    }
}

/// The row of an open run that lists more calls than its window: "Show all 19 calls", then "Show fewer" in the same
/// place.
struct WindowLine: View {
    let window: ConversationRows.Window
    let toggle: () -> Void
    @Environment(\.colorScheme) private var scheme
    private let scale = Sizes()

    var body: some View {
        let ink = Ink(isDark: scheme == .dark)
        let sizes = scale.metrics
        Button(action: toggle) {
            HStack(spacing: 6) {
                Image(systemName: window.expands ? "chevron.up" : "chevron.down")
                    .font(.system(size: sizes.icon * 0.7, weight: .semibold))
                    .foregroundStyle(ink.t3)
                    .accessibilityHidden(true)
                Text(window.words).font(sizes.wordFont()).foregroundStyle(ink.t2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .frame(minHeight: CC.size.hitTarget, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressedLine())
        .accessibilityLabel(window.words)
        .accessibilityIdentifier("session.group.\(window.place)")
    }
}

/// The calls of an open run stand indented 24 along a 1 pt guide at 18; any other row is left as it is.
struct GroupGuide: ViewModifier {
    let applies: Bool
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        content
            .padding(.leading, applies ? 24 : 0)
            .overlay(alignment: .leading) {
                if applies { Rectangle().fill(Ink(isDark: scheme == .dark).hair).frame(width: 1).padding(.leading, 18) }
            }
    }
}
