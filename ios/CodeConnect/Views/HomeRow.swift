import CodeConnectKit
import SwiftUI

/// One session on the home, two lines, as the Mac's sidebar draws it (S14) at the phone's size: its title and age, then
/// its second line by state with its agent and its state mark flush right. Text fades at its end, never an ellipsis.
///
/// Redrawn only when what it draws has changed (`Content`), so one session's event redraws its own row and no other;
/// its age redraws it on its own clock (`AgeTick`). Everything it draws is read by the screen above, once a pass, except
/// its computer's link: that is derived from the clock and from every frame that arrives, so it is read here, by this
/// thin view alone, and the row under it is redrawn only when the computer goes offline or comes back.
struct HomeRow: View {
    @Environment(Machines.self) private var machines
    let content: Content
    let action: () -> Void

    var body: some View {
        HomeRowFace(
            content: content, offline: machines.model(for: content.row.machineID)?.linkHealth.level == .offline,
            action: action
        )
        .equatable()
    }
}

extension HomeRow {
    struct Content: Equatable {
        let row: FleetRow
        /// The session whose state it shows: itself, or a sub-session lifted into it that needs the person.
        let mark: FleetRow
        /// Its second line after the computer (`HomeLine`), or nil for a finished session: project · computer.
        let line: String?
        let tone: HomeLine.Tone
        /// What its project is called, on a finished session's line.
        let project: String
        /// Its computer's everyday name, or nil where the line drops it (the list narrowed to it).
        let computer: String?
        let os: String?
        /// The waiting session the mark shows asks a question rather than for an approval: a ring, not a dot.
        let asksQuestion: Bool
        /// When it last did anything, or for a waiting one when it began to wait.
        let since: Date
    }
}

/// The row as drawn, from its content and whether its computer is reached.
private struct HomeRowFace: View, Equatable {
    let content: HomeRow.Content
    /// Its computer is not reached: nothing of it moves, and its times are the last known.
    let offline: Bool
    let action: () -> Void

    nonisolated static func == (lhs: HomeRowFace, rhs: HomeRowFace) -> Bool {
        lhs.content == rhs.content && lhs.offline == rhs.offline
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var lastTick = Date()
    @ScaledMetric(relativeTo: .body) private var height: CGFloat = 62
    @ScaledMetric(relativeTo: .footnote) private var markSize: CGFloat = 13

    private var row: FleetRow { content.row }
    private var needsYou: Bool { SessionList.needsYou(content.mark) }
    private var running: Bool { row.status == .running && !offline }
    private var clock: AgeClock { AgeClock(since: content.since, scale: .age) }

    var body: some View {
        #if DEBUG
            let _ = FleetRowRenders.record(row.id, lastTick: lastTick)
        #endif
        Button(action: action) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 10) {
                    title.ccFade().frame(maxWidth: .infinity, alignment: .leading)
                    Text(Format.age(since: content.since, now: AgeTick.renderTime(lastTick: lastTick)))
                        .ccType(CC.type.reading)
                        .monospacedDigit()
                        .foregroundStyle(CC.text.tertiary)
                        .fixedSize()
                }
                HStack(spacing: 6) {
                    second
                    Spacer(minLength: CC.space.xs)
                    AgentIcon(row.summary.agent, size: 14).foregroundStyle(CC.text.tertiary)
                    HomeStateMark(status: content.mark.status, limited: content.mark.summary.atLimit, question: content.asksQuestion)
                        .frame(width: markSize, height: markSize)
                }
            }
            .padding(.horizontal, CC.space.md)
            .frame(maxWidth: .infinity, minHeight: height, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // One element, framed by the row, saying what the row draws: the fades keep each line inside it.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken)
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("session-\(row.id)")
        .task(id: clock) { await AgeTick.follow(clock) { lastTick = $0 } }
        #if DEBUG
            .onAppear { FleetRowRenders.mounted(row.id) }
        #endif
    }

    /// The title, bright while it needs the person, shimmering while it runs, quieter once it is done.
    @ViewBuilder private var title: some View {
        let text = Text(row.title).ccType(CC.type.body)
        if running && !reduceMotion {
            text.foregroundStyle(CC.text.secondary).overlay { HomeShimmer().mask { text } }
        } else {
            text.foregroundStyle(needsYou ? CC.color.accent : running ? CC.text.secondary : CC.text.primary)
        }
    }

    /// Computer · what it asks or does, or for a finished session project · computer. The words give way before the
    /// computer's name.
    @ViewBuilder private var second: some View {
        HStack(spacing: 4) {
            if let line = content.line {
                computer
                if content.computer != nil { separator }
                Text(line).ccType(CC.type.reading).foregroundStyle(lineColour).ccFade()
            } else {
                Text(content.project).ccType(CC.type.reading).foregroundStyle(CC.text.tertiary).ccFade()
                if content.computer != nil {
                    separator
                    computer
                }
            }
        }
    }

    @ViewBuilder private var computer: some View {
        if let name = content.computer {
            HStack(spacing: 5) {
                ComputerKindMark(os: content.os, size: 12)
                Text(name).ccType(CC.type.reading)
                if offline { Text(RunListWords.offline).ccType(CC.type.reading) }
            }
            .foregroundStyle(CC.text.tertiary)
            .lineLimit(1)
            .fixedSize()
        }
    }

    private var separator: some View {
        Text(verbatim: "·").ccType(CC.type.reading).foregroundStyle(CC.text.disabled)
    }

    private var lineColour: Color {
        switch content.tone {
        case .asks: CC.color.warning
        case .failed: CC.color.danger
        case .quiet: CC.text.tertiary
        }
    }

    /// Its title, its state, its line, its computer, and how long since: what the row draws, in reading order.
    private var spoken: String {
        let now = AgeTick.renderTime(lastTick: lastTick)
        let state =
            content.mark.summary.atLimit
            ? HomeLine.limitReached : content.mark.status == .idle ? "Your turn" : content.mark.statusWord
        let ago = now.timeIntervalSince(content.since)
        return [
            row.title, state, content.line ?? content.project, content.computer.map { "on \($0)" },
            offline ? "Offline" : nil,
            needsYou ? "waiting \(Format.spokenDuration(ago))" : "last activity \(Format.spokenAge(ago))",
        ]
        .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
    }
}

/// A session's state mark: an amber dot for an approval, an amber ring for a question or the person's turn, a red ×
/// for a failure, a red ring at a usage limit; nothing otherwise.
struct HomeStateMark: View {
    let status: FleetStatus
    let limited: Bool
    let question: Bool

    var body: some View {
        GeometryReader { box in
            let side = box.size.width * 0.7
            ZStack {
                if limited {
                    Circle().strokeBorder(CC.color.danger, lineWidth: 1.6).frame(width: side, height: side)
                } else {
                    switch status {
                    case .blocked where question, .idle:
                        Circle().strokeBorder(CC.color.warning, lineWidth: 1.6).frame(width: side, height: side)
                    case .blocked:
                        Circle().fill(CC.color.warning).frame(width: side, height: side)
                    case .failed:
                        Path { path in
                            path.move(to: .zero)
                            path.addLine(to: CGPoint(x: side, y: side))
                            path.move(to: CGPoint(x: side, y: 0))
                            path.addLine(to: CGPoint(x: 0, y: side))
                        }
                        .stroke(CC.color.danger, style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
                        .frame(width: side, height: side)
                    default: EmptyView()
                    }
                }
            }
            .frame(width: box.size.width, height: box.size.height)
        }
        .accessibilityHidden(true)
    }
}

/// A running title's band: white across the title's own grey, sweeping from its leading edge to past its trailing one
/// every 2.4 s. A render holds it mid-sweep, as the board draws it.
private struct HomeShimmer: View {
    @State private var phase: CGFloat = 0.4

    var body: some View {
        GeometryReader { box in
            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0), .init(color: .white, location: 0.5),
                    .init(color: .clear, location: 1),
                ],
                startPoint: .leading, endPoint: .trailing
            )
            .frame(width: box.size.width * 0.44)
            .offset(x: (phase * 1.44 - 0.44) * box.size.width)
        }
        .allowsHitTesting(false)
        .onAppear {
            #if DEBUG
                if UserDefaults.standard.bool(forKey: "CC_RENDER_PROBE") { return }
            #endif
            phase = 0
            withAnimation(.easeInOut(duration: 2.4).repeatForever(autoreverses: false)) { phase = 1 }
        }
    }
}
