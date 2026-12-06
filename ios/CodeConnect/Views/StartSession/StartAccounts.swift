import CodeConnectKit
import SwiftUI

struct StartAccounts: View {
    let model: AppModel
    let agent: StartAgent
    let signIn: (AgentAccount?) -> Void
    let selected: () -> Void
    @State private var removing: AgentAccount?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if let book = model.accountBook {
                    let prefs = book.placement(for: agent)
                    let accounts = book.accounts(for: agent)
                    ForEach(prefs.rows, id: \.accountID) { entry in
                        if let row = accounts.first(where: { $0.id == entry.accountID }) {
                            accountRow(row, active: entry.enabled && !row.signingIn && !prefs.spread && book.activeID(for: agent) == row.id,
                                       showsMark: accounts.count > 1, selectable: entry.enabled && !prefs.spread)
                            CCHairline().padding(.leading, CC.space.md)
                        }
                    }
                    Button { signIn(nil) } label: {
                        Label("Add Account", systemImage: "plus").ccType(CC.type.body)
                            .padding(.horizontal, CC.space.md).frame(maxWidth: .infinity, minHeight: CC.size.rowMin, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(StartRowStyle()).disabled(!model.keepsAccounts(for: agent) || !model.canAddAccount(agent: agent))
                    .accessibilityIdentifier("start-account-add")
                }
                if let problem = model.accountsProblem {
                    Text(problem).ccType(CC.type.footnote).foregroundStyle(CC.color.danger).padding(CC.space.md)
                }
            }
        }
        .ccConfirmation($removing) { row in
            CCConfirmation(title: "Remove \(row.displayName)?", message: "This removes \(row.displayName) from CodeConnect.",
                answers: [.init(title: "Cancel", kind: .cancel, id: "accounts.remove.cancel"),
                          .init(title: "Remove", kind: .destructive, id: "accounts.remove.confirm") {
                              Task { await model.removeAccount(accountID: row.id) }
                          }])
        }
    }

    private func accountRow(_ row: AgentAccount, active: Bool, showsMark: Bool, selectable: Bool) -> some View {
        let reconnect = row.signedOut || row.reconnectRequired
        return HStack(spacing: 0) {
            Button {
                if reconnect, agent == .copilot { signIn(row); return }
                Task {
                    if reconnect {
                        await model.signInAccount(accountID: row.id)
                    } else if active {
                        selected()
                    } else if await model.activateAccount(agent: agent, accountID: row.id) {
                        selected()
                    }
                }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: CC.space.sm) {
                    VStack(alignment: .leading, spacing: CC.space.xxs) {
                        HStack(alignment: .firstTextBaseline, spacing: CC.space.xs) {
                            Text(row.displayName).ccType(CC.type.body).ccFade()
                            if active, !reconnect, showsMark {
                                Image(systemName: "checkmark").accessibilityLabel("Active account")
                            }
                        }
                        if !reconnect, let plan = row.facts?.plan, !plan.isEmpty {
                            Text(plan).ccType(CC.type.footnote).foregroundStyle(CC.text.secondary)
                        }
                    }
                    .layoutPriority(1)
                    Spacer(minLength: 0)
                    if reconnect {
                        Text("Sign in again").ccType(CC.type.footnote)
                    } else if let window = row.facts?.windows.max(by: { $0.usedPercent < $1.usedPercent }) {
                        let period = AccountSwitchWords.caption(minutes: window.windowMinutes).lowercased()
                        Text("\(window.usedPercent)% of \(period) limit used")
                            .ccType(CC.type.footnote).foregroundStyle(CC.text.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .foregroundStyle(CC.text.primary).padding(.horizontal, CC.space.md)
                .padding(.vertical, CC.space.xs).frame(minHeight: CC.size.rowMin).contentShape(Rectangle())
            }
            .buttonStyle(StartRowStyle()).disabled(row.signingIn || (!reconnect && !selectable))
            .accessibilityIdentifier("start-account-\(row.id)")
        }
        .contentShape(Rectangle())
        .contextMenu {
            Button(role: .destructive) { removing = row } label: { Label("Remove account", systemImage: "trash") }
        }
        .disabled(model.accountsBusy)
    }
}

struct AccountSignInForm: View {
    let model: AppModel
    let agent: StartAgent
    let row: AgentAccount?
    let added: () -> Void
    @State private var label = ""
    @State private var token = ""
    @State private var waiting = false
    @State private var problem: String?

    private var name: String { label.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var ready: Bool {
        (row != nil || (!name.isEmpty && name.unicodeScalars.count <= 64)) && (agent != .copilot || !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: CC.space.md) {
                if row == nil {
                    CCField(label: "Account name", text: $label, placeholder: "Account name")
                        .accessibilityIdentifier("accounts.add.name")
                }
                if agent == .copilot {
                    CCField(label: "GitHub token with Copilot access", text: $token, placeholder: "GitHub token",
                            isSecure: true, autocapitalization: .never, disableAutocorrection: true)
                        .accessibilityIdentifier("accounts.add.token")
                }
                if waiting {
                    HStack {
                        ProgressView()
                        if agent == .qwenCode {
                            Text("Type `/auth` in the Qwen session that just opened.")
                        } else {
                            Text("Signing in")
                        }
                    }.ccType(CC.type.footnote)
                }
                if let problem { Text(problem).ccType(CC.type.footnote).foregroundStyle(CC.color.danger) }
            }
            .padding(CC.space.md).disabled(waiting)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            CCActionBar {
                CCButton(row == nil ? "Add Account" : "Sign in again", size: .lg, fullWidth: true) {
                    let credential = agent == .copilot ? token.trimmingCharacters(in: .whitespacesAndNewlines) : nil
                    token = ""
                    waiting = true
                    problem = nil
                    Task {
                        let ok: Bool
                        if let row {
                            ok = await model.signInAccount(accountID: row.id, token: credential)
                        } else {
                            ok = await model.addAccount(agent: agent, label: name, token: credential)
                        }
                        waiting = false
                        if ok {
                            model.listProjects()
                            added()
                        } else {
                            problem = model.accountsProblem
                        }
                    }
                }
                .disabled(!ready || waiting || model.accountsBusy)
                .accessibilityIdentifier("accounts.add.submit")
            }
        }
    }
}
