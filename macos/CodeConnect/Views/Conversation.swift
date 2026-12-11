import CodeConnectKit
import SwiftUI

/// A run's conversation as a reading column, oldest at the top, opened at the newest: your words, the agent's prose
/// and code, each tool call folded to one line with its output under it, a decision where it was made, and the run's
/// notices, less a "Turn complete" that something on screen already ends (`TimelineBuilder.drawn`, as the iPhone draws
/// them), and less a `sessions_start` call, which its ask stands in for; a request still waiting on you keeps its place
/// as one line and is read and answered at the pane's foot. A table the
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
    let latest: Latest
    @Environment(\.agentsShown) private var agentsShown

    var body: some View {
        let shown = model.shown(for: key)
        let store = AppearanceStore.shared
        let rows = conversationItems(shown)
        ConversationTable(
            model: model, key: key,
            items: TimelineBuilder.withoutAnsweredMessageCards(
                TimelineBuilder.withoutStartCalls(
                    TimelineBuilder.withoutMailRows(TimelineBuilder.drawn(rows, keepingMail: true))),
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
                if rows.isEmpty { NothingRecorded(model: model, key: key) }
            }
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

    private func conversationItems(_ shown: SessionState.Shown?) -> [TimelineItem] {
        guard let shown else { return [] }
        let cards = Set(model.stoppedCards(for: key).map(\.requestID))
        var items = shown.timeline.filter { item in
            item.stoppedRequestID.map { !cards.contains($0) } ?? true
        }
        if let opening = shown.opening, opening.seq <= shown.drawnThrough, model.shownSummary(for: key)?.startedBy == nil,
            !items.contains(where: { $0.id == opening.id })
        {
            items.insert(opening, at: items.firstIndex { $0.seq > opening.seq } ?? items.endIndex)
        }
        if let summary = model.shownSummary(for: key), summary.atLimit,
            let last = items.last, case .notice(var notice) = last.content,
            let message = notice.failureMessage, !message.isEmpty
        {
            notice.title = message
            notice.detail = "\(summary.agent.productName) · \(Format.clock(last.date, now: last.date))"
            items[items.count - 1] = TimelineItem(id: last.id, seq: last.seq, date: last.date, content: .notice(notice))
        }
        return items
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
struct LatestPill: View {
    let latest: Latest

    var body: some View {
        if latest.away {
            Button { latest.jump() } label: {
                HStack(spacing: Theme.size(5)) {
                    Text(SessionWords.latest(new: latest.count)).font(Theme.ui(12))
                    Image(systemName: "arrow.down.circle").font(.system(size: Theme.size(10))).accessibilityHidden(true)
                }
                .foregroundStyle(Theme.text)
                .padding(.horizontal, Theme.size(10))
                .frame(height: Theme.size(24))
                .background(Theme.palette.latestPillFill, in: Capsule())
                .overlay(Capsule().strokeBorder(Theme.cardBorder))
                .shadow(color: Theme.palette.latestPillShadow, radius: Theme.palette.isDark ? Theme.size(12) : Theme.size(10), y: Theme.palette.isDark ? Theme.size(8) : Theme.size(4))
                .contentShape(Capsule())
            }
            .buttonStyle(.hover(radius: Theme.size(12), over: true, id: "session.latest"))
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
        if case .approval(let approval) = item.content, approval.isPending {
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
                } else if let other = notice.continuation {
                    ContinuationLine(title: notice.title, sessionUID: other)
                } else if notice.kind == .sessionStart, let summary = model.shownSummary(for: key) {
                    let shown = model.shown(for: key)
                    let firstMessage = shown?.opening?.id == item.id
                        && FleetStatusRule.status(summary: summary, shown: shown, reviewedSeq: 0) == .idle
                    NoticeLine(start: notice, summary: summary, firstMessage: firstMessage)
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
        HStack(spacing: Theme.size(7)) {
            Image(systemName: "arrow.down.circle").font(.system(size: Theme.size(11))).foregroundStyle(Theme.amber)
                .frame(width: Theme.size(14))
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

    /// Codex supplies the parsed action beside the shell command. Keep a compound command whole.
    private var action: (name: String, argument: String?) {
        if tool.name == "command", tool.category == .read,
            let actions = tool.input?["command_actions"]?.arrayValue, actions.count == 1,
            let path = actions[0]["path"]?.stringValue, !path.isEmpty
        {
            return ("Read", path.displaySafe)
        }
        return (tool.name, tool.argument)
    }

    /// How the call reads aloud: how it stands, the tool, what it was given and how long it took.
    private var spoken: String {
        [tool.status.label, action.name, action.argument ?? "", duration ?? ""]
            .filter { !$0.isEmpty }.joined(separator: ", ")
    }

    private var duration: String? {
        guard let ms = tool.durationMS else { return nil }
        if ms > 0 && ms < 100 { return "\(ms)ms" }
        if ms >= 60_000 { return Format.duration(ms: ms) }
        let seconds = Double(ms) / 1000
        return seconds.formatted(.number.precision(.fractionLength(0...1))) + "s"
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
            Text(action.name).font(Theme.ui(12.5)).foregroundStyle(Theme.text2).fadingLine(start: true)
            if let argument = action.argument, !argument.isEmpty {
                // A command reads from its start; any other argument, a path most often, keeps its end in view.
                Fading(start: !isCommandTool(action.name)) {
                    Text(argument.oneLine).font(Theme.mono(11.5)).foregroundStyle(Theme.text3)
                }
            }
            if let duration {
                Text(duration).font(Theme.mono(11)).foregroundStyle(Theme.text3)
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
    var firstMessage = false

    init(notice: NoticeItem) {
        severity = notice.severity
        title = notice.title
        detail = notice.detail
        stopped = notice.kind == .turnInterrupted
    }

    /// A session's start on one line, as the composer names its agent and model (`SessionWords.started`).
    init(start notice: NoticeItem, summary: SessionSummary, firstMessage: Bool) {
        severity = notice.severity
        self.firstMessage = firstMessage && notice.title == SessionWords.sessionStarted
        var start = notice
        if self.firstMessage, !summary.sessionUID.isEmpty, summary.sessionID != summary.sessionUID {
            start.title = "Session started at the computer"
        }
        let mainFolder = self.firstMessage && summary.repo?.mainPath == summary.cwd
        title = SessionWords.started(start, summary: summary) + (mainFolder ? " · in the main folder" : "")
        detail = nil
    }

    init(gap: GapNotice, dismiss: @escaping () -> Void) {
        severity = .warning
        title = gap.message
        detail = nil
        self.dismiss = dismiss
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.size(7)) {
            Image(
                systemName: stopped
                    ? "stop.circle"
                    : severity == .failure || severity == .warning ? "exclamationmark.circle" : "info.circle"
            )
            .font(.system(size: Theme.size(11)))
            .foregroundStyle(severity == .failure ? Theme.red : severity == .warning ? Theme.amber : Theme.text3)
            // The tool line's mark width: a notice's words and a tool's name start on one edge.
            .frame(width: Theme.size(14))
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Theme.size(3)) {
                Text(title).font(Theme.ui(12.5)).foregroundStyle(Theme.text2)
                    .fixedSize(horizontal: false, vertical: true)
                if firstMessage {
                    Text("Waiting for your first message. Its title names the session.")
                        .font(Theme.ui(12)).foregroundStyle(Theme.text3)
                        .padding(.top, Theme.size(11))
                }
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
