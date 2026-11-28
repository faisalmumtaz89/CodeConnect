import CodeConnectKit
import SwiftUI

/// The sessions a main's ask started, under its "Started N sessions…" row (Release 3, 50): each one's mark, title, what
/// it is doing and its model, live from the fleet; a click opens it. A session no longer in the fleet has no row.
struct StartedBlock: View {
    /// Their uids, in ccd's order.
    let sessions: [String]
    @Environment(Machines.self) private var machines
    @Environment(\.openSession) private var openSession

    var body: some View {
        let rows = sessions.compactMap { uid in machines.fleet.first { $0.summary.sessionUID == uid } }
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

    private func line(_ row: FleetRow) -> some View {
        HStack(spacing: 10) {
            StateIcon(status: row.status, limited: row.summary.atLimit)
            VStack(alignment: .leading, spacing: 1) {
                Text(row.title).font(Theme.ui(12.5, .medium)).foregroundStyle(Theme.text).lineLimit(1)
                Text(StartAskWords.doing(row)).font(Theme.ui(11.5)).foregroundStyle(Theme.text3).lineLimit(1)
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
        }
        .padding(.horizontal, 12)
        .frame(height: 40)
        .background(Color.white.opacity(0.03), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.white.opacity(0.06)))
        .contentShape(RoundedRectangle(cornerRadius: 8))
    }
}
