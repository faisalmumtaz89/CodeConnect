import CodeConnectKit
import SwiftUI

struct AddAccountButton: View {
    let model: AppModel
    let agent: StartAgent
    var added: (AgentAccount) -> Void = { _ in }
    @State private var showing = false

    var body: some View {
        Button { showing = true } label: {
            Label("Add Account", systemImage: "plus").font(Theme.ui(12))
        }
        .buttonStyle(.hover(radius: Theme.size(6), id: "settings.accounts.\(agent.rawValue).add"))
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

/// When several installed providers need an account, the Start form offers one button and lets the person choose.
struct StartAddAccount: View {
    let model: AppModel
    let agents: [StartAgent]
    @Environment(RowMenu.self) private var menu
    @State private var anchor = CGRect.zero
    @State private var adding: StartAgent?

    var body: some View {
        HStack(spacing: Theme.size(8)) {
            if agents.count == 1, let agent = agents.first {
                Text(agent.displayName).font(Theme.ui(13)).foregroundStyle(Theme.text2)
                AddAccountButton(model: model, agent: agent)
            } else {
                Button {
                    let items = agents.map { agent in
                        RowMenu.Item(id: "start.add.\(agent.rawValue)", title: agent.displayName, symbol: "person.crop.circle.badge.plus", destructive: false,
                                     enabled: model.keepsAccounts(for: agent) && model.canAddAccount(agent: agent)) {
                            adding = agent
                        }
                    }
                    menu.toggle(anchor, owner: "start.add", items: items)
                } label: { Label("Add Account", systemImage: "plus").font(Theme.ui(13)) }
                .buttonStyle(.hover(radius: Theme.size(6), id: "start.add"))
                .accessibilityIdentifier("start.add")
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { anchor = $0 }
                .sheet(item: $adding) { agent in AddAccountSheet(model: model, agent: agent) }
            }
        }
    }
}
