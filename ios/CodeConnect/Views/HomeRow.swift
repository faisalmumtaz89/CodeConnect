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
    @Environment(AppModel.self) private var fleetModel
    let content: Content
    /// A parent's "↳ N" control: opens or folds its sub-sessions.
    var fold: (() -> Void)?
    let action: () -> Void

    var body: some View {
        let owner = machines.model(for: content.row.machineID)
        let offline = owner.map { HomeOfflineCard.shows($0) } ?? false
        HomeRowFace(
            content: content, offline: offline, labelsOffline: offline && !HomeOfflineCard.shows(fleetModel),
            observedAt: offline ? owner?.fleetCachedAt ?? owner?.connection.lastContactAt : nil,
            fold: fold, action: action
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
        var displayedLine: String? {
            guard let line, mark.id != row.id else { return line }
            let ask = line.hasPrefix("Asks ") ? "asks " + line.dropFirst(5) : line
            return "↳ \(mark.title): \(ask)"
        }
        let tone: HomeLine.Tone
        /// What its project is called, on a finished session's line.
        let project: String
        /// Its computer's everyday name, or nil where the line drops it (the list narrowed to it).
        let computer: String?
        let os: String?
        /// Its sandbox's state after the place, "Paused" or "Waking", or nil while it runs.
        var state: String? = nil
        let approval: ApprovalItem?
        var asksQuestion: Bool {
            approval.map { DecisionCard.questionCard(card: $0.card, agent: mark.summary.agent) != nil } ?? false
        }
        var since: Date { approval?.requestedAt ?? mark.lastActive }
        /// A parent's sub-sessions: how many, and whether they are open under it.
        var subSessions: SubSessions? = nil
        /// A sub-session open under its parent: whether it is the last, where the guide line ends.
        var lastChild: Bool? = nil
        var placementID: String { lastChild == nil ? row.id : "child-\(row.id)" }
        /// Search's words, set bright where the title first has them.
        var highlight: String? = nil
    }

    struct SubSessions: Equatable {
        let count: Int
        let open: Bool
    }
}

/// The row as drawn, from its content and whether its computer is reached.
private struct HomeRowFace: View, Equatable {
    let content: HomeRow.Content
    /// Its computer is not reached: nothing of it moves, and its times are the last known.
    let offline: Bool
    let labelsOffline: Bool
    let observedAt: Date?
    let fold: (() -> Void)?
    let action: () -> Void

    nonisolated static func == (lhs: HomeRowFace, rhs: HomeRowFace) -> Bool {
        lhs.content == rhs.content && lhs.offline == rhs.offline && lhs.labelsOffline == rhs.labelsOffline && lhs.observedAt == rhs.observedAt
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var lastTick = Date()
    @ScaledMetric(relativeTo: .body) private var height: CGFloat = 62
    @ScaledMetric(relativeTo: .footnote) private var markSize: CGFloat = 9
    @ScaledMetric(relativeTo: .footnote) private var agentSize: CGFloat = 14
    /// A sub-session's guide: its line 20pt in, its tick into the title's middle, its text 40pt in.
    @ScaledMetric(relativeTo: .body) private var tickY: CGFloat = 22

    private var row: FleetRow { content.row }
    private var needsYou: Bool { SessionList.needsYou(content.mark) }
    private var running: Bool { row.status == .running && !offline }
    private var stamp: Date { row.id == content.mark.id ? content.since : row.lastActive }
    private var clock: AgeClock? { offline ? nil : AgeClock(since: stamp, scale: .age) }
    private var ageAt: Date { offline ? observedAt ?? lastTick : AgeTick.renderTime(lastTick: lastTick) }

    var body: some View {
        #if DEBUG
            let _ = FleetRowRenders.record(row.id, lastTick: lastTick)
        #endif
        Button(action: action) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 10) {
                    title.ccFade().frame(maxWidth: .infinity, alignment: .leading)
                    Text(ageAt.timeIntervalSince(stamp) < 60 ? "now" : Format.age(since: stamp, now: ageAt))
                        .ccType(CC.type.reading)
                        .monospacedDigit()
                        .foregroundStyle(CC.text.tertiary)
                        .fixedSize()
                }
                HStack(spacing: 8) {
                    second
                    Spacer(minLength: CC.space.xs)
                    AgentIcon(row.summary.agent, size: agentSize).foregroundStyle(CC.text.tertiary)
                    if let subSessions = content.subSessions { subSessionsControl(subSessions) }
                    if needsYou {
                        HomeStateMark(status: content.mark.status, limited: content.mark.summary.atLimit, question: content.asksQuestion)
                            .frame(width: markSize, height: markSize)
                    }
                }
            }
            .padding(.leading, content.lastChild == nil ? CC.space.md : 40)
            .padding(.trailing, CC.space.md)
            // Inside the 62pt the board draws at reading sizes; rows that grow past it keep apart.
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, minHeight: height, alignment: .leading)
            .overlay(alignment: .topLeading) { guide }
            .contentShape(Rectangle())
        }
        .buttonStyle(SessionTap())
        // One element, framed by the row, saying what the row draws: the fades keep each line inside it.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken)
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("session-\(content.placementID)")
        .task(id: clock) { if let clock { await AgeTick.follow(clock) { lastTick = $0 } } }
        #if DEBUG
            .onAppear { FleetRowRenders.mounted(row.id) }
        #endif
    }

    /// A horizontal drag across the row can finish inside it. Only a tap opens the conversation.
    private struct SessionTap: PrimitiveButtonStyle {
        func makeBody(configuration: Configuration) -> some View {
            configuration.label.onTapGesture(perform: configuration.trigger)
        }
    }

    /// Its title, search's words in the brightest ink and semibold where they first come in it.
    private var lit: AttributedString {
        var title = AttributedString(row.title)
        let words = content.highlight?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !words.isEmpty, let range = title.range(of: words, options: [.caseInsensitive, .diacriticInsensitive]) {
            title[range].foregroundColor = CC.color.accent
            title[range].inlinePresentationIntent = .stronglyEmphasized
        }
        return title
    }

    /// A parent's "↳ N ›": opens its sub-sessions under it, and folds them again (its chevron turns down while open).
    private func subSessionsControl(_ subSessions: HomeRow.SubSessions) -> some View {
        Button { fold?() } label: {
            HStack(spacing: CC.space.xxs) {
                CCIcon("arrow-elbow-down-right", size: 10, weight: .regular, relativeTo: .footnote)
                Text("\(subSessions.count)").ccType(CC.type.reading).monospacedDigit()
                CCIcon(subSessions.open ? "caret-down" : "caret-right", size: 8, weight: .bold, relativeTo: .footnote)
                    .foregroundStyle(CC.text.tertiary)
            }
            .foregroundStyle(CC.text.secondary)
            .padding(.leading, 6)
            .padding(.trailing, 7)
            .frame(minHeight: 22)
            .background(Color.white.opacity(0.12), in: Capsule())
            .fixedSize()
        }
        .buttonStyle(.plain)
    }

    /// A sub-session's guide line from the margin, with its tick into the title; the last one's line ends there.
    @ViewBuilder private var guide: some View {
        if let last = content.lastChild {
            Path { path in
                path.move(to: CGPoint(x: 20, y: 0))
                path.addLine(to: CGPoint(x: 20, y: last ? tickY : 400))
                path.move(to: CGPoint(x: 20, y: tickY))
                path.addLine(to: CGPoint(x: 32, y: tickY))
            }
            .stroke(Color.white.opacity(0.16), lineWidth: 1)
            .clipped()
            .accessibilityHidden(true)
        }
    }

    /// The title, bright while it needs the person, shimmering while it runs, quieter once it is done.
    @ViewBuilder private var title: some View {
        let text = Text(lit).ccType(CC.type.body)
        if running && !reduceMotion {
            text.foregroundStyle(CC.text.secondary).overlay { HomeShimmer().mask { text } }
        } else if needsYou {
            text.foregroundStyle(CC.color.accent)
        } else if running {
            text.foregroundStyle(CC.text.secondary)
        } else if row.status == .running || SessionList.bucket(row) == .done {
            text.foregroundStyle(CC.text.quietSessionTitle)
        } else {
            text.foregroundStyle(CC.text.primary)
        }
    }

    /// Computer · what it asks or does, or for a finished session project · computer. The words give way before the
    /// computer's name; at the accessibility sizes the line wraps instead, so the words are never cut to a letter.
    @ViewBuilder private var second: some View {
        if typeSize.isAccessibilitySize {
            wrapped.ccType(CC.type.reading).fixedSize(horizontal: false, vertical: true)
                .preference(key: CCLineCut.self, value: false)
        } else {
            faded
        }
    }

    /// The second line as one text that wraps.
    private var wrapped: Text {
        let dot = Text(verbatim: " · ").foregroundStyle(CC.text.disabled)
        let place = content.computer.map { name in
            (ComputerKindMark.symbol(content.os).map { Text(Image(systemName: $0)) + Text(verbatim: " ") }
                ?? Text(verbatim: "")) + placeWords.reduce(Text(name)) { $0 + dot + Text(verbatim: $1) }
        }
        if let line = content.displayedLine {
            // Keep a shell option's leading hyphens with its name when the activity wraps.
            let words = line.replacingOccurrences(of: #"(?<!\S)--(?=\S)"#, with: "-\u{2060}-\u{2060}", options: .regularExpression)
            let said = Text(verbatim: words).foregroundStyle(lineColour)
            return place.map { ($0 + dot).foregroundStyle(CC.text.tertiary) + said } ?? said
        }
        let project = Text(content.project).foregroundStyle(CC.text.tertiary)
        return place.map { project + dot + $0.foregroundStyle(CC.text.tertiary) } ?? project
    }

    private var faded: some View {
        HStack(spacing: 7) {
            if let line = content.displayedLine {
                computer
                if content.computer != nil { separator }
                Text(line).ccType(CC.type.reading).foregroundStyle(lineColour).ccFade(reportsCut: true)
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
            HStack(spacing: 7) {
                HStack(spacing: 5) {
                    ComputerKindMark(os: content.os, size: 12)
                    Text(name).ccType(CC.type.reading)
                }
                ForEach(placeWords, id: \.self) { word in
                    separator
                    Text(word).ccType(CC.type.reading)
                }
            }
            .foregroundStyle(CC.text.tertiary)
            .lineLimit(1)
            .fixedSize()
        }
    }

    /// What follows the place, each past a · as the project's: its sandbox's state, and "Offline" for a computer not
    /// reached.
    private var placeWords: [String] { [content.state, labelsOffline ? RunListWords.offline : nil].compactMap { $0 } }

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
        let state =
            content.mark.summary.atLimit
            ? HomeLine.limitReached : content.mark.status == .idle ? "Your turn" : content.mark.statusWord
        let ago = ageAt.timeIntervalSince(content.since)
        return [
            row.title, state, content.displayedLine ?? content.project,
            content.computer.map { "on " + ([$0] + [content.state].compactMap { $0 }).joined(separator: " · ") },
            content.subSessions.map { RunListWords.subSessionCount($0.count) },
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
            let side = box.size.width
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
                            let inset = side / 5
                            path.move(to: CGPoint(x: inset, y: inset))
                            path.addLine(to: CGPoint(x: side - inset, y: side - inset))
                            path.move(to: CGPoint(x: side - inset, y: inset))
                            path.addLine(to: CGPoint(x: inset, y: side - inset))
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
