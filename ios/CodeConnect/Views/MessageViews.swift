import CodeConnectKit
import SwiftUI

/// Opens another session by its key, from a message's header or a started session's strip.
struct OpenSessionAction {
    let open: (String) -> Void
    func callAsFunction(_ key: String) { open(key) }
}

/// The calls of the runs the reader opened, and of calls that only looked the reader opened on their own, by place
/// (`PhoneRows.folded`): read by the list and by `PageAnchor`, which reads the list's rows.
@Observable final class OpenRuns {
    var calls: Set<String> = []
}

extension EnvironmentValues {
    /// A call that only looked tells the list it was opened or closed on its own, so a run it joins opens with it.
    @Entry var lookedCallOpened: ((Bool) -> Void)? = nil
    @Entry var openSession = OpenSessionAction { _ in }
}

/// Where the other session is, as its own header writes it: project › branch · computer, the computer by its mark.
struct MessagePlace: Equatable {
    let project: String
    let branch: String?
    let computer: String

    var words: String { MessageWords.place(project: project, branch: branch, computer: computer) }
}

/// A message between sessions in its box (Release 4; FIX-RULES P2, boards fix-p-report, -started, -read-card):
/// outlined, never filled, since a filled block only ever means your own words. Its first line: an envelope, "From “T”",
/// then how a report's turn ended and when, small and to the right (under the title when one line can't hold
/// both), and a chevron when the phone lists that session;
/// under it, indented to the title, where that session is and then the text, folded when long in the conversation.
struct MessageBox: View {
    /// "From “T”", the sender by its short title (`StartAskWords.shortTitle`, as the Mac's brief box names it), or
    /// "From a session" for one the phone doesn't list.
    let header: String
    /// The session the header names, which a tap opens; nil for one the phone doesn't list, and in a card.
    let opens: String?
    let place: MessagePlace?
    let text: String
    let id: String
    var time: Date? = nil
    var outcome: String? = nil
    /// In the conversation, a long text folds at `FoldWords.lineLimit` with Show all; a card shows it whole.
    var folds = true
    @Environment(\.openSession) private var openSession
    @State private var open = false

    /// The envelope's column: the place line and the text start where the title does.
    private static let indent: CGFloat = 22
    private var lines: [Substring] { text.displaySafe.split(separator: "\n", omittingEmptySubsequences: false) }
    private var folded: Bool { folds && !open && lines.count > FoldWords.lineLimit }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerRow
            VStack(alignment: .leading, spacing: CC.space.xs) {
                if let place { placeLine(place) }
                if !text.isEmpty {
                    Text(verbatim: folded ? lines.prefix(FoldWords.lineLimit).joined(separator: "\n") : text.displaySafe)
                        .ccType(CC.type.reading)
                        .foregroundStyle(CC.text.primary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("\(id).text")
                    if folds, lines.count > FoldWords.lineLimit {
                        Button(open ? FoldWords.showFewer : FoldWords.showAll(lines.count)) { open.toggle() }
                            .ccType(CC.type.footnote)
                            .foregroundStyle(CC.color.accent)
                            .accessibilityIdentifier("\(id).fold")
                    }
                }
            }
            .padding(.leading, Self.indent)
            .padding(.top, CC.space.xxs)
        }
        .padding(.horizontal, CC.space.md)
        .padding(.vertical, CC.space.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(RoundedRectangle(cornerRadius: CC.radius.md).strokeBorder(CC.color.border))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(id)
    }

    /// How a report's turn ended, then when: after the title, small.
    private var after: String? {
        let ended = outcome.map { $0.prefix(1).uppercased() + $0.dropFirst() }
        let parts = [ended, time.map { $0.formatted(.dateTime.hour().minute()) }].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var title: some View {
        Text(verbatim: header)
            .ccType(CC.type.readingHeading)
            .foregroundStyle(CC.text.primary)
            .lineLimit(1)
    }

    private func afterText(_ after: String) -> some View {
        Text(verbatim: after)
            .ccType(CC.type.footnote)
            .foregroundStyle(CC.text.tertiary)
    }

    @ViewBuilder private var headerRow: some View {
        let label = HStack(alignment: .firstTextBaseline, spacing: CC.space.sm) {
            Image(systemName: "envelope")
                .font(.system(size: 12))
                .foregroundStyle(CC.text.secondary)
                .frame(width: Self.indent - CC.space.sm, alignment: .leading)
                .accessibilityHidden(true)
            // The title stays whole: how it ended and when go under it when one line can't hold both.
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: CC.space.sm) {
                    title.fixedSize()
                    Spacer(minLength: CC.space.xs)
                    if let after { afterText(after).fixedSize() }
                }
                VStack(alignment: .leading, spacing: CC.space.xxs) {
                    title.truncationMode(.tail)
                    if let after { afterText(after) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if opens != nil {
                CCIcon("caret-right", size: 10, weight: .semibold)
                    .foregroundStyle(CC.text.tertiary)
                    .accessibilityHidden(true)
            }
        }
        let said = header + (after.map { " · \($0)" } ?? "")
        if let opens {
            Button { openSession(opens) } label: { label.contentShape(Rectangle()) }
                .buttonStyle(.plain)
                .accessibilityLabel(said)
                .accessibilityHint("Opens that session")
                .accessibilityIdentifier("\(id).opens")
        } else {
            label.accessibilityElement(children: .ignore)
                .accessibilityLabel(said)
                .accessibilityIdentifier("\(id).header")
        }
    }

    private func placeLine(_ place: MessagePlace) -> some View {
        HStack(spacing: CC.space.xxs) {
            Text(verbatim: place.project).lineLimit(1).layoutPriority(1)
            if let branch = place.branch {
                Text(verbatim: "›")
                Text(verbatim: branch).font(.system(size: 11, design: .monospaced)).lineLimit(1).truncationMode(.middle)
            }
            Text(verbatim: "·")
            Image(systemName: "desktopcomputer").font(.system(size: 10)).foregroundStyle(CC.text.secondary)
                .accessibilityHidden(true)
            Text(verbatim: place.computer).foregroundStyle(CC.text.secondary).lineLimit(1).layoutPriority(1)
        }
        .ccType(CC.type.footnote)
        .foregroundStyle(CC.text.tertiary)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(place.words)
    }
}

extension View {
    /// A box's place in the conversation's column, whose list gives every row its side margin.
    fileprivate func timelineInset() -> some View {
        padding(.vertical, CC.space.xs)
    }
}

/// The messages a read card would hand over, each in its box, whole, oldest first; "No new messages" when none waits
/// (P5). Read in the card, where nothing opens another session.
struct ReadMailBoxes: View {
    let mail: [MailFact]
    let cardID: String
    @Environment(Machines.self) private var machines
    @Environment(AppModel.self) private var model

    var body: some View {
        if mail.isEmpty {
            Text(MessageWords.noNewMessages)
                .ccType(CC.type.reading)
                .foregroundStyle(CC.text.secondary)
                .accessibilityIdentifier("\(cardID).noMessages")
        } else {
            VStack(spacing: CC.space.sm) {
                ForEach(Array(mail.enumerated()), id: \.offset) { index, fact in
                    let from = machines.fleet.first { $0.summary.sessionUID == fact.fromUID }
                    MessageBox(
                        header: MessageWords.from(from.map { StartAskWords.shortTitle($0.title) }), opens: nil,
                        place: from.map(messagePlace)
                            ?? MessagePlace(
                                project: fact.fromProject.displaySafe, branch: nil,
                                computer: addressComputer(fact.fromComputer, here: model.machineName)),
                        text: fact.text, id: "\(cardID).mail.\(index)", folds: false)
                }
            }
        }
    }
}

/// Where a listed session is, as its own header writes it.
@MainActor func messagePlace(_ row: FleetRow) -> MessagePlace {
    MessagePlace(
        project: row.label.project, branch: row.summary.gitBranch?.displaySafe,
        computer: row.machineName ?? "Unknown computer")
}

/// A computer as a message's address names it: its Tailscale name, or ccd's "this.computer" (no Tailscale reading),
/// which is the computer the session runs on: `here`.
func addressComputer(_ address: String, here: String?) -> String {
    address == "this.computer" ? here ?? address : address.displaySafe
}

/// A message this session read, in its box; a report's own message carries its report: how its turn ended, and its
/// words. A sender the phone doesn't list: "From a session", over its project and computer, from the mail.
struct ReceivedBox: View {
    let mail: MailFact
    var report: NoticeItem.Report? = nil
    @Environment(Machines.self) private var machines
    @Environment(AppModel.self) private var model

    var body: some View {
        let from = machines.fleet.first { $0.summary.sessionUID == mail.fromUID }
        MessageBox(
            header: MessageWords.from(from.map { StartAskWords.shortTitle($0.title) }), opens: from?.summary.sessionKey,
            place: from.map(messagePlace)
                ?? MessagePlace(
                    project: mail.fromProject.displaySafe, branch: nil,
                    computer: addressComputer(mail.fromComputer, here: model.machineName)),
            text: report?.text ?? mail.text, id: "session.received.\(mail.messageID)", time: mail.at,
            outcome: report?.outcome)
        .timelineInset()
    }
}

/// A started session's report that names no message (from before minor 74), in the same box.
struct ReportBox: View {
    let report: NoticeItem.Report
    @Environment(Machines.self) private var machines

    var body: some View {
        let from = machines.fleet.first { $0.summary.sessionUID == report.fromUID }
        MessageBox(
            header: MessageWords.from(from.map { StartAskWords.shortTitle($0.title) }), opens: from?.summary.sessionKey, place: from.map(messagePlace),
            text: report.text, id: "session.report.\(report.fromUID).\(Int(report.at.timeIntervalSince1970))",
            time: report.at, outcome: report.outcome)
        .timelineInset()
    }
}

/// A started session's brief, in the same box: from the session that started it, where that session is, the brief as
/// you approved it.
struct BriefBox: View {
    let text: String
    let mainUID: String
    let date: Date
    let id: String
    @Environment(Machines.self) private var machines

    var body: some View {
        let main = machines.fleet.first { $0.summary.sessionUID == mainUID }
        MessageBox(
            header: MessageWords.from(main.map { StartAskWords.shortTitle($0.title) }), opens: main?.summary.sessionKey, place: main.map(messagePlace),
            text: text, id: id, time: date)
        .timelineInset()
    }
}

/// A message this session sent, in the tool-row column: ↗, who it went to and how it stands now, a chevron when that
/// session is listed, and its text under it in grey. A tap opens the session it went to.
struct SentRow: View {
    let mail: NoticeItem.SentMail
    @Environment(Machines.self) private var machines
    @Environment(AppModel.self) private var model
    @Environment(\.openSession) private var openSession

    var body: some View {
        let to = machines.fleet.first { $0.summary.sessionUID == mail.toUID }
        let title = to.map { StartAskWords.shortTitle($0.title) }
        let recipient = MessageWords.messageTo(
            title, project: mail.toProject?.displaySafe, computer: addressComputer(mail.toComputer, here: model.machineName))
        let state = " · " + MessageWords.state(mail.state, at: mail.at)
        let label = VStack(alignment: .leading, spacing: CC.space.xxs) {
            // The arrow and the chevron sit on the first line, as a box's caret does.
            HStack(alignment: .firstTextBaseline, spacing: CC.space.sm) {
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 12))
                    .foregroundStyle(CC.text.tertiary)
                    .frame(width: TimelineSpine.mark)
                    .accessibilityHidden(true)
                // The recipient by its short title, as the boxes name a sender, and kept whole: the state goes under
                // it when one line can't hold both.
                ViewThatFits(in: .horizontal) {
                    Text(verbatim: recipient + state).lineLimit(1).fixedSize()
                    VStack(alignment: .leading, spacing: 0) {
                        Text(verbatim: recipient).lineLimit(1).truncationMode(.tail)
                        Text(verbatim: MessageWords.state(mail.state, at: mail.at))
                    }
                }
                .ccType(CC.type.reading)
                .foregroundStyle(CC.text.secondary)
                if to != nil {
                    CCIcon("caret-right", size: 12, weight: .semibold)
                        .foregroundStyle(CC.text.tertiary)
                        .accessibilityHidden(true)
                }
                Spacer(minLength: 0)
            }
            if !mail.text.isEmpty {
                Text(verbatim: mail.text.displaySafe)
                    .ccType(CC.type.footnote)
                    .foregroundStyle(CC.text.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, TimelineSpine.mark + CC.space.sm)
            }
        }
        .padding(.vertical, CC.space.sm)
        let id = "session.sent.\(mail.messageID)"
        if let to {
            Button { openSession(to.summary.sessionKey) } label: { label.contentShape(Rectangle()) }
                .buttonStyle(.plain)
                .accessibilityLabel(recipient + state)
                .accessibilityValue(mail.text.displaySafe)
                .accessibilityIdentifier(id)
        } else {
            label.accessibilityElement(children: .combine).accessibilityIdentifier(id)
        }
    }
}

/// A started session's opening (board 52): who started it, and when you approved the ask, with that one time.
struct StartedByRow: View {
    let startedBy: NoticeItem.StartedBy
    @Environment(Machines.self) private var machines

    var body: some View {
        let main = machines.fleet.first { $0.summary.sessionUID == startedBy.mainUID }
        HStack(alignment: .firstTextBaseline, spacing: TimelineSpine.gap) {
            CCIcon("arrow-elbow-down-right", size: TimelineSpine.mark, weight: .medium, maxSize: CCColumn.markMaxSize)
                .foregroundStyle(CC.text.tertiary)
                .ccGutterMark()
                .ccMark(beside: CC.type.reading)
            Text(StartAskWords.startedBy(main?.title, at: startedBy.at))
                .ccType(CC.type.reading)
                .foregroundStyle(CC.text.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minHeight: 28)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("session.startedByLine")
    }
}

/// The rows a session's conversation draws, as the Mac draws them (`TimelineBuilder.drawn`, then `withoutMailRows`):
/// each message between sessions once, in its box or its sent row, a report where its message was read and nothing
/// for one whose read was denied, and none of the CodeConnect mail calls and wakes that carried them; no message card
/// once answered (`withoutAnsweredMessageCards`); and no `sessions_start` call, which its ask stands in for
/// (`withoutStartCalls`).
enum PhoneRows {
    static func drawn(_ items: [TimelineItem], agent: AgentKind?) -> [TimelineItem] {
        TimelineBuilder.withoutAnsweredMessageCards(
            TimelineBuilder.withoutStartCalls(
                TimelineBuilder.withoutMailRows(TimelineBuilder.drawn(items, keepingMail: true))),
            agent: agent)
    }

    /// The drawn rows with each run of calls that only looked folded under one row (`ConversationRows`). A run is open
    /// while any of its calls is in `openCalls` (calls' places), so it stays open as it grows and when a page brings
    /// earlier calls in front of it. `places`: the items' (`TimelineItem.places`); `gap`: the index of the drawn item
    /// the missed-events notice follows, which ends a run.
    static func folded(
        _ items: [TimelineItem], places: [String], gap: Int?, openCalls: Set<String>
    ) -> [ConversationRows.Row] {
        let breaks: Set<Int> = gap.map { [$0] } ?? []
        let open = ConversationRows.runs(items, breaks: breaks)
            .filter { places[$0].contains(where: openCalls.contains) }
            .map { ConversationRows.place(ofRunFrom: places[$0.lowerBound]) }
        return ConversationRows.folded(items, places: places, breaks: breaks, open: Set(open))
    }

    /// Where the missed-events notice stands among the drawn items (`GapNotice.index(in:)`), or nil for none.
    static func gapIndex(_ gap: GapNotice?, in items: [TimelineItem]) -> Int? {
        items.isEmpty ? nil : gap?.index(in: items)
    }

    /// The list's timeline rows as items, one per row, for what reads the list by position (`PageAnchor`): an item
    /// as itself, a run as its first call under the run's own place. An open run's row has no call of its own, since
    /// its first call has its own row; a closed run's stands for its first call, which it folds.
    static func listed(_ items: [TimelineItem], gap: GapNotice?, openCalls: Set<String>) -> [TimelineItem] {
        let places = TimelineItem.places(items)
        return folded(items, places: places, gap: gapIndex(gap, in: items), openCalls: openCalls).compactMap { row in
            switch row {
            case .item(let item, _): return item
            case .looked(let run):
                return places.firstIndex(of: run.memberPlaces[0]).map { index in
                    let first = items[index]
                    var call = run.tools[0]
                    if run.isOpen { call.toolUseID = nil }
                    return TimelineItem(id: run.place, seq: first.seq, date: first.date, content: .tool(call))
                }
            }
        }
    }

    /// Whether the missed-events notice, following the drawn item at `place`, goes under `row`: that item's own row,
    /// or its run's while the run is closed.
    static func gapFollows(_ row: ConversationRows.Row, place: String) -> Bool {
        if case .looked(let run) = row { return !run.isOpen && run.memberPlaces.last == place }
        return row.place == place
    }
}
