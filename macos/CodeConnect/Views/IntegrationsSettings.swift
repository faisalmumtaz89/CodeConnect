import CodeConnectKit
import SwiftUI

/// Settings › Integrations: the services sessions use beyond their agents. GitHub: one row per paired computer.
/// Sandboxes: one row per provider.
struct IntegrationsSettings: View {
    @Environment(Machines.self) private var machines
    @State private var providers = SandboxProviders.app()

    var body: some View {
        let computers = machines.models.filter(\.showsFleet)
        SettingsGroup(title: IntegrationsWords.github, line: IntegrationsWords.githubLine) {
            if computers.isEmpty {
                SettingsRow(title: FleetWords.noComputersYet, line: nil) { EmptyView() }
            }
            ForEach(computers, id: \.machineID) { GitHubRow(computer: $0) }
        }
        SandboxesGroup(providers: providers, raisingCap: Bindable(machines).raisingCap)
    }
}

/// A computer's GitHub row: its mark and name, who its gh is signed in as or, when it is not, why and Check Again under
/// them; the state at the right. A computer that is not connected reads Offline, quiet. Read when the row appears and
/// whenever its computer connects, and on Check Again.
private struct GitHubRow: View {
    let computer: AppModel

    private var id: String { computer.machineID ?? "" }

    var body: some View {
        let connected = computer.linkHealth.actionsEnabled
        let account = connected ? computer.githubAccount : nil
        HStack(alignment: .center, spacing: Theme.size(14)) {
            ComputerMark(os: computer.machineSystem?.lowercased(), size: 14)
                .foregroundStyle(connected ? Theme.text2 : Theme.text3)
                .frame(width: Theme.size(16))
            VStack(alignment: .leading, spacing: Theme.size(3)) {
                Text(computer.machineName ?? id).font(Theme.ui(13)).foregroundStyle(connected ? Theme.text : Theme.text3)
                    .fadingLine(start: true)
                if let account { detail(account) }
            }
            Spacer(minLength: Theme.size(12))
            if !connected {
                SettingsState(words: "Offline", dim: true)
            } else if let account {
                SettingsState(words: account.words, dim: account.reason != nil)
            }
        }
        .padding(.horizontal, Theme.size(16))
        .padding(.vertical, Theme.size(11))
        .frame(minHeight: Theme.size(60))
        .task(id: connected) { if connected { await computer.loadGitHubAccount() } }
    }

    @ViewBuilder
    private func detail(_ account: GitHubAccount) -> some View {
        if case .signedIn(let login) = account {
            Text(login).font(Theme.ui(13)).foregroundStyle(Theme.text3).lineLimit(1)
        } else if let reason = account.reason {
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                ForEach(Array(reason.enumerated()), id: \.offset) { _, phrase in
                    switch phrase {
                    case .words(let words):
                        Text(words).font(Theme.ui(13)).foregroundStyle(Theme.text3)
                    case .command(let command):
                        Text(command).font(Theme.mono(11.5)).foregroundStyle(Theme.text3)
                            .padding(.horizontal, Theme.size(3))
                            .background(Theme.code, in: RoundedRectangle(cornerRadius: Theme.size(3)))
                    }
                }
                Button(ChangesWords.checkAgain.titleStyle) { Task { await computer.loadGitHubAccount() } }
                    .buttonStyle(.hover(bare: true, id: "settings.integrations.\(id).checkAgain"))
                    .font(Theme.ui(13))
                    .foregroundStyle(Theme.text2)
                    .fixedSize()
                    .padding(.leading, Theme.size(8))
                    .accessibilityIdentifier("settings.integrations.\(id).checkAgain")
            }
        }
    }
}
