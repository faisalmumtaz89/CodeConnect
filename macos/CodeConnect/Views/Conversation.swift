import CodeConnectKit
import SwiftUI

/// A run's conversation as a reading column, oldest at the top, opened at the newest: your words, the agent's prose
/// and code, each tool call folded to one line with its output under it, a decision where it was made, and the run's
/// notices, less a "Turn complete" that something on screen already ends (`TimelineBuilder.drawn`, as the iPhone draws
/// them), and less a `sessions_start` call, which its ask stands in for; a request still waiting on you keeps its place
/// as one line, and is answered at the pane's foot, but an ask to start sessions is read whole in its place. A table the
/// app drives (`ConversationTable`): the app measures every row, keeps the reader's place through every change in the
/// same step, and builds only the rows near the screen. It opens at the newest row and follows new rows until the
/// reader scrolls up away from the end or opens a row to read it (`MacColumnLayout.following`); a reader who went up
/// stays where they are as rows land below or a page of earlier history lands above, and is followed again once they
/// come back to the end. Reaching the top pages back on its own, as the iPhone does (`Tail`). A reader away from the
/// end has the way back at the column's foot, saying how many rows arrived since they left (`LatestPill`).
struct Conversation: View {
    let model: AppModel
    let key: String
    /// The session's message edit, which a sent message's "…" opens.
    var edit: MessageEdit? = nil
    @Environment(Machines.self) private var machines
    @Environment(Setup.self) private var setup
    @Environment(\.openSession) private var openSession
    @Environment(RowMenu.self) private var rowMenu
    @State private var tail = Tail()
    @State private var latest = Latest()
    @Environment(\.agentsShown) private var agentsShown

    var body: some View {
        let shown = model.shown(for: key)
        let store = AppearanceStore.shared
        ConversationTable(
            model: model, key: key,
            items: TimelineBuilder.withoutAnsweredMessageCards(
                TimelineBuilder.withoutStartCalls(
                    TimelineBuilder.withoutMailRows(TimelineBuilder.drawn(shown?.timeline ?? [], keepingMail: true))),
                agent: model.shownSummary(for: key)?.agent),
            drawnThrough: shown?.drawnThrough ?? 0, gap: shown?.gap,
            working: model.shownSummary(for: key).flatMap {
                WorkingLine.of(
                    summary: $0, shown: shown, stopping: model.codexStop(for: key) == .inFlight,
                    connected: model.connection.phase.isConnected)
            },
            tail: tail, latest: latest, machines: machines, folder: folder,
            openSession: openSession, rowMenu: rowMenu, edit: edit,
            metricsVersion: store.metricsVersion, agentsShown: agentsShown,
            isDark: store.activeIsDark, increasedContrast: store.effectiveIncreasedContrast)
            .overlay {
                if shown?.timeline.isEmpty ?? true { NothingRecorded(model: model, key: key) }
            }
            .overlay(alignment: .bottom) { LatestPill(latest: latest) }
            .onChange(of: model.isReadyToPage(key)) { _, ready in
                if ready { tail.wake() }
            }
            .onAppear { [weak model] in
                tail.reachedTop = { [weak model, key] in model?.reachedTop(key: key) }
                tail.pageBackOnItsOwn = { [weak model, key] in model?.pageBackOnItsOwn(key: key) }
            }
        #if DEBUG
            .modifier(ShownOut(model: model, key: key))
        #endif
    }

    /// The session's folder when it runs on this Mac, its computer's daemon being this Mac's (`Setup.localMachineID`):
    /// its replies' file links open from there. Nil for a session on another computer, whose files are not here.
    private var folder: String? {
        #if DEBUG
            // `-CC_RUNS_HERE <folder>`: a test launch's sessions run on this Mac, in that folder.
            if let here = UserDefaults.standard.string(forKey: "CC_RUNS_HERE") { return here }
        #endif
        guard let thisMac = setup.localMachineID, model.connection.helloAck?.machineID == thisMac else { return nil }
        return model.shownSummary(for: key)?.cwd
    }
}

/// Whether the reader is away from the conversation's end, and how many rows arrived since they left: written by the
/// column (`ConversationColumn`), read by `LatestPill` alone, so a change repaints the pill and nothing else.
@Observable @MainActor final class Latest {
    var away = false
    var count = 0
    /// To the end, as End takes the reader there.
    @ObservationIgnored var jump: () -> Void = {}
}

/// The way back to the conversation's end, as the iPhone's: at the column's foot while the reader is away from the
/// end, "3 new ↓" or "Latest ↓" (Kit's words), raised off the rows by its shadow. Never drawn at the end, so it covers no
/// last line; only its capsule takes a click. Shown and gone by a cut.
private struct LatestPill: View {
    let latest: Latest

    var body: some View {
        if latest.away {
            Button { latest.jump() } label: {
                HStack(spacing: Theme.size(6)) {
                    Text(SessionWords.latest(new: latest.count)).font(Theme.ui(12.5, .medium))
                    Image(systemName: "arrow.down").font(.system(size: Theme.size(10), weight: .semibold)).accessibilityHidden(true)
                }
                .foregroundStyle(Theme.text)
                .padding(.horizontal, Theme.size(12))
                .frame(height: Theme.size(24))
                .background(Theme.palette.latestPillFill, in: Capsule())
                .overlay(Capsule().strokeBorder(Theme.cardBorder))
                .shadow(color: Theme.palette.latestPillShadow, radius: Theme.palette.isDark ? Theme.size(12) : Theme.size(10), y: Theme.palette.isDark ? Theme.size(8) : Theme.size(4))
                .contentShape(Capsule())
            }
            .buttonStyle(.hover(radius: Theme.size(12), over: true, id: "session.latest"))
            .padding(.bottom, Theme.size(12))
            .accessibilityLabel(SessionWords.jumpToLatest)
            .accessibilityValue(SessionWords.latest(new: latest.count))
            .accessibilityIdentifier("session.latest")
        }
    }
}

/// An empty conversation, as the iPhone says it: nothing recorded yet, and that its events appear here; on a run that
/// takes no reply, only that nothing was recorded.
private struct NothingRecorded: View {
    let model: AppModel
    let key: String

    var body: some View {
        VStack(spacing: Theme.size(12)) {
            Image(systemName: "clock")
                .font(.system(size: Theme.size(26), weight: .light))
                .foregroundStyle(Theme.text3)
                .padding(.bottom, Theme.size(4))
                .accessibilityHidden(true)
            let ended = model.shownSummary(for: key)?.takesNoReply == true
            Text(SessionWords.nothingRecorded(endedRun: ended)).font(Theme.ui(15, .semibold)).foregroundStyle(Theme.text)
            if !ended {
                Text(SessionWords.eventsAppearHere).font(Theme.ui(12.5)).foregroundStyle(Theme.text2)
            }
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, Theme.size(28))
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("session.nothingRecorded")
    }
}

/// The row above the first: while a page of earlier history is on its way it says so, at one height either way.
/// Reaching the top is what asks for the page (`Tail`).
struct Earlier: View {
    let model: AppModel
    let key: String

    var body: some View {
        let loading = model.isLoadingEarlier(key)
        Text(SessionWords.loadingEarlier)
            .font(Theme.ui(12))
            .foregroundStyle(Theme.text3)
            .frame(maxWidth: .infinity)
            .opacity(loading ? 1 : 0)
            .accessibilityHidden(!loading)
            .accessibilityIdentifier("session.earlier")
    }
}

struct ConversationRow: View {
    let item: TimelineItem
    let model: AppModel
    /// The session it is in.
    let key: String

    var body: some View {
        row.modifier(EditDim(seq: item.seq))
    }

    @ViewBuilder private var row: some View {
        if case .approval(let approval) = item.content, approval.isPending, !RequestBlock.asksToStart(approval) {
            // One element, named by its words.
            WaitingLine().accessibilityIdentifier("session.row.\(item.id)")
        } else {
            content
                // One element per row: an identifier on a row of several texts otherwise lands on each.
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("session.row.\(item.id)")
        }
    }

    @ViewBuilder private var content: some View {
        switch item.content {
        case .userMessage(let text, let isCommand):
            if let main = item.briefFrom {
                BriefBox(text: text, mainUID: main, time: item.date, id: "session.brief.\(item.id)")
            } else {
                if isCommand || item.notSent {
                    Prompt(text: text, isCommand: isCommand, notSent: item.notSent)
                } else {
                    Prompt(text: text, isCommand: isCommand, notSent: false)
                        .modifier(MessageMore(item: item, text: text, model: model, key: key))
                }
            }
        case .agentMessage(let text, let isInterrupted):
            Prose(text: text, isInterrupted: isInterrupted)
        case .tool(let tool):
            ToolLine(tool: tool, id: item.id)
        case .approval(let approval):
            RequestBlock(approval: approval, model: model)
        case .notice(let notice):
            // One column, leading: a notice and the block of what it started.
            VStack(alignment: .leading, spacing: 0) {
                if let sent = notice.sentMail {
                    SentRow(mail: sent, here: model.machineName, id: "session.sent.\(sent.messageID)")
                } else if let received = notice.receivedMail {
                    // A report's own message carries its report: how its turn ended, and its words without the
                    // envelope ccd mailed the agent.
                    ReceivedBox(
                        mail: received, outcome: notice.report?.outcome, words: notice.report?.text,
                        here: model.machineName,
                        id: "session.received.\(received.messageID)")
                } else if let report = notice.report {
                    ReportBox(report: report)
                } else if let startedBy = notice.startedBy {
                    StartedByLine(startedBy: startedBy)
                } else if notice.kind == .sessionStart, let summary = model.shownSummary(for: key) {
                    NoticeLine(start: notice, summary: summary)
                } else {
                    NoticeLine(notice: notice)
                }
                if !notice.started.isEmpty { StartedBlock(sessions: notice.started, reports: notice.reports) }
            }
        }
    }
}

/// Where a request still waiting on you was asked: one line in its place, pointing at the pane's foot, where the
/// request itself is read and answered.
private struct WaitingLine: View {
    var body: some View {
        HStack(spacing: Theme.size(8)) {
            Image(systemName: "arrow.down.circle").font(.system(size: Theme.size(11))).foregroundStyle(Theme.amber)
                .accessibilityHidden(true)
            Text("Waiting for you below").font(Theme.ui(12.5)).foregroundStyle(Theme.text2)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Waiting for you below")
    }
}

/// What you said: one raised block, a slash command in the code face, and the files it carried as tiles under it (read
/// back from its text, Kit's `AttachedFiles`); under them, when a Stop cancelled the send, the composer's own note shape
/// saying so.
private struct Prompt: View {
    let text: String
    let isCommand: Bool
    let notSent: Bool

    var body: some View {
        let sent = AttachedFiles.split(text)
        VStack(alignment: .leading, spacing: Theme.size(6)) {
            if !sent.words.isEmpty { block(sent.words) }
            if !sent.paths.isEmpty { SentFiles(paths: sent.paths) }
            if notSent {
                HStack(alignment: .firstTextBaseline, spacing: Theme.size(6)) {
                    Image(systemName: "exclamationmark.circle").foregroundStyle(Theme.amber).accessibilityHidden(true)
                    Text("Not sent: stopped").foregroundStyle(Theme.text2)
                }
                .font(Theme.ui(12))
            }
        }
    }

    private func block(_ text: String) -> some View {
        let size = CGFloat(TypographyPreferences.defaultReadingSize)
        let font = isCommand ? Theme.monoFont(max(9, 12.5 + Theme.typography.codeDelta)) : Prose.font(size)
        let leading = max(0, font.pointSize * 1.45 - NSLayoutManager().defaultLineHeight(for: font))
        let shape = RoundedRectangle(cornerRadius: Theme.promptRadius)
        return Text(text)
            .font(isCommand ? Theme.code(12.5) : Theme.reading(size))
            .foregroundStyle(Theme.text)
            .lineSpacing(leading)
            .textSelection(.enabled)
            .padding(.horizontal, Theme.promptHorizontalInset)
            .padding(.vertical, Theme.promptVerticalInset + leading / 2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.raised, in: shape)
            .overlay(shape.strokeBorder(Theme.hairline, lineWidth: Theme.promptStroke))
    }
}

/// A tool call folded to one line: how it ended, its name, what it was given and how long it took. One with what it was
/// sent or what came back opens to show them, in that order, as the iPhone does.
private struct ToolLine: View {
    let tool: ToolItem
    let id: String
    @State private var ownOpen = false
    @Environment(RowOpenings.self) private var openings: RowOpenings?
    @Environment(\.conversationTail) private var tail

    private var open: Bool { openings?.tool ?? ownOpen }

    /// What it was sent, what came back, or that the computer cut it short: something to open.
    private var opens: Bool { tool.input?.isNull == false || tool.output?.isEmpty == false || tool.isTruncated }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.size(8)) {
            if opens {
                Button { toggle() } label: { line(opens: true) }
                    // The row spans the column: its fill ends on both of its edges.
                    .buttonStyle(.hover(bare: true, flush: [.leading, .trailing], id: "session.tool.\(id)"))
                    .accessibilityLabel(spoken)
                    .accessibilityIdentifier("session.tool.\(id)")
                    .accessibilityValue(open ? "open" : "closed")
                if open {
                    if let input = tool.input, !input.isNull { CodeBlock(text: input.prettyJSONString) }
                    if let output = tool.output, !output.isEmpty { CodeBlock(text: output) }
                    // Kit marks the call or its result cut whole by the computer: which one, the row cannot tell.
                    if tool.isTruncated {
                        Text(SessionWords.cutShort)
                            .font(Theme.ui(11.5)).foregroundStyle(Theme.text3)
                    }
                }
            } else {
                // One element either way, found by the same id; its name starts with how the call stands.
                line(opens: false)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(spoken)
                    .accessibilityIdentifier("session.tool.\(id)")
            }
        }
    }

    /// Opening the row is choosing to read it: the follow hears first, before the row grows.
    private func toggle() {
        if !open { tail?.leave() }
        if let openings { openings.tool.toggle() } else { ownOpen.toggle() }
    }

    /// How the call reads aloud: how it stands, the tool, what it was given and how long it took.
    private var spoken: String {
        [tool.status.label, tool.name, tool.argument ?? "", tool.durationMS.map { Format.duration(ms: $0) } ?? ""]
            .filter { !$0.isEmpty }.joined(separator: ", ")
    }

    private func line(opens: Bool) -> some View {
        HStack(spacing: Theme.size(7)) {
            Image(systemName: Self.symbol(tool.status))
                .font(.system(size: Theme.size(11)))
                .foregroundStyle(tool.status == .failed ? Theme.red : Theme.text3)
                .frame(width: Theme.size(14))
                // Hidden: a checkmark symbol in a button's label marks the button selected; the name carries the word.
                .accessibilityHidden(true)
            // A long name keeps its end, the tool, in view.
            Text(tool.name).font(Theme.ui(12.5)).foregroundStyle(Theme.text2).fadingLine(start: true)
            if let argument = tool.argument, !argument.isEmpty {
                // A command reads from its start; any other argument, a path most often, keeps its end in view.
                Fading(start: !isCommandTool(tool.name)) {
                    Text(argument.oneLine).font(Theme.mono(11.5)).foregroundStyle(Theme.text3)
                }
            }
            if let ms = tool.durationMS {
                Text(Format.duration(ms: ms)).font(Theme.mono(11)).foregroundStyle(Theme.text3)
            }
            if opens {
                Image(systemName: open ? "chevron.down" : "chevron.right")
                    .font(.system(size: Theme.size(8.5), weight: .semibold))
                    .foregroundStyle(Theme.text3)
                    .accessibilityHidden(true)
            }
            Spacer(minLength: 0)
        }
    }

    static func symbol(_ status: ToolStatus) -> String {
        switch status {
        case .running: "circle.dotted"
        case .succeeded: "checkmark.circle"
        case .failed: "xmark.circle"
        case .interrupted: "stop.circle"
        case .denied: "hand.raised"
        case .unresolved: "questionmark.circle"
        }
    }
}

/// Something the run reported about itself, quiet unless it went wrong; and the run's missed-events notice, where the
/// Kit places it (`GapNotice.index(in:)`), as a warning whose Dismiss at the trailing edge lets it go
/// (`AppModel.dismissGap`), as the iPhone's marker does.
/// A folded run of calls (`ConversationRows`), as Orca draws one: its category's mark (a wrench for a mixed run), one
/// sentence in the tool's quiet words ("Read 3 files, ran 2 commands, and edited 1 file"), what failed or was cut short
/// after it, a check once every call finished well, and the chevron that turns down when it is open. While it ends a
/// running turn its words are in the present tense, at the text's full colour and pulsing (not under Reduce Motion),
/// with the latest call named after them. No duration: each call keeps its own, under it.
struct ToolRunLine: View {
    let toolRun: ConversationRows.ToolRun
    let toggle: () -> Void
    /// How far a run's calls are set in under it: their marks stand under its words.
    static var inset: CGFloat { Theme.size(21) }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dim = false

    var body: some View {
        let words = toolRun.words
        Button(action: toggle) {
            HStack(alignment: .firstTextBaseline, spacing: Theme.size(7)) {
                Image(systemName: Self.mark(toolRun.tools)).font(.system(size: Theme.size(11))).foregroundStyle(Theme.text3)
                    .frame(width: Theme.size(14)).accessibilityHidden(true)
                Text(words).font(Theme.ui(12.5)).foregroundStyle(toolRun.isLive ? Theme.text : Theme.text3)
                    .fadingLines(2)
                    .opacity(toolRun.isLive && dim ? 0.5 : 1)
                    .layoutPriority(1)
                if let marks {
                    Text("· " + marks).font(Theme.ui(11)).monospacedDigit().foregroundStyle(Theme.text3).fixedSize()
                }
                if !toolRun.isLive, toolRun.succeeded {
                    Image(systemName: "checkmark").font(.system(size: Theme.size(9), weight: .semibold)).foregroundStyle(Theme.text3)
                        .accessibilityHidden(true)
                }
                if toolRun.isLive, let latest {
                    Fading { Text(latest.oneLine).font(Theme.ui(11)).foregroundStyle(Theme.text3) }
                }
                Image(systemName: toolRun.isOpen ? "chevron.down" : "chevron.right")
                    .font(.system(size: Theme.size(8.5), weight: .semibold)).foregroundStyle(Theme.text3).accessibilityHidden(true)
                Spacer(minLength: 0)
            }
        }
        .buttonStyle(.hover(bare: true, flush: [.leading, .trailing], id: "session.run.\(toolRun.place)"))
        .accessibilityLabel([words, marks].compactMap { $0 }.joined(separator: ", "))
        .accessibilityIdentifier("session.run.\(toolRun.place)")
        .accessibilityValue(toolRun.isOpen ? "open" : "closed")
        .onAppear { pulse(toolRun.isLive) }
        .onChange(of: toolRun.isLive) { _, live in pulse(live) }
    }

    /// "1 failed, 1 interrupted", or nil when nothing did.
    private var marks: String? {
        let parts = [toolRun.failed > 0 ? "\(toolRun.failed) failed" : nil, toolRun.interrupted > 0 ? "\(toolRun.interrupted) interrupted" : nil]
            .compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    /// The call the run is on, as its own row names it.
    private var latest: String? {
        guard let last = toolRun.tools.last else { return nil }
        return [last.name, last.argument].compactMap { $0 }.joined(separator: " ")
    }

    private func pulse(_ live: Bool) {
        guard live, !reduceMotion else {
            dim = false
            return
        }
        withAnimation(.easeInOut(duration: 1).repeatForever(autoreverses: true)) { dim = true }
    }

    /// The run's mark: its calls' one category's, or a wrench for a run of more than one.
    static func mark(_ tools: [ToolItem]) -> String {
        let categories = Set(tools.map(\.category))
        guard categories.count == 1, let category = categories.first else { return "wrench.adjustable" }
        switch category {
        case .read: return "eye"
        case .search: return "magnifyingglass"
        case .list: return "folder"
        case .command: return "terminal"
        case .edit: return "pencil"
        case .web: return "globe"
        case .mcp: return "powerplug"
        case .agent: return "person.crop.circle"
        case .plan: return "checklist"
        case .other: return "wrench.adjustable"
        }
    }
}

/// The column's foot while the run works: "Working 0:45" in a notice's quiet words, its mark the fleet's running
/// one. Its clock ticks here alone, each second, so nothing else on screen is measured or moved for it; VoiceOver
/// hears "Working" once, not each digit.
struct WorkingFoot: View {
    let line: WorkingLine

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.size(7)) {
            // The fleet's running mark (`FleetList`'s status ring), not a tool's waiting one: the run is at work.
            ZStack {
                Circle().strokeBorder(Theme.text3.opacity(0.5), lineWidth: 1.5)
                Circle().trim(from: 0, to: 0.62).stroke(Theme.text, lineWidth: 1.5).rotationEffect(.degrees(-90))
                    .padding(Theme.size(0.75))
            }
            .frame(width: Theme.size(11), height: Theme.size(11)).frame(width: Theme.size(14))
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Text(SessionWords.working(since: line.since, now: context.date))
                    .font(Theme.ui(12.5)).foregroundStyle(Theme.text2).monospacedDigit()
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(SessionWords.workingSpoken)
        .accessibilityIdentifier("conversation.working")
    }
}

struct NoticeLine: View {
    let severity: NoticeSeverity
    let title: String
    let detail: String?
    var dismiss: (() -> Void)? = nil
    /// A turn the person stopped: its row takes the stopped call's own mark, as the iPhone's does.
    var stopped = false
    /// A session's start: its row takes the agent's mark.
    var agent: AgentKind? = nil

    init(notice: NoticeItem) {
        severity = notice.severity
        title = notice.title
        detail = notice.detail
        stopped = notice.kind == .turnInterrupted
    }

    /// A session's start on one line, as the composer names its agent and model (`SessionWords.started`).
    init(start notice: NoticeItem, summary: SessionSummary) {
        severity = notice.severity
        title = SessionWords.started(notice, summary: summary)
        detail = nil
        agent = summary.agent
    }

    init(gap: GapNotice, dismiss: @escaping () -> Void) {
        severity = .warning
        title = gap.message
        detail = nil
        self.dismiss = dismiss
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.size(7)) {
            Group {
                if let agent {
                    AgentIcon(agent, size: Theme.size(11))
                } else {
                    Image(
                        systemName: stopped
                            ? "stop.circle"
                            : severity == .failure || severity == .warning ? "exclamationmark.circle" : "info.circle"
                    )
                    .font(.system(size: Theme.size(11)))
                }
            }
            .foregroundStyle(severity == .failure ? Theme.red : severity == .warning ? Theme.amber : Theme.text3)
            // The tool line's mark width: a notice's words and a tool's name start on one edge.
            .frame(width: Theme.size(14))
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Theme.size(3)) {
                Text(title).font(Theme.ui(12.5)).foregroundStyle(Theme.text2)
                    .fixedSize(horizontal: false, vertical: true)
                if let detail, !detail.isEmpty {
                    Text(detail).font(Theme.ui(12)).foregroundStyle(Theme.text3).textSelection(.enabled)
                }
            }
            if let dismiss {
                Spacer(minLength: Theme.size(12))
                ActionButton(title: "Dismiss", key: nil, prominent: false, id: "conversation.gap.dismiss", action: dismiss)
                    // Its word whole: the sentence wraps first.
                    .fixedSize()
                    .accessibilityLabel("Dismiss this notice")
            }
        }
    }
}

#if DEBUG
    /// `-CC_SHOWN_OUT <path>`: each time the open run's rows change, the ids of the rows the column draws
    /// (`TimelineBuilder.drawn` of `shown(for:)`), one per line, then whether its head is cut, so a test compares the
    /// screen with them from outside the app.
    private struct ShownOut: ViewModifier {
        let model: AppModel
        let key: String

        func body(content: Content) -> some View {
            let shown = model.shown(for: key)
            let lines = TimelineBuilder.drawn(shown?.timeline ?? []).map(\.id) + ["headTruncated=\(shown?.headTruncated ?? false)"]
            content.task(id: lines) {
                guard let path = UserDefaults.standard.string(forKey: "CC_SHOWN_OUT") else { return }
                try? (lines.joined(separator: "\n") + "\n").write(toFile: path, atomically: true, encoding: .utf8)
            }
        }
    }
#endif
