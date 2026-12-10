import CodeConnectKit
import SwiftUI

/// One row of the semantic timeline.
///
/// The vertical rhythm — 8pt inside a turn, 20pt between turns — is owned by the
/// list, not by the rows, so a row cannot invent its own spacing and pull the
/// whole column out of true.
///
/// **No clock reaches this row.**
///
/// It used to take a `now` that `SessionDetailView` read from `AppModel.now`,
/// which advances every second. One of the five kinds of row draws an age; the
/// other four never look at the clock at all — but `now` was a stored property,
/// so every row in the timeline became a new value once a second, and this type
/// holds a closure, which is enough to stop SwiftUI proving two of its values
/// equal. Every realized row therefore re-evaluated its body once a second.
/// Measured on a 400-event timeline, untouched: **456 row bodies per second**,
/// when the timeline was a `LazyVStack` that had realized all of them.
///
/// The one row that draws an age owns its own clock now — see `ApprovalRow` —
/// so nothing here has a reason to change when only the time has.
struct TimelineRow: View {
    let item: TimelineItem
    /// Needed to read a card's risk: whether the daemon classifies decides
    /// whether an absent `risk_class` means "medium" or "this daemon never
    /// said".
    let profile: DaemonProfile
    /// The run, whose agent decides whether a card is Claude's question and whose agent and model name its start.
    let summary: SessionSummary?
    private var agent: AgentKind? { summary?.agent }
    /// Why the run's computer cannot be reached now, which a question says
    /// while nothing is known of it.
    let linkReason: String?
    /// Fired after a long message collapses, with this row's own id, so the
    /// screen can bring the row back under the viewport — see `AgentMessageRow`.
    var onCollapse: ((String) -> Void)? = nil
    /// Fired the instant a long message expands: the reader has chosen to
    /// read history, and the screen's tail-following must know *now*.
    var onExpand: (() -> Void)? = nil
    /// Fired when the reader asks to rewind the session back to a user prompt (`item.seq`).
    var onRewind: ((UInt64) -> Void)? = nil
    let onOpenApproval: (ApprovalItem) -> Void

    var body: some View {
        switch item.content {
        case .userMessage(let text, let isCommand):
            if let main = item.briefFrom {
                BriefBox(text: text, mainUID: main, date: item.date, id: "session.brief.\(item.id)")
            } else {
                let rewindAction: (() -> Void)? =
                    (!isCommand && !item.notSent && (summary?.rewind?.prompts?.contains(item.seq) ?? true)) ? onRewind.map { callback in { callback(item.seq) } } : nil
                UserMessageRow(
                    text: text, date: item.date, isCommand: isCommand, notSent: item.notSent,
                    onRewind: rewindAction)
            }
        case .agentMessage(let text, let isInterrupted):
            AgentMessageRow(
                text: text, isInterrupted: isInterrupted,
                onCollapse: { onCollapse?(item.id) }, onExpand: onExpand)
        case .tool(let tool):
            ToolRow(tool: tool)
        case .approval(let approval):
            if let questions = DecisionCard.questionCard(card: approval.card, agent: agent) {
                QuestionRow(
                    approval: approval, questions: questions,
                    risk: approval.assessment(profile: profile).effective,
                    answersQuestions: profile.knownAnswersQuestions, linkReason: linkReason,
                    agent: agent, resolvesCodexCards: profile.resolvesCodexCards
                ) { onOpenApproval(approval) }
            } else {
                ApprovalRow(
                    approval: approval, risk: approval.shownRisk(profile: profile) ?? .low, agent: agent
                ) { onOpenApproval(approval) }
            }
        case .notice(let notice):
            if let sent = notice.sentMail {
                SentRow(mail: sent)
            } else if let received = notice.receivedMail {
                // A report's own message carries its report: how its turn ended, and its words.
                ReceivedBox(mail: received, report: notice.report)
            } else if let report = notice.report {
                ReportBox(report: report)
            } else if let startedBy = notice.startedBy {
                StartedByRow(startedBy: startedBy)
            } else if notice.kind == .sessionStart, let summary {
                NoticeRow(notice: Self.startLine(notice, summary: summary), date: item.date, agent: summary.agent)
            } else {
                NoticeRow(notice: notice, date: item.date)
            }
        }
    }
}

extension TimelineRow {
    /// A session's start on one line, as the composer names its agent and model (board 51): "Session started · Claude
    /// Code · Opus 5.5" (`SessionWords.started`, as the Mac draws it).
    static func startLine(_ notice: NoticeItem, summary: SessionSummary) -> NoticeItem {
        var line = notice
        line.title = SessionWords.started(notice, summary: summary)
        line.detail = nil
        return line
    }
}

/// The session screen's own two columns — **the same two the whole app has**.
///
/// This used to be a third content column. The list supplies a 16pt margin, the
/// gutter was 16 and the gap 12, so every line of text on the session screen
/// started at 44 while the fleet's started at 52 and the Deck's at 16: four left
/// edges where the app allows two — 32 for marks and glyphs, 52 for language.
/// The gutter is 24 now, so text lands on 52 exactly as it does on a fleet row,
/// and its marks are centred on the app's one mark axis, 36 from the screen's
/// edge, by `ccGutterMark()` (measured at L: a tool glyph spans 26.7–44.7,
/// centre 35.7).
///
/// Named rather than repeated so a tool row and a notice row cannot drift
/// apart, which is exactly what happened when each of them owned
/// its own padding.
enum TimelineSpine {
    /// Holds the tool glyph and the notice glyph: 16 → 40
    /// from the screen's edge, each centred on the mark axis (`ccGutterMark()`).
    static let gutter: CGFloat = CC.space.xl
    static let gap: CGFloat = CC.space.sm
    /// 24 (gutter) + 12 (gap) = 36 from the list's leading edge; **52** from the
    /// screen's.
    static let content: CGFloat = gutter + gap
    /// A row's glyph beside `reading` words, centred on their first line by
    /// `.ccMark(beside: CC.type.reading)`.
    static let mark: CGFloat = 12
}

extension View {
    /// Places a mark in the timeline's gutter column, **centred on the app's
    /// one mark axis** (`CCColumn.markCentre`, 36 on screen) rather than pushed
    /// against the column's edge, where a 10pt dot and an 18pt glyph ended on
    /// one line and centred on two.
    ///
    /// **Never against the text.** At accessibility sizes a glyph outgrows the
    /// gutter, and centred it would touch the words beside it; a mark that wide
    /// moves left until `CCColumn.markClearance` separates them.
    func ccGutterMark() -> some View {
        alignmentGuide(.leading) { mark in
            max(
                mark.width / 2 - CCColumn.markCentre,
                mark.width - (TimelineSpine.content - CCColumn.markClearance))
        }
        .frame(width: TimelineSpine.gutter, alignment: .leading)
    }
}

// MARK: - Messages

/// What you said, in a quiet surface on Claude's own reading lane.
///
/// Your words and the reply they prompted start on one edge, 28pt from the
/// screen's, so a conversation reads down one line. Nothing marks the row in
/// the gutter: "YOU" and the raised surface already say whose words these are.
struct UserMessageRow: View {
    let text: String
    let date: Date
    /// A slash command the user issued — `/model sonnet` — rendered in the
    /// kit's command typography rather than prose, because every character
    /// position in a command is load-bearing.
    var isCommand: Bool = false
    /// The daemon told us a Stop cancelled this send: the row reads "Not sent:
    /// stopped", and its words stand as a card above the reply box (`StoppedCardsStrip`).
    var notSent: Bool = false
    /// Edit this message and send it again from here (a rewind), when the session can be rewound.
    var onRewind: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: CC.space.xxs) {
            HStack(spacing: CC.space.xs) {
                Text("YOU")
                    .ccType(CC.type.micro)
                    .foregroundStyle(CC.text.tertiary)
                if notSent {
                    Text("Not sent: stopped")
                        .ccType(CC.type.micro)
                        .foregroundStyle(CC.color.warning)
                }
                Spacer(minLength: CC.space.xs)
                Text(date, format: .dateTime.hour().minute())
                    .ccType(CC.type.monoSmall)
                    .foregroundStyle(CC.text.tertiary)
            }
            // **`YOU` is a text run, so it starts where text starts**: on the
            // reading lane, one `sm` step off the list's 16pt margin, where
            // Claude's reply starts too. The timestamp keeps the trailing edge.
            .padding(.leading, CC.space.sm)

            // The surface **hangs back by its own padding**, the kit's rule for
            // a surface on the reading lane (`CCColumn.hang`): border on the 16pt
            // page margin, words on 28 under `YOU` — the same edges a code block
            // or table in Claude's reply keeps.
            // Files the message carried: the daemon appends their paths to the words; they show as tiles.
            let parts = AttachedFiles.split(text)
            if !parts.words.isEmpty {
                Text(parts.words)
                    .ccType(isCommand ? CC.type.readingMono : CC.type.reading)
                    .foregroundStyle(CC.text.primary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(CC.space.sm)
                    .background(
                        CC.color.surfaceRaised,
                        in: RoundedRectangle(cornerRadius: CC.radius.md, style: .continuous))
            }
            if !parts.paths.isEmpty {
                SentAttachments(paths: parts.paths)
            }
        }
        // The message's menu takes the long press from its words' own Copy, so it carries Copy itself.
        .contextMenu {
            Button { CCPasteboard.copy(AttachedFiles.split(text).words) } label: {
                Label(RewindWords.copyAction, image: "copy")
            }
            if let onRewind {
                Button(action: onRewind) { Label(RewindWords.editAction, image: "pencil-simple") }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(notSent ? "You said: \(text). Not sent: stopped." : "You said: \(text)")
        .modifier(UserMessageRewindAccessibilityAction(onRewind: onRewind))
    }
}

private struct UserMessageRewindAccessibilityAction: ViewModifier {
    let onRewind: (() -> Void)?

    func body(content: Content) -> some View {
        if let onRewind {
            content.accessibilityAction(named: RewindWords.editAction, onRewind)
        } else {
            content
        }
    }
}

struct Prose: View {
    let text: String
    var codeLineLimit: Int? = 12

    var body: some View {
        VStack(alignment: .leading, spacing: CC.space.xxs) {
            ForEach(Array(AgentProse.segments(text).enumerated()), id: \.offset) {
                _, segment in
                switch segment {
                case .prose(let prose):
                    Text(AgentProse.inline(prose))
                        .ccType(CC.type.reading)
                        .foregroundStyle(CC.text.primary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                case .code(let code):
                    CCMonoBlock(code, lineLimit: codeLineLimit)
                case .table(let table):
                    AgentTableView(table: table)
                case .list(let list):
                    AgentListView(list: list)
                case .heading(let heading):
                    // One style for all six levels; the marker's job was
                    // hierarchy in a document, and here it is a title over
                    // a paragraph.
                    Text(AgentProse.inline(heading))
                        .ccType(CC.type.readingHeading)
                        .foregroundStyle(CC.text.primary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, CC.space.xs)
                }
            }
        }
    }
}

/// The ground of the timeline, and therefore **no container at all**.
///
/// Prose truncates at four lines with an explicit expander — long agent essays
/// are the main thing that makes a phone timeline unreadable — and the expansion
/// grows downward from the button, never yanking the reader upward.
struct AgentMessageRow: View {
    let text: String
    /// The turn was aborted while this reply was being written — the wire's
    /// `interrupted` flag, drawn rather than dropped. Silence here would let a
    /// half-sentence read as the whole answer.
    var isInterrupted: Bool = false
    /// Fired **before** the collapse, on a "Show less" tap. Collapsing removes
    /// a screen or more of height in place and the scroll view keeps its
    /// offset, which lands the reader in the blank where the text used to be.
    /// The screen anchors to this row while it is still expanded, so the
    /// height that vanishes goes from below the reader's eyes.
    var onCollapse: (() -> Void)? = nil
    /// Fired synchronously from the expand tap, before any layout moves.
    var onExpand: (() -> Void)? = nil
    @State private var expanded = false

    // CRLF is one grapheme to Swift, so counting "\n" alone misses every
    // line of a CRLF message — the same measured fact AgentProse.segments
    // splits around, applied to the collapse threshold.
    private var isLong: Bool {
        text.count > 280
            || text.split(whereSeparator: { $0 == "\n" || $0 == "\r\n" }).count > 4
    }

    var body: some View {
        // Spacing 0 at this level so the expander owns the whole gap on both
        // of its sides. Inherited from the stack, the gap above it was the
        // segment spacing and the gap below it was whatever the row's own
        // padding happened to be — two different numbers, and different again
        // depending on whether prose, a code block or a table came last.
        VStack(alignment: .leading, spacing: 0) {
            if isLong && !expanded {
                // The collapsed preview is ONE `Text`, whole-message. A
                // `lineLimit` on the segmented form below would clamp each
                // segment separately — four lines *per paragraph and per code
                // block* is not a four-line preview. Fences appear literally
                // here, which a preview can afford; the expansion renders them
                // properly.
                //
                // Clamped **only because the expander exists.** `isLong` is a
                // character-count proxy for rendered lines, and a proxy
                // misses: a 202-character sentence wraps to five lines on a
                // phone, and the old unconditional clamp amputated line five
                // with no button to reveal it. Below the threshold the message
                // renders whole; the clamp is the price of a "Show more",
                // never a tax on its absence.
                Text(AgentProse.inline(AgentProse.previewSource(text)))
                    .ccType(CC.type.reading)
                    .foregroundStyle(CC.text.primary)
                    .textSelection(.enabled)
                    .ccFade(lines: 4)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Prose(text: text)
            }
            // **The abort, said once, under the words it applies to.** Not a
            // banner and not a colour: an interrupted reply is still the
            // agent's prose, and the fact that it stops early belongs where the
            // stopping happened.
            if isInterrupted {
                HStack(alignment: .firstTextBaseline, spacing: CC.space.xxs) {
                    CCIcon("stop-circle", size: 12, weight: .regular, relativeTo: .caption)
                        .ccMark(beside: CC.type.micro)
                    Text(SessionWords.interrupted)
                        .ccType(CC.type.micro)
                }
                .foregroundStyle(CC.text.tertiary)
                .padding(.top, CC.space.xs)
                .accessibilityElement(children: .combine)
                .accessibilityLabel(SessionWords.interruptedSpoken)
            }
            if isLong {
                CCButton(expanded ? "Show less" : "Show more", variant: .ghost, size: .sm) {
                    let collapsing = expanded
                    if !collapsing { onExpand?() }
                    // **Anchored before the collapse, and only before it.**
                    //
                    // Re-anchoring afterwards asks the scroll view to put this
                    // row at the top of a timeline that has just lost several
                    // screens of height — a position that may no longer exist.
                    // A reader who had scrolled to the foot of a long message
                    // was left in blank and nothing recovered it. Reported
                    // twice from a device.
                    //
                    // Anchoring first is satisfiable by construction: the row
                    // is still in its expanded geometry, so its top is a real
                    // target, and that top does not move when height is later
                    // removed from below it. The collapse then shrinks the row
                    // beneath the reader's eyes, which can strand nothing.
                    // Neither this anchor nor the toggle below it animates, so
                    // "before" is a strict ordering rather than two easings
                    // overlapping.
                    // **A cut, not a slide** — the same call the "Latest" pill
                    // makes, for the same reason, and here it is a liveness
                    // property rather than a frame-budget one.
                    //
                    // Expanded, this row is taller than the screen, and the
                    // timeline's content height is an *estimate* derived from
                    // the rows it has realized — the `List` estimates as the
                    // earlier `LazyVStack` did. Animating the toggle made that
                    // estimate an input to the animation's own target: the
                    // in-flight frame moved the estimate, the estimate
                    // re-derived the target, and the interpolation restarted
                    // against it — so 0.18s of easing need never finish.
                    // Measured under the `LazyVStack` on
                    // iPhone 17 Pro / iOS 26.3.1 under `sample`: the whole
                    // main thread inside `GraphHost.flushTransactions` →
                    // `RootGeometry` → `sizeThatFits`, `propagate_dirty` the
                    // hottest leaf and `AnimatableAttributeHelper.checkReset`
                    // in every sample, for as long as the process was left
                    // alive. No view body is re-evaluated in that window,
                    // which is what leaves the animation rather than an
                    // invalidation loop. Winding up, it also drives the
                    // scroll offset ~119pt past the content end and lets the
                    // clamp pull it back, over and over; once it latches even
                    // that stops and only the graph still turns. A height
                    // change this large has to land in one step.
                    //
                    // The transaction, not a bare toggle, is what makes it
                    // one: every tap on the timeline also clears composer
                    // focus through a simultaneous gesture, and the screen's
                    // chrome animation is keyed on that focus — with the
                    // keyboard up, one tap changes both in one update and the
                    // ancestor `.animation(value:)` would enrol this height
                    // change in its own easing. `disablesAnimations` is the
                    // documented override for exactly that inheritance.
                    withTransaction(\.disablesAnimations, true) {
                        if collapsing { onCollapse?() }
                        expanded.toggle()
                    }
                }
                // The same on both sides, and the same in both states: the
                // control reads as belonging to the message rather than
                // crowding whatever it follows.
                .padding(.vertical, CC.space.sm)
            }
        }
        // **No container is not the same as no column.** The agent's prose is
        // the ground of the timeline and draws nothing around itself, so it
        // reads in its own lane: one `sm` step off the list's 16pt margin, which
        // lands text on x=28. That is deliberately inside the 52 the tool and
        // notice rows hold — those carry a glyph in the gutter and stay on the
        // operational column, while prose, which has no mark to hang there,
        // reads wider; your own messages share this lane. The asymmetry is the
        // point of the reading lane.
        .padding(.leading, CC.space.sm)
        // And having stepped out, it says so: the declared column is what lets a
        // mono block or a table inside this message hang its border one inner
        // padding back — border on the 16pt page margin, text on the prose
        // column at 28 — by the kit's one rule instead of by private arithmetic.
        // One border edge, one text edge, for every surface.
        .ccColumnInset(CC.space.sm)
        // **Combined only while collapsed.** The collapsed preview is one
        // clamped Text, and "Agent said: …" makes it one clean VoiceOver
        // stop. Expanded, the message can be arbitrarily long — folding the
        // whole of it into a single synthetic label while its selectable
        // segments are also combined makes the accessibility element's cost
        // proportional to the message squared: measured as UI-test snapshot
        // queries timing out at 30s apiece over one expanded message, and a
        // VoiceOver user pays the same bill. Expanded, the segments stand as
        // their own elements and read in order, which is also how a long
        // document should sound.
        .accessibilityElement(children: expanded ? .contain : .combine)
        // The semantic preview, not the raw text: while collapsed, VoiceOver
        // should say "Table: Command, Status — 4 rows", never recite pipe
        // delimiters, and heading markers are noise read aloud too.
        .accessibilityLabel(expanded ? "" : "Agent said: \(AgentProse.previewSource(text))")
    }
}

// MARK: - Tool calls

/// One semantic line per tool call: the tool *name* is prose and its *argument*
/// is code, and the type says so.
///
/// Running is conveyed by the absence of a duration and a static glyph — the
/// `symbolEffect(.pulse)` is gone, because in a busy session that was four or
/// five independently breathing glyphs.
struct ToolRow: View {
    let tool: ToolItem
    @State private var expanded: Bool
    /// A failure auto-expands **once**, on arrival. A reader who collapses it
    /// stays collapsed, which is why this is state and not a computed property.
    @State private var didAutoExpand: Bool

    @Environment(\.tailWatch) private var tailWatch
    @Environment(\.callOpened) private var callOpened

    init(tool: ToolItem) {
        self.tool = tool
        let failed = tool.status == .failed
        _expanded = State(initialValue: failed)
        _didAutoExpand = State(initialValue: failed)
    }

    private var hasDetail: Bool {
        (tool.input?.isNull == false) || !(tool.output ?? "").isEmpty || tool.isTruncated
    }

    var body: some View {
        VStack(alignment: .leading, spacing: CC.space.xs) {
            Button {
                guard hasDetail else { return }
                if !expanded { tailWatch?.open() }
                withAnimation(CC.motion.small) { expanded.toggle() }
                callOpened?(expanded)
            } label: {
                summaryLine
            }
            .buttonStyle(CCToolRowStyle())
            .allowsHitTesting(hasDetail)

            if expanded {
                detail
                    // Inset to the content column, so an expanded payload lines
                    // up with the tool name rather than with its glyph.
                    .padding(.leading, TimelineSpine.content)
            }
        }
        // A failed call keeps a 2pt bar down its whole gutter for as long as it
        // is on screen — the one place a tool row is allowed a colour. Drawn as
        // an overlay rather than as a layout child so that a failure does not
        // shunt its own row sideways: the glyph stays exactly where it sits on
        // every other row.
        .overlay(alignment: .leading) {
            if tool.status == .failed {
                Rectangle()
                    .fill(CC.color.danger)
                    .frame(width: 2)
                    .accessibilityHidden(true)
            }
        }
        .onChange(of: tool.status) { _, status in
            // Auto-expansion happens once, on arrival. A reader who collapses it
            // stays collapsed.
            guard status == .failed, !didAutoExpand else { return }
            didAutoExpand = true
            withAnimation(CC.motion.small) { expanded = true }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityHint(
            hasDetail ? "Double tap to \(expanded ? "collapse" : "expand") this tool call" : "")
    }

    private var summaryLine: some View {
        CCAdaptiveStack(horizontalSpacing: CC.space.sm, verticalSpacing: CC.space.xxs) {
            // On the first baseline, the glyph centres on the tool's name — the
            // pair's first line, side by side or stacked.
            HStack(alignment: .firstTextBaseline, spacing: TimelineSpine.gap) {
                CCIcon(
                    ToolSummary.symbol(tool: tool.name), size: TimelineSpine.mark, weight: .medium,
                    maxSize: CCColumn.markMaxSize)
                    .foregroundStyle(CC.text.tertiary)
                    // Fixed to the gutter column, because `CCIcon` sizes its own
                    // frame from the glyph and a column of tool rows has to line
                    // up whatever symbols it happens to hold.
                    .ccGutterMark()
                    .ccMark(beside: CC.type.reading)
                // **One line of words at every size**: the name, then the
                // command, on the reply's text, so a tool call reads as a line
                // of the conversation. No shared column. The pair keeps the name
                // to at most half the row and gives the command the rest, so a
                // long name never hides the command. The name fades at its end;
                // a command at its end too, and a path at its start, so the file
                // stays in view.
                CCToolPairLayout(labels: [], alignment: .firstTextBaseline) {
                    Text(tool.name)
                        .ccType(CC.type.reading.weight(.medium))
                        .foregroundStyle(CC.text.primary)
                        .ccFade()
                    if let argument = tool.argument {
                        Text(argument.oneLine)
                            .ccType(CC.type.readingMono)
                            .foregroundStyle(CC.text.secondary)
                            .ccFade(isCommandTool(tool.name) ? .end : .start)
                    }
                }
                Spacer(minLength: CC.space.xxs)
            }
            statusView
        }
        // **36 is the band; 44 is the target.** `DESIGN-SCREENS.md` specifies
        // this row as "one semantic line, 36pt tall, 44pt hit area" and the
        // same document's rule is "44×44pt minimum, no exceptions" — the 36 was
        // built and the 44 was not, which made this the only tappable thing in
        // the app under the floor. Measured: 370×36, `hittable=Y`.
        //
        // It escaped because this row hand-rolls a `Button` rather than going
        // through `CCButton`, whose `init` enforces the rule. `CCDisclosure` is
        // the same three-modifier chain done correctly, and its own doc comment
        // names these very rows as its use case.
        //
        // Conditional because a row with nothing to expand is not a control —
        // `allowsHitTesting(hasDetail)` above already says so — and this kit
        // pays density "only where a control exists".
        .frame(minHeight: hasDetail ? CC.size.hitTarget : CC.size.controlSm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var detail: some View {
        if let input = tool.input, !input.isNull {
            CCMonoBlock(input.prettyJSONString, lineLimit: FoldWords.lineLimit)
        }
        if let output = tool.output, !output.isEmpty {
            CCMonoBlock(
                output, lineLimit: FoldWords.lineLimit, tone: tool.status == .failed ? .danger : .neutral)
        }
        if tool.isTruncated {
            // Verbatim. This sentence is the honest description of a payload cap
            // and it must survive every redesign.
            Text(SessionWords.cutShort)
                .ccType(CC.type.footnote)
                .foregroundStyle(CC.color.warning)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var statusView: some View {
        HStack(alignment: .firstTextBaseline, spacing: CC.space.xs) {
            if let duration = tool.durationMS {
                Text(Format.duration(ms: duration))
                    .ccType(CC.type.monoSmall)
                    .foregroundStyle(CC.text.tertiary)
            }
            CCIcon(tool.status.symbol, size: 12, weight: .semibold, relativeTo: .caption)
                .ccMark(beside: CC.type.monoSmall)
                .foregroundStyle(
                    tool.status.ccTone == .neutral
                        ? (tool.status == .running ? CC.text.primary : CC.text.tertiary)
                        : tool.status.ccTone.color)
        }
    }

    private var accessibilityLabel: String {
        var parts = ["\(tool.name) tool call"]
        if let argument = tool.argument { parts.append(argument.firstLine) }
        parts.append(tool.status.label)
        if let duration = tool.durationMS { parts.append("took \(Format.duration(ms: duration))") }
        return parts.filter { !$0.isEmpty }.joined(separator: ", ")
    }
}

/// A folded run of calls (`ConversationRows`), drawn as Orca's phone draws one (design 7.2): the mark of its calls' kind,
/// the run's sentence, the calls that failed or were interrupted counted after it, and a caret that turns down while it
/// is open. Live, the sentence is in the present tense and pulses, the latest call under it. The whole row opens and
/// closes it; open, its calls follow as their own rows, set in under its words.
struct RunRow: View {
    let run: ConversationRows.ToolRun
    let toggle: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dim = false

    /// One kind for the whole run, or the wrench when its calls are of more than one.
    private var mark: String {
        let kinds = Set(run.tools.map(\.category))
        switch kinds.count == 1 ? kinds.first : nil {
        case .read: return "file-text"
        case .search: return "magnifying-glass"
        case .command: return "terminal-window"
        case .edit: return "pencil-line"
        case .web: return "globe"
        case .agent: return "users"
        case .plan: return "list-checks"
        default: return "wrench"
        }
    }

    private var counts: String? {
        let parts = [
            run.failed > 0 ? "\(run.failed) failed" : nil,
            run.interrupted > 0 ? "\(run.interrupted) interrupted" : nil,
        ].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    private var latest: String? {
        guard run.isLive, let last = run.tools.last else { return nil }
        return [last.name, last.argument].compactMap { $0 }.joined(separator: " ").oneLine
    }

    /// The run's words, then its counts in their own quieter type.
    private var sentence: Text {
        let words = Text(run.words).foregroundStyle(run.isLive ? CC.text.primary : CC.text.secondary)
        guard let counts else { return words }
        let tail = Text(" · \(counts)").font(.system(CC.type.monoSmall.relativeTo, design: CC.type.monoSmall.design)).foregroundStyle(CC.text.tertiary)
        return words + tail
    }

    var body: some View {
        Button(action: toggle) {
            HStack(alignment: .firstTextBaseline, spacing: TimelineSpine.gap) {
                CCIcon(mark, size: TimelineSpine.mark, weight: .medium, maxSize: CCColumn.markMaxSize)
                    .foregroundStyle(CC.text.tertiary)
                    .ccGutterMark()
                    .ccMark(beside: CC.type.reading)
                VStack(alignment: .leading, spacing: CC.space.xxs) {
                    HStack(alignment: .firstTextBaseline, spacing: CC.space.sm) {
                        sentence
                            .ccType(CC.type.reading)
                            .ccFade(lines: 2)
                            .opacity(run.isLive && dim ? 0.5 : 1)
                        // Settled with every call finished well: the Mac's check.
                        if !run.isLive && run.succeeded {
                            CCIcon("check", size: 12, weight: .semibold)
                                .foregroundStyle(CC.text.tertiary)
                                .accessibilityHidden(true)
                        }
                        CCIcon(run.isOpen ? "caret-down" : "caret-right", size: 12, weight: .semibold)
                            .foregroundStyle(CC.text.tertiary)
                    }
                    if let latest {
                        Text(latest)
                            .ccType(CC.type.micro)
                            .foregroundStyle(CC.text.tertiary)
                            .ccFade()
                    }
                }
                Spacer(minLength: CC.space.xxs)
            }
            .frame(minHeight: CC.size.hitTarget)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(CCToolRowStyle())
        .onAppear { pulse() }
        .onChange(of: run.isLive) { _, _ in pulse() }
        .accessibilityLabel([run.words, counts].compactMap { $0 }.joined(separator: ", "))
        .accessibilityValue(run.isOpen ? "open" : "closed")
        .accessibilityHint("Double tap to \(run.isOpen ? "hide" : "show") the \(run.tools.count) calls")
        .accessibilityIdentifier("session.run.\(run.place)")
    }

    /// Orca's live pulse, opacity 1 to 0.5 over 2 s; none under Reduce Motion, and none once the run settles.
    private func pulse() {
        guard run.isLive, !reduceMotion else {
            dim = false
            return
        }
        withAnimation(.easeInOut(duration: 2).repeatForever(autoreverses: true)) { dim = true }
    }
}

/// The conversation's foot while the run works (`WorkingLine`): "Working 0:45" in a notice's quiet words, marked as
/// the session list marks a running session. Its clock ticks here alone, each second, so nothing else in the list is
/// measured for it; VoiceOver hears "Working" once, not each digit.
struct WorkingFoot: View {
    let line: WorkingLine

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: TimelineSpine.gap) {
            // The session list's mark for a running session, as the Mac's line takes its sidebar's.
            CCStatusDot(color: FleetStatus.running.ccDotColor)
                .ccGutterMark()
                .ccMark(beside: CC.type.reading)
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Text(SessionWords.working(since: line.since, now: context.date))
                    .ccType(CC.type.reading)
                    .foregroundStyle(CC.text.secondary)
                    .monospacedDigit()
            }
            Spacer(minLength: 0)
        }
        .padding(.top, CC.space.xs)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(SessionWords.workingSpoken)
        .accessibilityIdentifier("session.working")
    }
}

private struct CCToolRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(configuration.isPressed ? CC.color.surfaceRaised : Color.clear)
            .ccAnimation(CC.motion.micro, value: configuration.isPressed)
    }
}

// MARK: - Approvals

/// An approval is a document, not a dialog — this row is the *preview* of that
/// document, and it never becomes the tap target for the decision itself.
///
/// One card fill plus a coloured hairline, never an orange-tinted background:
/// fills are for the Decision Card's action bar, not for list rows. The card's
/// own surface is `CCCard`'s single construction — against the timeline's `bg`
/// ground it already reads as raised, and a second fill invented for one
/// component is how a kit ends up with two ways to draw one object.
struct ApprovalRow: View {
    let approval: ApprovalItem
    let risk: RiskClass
    var agent: AgentKind? = nil
    let onOpen: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize
    /// See `CCToolColumn` — one left edge for every command on this screen.
    @Environment(\.ccToolLabelWidths) private var toolLabelWidths

    /// Mirrors `CCStatusDot`'s own ramp and ceiling, so the gutter the dot hangs
    /// in is always exactly the dot plus one 8pt gap.
    @ScaledMetric(relativeTo: .footnote) private var scaledDot: CGFloat =
        CCStatusDot.Size.cardHeader.rawValue

    /// **This row's own clock, ticking at the rate this row can actually show.**
    ///
    /// The same mechanism the fleet's rows use, for the same reason — see
    /// `FleetRowView.now`. Both of the rules that make it safe live in
    /// `AgeTick.renderTime`: the tick has to be *read* during render or nothing
    /// invalidates, and what is rendered is the wall clock rather than the stamp
    /// this row fell asleep holding.
    @State private var lastTick = Date()

    private var now: Date { AgeTick.renderTime(lastTick: lastTick) }

    /// The one age this row draws, and the resolution it draws it at.
    ///
    /// A **pending** card is the timeline's one honest per-second tick:
    /// `CCWaitClock` prints seconds all the way to an hour, and how long an
    /// agent has been held is the number this row exists to carry. A
    /// **resolved** card prints a coarsening age, so it sleeps until that age
    /// stops being true — an hour at a time, once it is hours old.
    private var clock: AgeClock {
        if let outcome = approval.outcome {
            return AgeClock(since: outcome.resolvedDate, scale: .age)
        }
        // A Codex resolution carries no timestamp on any arm, so a card that
        // ended that way has no age to tick — and the coarse scale is what stops
        // a settled row waking the screen once a second for a clock it does not
        // draw.
        if approval.codexResolution != nil {
            return AgeClock(since: approval.requestedAt, scale: .age)
        }
        return AgeClock(since: approval.requestedAt, scale: .clock)
    }

    var body: some View {
        content
            .accessibilityElement(children: .combine)
            .accessibilityLabel(accessibilityLabel)
            .accessibilityAddTraits(approval.isPending ? [.isButton] : [])
            .accessibilityAction { if approval.isPending { onOpen() } }
            // Restarted whenever the timestamp this row counts from changes — a card
            // being answered moves it from `requestedAt` to `resolvedDate` and from
            // seconds to a coarsening age — because the old deadline was computed
            // from the old anchor and the old resolution.
            .task(id: clock) { await AgeTick.follow(clock) { lastTick = $0 } }
    }

    @ViewBuilder private var content: some View {
        #if DEBUG
            if let option = ApprovalCardOption.current { optioned(option) } else { card }
        #else
            card
        #endif
    }

    private var card: some View {
        CCCard(
            border: approval.isPending ? CC.color.warning.opacity(0.45) : CC.color.border
        ) {
            VStack(alignment: .leading, spacing: CC.space.sm) {
                headerLine
                summaryLine
                footer
            }
        }
    }

    /// The dot **hangs in the gutter**, the way `CCSectionHeader`'s does: drawn
    /// as an overlay and offset out of the leading edge, so it takes no layout
    /// width at all.
    ///
    /// Inline, it pushed `NEEDS YOU` to 49 while the two lines under it sat on
    /// 32 — two text edges inside one card, which is the misalignment the whole
    /// app is arranged to avoid, in miniature. Now the card runs one gutter (32,
    /// the dot) and one content column (52, everything written), the same two
    /// the fleet's rows use.
    private var headerLine: some View {
        CCAdaptiveStack(horizontalSpacing: CC.space.xs, verticalSpacing: CC.space.xs) {
            Text(Self.headerTitle(for: approval))
                .ccType(CC.type.micro.weight(.semibold))
                .foregroundStyle(approval.isPending ? CC.color.warning : CC.text.tertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .overlay(alignment: .leading) {
                    CCStatusDot(
                        color: approval.isPending ? CC.color.warning : CC.text.tertiary,
                        size: CCStatusDot.Size.cardHeader.rawValue,
                        pulses: approval.isPending)
                    .offset(x: dotOffset)
                    .accessibilityHidden(true)
                }
            CCRiskTag(risk)
        }
    }

    /// Back from the text to the mark axis, less half the dot, so the dot is
    /// centred on `CCColumn.markCentre` at every size: it grows about the axis
    /// rather than toward the text, as `CCSectionHeader`'s does.
    private var dotOffset: CGFloat {
        let width = min(scaledDot, CCStatusDot.Size.cardHeader.rawValue * CC.size.dotMaxScale)
        return -(CCColumn.content - CCColumn.markCentre + width / 2)
    }

    /// An ask to start sessions whose rows are what ccd hashed: named by its heading, never by its tool.
    private var startAsk: StartAsk? { StartAsk.verified(approval.card) }

    private var messageHeading: String? {
        guard let agent, MessageCard.step(card: approval.card, agent: agent) != nil else { return nil }
        return CardWords.asks(agent.displayName, card: approval.card, kind: agent)
    }

    @ViewBuilder
    private var summaryLine: some View {
        if let startAsk {
            VStack(alignment: .leading, spacing: CC.space.xxs) {
                Text(StartAskWords.heading(startAsk.rows.count))
                    .ccType(CC.type.reading)
                    .foregroundStyle(CC.text.primary)
                if approval.isPending {
                    Text(StartAskWords.trail(startAsk.trail))
                        .ccType(CC.type.footnote)
                        .foregroundStyle(CC.text.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } else if let messageHeading {
            Text(messageHeading).ccType(CC.type.reading).foregroundStyle(CC.text.primary)
        } else {
            callLine
        }
    }

    private var callLine: some View {
        // Adaptive, like the fleet row's activity line: at AX5 a `callout` tool
        // name and a command cannot share 340pt, and side by side the command
        // wrapped into a column half the card wide.
        let layout =
            typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: CC.space.xxs))
            : AnyLayout(CCToolPairLayout(labels: toolLabelWidths, alignment: .firstTextBaseline))
        return layout {
            Text(approval.card.toolName)
                .ccType(CC.type.reading)
                .foregroundStyle(CC.text.primary)
                .ccToolLabelColumn(disabled: typeSize.isAccessibilitySize)
            if let argument = approval.card.argumentBesideName {
                // The kit's container-less mono run, shared with the fleet row
                // and the Deck's accessory bar. It wraps rather than truncating
                // at accessibility sizes: measured at AX5, cut to one line this
                // read `git…main`, which is two halves of a command and not a
                // fact — on the row whose whole job is to say what is waiting.
                CCMonoBlock(
                    inline: argument, fade: isCommandTool(approval.card.toolName) ? .end : .start,
                    style: CC.type.readingMono)
            }
        }
    }

    @ViewBuilder
    private var footer: some View {
        if let outcome = approval.outcome {
            resolvedFooter(outcome)
        } else if let resolution = approval.codexResolution {
            codexResolvedFooter(resolution)
        } else {
            CCAdaptiveStack(horizontalSpacing: CC.space.sm, verticalSpacing: CC.space.xs) {
                CCWaitClock(since: approval.requestedAt, now: now, prefix: "waiting")
                CCAdaptiveSpacer(minLength: CC.space.xs)
                CCButton("Review", variant: .primary, size: .sm, action: onOpen)
            }
        }
    }

    @ViewBuilder
    private func resolvedFooter(_ outcome: AnswerOutcome) -> some View {
        if startAsk != nil, let receipt = StartAsk.receipt(outcome) {
            // A closed ask (board fix-p-closed): why nothing started, whole across the card, then its age and View.
            VStack(alignment: .leading, spacing: CC.space.xs) {
                Text(receipt)
                    .ccType(CC.type.reading)
                    .foregroundStyle(CC.text.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: CC.space.sm) {
                    Spacer(minLength: 0)
                    Text(Format.age(since: outcome.resolvedDate, now: now))
                        .ccType(CC.type.monoSmall)
                        .foregroundStyle(CC.text.tertiary)
                    CCButton("View", variant: .ghost, size: .sm, action: onOpen)
                }
            }
        } else {
            resolvedLine(outcome)
        }
    }

    private func resolvedLine(_ outcome: AnswerOutcome) -> some View {
        CCAdaptiveStack(horizontalSpacing: CC.space.sm, verticalSpacing: CC.space.xs) {
            Text(resolution(outcome))
                .ccType(CC.type.reading)
                .foregroundStyle(CC.text.secondary)
                .fixedSize(horizontal: false, vertical: true)
            CCAdaptiveSpacer(minLength: CC.space.xs)
            Text(Format.age(since: outcome.resolvedDate, now: now))
                .ccType(CC.type.monoSmall)
                .foregroundStyle(CC.text.tertiary)
            CCButton("View", variant: .ghost, size: .sm, action: onOpen)
        }
    }

    /// **What a Codex card ended as**, in its own vocabulary.
    ///
    /// A separate footer rather than a mapping onto `AnswerOutcome`, for the
    /// same reason `ApprovalItem` keeps the two apart: a `cleared(turn_aborted)`
    /// is not "Denied", an answer may name no decision at all, and
    /// `AnswerOutcome` cannot express either without claiming something.
    ///
    /// No timestamp. The Codex wire carries a `resolved_at` on **no arm at all**
    /// — `AnswerOutcome`'s is what the age beside a Claude row is drawn from —
    /// and an age computed from when this phone happened to receive the frame
    /// would be a number about the phone dressed as a number about the Mac.
    @ViewBuilder
    private func codexResolvedFooter(_ resolution: CodexResolution) -> some View {
        CCAdaptiveStack(horizontalSpacing: CC.space.sm, verticalSpacing: CC.space.xs) {
            if resolution != .cleared(cause: .turnAborted) {
                Text(CodexProse.resolution(resolution).title)
                    .ccType(CC.type.reading)
                    .foregroundStyle(CC.text.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            CCAdaptiveSpacer(minLength: CC.space.xs)
            CCButton("View", variant: .ghost, size: .sm, action: onOpen)
        }
    }

    /// The persisted approval row's header word. Pending is the fleet's own
    /// word for a run held on a card, `FleetStatus.blocked`'s label, set as a
    /// badge ("WAITING FOR YOU");
    /// otherwise the row carries a recorded outcome, and an `indeterminate` one —
    /// which the daemon could not confirm reached the agent — reads "UNCONFIRMED",
    /// never the definitive "RESOLVED". Static and pure so the string is testable
    /// off the real `ApprovalItem` the builder produces, without rendering the row.
    ///
    /// **A Codex ending counts.** Read against `approval.outcome` alone this row
    /// said `NEEDS YOU` — with a live `Review` button and a ticking wait clock —
    /// on a card that had already been answered. Caught by looking at a render
    /// of a resolved Codex card; the builder's own tests were green,
    /// because the defect was in a second reader that had not been told.
    static func headerTitle(for approval: ApprovalItem) -> String {
        if let outcome = approval.outcome {
            return outcome.indeterminate ? "UNCONFIRMED" : "RESOLVED"
        }
        if let resolution = approval.codexResolution { return Self.codexHeader(for: resolution) }
        return FleetStatus.blocked.label.uppercased()
    }

    /// One word for how a Codex card ended. `RETIRED` rather than `RESOLVED` for
    /// the endings nobody answered: a question that timed out or went away with
    /// its turn was not resolved by anyone, and saying so would credit a
    /// decision that was never made.
    static func codexHeader(for resolution: CodexResolution) -> String {
        switch resolution {
        case .answered: return "RESOLVED"
        case .cleared(.turnAborted): return "UNANSWERED"
        case .cleared, .timeout: return "RETIRED"
        case .unknown, .unrecognisedStatus: return "UNCONFIRMED"
        }
    }

    /// A closed ask's receipt (why nothing started, and where), or any other card's resolution.
    private func resolution(_ outcome: AnswerOutcome) -> String {
        startAsk.flatMap { _ in StartAsk.receipt(outcome) } ?? Self.resolutionText(for: outcome)
    }

    static func resolutionText(for outcome: AnswerOutcome) -> String {
        DecisionCard.resolutionText(for: outcome)
    }

    /// The spoken label for a row carrying a recorded outcome. An unconfirmed
    /// outcome is announced as such — never "Resolved approval", which would
    /// speak a confirmation VoiceOver users cannot see is false.
    static func resolvedAccessibilityLabel(for outcome: AnswerOutcome, call: String) -> String {
        let lead = outcome.indeterminate ? "Unconfirmed approval" : "Resolved approval"
        return "\(lead). \(resolutionText(for: outcome)). \(call)."
    }

    /// The call as `summaryLine` draws it — the tool, then the first line of
    /// its argument — read back as two clauses, as the fleet row's
    /// `spokenActivity` reads them. The row combines its children under one
    /// label, so VoiceOver hears this and never the drawn command: built from
    /// the tool name alone it said `Bash` where the fleet row and the Deck said
    /// `git push --force origin main`.
    ///
    /// A first line with nothing on it — a command of spaces, or one that opens
    /// with a line break — is spoken as no argument at all, rather than as an
    /// empty clause (`Bash, , waiting`).
    private var spokenCall: String {
        if let startAsk { return StartAskWords.heading(startAsk.rows.count) }
        if let messageHeading { return messageHeading }
        let tool = approval.card.toolName
        guard
            let argument = approval.card.argumentBesideName?.firstLine,
            !argument.isEmpty
        else { return tool }
        return "\(tool), \(argument)"
    }

    /// What VoiceOver says on the row: the row is one combined element with
    /// this label, never the tool name and command drawn inside it.
    var accessibilityLabel: String {
        if let outcome = approval.outcome {
            if startAsk != nil, let receipt = StartAsk.receipt(outcome) { return "\(spokenCall) \(receipt)." }
            return Self.resolvedAccessibilityLabel(for: outcome, call: spokenCall)
        }
        if let resolution = approval.codexResolution {
            if resolution == .cleared(cause: .turnAborted) { return "Unanswered. \(spokenCall)." }
            let banner = CodexProse.resolution(resolution)
            return "\(banner.oneLine) \(spokenCall)."
        }
        if startAsk != nil {
            return "\(spokenCall) waiting \(Format.spokenDuration(now.timeIntervalSince(approval.requestedAt)))"
        }
        return
            "Pending approval, risk \(risk.label), \(spokenCall), waiting \(Format.spokenDuration(now.timeIntervalSince(approval.requestedAt)))"
    }
}

#if DEBUG
    /// `-CC_APPROVAL_OPTION n`: how the chat draws an approval, for choosing between three designs on one fixture
    /// (`-CC_FIXTURE_APPROVALS`). Absent, the row is today's card.
    enum ApprovalCardOption: Int {
        /// Follows Orca and t3code: a pending card shows its whole call and one full-width Review; an answered one is
        /// a single line with its mark, what was decided and where, the call, its age and a caret.
        case reference = 1
        /// A two-line pending card; an answered one is a line of words with no mark and no caret.
        case compact
        /// Today's card while pending; an answered one is `reference`'s line.
        case pendingOnly

        static var current: ApprovalCardOption? {
            ApprovalCardOption(rawValue: UserDefaults.standard.integer(forKey: "CC_APPROVAL_OPTION"))
        }
    }

    extension ApprovalRow {
        /// An answered card as Kit's one line (the Mac conversation's own); nil keeps the whole card for every ending
        /// that needs its words (unconfirmed, retired, a closed ask) and at accessibility sizes.
        private var answeredRecord: DecisionCard.Record? {
            guard !approval.isPending, startAsk == nil, !typeSize.isAccessibilitySize else { return nil }
            return DecisionCard.record(
                card: approval.card, attempt: nil, persisted: approval.outcome, codex: approval.codexResolution,
                isBacked: true, now: now)
        }

        @ViewBuilder func optioned(_ option: ApprovalCardOption) -> some View {
            if let record = answeredRecord {
                answeredLine(record, plain: option == .compact)
            } else if approval.isPending, startAsk == nil, messageHeading == nil, !typeSize.isAccessibilitySize {
                switch option {
                case .reference: referenceCard
                case .compact: compactCard
                case .pendingOnly: card
                }
            } else {
                card
            }
        }

        /// What was decided and where, then the call and how long ago; the whole line opens the decision.
        private func answeredLine(_ record: DecisionCard.Record, plain: Bool) -> some View {
            Button(action: onOpen) {
                HStack(spacing: 0) {
                    Color.clear
                        .frame(width: CCColumn.content, height: 1)
                        .overlay(alignment: .leading) {
                            if !plain {
                                CCIcon(Self.mark(for: record.icon), size: 14)
                                    .foregroundStyle(CC.text.tertiary)
                                    .padding(.leading, CCColumn.markCentre - 7)
                                    .accessibilityHidden(true)
                            }
                        }
                    HStack(spacing: CC.space.xs) {
                        Text(record.text)
                            .ccType(CC.type.footnote)
                            .foregroundStyle(CC.text.secondary)
                            .fixedSize()
                        Text(messageHeading ?? approval.card.toolName)
                            .ccType(CC.type.footnote)
                            .foregroundStyle(CC.text.tertiary)
                            .ccFade()
                        Spacer(minLength: CC.space.xs)
                        if let outcome = approval.outcome {
                            Text(Format.age(since: outcome.resolvedDate, now: now))
                                .ccType(CC.type.monoSmall)
                                .foregroundStyle(CC.text.tertiary)
                                .fixedSize()
                        }
                        if !plain {
                            CCIcon("caret-right", size: 12).foregroundStyle(CC.text.tertiary)
                                .accessibilityHidden(true)
                        }
                    }
                    .padding(.trailing, CC.space.md)
                }
                .frame(minHeight: CC.size.hitTarget)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }

        /// The phone's own mark for the shield Kit names: allowed, declined, or nobody's decision.
        private static func mark(for kitIcon: String) -> String {
            switch kitIcon {
            case "checkmark.shield": return "shield-check"
            case "xmark.shield": return "x-circle"
            default: return "circle-dashed"
            }
        }

        /// The whole call in a block (a path wraps, never cut), and one full-width Review under it.
        private var referenceCard: some View {
            CCCard(border: CC.color.warning.opacity(0.45)) {
                VStack(alignment: .leading, spacing: CC.space.sm) {
                    headerLine
                    Text(approval.card.toolName).ccType(CC.type.reading).foregroundStyle(CC.text.primary)
                    if let argument = approval.card.argumentBesideName {
                        CCMonoBlock(argument, lineLimit: 3, showsCopy: false, isSmall: true)
                    }
                    CCWaitClock(since: approval.requestedAt, now: now, prefix: "waiting")
                    CCButton("Review", variant: .primary, size: .md, fullWidth: true, action: onOpen)
                }
            }
        }

        /// The call on one line, then how long it has waited, its risk and Review.
        private var compactCard: some View {
            CCCard(border: CC.color.warning.opacity(0.45)) {
                VStack(alignment: .leading, spacing: CC.space.xs) {
                    callLine
                    HStack(spacing: CC.space.xs) {
                        CCWaitClock(since: approval.requestedAt, now: now, prefix: "waiting")
                            .overlay(alignment: .leading) {
                                CCStatusDot(
                                    color: CC.color.warning, size: CCStatusDot.Size.cardHeader.rawValue, pulses: true
                                )
                                .offset(x: dotOffset)
                                .accessibilityHidden(true)
                            }
                        CCRiskTag(risk)
                        Spacer(minLength: CC.space.xs)
                        CCButton("Review", variant: .primary, size: .sm, action: onOpen)
                    }
                }
            }
        }
    }
#endif

// MARK: - Questions

/// Claude's question, previewed: what it asks, in its own words, and where it
/// stands — the question card's own status (`QuestionCardStatus.recorded`), so
/// the row and the card it opens cannot disagree.
///
/// Its own row rather than an `ApprovalRow`, because a question is not a
/// command waiting on a verdict: it has no tool name to put in the command
/// column, no execution risk worth a badge unless it is HIGH, and an
/// ending that is an answer rather than Allowed or Denied. One status treatment
/// while it waits — its glyph, amber — where the approval row also tints its
/// border, pulses a dot and prints NEEDS YOU.
struct QuestionRow: View {
    let approval: ApprovalItem
    let questions: QuestionCard
    let risk: RiskClass
    let answersQuestions: Bool?
    let linkReason: String?
    /// The run's agent and whether the daemon retires its cards — a Codex
    /// question's recorded answer is read under a different rule than a Claude one.
    let agent: AgentKind?
    let resolvesCodexCards: Bool
    let onOpen: () -> Void

    /// See `ApprovalRow.lastTick`: the same clock, for the same two ages.
    @State private var lastTick = Date()

    private var now: Date { AgeTick.renderTime(lastTick: lastTick) }

    private var clock: AgeClock {
        if let outcome = approval.outcome {
            return AgeClock(since: outcome.resolvedDate, scale: .age)
        }
        return AgeClock(since: approval.requestedAt, scale: .clock)
    }

    private var status: QuestionCardStatus {
        .recorded(
            approval, answersQuestions: answersQuestions, linkReason: linkReason,
            resolvesCodexCards: resolvesCodexCards, agent: agent)
    }

    private var title: String {
        questions.questions.count == 1 ? "Question" : "\(questions.questions.count) questions"
    }

    var body: some View {
        CCCard(border: CC.color.border) {
            VStack(alignment: .leading, spacing: CC.space.sm) {
                titleLine
                // Prose, set as prose, and cut at its end when it is long: the
                // whole of it is on the card one tap away.
                Text(questions.questions[0].text)
                    .ccType(CC.type.reading)
                    .foregroundStyle(CC.text.secondary)
                    .ccFade(lines: 2)
                    .fixedSize(horizontal: false, vertical: true)
                footer
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityAddTraits(.isButton)
        // The row's one action opens the card, in every state — the same
        // thing its Answer or View button does.
        .accessibilityAction { onOpen() }
        .task(id: clock) { await AgeTick.follow(clock) { lastTick = $0 } }
    }

    /// The glyph **hangs in the gutter**, centred on the mark axis as
    /// `ApprovalRow`'s dot is, so the title starts on the card's one text edge
    /// with the question under it. It is the row's status mark too: amber while
    /// the question waits on someone.
    private var titleLine: some View {
        CCAdaptiveStack(horizontalSpacing: CC.space.xs, verticalSpacing: CC.space.xs) {
            Text(title)
                .ccType(CC.type.reading)
                .foregroundStyle(CC.text.primary)
                .overlay(alignment: Alignment(horizontal: .leading, vertical: .firstTextBaseline)) {
                    CCIcon(
                        "chat-circle-text", size: TimelineSpine.mark, weight: .medium,
                        maxSize: CCColumn.markMaxSize)
                        .ccMark(beside: CC.type.reading)
                        .foregroundStyle(approval.isPending ? CC.color.warning : CC.text.tertiary)
                        .fixedSize()
                        // Centred on the mark axis, 16 back from the text edge,
                        // and never closer to the title than the clearance.
                        .alignmentGuide(.leading) {
                            max(
                                $0.width / 2 + CCColumn.content - CCColumn.markCentre,
                                $0.width + CCColumn.markClearance)
                        }
                        .accessibilityHidden(true)
                }
            CCAdaptiveSpacer(minLength: 0)
            // A HIGH question's class is on its row, as on its card; a lower
            // class marks nothing a question does.
            if risk == .high { CCRiskTag(risk) }
        }
    }

    @ViewBuilder
    private var footer: some View {
        CCAdaptiveStack(horizontalSpacing: CC.space.sm, verticalSpacing: CC.space.xs) {
            if let summary = status.summary(of: questions) {
                Text(summary)
                    .ccType(CC.type.reading)
                    .foregroundStyle(CC.text.secondary)
                    .ccFade(lines: 2)
                    .fixedSize(horizontal: false, vertical: true)
                CCAdaptiveSpacer(minLength: CC.space.xs)
                if let outcome = approval.outcome {
                    HStack(alignment: .firstTextBaseline, spacing: CC.space.xxs) {
                        Text(Format.age(since: outcome.resolvedDate, now: now))
                            .ccType(CC.type.monoSmall)
                        Text("ago").ccType(CC.type.footnote)
                    }
                    .foregroundStyle(CC.text.tertiary)
                    .ccFade()
                }
                CCButton("View", variant: .ghost, size: .sm, action: onOpen)
            } else {
                CCWaitClock(since: approval.requestedAt, now: now, prefix: "waiting")
                CCAdaptiveSpacer(minLength: CC.space.xs)
                CCButton("Answer", variant: .primary, size: .sm, action: onOpen)
            }
        }
    }

    private var accessibilityLabel: String {
        let state =
            status.summary(of: questions)
            ?? "waiting \(Format.spokenDuration(now.timeIntervalSince(approval.requestedAt)))"
        return "\(title) from \(agent?.displayName ?? "Claude"). \(questions.questions[0].text). \(state)."
    }
}

// MARK: - Notices

struct NoticeRow: View {
    let notice: NoticeItem
    let date: Date
    /// A session's start: its row takes the agent's mark.
    var agent: AgentKind? = nil
    /// The agent's mark grows with the reading text, as `CCIcon` does, to the gutter's largest (`CCColumn.markMaxSize`).
    @ScaledMetric(relativeTo: .body) var agentMarkSize = TimelineSpine.mark

    var body: some View {
        if notice.kind == .turnComplete, notice.severity != .failure {
            // Drawn only where nothing else ends the turn
            // (`TimelineBuilder.drawn`), so it is one quiet line on the reading
            // lane rather than a success mark. A turn that failed is marked, with its agent's words.
            Text(notice.title)
                .ccType(CC.type.reading)
                .foregroundStyle(CC.text.tertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, CC.space.sm)
        } else {
            marked
        }
    }

    private var marked: some View {
        HStack(alignment: .firstTextBaseline, spacing: TimelineSpine.gap) {
            Group {
                if let agent {
                    let size = min(agentMarkSize, CCColumn.markMaxSize)
                    // `CCIcon`'s column width, so a start row's words start where every notice's do.
                    AgentIcon(agent, size: size).frame(width: size * 1.35)
                } else {
                    CCIcon(notice.symbol, size: TimelineSpine.mark, weight: .medium, maxSize: CCColumn.markMaxSize)
                }
            }
            .foregroundStyle(tone == .neutral ? CC.text.tertiary : tone.color)
            .ccGutterMark()
            .ccMark(beside: CC.type.reading)

            // The time goes under the words at accessibility sizes. Beside
            // them at AX5 it took a third of the row, and a computer's name
            // broke mid-word in what was left: `cc-12@bui` / `ld-server-`.
            CCAdaptiveStack(
                horizontalSpacing: TimelineSpine.gap, verticalSpacing: CC.space.xxs,
                verticalAlignment: .firstTextBaseline
            ) {
                VStack(alignment: .leading, spacing: CC.space.xxs) {
                    Text(notice.title)
                        .ccType(CC.type.reading)
                        .foregroundStyle(CC.text.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let detail = notice.detail, !detail.isEmpty {
                        // Inline-parsed like the prose it previews — asterisks in a
                        // summary are the same artifact as asterisks in the body.
                        // Never clamped: a notice's detail is the whole of what the
                        // reader gets. (Turn-complete used to preview the agent's
                        // message here, clamped, directly above the message row —
                        // which read as a duplicate; its detail is now nil at the
                        // builder, so the boundary is a boundary.)
                        Text(AgentProse.inline(detail))
                            // A run's start names its model as the agent reported it: an id, in code type.
                            .ccType(notice.kind == .sessionStart ? CC.type.reading.monospaced() : CC.type.reading)
                            .foregroundStyle(CC.text.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Text(date, format: .dateTime.hour().minute())
                    .ccType(CC.type.monoSmall)
                    .foregroundStyle(CC.text.tertiary)
            }
        }
        .frame(minHeight: 28)
        .accessibilityElement(children: .combine)
    }

    private var tone: CCTone { notice.severity.ccTone }
}
