import CodeConnectKit
import SwiftUI

struct AddAccountButton: View {
    let model: AppModel
    let agent: StartAgent
    var added: (AgentAccount) -> Void = { _ in }
    @State private var showing = false

    var body: some View {
        Button { showing = true } label: {
            Label("Add Account", systemImage: "plus").font(Theme.ui(13)).foregroundStyle(Theme.text2)
        }
        .buttonStyle(.hover(bare: true, id: "settings.accounts.\(agent.rawValue).add"))
        .disabled(!model.keepsAccounts(for: agent) || !model.canAddAccount(agent: agent) || !model.starter.availableAgents.contains(agent))
        .accessibilityLabel("Add Account")
        .accessibilityIdentifier("settings.accounts.\(agent.rawValue).add")
        .sheet(isPresented: $showing) {
            AddAccountSheet(model: model, agent: agent) { row in
                if let row { added(row) }
            }
        }
    }
}
