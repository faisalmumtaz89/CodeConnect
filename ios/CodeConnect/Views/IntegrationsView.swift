import CodeConnectKit
import SwiftUI

/// Settings › Integrations: the services sessions use beyond their agents. GitHub: one row per paired computer.
/// Sandboxes: one row per provider.
struct IntegrationsView: View {
    @Environment(Machines.self) private var machines
    @State private var providers = SandboxProviders.app()

    private var computers: [AppModel] { machines.models.filter(\.listsAsComputer) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: CC.rhythm.sections) {
                VStack(alignment: .leading, spacing: CC.rhythm.textSurface) {
                    CCSectionHeader(IntegrationsWords.github)
                    Text(IntegrationsWords.githubLine)
                        .ccType(CC.type.footnote)
                        .foregroundStyle(CC.text.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                    CCCard(padding: 0) {
                        VStack(spacing: 0) {
                            if computers.isEmpty {
                                CCRow(FleetWords.noComputersYet, showsChevron: false, separator: false)
                            }
                            ForEach(Array(computers.enumerated()), id: \.element.machineID) { index, computer in
                                GitHubRow(computer: computer, separator: index < computers.count - 1)
                            }
                        }
                    }
                }
                SandboxesGroup(providers: providers)
                AgentPlaceGroup(providers: providers).onAppear { providers.reload() }
            }
            .padding(.horizontal, CC.space.md)
            .padding(.vertical, CC.space.lg)
        }
        .background(CC.color.bg)
        .ccNavigationChrome()
        .ccNavigationTitle("Integrations")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// A computer's GitHub row: its kind and name, who its gh is signed in as or, when it is not, why; the state at the
/// right, and under the reason Check Again, which the row does when tapped. A computer that is not connected reads
/// Offline, quiet. Read when the row appears and whenever its computer connects.
private struct GitHubRow: View {
    let computer: AppModel
    let separator: Bool

    var body: some View {
        let connected = computer.linkHealth.actionsEnabled
        let account = connected ? computer.githubAccount : nil
        let name = computer.machineName ?? "Not paired"
        let login = account?.login
        let reason = account?.reasonSentence
        let state = connected ? account?.words : "Offline"
        CCRow(
            name,
            subtitle: login ?? reason,
            showsChevron: false,
            separator: separator,
            isDimmed: !connected,
            accessibilityLabelText: [name, login ?? reason, state, reason == nil ? nil : ChangesWords.checkAgain]
                .compactMap { $0 }.joined(separator: ", "),
            action: reason == nil ? nil : { Task { await computer.loadGitHubAccount() } }
        ) {
            ComputerKindMark(os: computer.machineSystem?.lowercased())
                .foregroundStyle(CC.text.tertiary)
        } trailing: {
            if let state {
                Text(state)
                    .ccType(CC.type.footnote)
                    .foregroundStyle(login != nil ? CC.text.secondary : CC.text.tertiary)
                    .fixedSize()
            }
        } meta: {
            if reason != nil {
                Text(ChangesWords.checkAgain.titleStyle)
                    .ccType(CC.type.footnote)
                    .foregroundStyle(CC.text.secondary)
            }
        }
        .task(id: connected) { if connected { await computer.loadGitHubAccount() } }
    }
}
