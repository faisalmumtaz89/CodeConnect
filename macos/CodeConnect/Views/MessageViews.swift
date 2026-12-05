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
    var folds = false
    var rendersProse = false
    @Environment(\.openSession) private var openSession
    /// In the column, whether it was opened is the row's, kept as the row is made again.
    @Environment(RowOpenings.self) private var openings: RowOpenings?
    @Environment(\.conversationTail) private var tail
    @State private var ownOpen = false

    private var open: Bool { openings?.message ?? ownOpen }
    private var lines: [Substring] { text.displaySafe.split(separator: "\n", omittingEmptySubsequences: false) }
    private var folded: Bool { folds && !open && lines.count > FoldWords.lineLimit }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.size(6)) {
            headerRow
            // Read as one line, as the session header's is.
            if let place { place.accessibilityElement(children: .combine) }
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
                            .lineSpacing(Theme.size(3))
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.trailing, CopyButton.slot)
                .accessibilityIdentifier("\(id).text")
                if folds, lines.count > FoldWords.lineLimit {
                    Button(open ? FoldWords.showFewer : FoldWords.showAll(lines.count)) { toggle() }
                        .buttonStyle(.hover(bare: true, id: "\(id).fold"))
                        .font(Theme.ui(12)).foregroundStyle(Theme.text2)
                        .accessibilityIdentifier("\(id).fold")
                }
            }
        }
        .padding(.horizontal, Theme.size(12))
        .padding(.vertical, Theme.size(9))
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(RoundedRectangle(cornerRadius: Theme.size(8)).strokeBorder(Theme.hairline))
        // Outside the text, so Copy is a control of its own.
        .overlay(alignment: .bottomTrailing) {
            if !text.isEmpty { CopyButton(text: text, id: "\(id).copy").padding(Theme.size(4)) }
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
        return parts.isEmpty ? nil : " · " + parts.joined(separator: " · ")
    }
    private var said: String { header + (after ?? "") }

    @ViewBuilder private var headerRow: some View {
        let label = HStack(spacing: Theme.size(6)) {
            // A long title shortens; how it ended and when stay whole.
            HStack(spacing: 0) {
                Text(verbatim: header).fadingLine()
                if let after { Text(verbatim: after).fixedSize() }
            }
            .font(Theme.ui(12.5, .medium)).foregroundStyle(Theme.text)
            Spacer(minLength: Theme.size(8))
            if opens != nil {
                Image(systemName: "chevron.right").font(.system(size: Theme.size(9), weight: .semibold))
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
/// now, a chevron when that session is listed, and its words below. The header opens the recipient.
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
        let state = " · " + MessageWords.state(mail.state, at: mail.at)
        let label = HStack(spacing: Theme.size(7)) {
            Image(systemName: "arrow.up.right").font(.system(size: Theme.size(11))).foregroundStyle(Theme.text3)
                .frame(width: Theme.size(14)).accessibilityHidden(true)
            // A long title shortens; the state stays whole.
            HStack(spacing: 0) {
                Text(verbatim: recipient).fadingLine()
                Text(verbatim: state).fixedSize()
            }
            .font(Theme.ui(12.5)).foregroundStyle(Theme.text2)
            if to != nil {
                Image(systemName: "chevron.right").font(.system(size: Theme.size(8.5), weight: .semibold))
                    .foregroundStyle(Theme.text3).accessibilityHidden(true)
            }
            Spacer(minLength: 0)
        }
        VStack(alignment: .leading, spacing: Theme.size(3)) {
            if let to {
                Button { openSession(to.id) } label: { label.contentShape(Rectangle()) }
                    .buttonStyle(.hover(bare: true, flush: [.leading, .trailing], id: id))
                    .accessibilityLabel(recipient + state)
                    .accessibilityIdentifier(id)
            } else {
                label.accessibilityElement(children: .combine).accessibilityIdentifier(id)
            }
            if !mail.text.isEmpty {
                Prose(text: mail.text.displaySafe, isInterrupted: false, lineHeight: .message)
                    .padding(.leading, Theme.size(21))
            }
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
            text: words ?? mail.text, id: id, time: mail.at, outcome: outcome, folds: true, rendersProse: true)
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
            time: report.at, outcome: report.outcome, folds: true, rendersProse: true)
    }
}

/// A started session's brief (52), in the same box: from the session that started it, where that session is, the
/// brief as you approved it.
struct BriefBox: View {
    let text: String
    let mainUID: String
    let id: String
    @Environment(Machines.self) private var machines

    var body: some View {
        let main = machines.fleet.first { $0.summary.sessionUID == mainUID }
        MessageBox(
            header: MessageWords.from(main.map { StartAskWords.shortTitle($0.title) }), opens: main?.id,
            place: main.map { PlaceLine($0, machines: machines) },
            text: text, id: id, folds: true)
    }
}

/// A computer as a message's address names it: its Tailscale name, or ccd's "this.computer" (no Tailscale reading,
/// mail.rs), which is the computer the session runs on: `here`.
func addressComputer(_ address: String, here: String?) -> String {
    address == "this.computer" ? here ?? address : address.displaySafe
}
