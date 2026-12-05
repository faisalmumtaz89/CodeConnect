import CodeConnectKit
import SwiftUI

/// A message between sessions in its box (Release 4, 54–60): outlined, never filled, since a filled box only ever
/// means your own words. Its header names the other session, and opens it when the app lists it; under it, where that
/// session is, as its own header writes it; then the text, whole.
struct MessageBox: View {
    /// "To “T”" or "From “T”", or its words for a session the app doesn't list.
    let header: String
    /// The session the header names, which a click opens; nil for one the app doesn't list.
    let opens: String?
    /// Where that session is; nil when the header already says it.
    let place: PlaceLine?
    let text: String
    let id: String
    /// When it came, and for a report how the turn ended: after the header's words.
    var time: Date? = nil
    var outcome: String? = nil
    /// In the conversation, a long text folds at `FoldWords.lineLimit` with Show all; a card shows it whole.
    var inConversation = false
    var rendersProse = false
    var outgoing = false
    @Environment(\.openSession) private var openSession
    /// In the column, whether it was opened is the row's, kept as the row is made again.
    @Environment(RowOpenings.self) private var openings: RowOpenings?
    @Environment(\.conversationTail) private var tail
    @State private var ownOpen = false

    private var open: Bool { openings?.message ?? ownOpen }
    private var lines: [Substring] { text.displaySafe.split(separator: "\n", omittingEmptySubsequences: false) }
    private var folded: Bool { inConversation && !open && lines.count > FoldWords.lineLimit }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerRow.frame(minHeight: Theme.size(15))
            // Read as one line, as the session header's is.
            if let place {
                place.frame(minHeight: Theme.size(14)).accessibilityElement(children: .combine)
                    .padding(.leading, Theme.size(22))
                    .padding(.top, Theme.size(3))
            }
            if !text.isEmpty {
                let visible = folded ? lines.prefix(FoldWords.lineLimit).joined(separator: "\n") : text.displaySafe
                Group {
                    if rendersProse {
                        Prose(text: visible, isInterrupted: false, lineHeight: .message)
                            .environment(\.replyFolder, nil)
                    } else {
                        Text(verbatim: visible)
                            .font(Theme.ui(13))
                            .foregroundStyle(Theme.text)
                            .lineHeight(.exact(points: Theme.size(13 * 1.45)))
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                    .padding(.trailing, CopyButton.slot - Theme.size(8))
                    .offset(y: Theme.size(1))
                    .padding(.leading, Theme.size(22))
                    .padding(.top, Theme.size(6))
                    .accessibilityIdentifier("\(id).text")
                if inConversation, lines.count > FoldWords.lineLimit {
                    Button(open ? FoldWords.showFewer : FoldWords.showAll(lines.count)) { toggle() }
                        .buttonStyle(.hover(bare: true, id: "\(id).fold"))
                        .font(Theme.ui(12)).foregroundStyle(Theme.text2)
                        .padding(.leading, Theme.size(22))
                        .padding(.top, Theme.size(6))
                        .accessibilityIdentifier("\(id).fold")
                }
            }
        }
        .padding(.horizontal, Theme.size(12))
        .padding(.top, Theme.size(10))
        .padding(.bottom, Theme.size(11))
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(RoundedRectangle(cornerRadius: Theme.size(8)).strokeBorder(Theme.menuBorder))
        .overlay(alignment: .bottomTrailing) {
            if !text.isEmpty { CopyButton(text: text, id: "\(id).copy").padding(Theme.size(4)) }
        }
        .contextMenu {
            if !text.isEmpty {
                Button("Copy") { copyToPasteboard(text) }
                    .accessibilityIdentifier("\(id).copyMenu")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(id)
    }

    /// Opening it is choosing to read it: the follow hears first, before the row grows.
    private func toggle() {
        if !open { tail?.leave() }
        if let openings { openings.message.toggle() } else { ownOpen.toggle() }
    }

    /// After the header's words: how a report's turn ended, then when.
    private var after: String? {
        let ended = outcome.map { $0.prefix(1).uppercased() + $0.dropFirst() }
        let parts = [ended, time.map { $0.formatted(.dateTime.hour().minute()) }].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
    private var said: String { header + (after.map { " · " + $0 } ?? "") }

    @ViewBuilder private var headerRow: some View {
        let label = HStack(spacing: Theme.size(8)) {
            Image(outgoing ? "session-outgoing" : "session-envelope").resizable()
                .foregroundStyle(outgoing ? Theme.text3 : Theme.text)
                .frame(width: Theme.size(14), height: Theme.size(14)).accessibilityHidden(true)
            Text(verbatim: header).font(Theme.ui(12.5, .medium)).foregroundStyle(Theme.text).fadingLine()
            Spacer(minLength: 0)
            if let after { Text(verbatim: after).font(Theme.ui(11.5)).foregroundStyle(Theme.text3).fixedSize() }
            if opens != nil && inConversation {
                Image(systemName: "chevron.right").font(.system(size: Theme.size(8), weight: .medium))
                    .foregroundStyle(Theme.text3).accessibilityHidden(true)
            }
        }
        if let opens {
            Button { openSession(opens) } label: { label.contentShape(Rectangle()) }
                .buttonStyle(.hover(bare: true, flush: [.leading, .trailing], id: "\(id).opens"))
                .accessibilityLabel(said)
                .accessibilityIdentifier("\(id).opens")
        } else {
            label.accessibilityElement(children: .combine).accessibilityIdentifier("\(id).header")
        }
    }
}

extension PlaceLine {
    /// Where a listed session is, as its own header writes it.
    init(_ row: FleetRow, machines: Machines) {
        self.init(
            project: SessionList.projectName(row), branch: row.summary.gitBranch?.displaySafe,
            computer: row.machineName ?? "Unknown computer", os: machines.model(for: row.machineID)?.machineOS)
    }
}

/// A message this session sent, in the tool-row column (Release 4, 56, 57, 59): ↗, who it went to and how it stands
/// now, a chevron when that session is listed, and its text under it in grey. A click opens the session it went to.
struct SentRow: View {
    let mail: NoticeItem.SentMail
    /// This computer's name, for an address's "this.computer".
    let here: String?
    let id: String
    @Environment(Machines.self) private var machines
    @Environment(\.openSession) private var openSession

    var body: some View {
        let to = machines.fleet.first { $0.summary.sessionUID == mail.toUID }
        let recipient = MessageWords.messageTo(
            to?.title, project: mail.toProject?.displaySafe, computer: addressComputer(mail.toComputer, here: here))
        let state = "· " + MessageWords.state(mail.state, at: mail.at)
        let line = recipient + " " + state
        let label = VStack(alignment: .leading, spacing: Theme.size(4)) {
            HStack(alignment: .firstTextBaseline, spacing: Theme.size(7)) {
                Image("session-outgoing").resizable().foregroundStyle(Theme.text3)
                    .frame(width: Theme.size(14), height: Theme.size(14)).accessibilityHidden(true)
                // A long title shortens; the state stays whole.
                HStack(spacing: Theme.size(7)) {
                    Text(verbatim: recipient).fadingLine()
                    Text(verbatim: state).font(Theme.ui(11.5)).foregroundStyle(Theme.text3).fixedSize()
                }
                .font(Theme.ui(12.5)).foregroundStyle(Theme.text2)
                if to != nil {
                    Image(systemName: "chevron.right").font(.system(size: Theme.size(8.5), weight: .semibold))
                        .foregroundStyle(Theme.text3).accessibilityHidden(true)
                }
                Spacer(minLength: 0)
            }
            .frame(height: Theme.size(17))
            if !mail.text.isEmpty {
                Prose(text: mail.text.displaySafe, isInterrupted: false, textColor: Theme.text2, recipient: to?.id, lineHeight: .message)
                    .padding(.leading, Theme.size(21))
            }
        }
        if let to {
            Button { openSession(to.id) } label: { label.contentShape(Rectangle()) }
                .buttonStyle(.hover(bare: true, flush: [.leading, .trailing], id: id))
                .accessibilityLabel(line)
                .accessibilityValue(mail.text.displaySafe)
                .accessibilityIdentifier(id)
        } else {
            label.accessibilityElement(children: .combine).accessibilityIdentifier(id)
        }
    }
}

/// A message this session read, in its box: who sent it and when, where that session is, the text, folded when long.
/// A sender the app doesn't list: "From a session", over its project and computer, from the mail.
struct ReceivedBox: View {
    let mail: MailFact
    var outcome: String? = nil
    /// In place of the mail's text: a report's words.
    var words: String? = nil
    /// This computer's name, for an address's "this.computer".
    let here: String?
    let id: String
    @Environment(Machines.self) private var machines

    var body: some View {
        let from = machines.fleet.first { $0.summary.sessionUID == mail.fromUID }
        MessageBox(
            header: MessageWords.from(from?.title), opens: from?.id,
            place: from.map { PlaceLine($0, machines: machines) }
                ?? PlaceLine(
                    project: mail.fromProject.displaySafe, branch: nil,
                    computer: addressComputer(mail.fromComputer, here: here),
                    os: nil),
            text: words ?? mail.text, id: id, time: mail.at, outcome: outcome, inConversation: true, rendersProse: true)
    }
}

/// A started session's report on its main (51), in the same box as any message: who, how its turn ended and when,
/// where it is, its words.
struct ReportBox: View {
    let report: NoticeItem.Report
    @Environment(Machines.self) private var machines

    var body: some View {
        let from = machines.fleet.first { $0.summary.sessionUID == report.fromUID }
        MessageBox(
            header: MessageWords.from(from?.title), opens: from?.id,
            place: from.map { PlaceLine($0, machines: machines) },
            text: report.text, id: "session.report.\(report.fromUID).\(Int(report.at.timeIntervalSince1970))",
            time: report.at, outcome: report.outcome, inConversation: true, rendersProse: true)
    }
}

/// A started session's brief (52), in the same box: from the session that started it, where that session is, the
/// brief as you approved it.
struct BriefBox: View {
    let text: String
    let mainUID: String
    let time: Date
    let id: String
    @Environment(Machines.self) private var machines

    var body: some View {
        let main = machines.fleet.first { $0.summary.sessionUID == mainUID }
        MessageBox(
            header: StartAskWords.briefFrom(main?.title), opens: main?.id,
            place: main.map { PlaceLine($0, machines: machines) },
            text: text, id: id, time: time, inConversation: true)
    }
}

/// A computer as a message's address names it: its Tailscale name, or ccd's "this.computer" (no Tailscale reading,
/// mail.rs), which is the computer the session runs on: `here`.
func addressComputer(_ address: String, here: String?) -> String {
    address == "this.computer" ? here ?? address : address.displaySafe
}
