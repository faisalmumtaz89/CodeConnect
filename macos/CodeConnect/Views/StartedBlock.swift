import CodeConnectKit
import SwiftUI

/// The sessions a main's ask started, under its "Started N sessions…" row (Release 3, 50): each one's mark, title, what
/// it is doing and its model, live from the fleet; a click opens it. A session no longer in the fleet has no row.
struct StartedBlock: View {
    /// Their uids, in ccd's order.
    let sessions: [String]
    /// The latest report from each, by uid: a reported session's row says how its turn ended and what it left.
    let reports: [String: NoticeItem.Report]
    /// Those that finished in their sandbox and are coming home, by uid: their row says so until their report is filed.
    let homing: Set<String>
    @Environment(Machines.self) private var machines
    @Environment(\.openSession) private var openSession

    var body: some View {
        let rows = sessions.compactMap { uid in machines.fleet.first { $0.summary.sessionUID == uid } }
        if !rows.isEmpty {
            VStack(alignment: .leading, spacing: Theme.size(6)) {
                HStack(spacing: Theme.size(6)) {
                    StartedSessionMark()
                    Text(StartAskWords.startedFrom).font(Theme.ui(11.5))
                }
                .foregroundStyle(Theme.text3)
                ForEach(rows) { row in
                    Button { openSession(row.id) } label: { line(row) }
                        .buttonStyle(.hover(radius: Theme.size(8), id: "session.started.\(row.id)"))
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("session.started.\(row.id)")
                }
            }
            // Under the notice's words, past its mark.
            .padding(.leading, Theme.size(21))
            .padding(.top, Theme.size(14))
        }
    }

    private func line(_ row: FleetRow) -> some View {
        let model = machines.model(forSession: row.id)
        let stat = row.status == .running ? row.summary.diffStat : nil
        return HStack(spacing: Theme.size(10)) {
            StateIcon(
                status: row.status, offline: model?.linkHealth.level == .offline,
                limited: row.summary.atLimit)
            VStack(alignment: .leading, spacing: Theme.size(1)) {
                Text(row.title).font(Theme.ui(12.5, .medium)).foregroundStyle(Theme.text).fadingLine()
                // Two lines at most: what a session left can name a limit's reset and its uncommitted work.
                Text(detail(row, model: model, stat: stat))
                    .font(Theme.ui(11.5)).foregroundStyle(Theme.text3).fadingLines(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: Theme.size(5)) {
                AgentMark(agent: row.summary.agent)
                if let model = row.summary.model {
                    Text(RunSettings.modelName(confirmed: model.value, menus: row.summary.menus, label: row.summary.modelLabel).text)
                }
            }
            .font(Theme.ui(11.5))
            .foregroundStyle(Theme.text3)
            Image(systemName: "chevron.right").font(.system(size: Theme.size(9), weight: .semibold)).foregroundStyle(Theme.text3)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, Theme.size(12))
        .padding(.vertical, Theme.size(4))
        .frame(minHeight: Theme.size(40))
        .background(Theme.palette.startedFill, in: RoundedRectangle(cornerRadius: Theme.size(8)))
        .overlay(RoundedRectangle(cornerRadius: Theme.size(8)).strokeBorder(Theme.buttonBorder))
        .contentShape(RoundedRectangle(cornerRadius: Theme.size(8)))
        .task(id: stat) {
            if stat != nil { _ = await model?.readRunGit(key: row.id) }
        }
    }

    private func detail(_ row: FleetRow, model: AppModel?, stat: DiffStat?) -> String {
        let line = StartAskWords.blockLine(
            row, report: reports[row.summary.sessionUID], comingHome: homing.contains(row.summary.sessionUID))
        guard let stat, let changed = model?.runGit(for: row.id)?.git?.changed,
            changed.complete, let files = Int(exactly: changed.files), files > 0,
            changed.added == stat.added, changed.removed == stat.removed
        else { return line }
        return "\(line) · \(ChangesWords.files(files)) changed"
    }
}

private struct StartedSessionMark: View {
    var body: some View {
        Canvas { context, size in
            context.scaleBy(x: size.width / 14, y: size.height / 14)
            var mark = Path(roundedRect: CGRect(x: 1.8, y: 2.2, width: 10.4, height: 4), cornerRadius: 1.2)
            mark.move(to: CGPoint(x: 4.2, y: 6.2))
            mark.addLine(to: CGPoint(x: 4.2, y: 9.8))
            mark.addLine(to: CGPoint(x: 7.4, y: 9.8))
            mark.addRoundedRect(in: CGRect(x: 7.4, y: 8.2, width: 4.8, height: 3.4), cornerSize: CGSize(width: 1, height: 1))
            context.stroke(mark, with: .foreground, style: StrokeStyle(lineWidth: 1.15, lineCap: .round, lineJoin: .round))
        }
        .frame(width: Theme.size(14), height: Theme.size(14))
        .accessibilityHidden(true)
    }
}

/// A started session's opening row (Release 3, 52): who started it (its title, from the fleet) and when the ask was
/// approved.
struct StartedByLine: View {
    let startedBy: NoticeItem.StartedBy
    @Environment(Machines.self) private var machines

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.size(7)) {
            Image(systemName: "info.circle").font(.system(size: Theme.size(11))).foregroundStyle(Theme.text3)
                .frame(width: Theme.size(14)).accessibilityHidden(true)
            Text(StartAskWords.startedBy(machines.title(ofSession: startedBy.mainUID), at: startedBy.at))
                .font(Theme.ui(12.5)).foregroundStyle(Theme.text2).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("session.startedByLine")
    }
}

/// Where a conversation went on, or came from (`provider_handoff`, minor 89): the computer's own words, "Continued in
/// Codex" or "Continued from Claude Code", one quiet line, a click opening the other session where it is listed.
struct ContinuationLine: View {
    let title: String
    let sessionUID: String
    @Environment(Machines.self) private var machines
    @Environment(\.openSession) private var openSession

    var body: some View {
        let listed = machines.title(ofSession: sessionUID) != nil
        let line = HStack(alignment: .firstTextBaseline, spacing: Theme.size(7)) {
            Image(systemName: "arrow.turn.down.right").font(.system(size: Theme.size(11))).foregroundStyle(Theme.text3)
                .frame(width: Theme.size(14)).accessibilityHidden(true)
            Text(title).font(Theme.ui(12.5)).foregroundStyle(Theme.text2).fixedSize(horizontal: false, vertical: true)
        }
        if listed {
            Button { openSession(sessionUID) } label: { line }
                .buttonStyle(.hover(bare: true, flush: [.leading, .trailing], id: "session.continuation"))
                .accessibilityLabel(title)
                .accessibilityIdentifier("session.continuation")
        } else {
            line.accessibilityElement(children: .combine).accessibilityIdentifier("session.continuation")
        }
    }
}

extension Machines {
    /// What a session is called in the list, by its uid; nil when it is not in the fleet.
    func title(ofSession uid: String) -> String? { fleet.first { $0.summary.sessionUID == uid }?.title }
}
