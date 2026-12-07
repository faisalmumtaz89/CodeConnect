import CodeConnectKit
import SwiftUI

struct AddAccountSheet: View {
    private let model: AppModel
    private let added: (AgentAccount?) -> Void
    @Environment(\.openURL) private var openURL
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
        #if os(macOS)
        .onChange(of: signIn.localBrowserLink) { _, link in
            if let link { openURL(link) { opened in signIn.recordOpen(opened, link: link) } }
        }
        #endif
        .onDisappear { signIn.cancel() }
        #if os(iOS)
        .ccResizableSheet()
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
    #if os(iOS)
    @Environment(\.dynamicTypeSize) private var typeSize
    #endif

    private var title: String { signIn.row == nil ? "Add account" : "Sign in again" }
    private var context: String {
        let provider = signIn.agent.displayName
        guard let account = signIn.row?.displayName, !account.isEmpty, account != provider else { return provider }
        return "\(provider) · \(account)"
    }
    private var showsSubmit: Bool {
        if case .browser(_, true, _, _) = signIn.phase { return true }
        return signIn.phase == .verifying && signIn.submitted
    }

    private var refusal: String? {
        if case .refused(let reason) = signIn.phase { return reason }
        return nil
    }

    var body: some View {
        #if os(macOS)
        if let refusal { notice(refusal) } else { form }
        #else
        form
            .accessibilityHidden(refusal != nil)
            .overlay { if let refusal { notice(refusal) } }
        #endif
    }

    @ViewBuilder private func notice(_ reason: String) -> some View {
        let heading = "\(signIn.agent.displayName) sign-in failed"
        let name = signIn.row?.displayName ?? ""
        let message = name.isEmpty ? reason : "\(name)\n\(reason)"
        #if os(macOS)
        ConfirmationCard(confirmation: Confirmation(title: heading, message: message, answers: signIn.canRetry
            ? [.init(title: "Cancel", kind: .cancel, id: "accounts.add.cancel", perform: cancel),
               .init(title: "Try Again", kind: .plain, id: "accounts.login.retry", perform: retry)]
            : [.init(title: "OK", kind: .ok, id: "accounts.login.ok", perform: cancel)]),
                         typed: .constant(""), answer: { $0.perform() })
        #else
        CCConfirmationScreen(confirmation: CCConfirmation(title: heading, message: message, answers: signIn.canRetry
            ? [.init(title: "Cancel", kind: .cancel, id: "accounts.add.cancel", perform: cancel),
               .init(title: "Try Again", kind: .plain, id: "accounts.login.retry", perform: retry)]
            : [.init(title: "OK", kind: .ok, id: "accounts.login.ok", perform: cancel)]),
                             typed: .constant(""), answer: { $0.perform() })
        #endif
    }

    @ViewBuilder private var form: some View {
        #if os(macOS)
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: Theme.size(14)) {
                Text(title).font(Theme.ui(15, .semibold)).accessibilityAddTraits(.isHeader)
                supporting(context)
                content
            }
            .padding(Theme.size(20))
            SheetBar(action: showsSubmit ? "Verify" : nil, actionID: "accounts.add.submit",
                     blocked: !signIn.canSubmit, perform: signIn.submitCode, cancel: cancel,
                     cancelID: "accounts.add.cancel", returnAlone: true) { EmptyView() }
        }
        .frame(width: Theme.size(400), alignment: .leading)
        .foregroundStyle(Theme.text).background(Theme.sheet)
        #else
        CCSheetChrome(title, subtitle: context, onClose: cancel, closeLabel: "Cancel sign-in") {
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: CC.space.md) {
                        content
                        if showsSubmit && typeSize.isAccessibilitySize { submit }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(CC.space.md)
                }
                .scrollBounceBehavior(.basedOnSize)
                if showsSubmit && !typeSize.isAccessibilitySize { CCActionBar { submit } }
            }
        }
        #endif
    }

    @ViewBuilder private var content: some View {
        switch signIn.phase {
        case .provider:
            supporting("Choose a provider")
            VStack(spacing: 0) {
                ForEach(signIn.choices, id: \.self) { method in
                    let id = "accounts." + signIn.agent.rawValue + "." + method.rawValue
                    Button {
                        signIn.choose(method)
                        begin()
                    } label: {
                        #if os(macOS)
                        MenuRow { Text(method.title).font(Theme.ui(13)) } trailing: {
                            PanelGlyph("chevron.right", size: 10)
                        }
                        #else
                        StartStepRow(title: method.title)
                        #endif
                    }
                    #if os(macOS)
                    .buttonStyle(.menuRow(id: id))
                    #else
                    .buttonStyle(StartRowStyle())
                    #endif
                    .accessibilityIdentifier(id)
                }
            }
        case .starting: progress("Starting sign-in")
        case .verifying:
            #if os(macOS)
            progress("Verifying")
            #else
            if !signIn.submitted { progress("Verifying") }
            #endif
        case .browser(let link, let paste, let hint, let code):
            let primary = signIn.pageOpened != true && !signIn.correctingPaste && !signIn.canSubmit
            let open = { openURL(link) { signIn.recordOpen($0, link: link) } }
            #if os(macOS)
            ActionButton(title: "Open sign-in page", key: nil, prominent: primary, id: "accounts.login.open", action: open)
            #else
            CCButton("Open sign-in page", variant: primary ? .primary : .secondary, size: .lg, fullWidth: true, action: open)
                .accessibilityIdentifier("accounts.login.open")
            #endif
            if signIn.pageOpened == false {
                #if os(macOS)
                problem("The sign-in page could not open.")
                #else
                CCBanner("The sign-in page could not open.", tone: .danger)
                #endif
            }
            if paste { pasteField(hint) }
            else {
                #if os(macOS)
                VStack(alignment: .leading, spacing: Theme.size(6)) {
                    if !hint.isEmpty { supporting(hint) }
                    if let code { CodeBlock(text: code).accessibilityIdentifier("accounts.login.deviceCode") }
                }
                #else
                VStack(alignment: .leading, spacing: CC.space.xs) {
                    if !hint.isEmpty { supporting(hint) }
                    if let code { CCMonoBlock(code).accessibilityIdentifier("accounts.login.deviceCode") }
                }
                #endif
                if signIn.pageOpened == true { progress("Waiting for sign-in") }
            }
        case .refused: EmptyView()
        }
    }

    private func retry() { signIn.retry(); begin() }

    @ViewBuilder private func pasteField(_ hint: String) -> some View {
        let label = signIn.agent == .claude ? "Paste the code from Claude" : "Paste the code or the page address"
        let detail = signIn.correctingPaste || hint.isEmpty || [
            "Paste the code from Claude here.", "After signing in, copy the final page address.",
            "After signing in, paste the code or final page URL here."
        ].contains(hint) ? nil : hint
        #if os(macOS)
        VStack(alignment: .leading, spacing: Theme.size(6)) {
            Text(label).font(Theme.ui(11, .medium)).foregroundStyle(Theme.text3)
            SecureField("", text: $signIn.input, prompt: Text("Sign-in response").foregroundStyle(Theme.text3))
                .textFieldStyle(.plain).font(Theme.ui(12.5)).foregroundStyle(Theme.text)
                .autocorrectionDisabled()
                .padding(.horizontal, Theme.size(10)).frame(height: Theme.size(30))
                .background(Theme.palette.isDark ? Color.black.opacity(0.25) : Theme.code, in: RoundedRectangle(cornerRadius: Theme.size(7)))
                .overlay(RoundedRectangle(cornerRadius: Theme.size(7)).strokeBorder(Theme.hairline))
                .accessibilityLabel(label).accessibilityIdentifier("accounts.login.code")
            if let error = signIn.fieldError { problem(error) }
            else if let detail { supporting(detail) }
        }
        #else
        CCField(label: label, text: $signIn.input, placeholder: "Sign-in response", hint: detail,
                error: signIn.fieldError, isSecure: true, submitLabel: .go, autocapitalization: .never,
                disableAutocorrection: true, isMono: true, labelOnContentColumn: false, onSubmit: signIn.submitCode)
            .accessibilityIdentifier("accounts.login.code")
        #endif
    }

    private func supporting(_ text: String) -> some View {
        #if os(macOS)
        Text(text).font(Theme.ui(13)).foregroundStyle(Theme.text2).fixedSize(horizontal: false, vertical: true)
        #else
        Text(text).ccType(CC.type.body).foregroundStyle(CC.text.secondary).fixedSize(horizontal: false, vertical: true)
        #endif
    }

    #if os(macOS)
    private func problem(_ text: String) -> some View {
        Text(text).font(Theme.ui(12)).foregroundStyle(Theme.red).lineSpacing(Theme.size(2))
            .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("accounts.login.problem")
    }
    #else
    private var submit: some View {
        CCButton(signIn.submitted ? "Verifying" : "Verify", size: .lg, fullWidth: true,
                 isLoading: signIn.submitted, disabledReason: signIn.submitted ? nil : signIn.submitProblem.map { CCDisabledReason($0) },
                 action: signIn.submitCode)
            .accessibilityIdentifier("accounts.add.submit")
    }
    #endif

    private func progress(_ title: String) -> some View {
        #if os(macOS)
        HStack(spacing: Theme.size(8)) {
            ProgressView().controlSize(.small).accessibilityHidden(true)
            Text(title).font(Theme.ui(12)).foregroundStyle(Theme.text2)
        }
        #else
        HStack(spacing: CC.space.sm) {
            CCProgressRing().accessibilityHidden(true)
            supporting(title)
        }
        #endif
    }
}
