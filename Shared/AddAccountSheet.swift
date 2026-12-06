import CodeConnectKit
import SwiftUI

struct AddAccountSheet: View {
    private let model: AppModel
    private let added: (AgentAccount?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var signIn: AccountSignIn

    init(model: AppModel, agent: StartAgent, reconnecting: AgentAccount? = nil,
         added: @escaping (AgentAccount?) -> Void = { _ in }) {
        self.model = model
        self.added = added
        _signIn = State(initialValue: AccountSignIn(model: model, agent: agent, row: reconnecting))
    }

    var body: some View {
        AccountSignInContent(signIn: signIn, begin: begin, cancel: {
            signIn.cancel()
            dismiss()
        })
        .onAppear { if signIn.phase == .starting { begin() } }
        .onDisappear { signIn.cancel() }
        #if os(iOS)
        .ccResizableSheet()
        .presentationDragIndicator(.visible)
        #endif
    }

    private func begin() {
        signIn.begin { row in
            model.listProjects()
            added(row)
            dismiss()
        }
    }
}

struct AccountSignInContent: View {
    @Bindable var signIn: AccountSignIn
    let begin: () -> Void
    let cancel: () -> Void
    @Environment(\.openURL) private var openURL

    var body: some View {
        #if os(macOS)
        VStack(alignment: .leading, spacing: 0) {
            content
            footer
        }
        .frame(width: Theme.size(400), alignment: .leading)
        .foregroundStyle(Theme.text).background(Theme.sheet)
        #else
        VStack(spacing: 0) {
            ScrollView { content.frame(maxWidth: .infinity, alignment: .leading) }
                .scrollBounceBehavior(.basedOnSize)
            footer
        }
        .safeAreaPadding(.top, 8)
        .autocorrectionDisabled().textInputAutocapitalization(.never)
        #endif
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 5) {
                Text(signIn.row?.displayName ?? signIn.agent.displayName)
                    .font(.subheadline).foregroundStyle(.secondary)
                Text(signIn.row == nil ? "Add Account" : "Sign in again")
                    .font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
            }
            switch signIn.phase {
            case .ompProvider:
                VStack(alignment: .leading, spacing: 8) {
                    Text("Choose a provider").font(.subheadline)
                    ForEach(AccountSignIn.OmpMethod.allCases, id: \.self) { method in
                        let id = "accounts.omp." + method.rawValue
                        #if os(macOS)
                        ActionButton(title: method.title, key: nil, prominent: false, usesTitleStyle: false, id: id) {
                            choose(method)
                        }
                        #else
                        Button(method.title) { choose(method) }
                            .buttonStyle(.bordered).accessibilityIdentifier(id)
                        #endif
                    }
                }
            case .starting:
                progress("Starting sign-in")
            case .token(let problem):
                VStack(alignment: .leading, spacing: 8) {
                    Text("GitHub token with Copilot access").font(.subheadline)
                    SecureField("GitHub token", text: $signIn.input)
                        .textFieldStyle(.roundedBorder).accessibilityLabel("GitHub token")
                        .accessibilityIdentifier("accounts.add.token")
                        .onSubmit { begin() }
                    if let problem { refusal(problem) }
                }
            case let .browser(link, needsCode, hint, userCode):
                prominent("Open sign-in page", id: "accounts.login.open") {
                    openURL(link) { signIn.pageOpened = $0 }
                }
                if signIn.pageOpened == false { Text("The sign-in page could not open.").foregroundStyle(.red) }
                if needsCode {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Paste the code or the page address").font(.subheadline)
                        SecureField("Code or page address", text: $signIn.input)
                            .textFieldStyle(.roundedBorder).accessibilityLabel("Paste the code or the page address")
                            .accessibilityIdentifier("accounts.login.code")
                            .onSubmit { signIn.submitCode() }
                        if !hint.isEmpty, hint != "After signing in, copy the final page address.",
                           hint != "After signing in, paste the code or final page URL here." {
                            Text(hint).font(.subheadline).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                } else {
                    if !hint.isEmpty { Text(hint).font(.subheadline).fixedSize(horizontal: false, vertical: true) }
                    if let userCode {
                        Text(userCode).font(.title3.monospaced().weight(.semibold))
                            .textSelection(.enabled).accessibilityIdentifier("accounts.login.deviceCode")
                    }
                    if signIn.pageOpened == true { progress("Verifying") }
                }
            case .verifying:
                progress("Verifying")
            case .refused(let message):
                refusal(message)
            }
        }
        .padding(24)
    }

    private var footer: some View {
        VStack(spacing: 0) {
            Divider()
            HStack {
                Spacer(minLength: 0)
                #if os(macOS)
                ActionButton(title: "Cancel", key: "esc", prominent: false, id: "accounts.add.cancel", action: cancel)
                    .keyboardShortcut(.cancelAction)
                #else
                Button("Cancel", role: .cancel, action: cancel)
                    .accessibilityIdentifier("accounts.add.cancel")
                #endif
                switch signIn.phase {
                case .token:
                    submit("Sign in", action: begin)
                case .browser(_, true, _, _):
                    submit("Verify", action: signIn.submitCode)
                default: EmptyView()
                }
            }
            .padding(.horizontal, 24).padding(.vertical, 12)
        }
    }

    private func choose(_ method: AccountSignIn.OmpMethod) {
        signIn.chooseOmpMethod(method)
        begin()
    }

    private func refusal(_ message: String) -> some View {
        Text(message).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("accounts.login.problem")
    }

    private func progress(_ title: String) -> some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small).accessibilityHidden(true)
            Text(title)
        }
    }

    private func submit(_ title: String, action: @escaping () -> Void) -> some View {
        prominent(title, id: "accounts.add.submit", action: action).disabled(!signIn.canSubmit)
    }

    private func prominent(_ title: String, id: String, action: @escaping () -> Void) -> some View {
        #if os(macOS)
        ActionButton(title: title, key: nil, prominent: true, usesTitleStyle: false, id: id, action: action)
        #else
        Button(title, action: action).buttonStyle(.borderedProminent).accessibilityIdentifier(id)
        #endif
    }
}
