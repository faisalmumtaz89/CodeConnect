import CodeConnectKit
import SwiftUI

extension EnvironmentValues {
    /// Opens another session by its key, from a message's header or a started session's strip.
    @Entry var openSession: (String) -> Void = { _ in }
}

/// A message between sessions in its box (Release 4; FIX-RULES P2): outlined, never filled, since a filled block only
/// ever means your own words. Its header names the other session, with how a report's turn ended and when, and opens it
/// when the phone lists it; under it, where that session is, as its own header writes it; then the text, folded when
/// long.
struct MessageBox: View {
    /// "From “T”", or "From a session" for one the phone doesn't list.
    let header: String
    /// The session the header names, which a tap opens; nil for one the phone doesn't list.
    let opens: String?
    /// Where that session is: project › branch · computer.
    let place: String?
    let text: String
    let id: String
    var time: Date? = nil
    var outcome: String? = nil
    /// In the conversation, a long text folds at `FoldWords.lineLimit` with Show all; a card shows it whole.
    var folds = true
    @Environment(\.openSession) private var openSession
    @State private var open = false

    private var lines: [Substring] { text.displaySafe.split(separator: "\n", omittingEmptySubsequences: false) }
    private var folded: Bool { folds && !open && lines.count > FoldWords.lineLimit }

    var body: some View {
        VStack(alignment: .leading, spacing: CC.space.xs) {
            headerRow
            if let place {
                Text(verbatim: place)
                    .ccType(CC.type.footnote)
                    .foregroundStyle(CC.text.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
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
        .padding(.horizontal, CC.space.md)
        .padding(.vertical, CC.space.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(RoundedRectangle(cornerRadius: CC.radius.md).strokeBorder(CC.color.border))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(id)
    }

    /// After the header's words: how a report's turn ended, then when.
    private var after: String? {
        let ended = outcome.map { $0.prefix(1).uppercased() + $0.dropFirst() }
        let parts = [ended, time.map { $0.formatted(.dateTime.hour().minute()) }].compactMap { $0 }
        return parts.isEmpty ? nil : " · " + parts.joined(separator: " · ")
    }

    @ViewBuilder private var headerRow: some View {
        let label = HStack(spacing: CC.space.xs) {
            // A long title shortens; how it ended and when stay whole.
            HStack(spacing: 0) {
                Text(verbatim: header).lineLimit(1).truncationMode(.tail)
                if let after { Text(verbatim: after).fixedSize() }
            }
            .ccType(CC.type.callout.weight(.medium))
            .foregroundStyle(CC.text.primary)
            Spacer(minLength: CC.space.xs)
            if opens != nil {
                CCIcon("caret-right", size: 12, weight: .semibold)
                    .foregroundStyle(CC.text.tertiary)
                    .accessibilityHidden(true)
            }
        }
        if let opens {
            Button { openSession(opens) } label: { label.contentShape(Rectangle()) }
                .buttonStyle(.plain)
                .accessibilityLabel(header + (after ?? ""))
                .accessibilityHint("Opens that session")
                .accessibilityIdentifier("\(id).opens")
        } else {
            label.accessibilityElement(children: .combine).accessibilityIdentifier("\(id).header")
        }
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
                        header: MessageWords.from(from?.title), opens: nil,
                        place: from.map(messagePlace)
                            ?? MessageWords.place(
                                project: fact.fromProject.displaySafe, branch: nil,
                                computer: addressComputer(fact.fromComputer, here: model.machineName)),
                        text: fact.text, id: "\(cardID).mail.\(index)", folds: false)
                }
            }
        }
    }
}

/// Where a listed session is, as its own header writes it.
@MainActor func messagePlace(_ row: FleetRow) -> String {
    MessageWords.place(
        project: ProjectList.projectName(row), branch: row.summary.gitBranch?.displaySafe,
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
            header: MessageWords.from(from?.title), opens: from?.summary.sessionKey,
            place: from.map(messagePlace)
                ?? MessageWords.place(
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
            header: MessageWords.from(from?.title), opens: from?.summary.sessionKey, place: from.map(messagePlace),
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
            header: MessageWords.from(main?.title), opens: main?.summary.sessionKey, place: main.map(messagePlace),
            text: text, id: id, time: date)
        .timelineInset()
    }
}

/// A message this session sent, in the tool-row column: →, who it went to and how it stands now, a chevron when that
/// session is listed, and its text under it in grey. A tap opens the session it went to.
struct SentRow: View {
    let mail: NoticeItem.SentMail
    @Environment(Machines.self) private var machines
    @Environment(AppModel.self) private var model
    @Environment(\.openSession) private var openSession

    var body: some View {
        let to = machines.fleet.first { $0.summary.sessionUID == mail.toUID }
        let recipient = MessageWords.messageTo(
            to?.title, project: mail.toProject?.displaySafe, computer: addressComputer(mail.toComputer, here: model.machineName))
        let state = " · " + MessageWords.state(mail.state, at: mail.at)
        let label = VStack(alignment: .leading, spacing: CC.space.xxs) {
            HStack(spacing: CC.space.sm) {
                CCIcon("arrow-right", size: 15)
                    .foregroundStyle(CC.text.tertiary)
                    .frame(width: TimelineSpine.mark)
                    .accessibilityHidden(true)
                HStack(spacing: 0) {
                    Text(verbatim: recipient).lineLimit(1).truncationMode(.tail)
                    Text(verbatim: state).fixedSize()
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
}
