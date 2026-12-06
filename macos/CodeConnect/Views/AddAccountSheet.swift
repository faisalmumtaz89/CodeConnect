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
            AddAccountSheet(model: model, agent: agent, added: added)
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

struct AddAccountSheet: View {
    let model: AppModel
    let agent: StartAgent
    var reconnecting: AgentAccount?
    var added: (AgentAccount) -> Void = { _ in }
    @Environment(\.dismiss) private var dismiss
    @State private var label = ""
    @State private var token = ""
    @State private var waiting = false
    @State private var problem: String?

    private var name: String { label.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var title: String { reconnecting == nil ? "Add Account" : "Sign in again" }
    private var ready: Bool {
        (reconnecting != nil || (!name.isEmpty && name.unicodeScalars.count <= 64)) && (agent != .copilot || !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: Theme.size(18)) {
                HStack(spacing: Theme.size(8)) {
                    AgentIcon(AgentKind(agent), size: Theme.size(18))
                    Text(reconnecting?.displayName ?? agent.displayName).font(Theme.ui(14, .medium))
                }
                Text(title).font(Theme.ui(21, .medium)).accessibilityAddTraits(.isHeader)
                VStack(alignment: .leading, spacing: Theme.size(7)) {
                    if reconnecting == nil {
                        Text("Account name").font(Theme.ui(12)).foregroundStyle(Theme.text2)
                        TextField("Account name", text: $label).textFieldStyle(.roundedBorder)
                            .accessibilityLabel("Account name").accessibilityIdentifier("accounts.add.name")
                    }
                    if agent == .copilot {
                        Text("GitHub token with Copilot access").font(Theme.ui(12)).foregroundStyle(Theme.text2)
                            .padding(.top, Theme.size(6))
                        SecureField("GitHub token", text: $token).textFieldStyle(.roundedBorder)
                            .accessibilityLabel("GitHub token").accessibilityIdentifier("accounts.add.token")
                    }
                }.disabled(waiting)
                if waiting {
                    HStack {
                        ProgressView().controlSize(.small)
                        if agent == .qwenCode {
                            Text("Type `/auth` in the Qwen session that just opened.")
                        } else {
                            Text("Signing in")
                        }
                    }.font(Theme.ui(13)).foregroundStyle(Theme.text2)
                }
                if let problem {
                    Text(problem).font(Theme.ui(13)).foregroundStyle(Theme.red).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(Theme.size(24))
            SheetBar(action: title, actionID: "accounts.add.submit",
                    blocked: !ready || waiting || model.accountsBusy, perform: submit,
                    cancel: { dismiss() }, cancelID: "accounts.add.cancel", cancelTitle: waiting ? "Close" : "Cancel",
                    returnAlone: true) {
                EmptyView()
            }
        }
        .frame(width: Theme.size(380)).foregroundStyle(Theme.text)
        .background(Theme.sheet)
    }

    private func submit() {
        guard ready, !waiting else { return }
        let existing = Set(model.accountBook?.accounts(for: agent).map(\.id) ?? [])
        let credential = agent == .copilot ? token.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        token = ""
        waiting = true
        problem = nil
        Task {
            let ok: Bool
            if let reconnecting {
                ok = await model.signInAccount(accountID: reconnecting.id, token: credential)
            } else {
                ok = await model.addAccount(agent: agent, label: name, token: credential)
            }
            waiting = false
            if ok {
                model.listProjects()
                if reconnecting == nil, let row = model.accountBook?.accounts(for: agent).first(where: { !existing.contains($0.id) }) { added(row) }
                dismiss()
            } else {
                problem = model.accountsProblem
            }
        }
    }
}
