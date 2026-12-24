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

    /// The same window to allow the Claude account `account` in sandboxes.
    init(model: AppModel, allowingInSandboxes account: AgentAccount) {
        self.model = model
        added = { _ in }
        _signIn = State(initialValue: AccountSignIn(model: model, agent: .claude, row: account, forSandboxes: true))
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
        // The approval's sentence makes it taller than a sign-in: six tenths of the screen shows it whole.
        .presentationDetents([signIn.forSandboxes ? .fraction(0.61) : .medium, CCSheetDetents.expanded])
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

extension View {
    /// The window that allows a Claude account in sandboxes, over this view while `account` names one; closed, it names
    /// none.
    func allowsInSandboxes(_ account: Binding<String?>) -> some View { modifier(AllowsInSandboxes(account: account)) }

    /// The same while `flow` waits for its account to be allowed; closed without that, the flow is given up.
    func allowsInSandboxes(_ flow: SandboxFlow) -> some View {
        allowsInSandboxes(Binding { flow.allowing } set: { _ in if flow.allowing != nil { flow.cancel() } })
    }
}

private struct AllowsInSandboxes: ViewModifier {
    @Binding var account: String?
    @Environment(Machines.self) private var machines

    func body(content: Content) -> some View {
        content.sheet(isPresented: Binding { account.flatMap(machines.account) != nil } set: { if !$0 { account = nil } }) {
            if let found = account.flatMap(machines.account) {
                AddAccountSheet(model: found.computer, allowingInSandboxes: found.account)
            }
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

    private var title: String {
        if signIn.forSandboxes { return SandboxStateWords.allowTitle }
        return signIn.row == nil ? "Add account" : "Sign in again"
    }
    var context: String {
        var parts = [signIn.agent.displayName]
        if let method = signIn.method { parts.append(method.title) }
        if let account = signIn.row?.displayName, !account.isEmpty, account != signIn.agent.displayName { parts.append(account) }
        return parts.joined(separator: " · ")
    }
    private var showsSubmit: Bool {
        if case .browser(_, true, _, _) = signIn.phase { return true }
        return false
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
        let heading = signIn.forSandboxes ? SandboxStateWords.allowFailed
            : signIn.row.map { "Couldn’t sign in as “\($0.displayName)”" } ?? "\(signIn.agent.displayName) sign-in failed"
        #if os(macOS)
        ConfirmationCard(confirmation: Confirmation(title: heading, message: reason, answers: signIn.canRetry
            ? [.init(title: "Cancel", kind: .cancel, id: "accounts.add.cancel", perform: cancel),
               .init(title: "Try Again", kind: .ok, id: "accounts.login.retry", perform: retry)]
            : [.init(title: "OK", kind: .ok, id: "accounts.login.ok", perform: cancel)]),
                         typed: .constant(""), answer: { $0.perform() })
        #else
        CCConfirmationScreen(confirmation: CCConfirmation(title: heading, message: reason, answers: signIn.canRetry
            ? [.init(title: "Cancel", kind: .cancel, id: "accounts.add.cancel", perform: cancel),
               .init(title: "Try again", kind: .ok, id: "accounts.login.retry", perform: retry)]
            : [.init(title: "OK", kind: .ok, id: "accounts.login.ok", perform: cancel)]),
                             typed: .constant(""), answer: { $0.perform() })
        #endif
    }

    @ViewBuilder private var form: some View {
        #if os(macOS)
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: Theme.size(14)) {
                VStack(alignment: .leading, spacing: Theme.size(4)) {
                    Text(title).font(Theme.ui(15, .semibold)).accessibilityAddTraits(.isHeader)
                    Text(context).font(Theme.ui(12.5)).foregroundStyle(Theme.text2)
                }
                content
            }
            .padding(Theme.size(20))
            SheetBar(action: showsSubmit ? (signIn.submitted ? "Verifying" : "Verify") : nil, actionID: "accounts.add.submit",
                     blocked: !signIn.canSubmit, perform: signIn.submitCode, cancel: cancel,
                     cancelID: "accounts.add.cancel", returnAlone: true) { EmptyView() }
        }
        .frame(width: Theme.size(400), alignment: .leading)
        .foregroundStyle(Theme.text).background(Theme.sheet)
        #else
        let pinsSubmit = showsSubmit && !typeSize.isAccessibilitySize && signIn.pageOpened != false
        CCSheetChrome(title, subtitle: context, onClose: cancel, closeLabel: "Cancel sign-in") {
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: CC.space.md) {
                        content
                        if showsSubmit && !pinsSubmit { submit }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, CC.space.md)
                    .padding(.horizontal, signIn.phase == .provider ? 0 : CC.space.md)
                }
                .scrollBounceBehavior(.basedOnSize)
                if pinsSubmit { CCActionBar { submit } }
            }
            .ccActionBarSafeAreaFill(pinsSubmit)
        }
        #endif
    }

    @ViewBuilder private var content: some View {
        if signIn.forSandboxes { supporting(SandboxStateWords.allowLine(signIn.computer)) }
        switch signIn.phase {
        case .provider:
            #if os(macOS)
            supporting(signIn.agent == .opencode ? "Choose a subscription" : "Choose a provider")
            #endif
            VStack(spacing: 0) {
                ForEach(signIn.choices, id: \.self) { method in
                    let id = "accounts." + signIn.agent.rawValue + "." + method.rawValue
                    Button {
                        signIn.choose(method)
                        begin()
                    } label: {
                        #if os(macOS)
                        MenuRow { Text(method.title).font(Theme.ui(12.5)) } trailing: {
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
                    #if os(iOS)
                    CCHairline().padding(.leading, CC.space.md)
                    #endif
                }
            }
            #if os(macOS)
            .background(Theme.boxFill, in: RoundedRectangle(cornerRadius: Theme.size(7)))
            .overlay(RoundedRectangle(cornerRadius: Theme.size(7)).strokeBorder(Theme.hairline))
            #endif
        case .starting: progress("Starting sign-in")
        case .verifying: progress("Verifying")
        case .browser(let link, let paste, let hint, let code):
            if !paste {
                #if os(macOS)
                VStack(alignment: .leading, spacing: Theme.size(6)) {
                    if !hint.isEmpty { supporting(hint) }
                    if let code { CodeBlock(text: code).accessibilityIdentifier("accounts.login.deviceCode") }
                }
                #else
                VStack(alignment: .leading, spacing: CC.space.xs) {
                    if !hint.isEmpty { supporting(hint) }
                    if let code { CCMonoBlock(code).onContainerEdge().accessibilityIdentifier("accounts.login.deviceCode") }
                }
                #endif
            }
            let primary = signIn.pageOpened != true && !signIn.correctingPaste
                && signIn.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let open = { openURL(link) { signIn.recordOpen($0, link: link) } }
            #if os(macOS)
            ActionButton(title: "Open sign-in page", key: primary && !paste ? "↩" : nil,
                         prominent: primary, id: "accounts.login.open", action: open)
                .keyboardShortcut(primary && !paste ? .defaultAction : nil)
                .disabled(signIn.submitted)
            #else
            CCButton("Open sign-in page", variant: primary ? .primary : .secondary, size: .lg, fullWidth: true, action: open)
                .disabled(signIn.submitted)
                .accessibilityIdentifier("accounts.login.open")
            #endif
            if signIn.pageOpened == false {
                #if os(macOS)
                problem("The sign-in page could not open.")
                #else
                CCBanner("Could not open sign-in page", message: "Try opening the page again.", tone: .danger)
                #endif
            }
            if paste { pasteField(hint).disabled(signIn.submitted) }
            else if signIn.pageOpened == true { progress("Waiting for sign-in") }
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
            TextField("", text: $signIn.input, prompt: Text("Sign-in response").foregroundStyle(Theme.text3))
                .textFieldStyle(.plain).font(Theme.mono(12.5)).foregroundStyle(Theme.text)
                .autocorrectionDisabled()
                .padding(.horizontal, Theme.size(10)).frame(height: Theme.size(30))
                .background(Theme.palette.isDark ? Color.black.opacity(0.25) : Theme.code, in: RoundedRectangle(cornerRadius: Theme.size(7)))
                .overlay(RoundedRectangle(cornerRadius: Theme.size(7)).strokeBorder(Theme.hairline))
                .accessibilityLabel(label).accessibilityIdentifier("accounts.login.code")
            if let error = signIn.fieldError ?? (signIn.input.isEmpty ? nil : signIn.submitProblem) { problem(error) }
            else if let detail { supporting(detail) }
        }
        #else
        CCCard(contentColumn: false) {
            CCField(label: label, text: $signIn.input, placeholder: "Sign-in response", hint: detail,
                    error: signIn.fieldError, submitLabel: .go, autocapitalization: .never,
                    disableAutocorrection: true, isMono: true, labelOnContentColumn: false, onSubmit: signIn.submitCode)
                .accessibilityIdentifier("accounts.login.code")
        }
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
        CCButton("Verify", size: .lg, fullWidth: true,
                 isLoading: signIn.submitted, disabledReason: signIn.submitted || signIn.fieldError != nil ? nil : signIn.submitProblem.map { CCDisabledReason($0) },
                 action: signIn.submitCode)
            .disabled(signIn.fieldError != nil)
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
