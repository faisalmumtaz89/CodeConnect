import CodeConnectKit
import SwiftUI

/// The sessions a main's ask started, under its "Started N sessions…" row (Release 3, 50): each one's mark, title, what
/// it is doing and its model, live from the fleet; a click opens it. A session no longer in the fleet has no row.
struct StartedBlock: View {
    /// Their uids, in ccd's order.
    let sessions: [String]
    /// The latest report from each, by uid: a reported session's row says how its turn ended and what it left.
    let reports: [String: NoticeItem.Report]
    @Environment(Machines.self) private var machines
    @Environment(\.openSession) private var openSession

    var body: some View {
        let rows = sessions.compactMap { uid in machines.fleet.first { $0.summary.sessionUID == uid } }
        if !rows.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text(StartAskWords.startedFrom).font(Theme.ui(11.5)).foregroundStyle(Theme.text3)
                ForEach(rows) { row in
                    Button { openSession(row.id) } label: { line(row) }
                        .buttonStyle(.plain)
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("session.started.\(row.id)")
                }
            }
            // Under the notice's words, past its mark.
            .padding(.leading, 21)
            .padding(.top, 4)
        }
    }

    private func line(_ row: FleetRow) -> some View {
        HStack(spacing: 10) {
            StateIcon(
                status: row.status, offline: machines.model(for: row.machineID)?.linkHealth.level == .offline,
                limited: row.summary.atLimit)
            VStack(alignment: .leading, spacing: 1) {
                Text(row.title).font(Theme.ui(12.5, .medium)).foregroundStyle(Theme.text).lineLimit(1)
                // Two lines at most: what a session left can name a limit's reset and its uncommitted work.
                Text(StartAskWords.blockLine(row, report: reports[row.summary.sessionUID]))
                    .font(Theme.ui(11.5)).foregroundStyle(Theme.text3).lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 5) {
                AgentMark(agent: row.summary.agent)
                if let model = row.summary.model {
                    Text(RunSettings.modelName(confirmed: model.value, menus: row.summary.menus, label: row.summary.modelLabel).text)
                }
            }
            .font(Theme.ui(11.5))
            .foregroundStyle(Theme.text3)
            Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(Theme.text3)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .frame(minHeight: 40)
        .background(Color.white.opacity(0.03), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.white.opacity(0.06)))
        .contentShape(RoundedRectangle(cornerRadius: 8))
    }
}

/// A started session's report on its main (Release 3, 51): who (its title, from the fleet), how its turn ended and
/// when, over its words, whole, as the session wrote them.
struct ReportLine: View {
    let report: NoticeItem.Report
    @Environment(Machines.self) private var machines

    var body: some View {
        let title = machines.fleet.first { $0.summary.sessionUID == report.fromUID }?.title
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "arrow.turn.down.left").font(.system(size: 10)).accessibilityHidden(true)
                Text(StartAskWords.report(from: title, outcome: report.outcome, at: report.at))
            }
            .font(Theme.ui(11.5))
            .foregroundStyle(Theme.text3)
            .padding(.leading, 2)
            if !report.text.isEmpty {
                Text(report.text)
                    .font(Theme.ui(13))
                    .foregroundStyle(Theme.text)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    // The prompt's own frame, on the board's fainter fill: words handed to this session, not typed.
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.white.opacity(0.03), in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.hairline))
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("session.report.\(report.fromUID).\(Int(report.at.timeIntervalSince1970))")
    }
}

/// A started session's opening row (Release 3, 52): who started it (its title, from the fleet) and when the ask was
/// approved.
struct StartedByLine: View {
    let startedBy: NoticeItem.StartedBy
    @Environment(Machines.self) private var machines

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Image(systemName: "arrow.triangle.branch").font(.system(size: 11)).foregroundStyle(Theme.text3)
                .frame(width: 14).accessibilityHidden(true)
            Text(StartAskWords.startedBy(machines.title(ofSession: startedBy.mainUID), at: startedBy.at))
                .font(Theme.ui(12.5)).foregroundStyle(Theme.text2).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("session.startedByLine")
    }
}

extension Machines {
    /// What a session is called in the list, by its uid; nil when it is not in the fleet.
    func title(ofSession uid: String) -> String? { fleet.first { $0.summary.sessionUID == uid }?.title }
}
