import CodeConnectKit
import SwiftUI

/// What approves the agent in a sandbox, wherever its step shows (the start page, a move's rows, another device's start
/// in its session): Claude's link and the code its page shows, or Codex's page and the code entered there. A refused or
/// run-out sign-in says so in the agent's words and offers Try Again. Cancel stands with each of these, and Esc is Cancel.
struct SandboxSignInView: View {
    let step: any SandboxSignInApproval
    var width: CGFloat = 440
    /// The code Claude's page showed, held only while it is typed or pasted.
    #if DEBUG
        @State private var code = UserDefaults.standard.string(forKey: "CC_SANDBOX_CODE") ?? ""
    #else
        @State private var code = ""
    #endif
    @Environment(\.openURL) private var openURL

    /// Whether the step at `state` has something to show, and with it its Cancel.
    static func drawsCancel(_ state: SandboxSignInState) -> Bool {
        state.step == .failed || state.step == .expired || state.needsCode || state.userCode != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.size(8)) {
            if let state = step.signIn {
                switch state.step {
                case .failed, .expired:
                    Text(state.message ?? "").font(Theme.ui(12.5)).foregroundStyle(Theme.text2)
                        .fixedSize(horizontal: false, vertical: true)
                    buttons { ActionButton(title: SandboxStartWords.tryAgain, key: nil, prominent: true, id: "start.sandbox.tryAgain", action: step.tryAgain) }
                default:
                    if state.needsCode { claude(state) } else if let user = state.userCode { codex(state, code: user) }
                }
            }
        }
        .frame(width: Theme.size(width), alignment: .leading)
    }

    private func link(_ name: String, _ url: URL?) -> Text {
        Text(name + " ↗").foregroundColor(Ink.link)
    }

    private func claude(_ state: SandboxSignInState) -> some View {
        VStack(alignment: .leading, spacing: Theme.size(8)) {
            HStack(spacing: 0) {
                Text(SandboxStartWords.claudeBefore)
                Button { if let url = state.link { openURL(url) } } label: { link(SandboxStartWords.claudeLink, state.link) }
                    .buttonStyle(.plain).pointerStyle(.link).accessibilityIdentifier("start.sandbox.link")
                Text(SandboxStartWords.claudeAfter)
            }
            .font(Theme.ui(12.5)).foregroundStyle(Theme.text2)
            TextField("", text: $code, prompt: Text(SandboxStartWords.codePlaceholder).foregroundStyle(Theme.text3))
                .textFieldStyle(.plain)
                .font(Theme.ui(12.5))
                .foregroundStyle(Theme.text)
                .padding(.horizontal, Theme.size(10))
                .frame(height: Theme.size(30))
                .background(Theme.code, in: RoundedRectangle(cornerRadius: Theme.size(6)))
                .overlay(RoundedRectangle(cornerRadius: Theme.size(6)).strokeBorder(Theme.hairline))
                .accessibilityLabel("Code from Claude")
                .accessibilityIdentifier("start.sandbox.code")
                .onSubmit(submit)
            buttons {
                ActionButton(title: SandboxStartWords.signIn, key: "↩", prominent: true, id: "start.sandbox.signIn", action: submit)
                    .disabled(code.isEmpty)
            }
        }
    }

    private func codex(_ state: SandboxSignInState, code user: String) -> some View {
        VStack(alignment: .leading, spacing: Theme.size(8)) {
            HStack(spacing: 0) {
                Text(SandboxStartWords.codexOpen(state.link?.host.map { $0 + (state.link?.path ?? "") } ?? "", code: user))
            }
            .font(Theme.ui(12.5)).foregroundStyle(Theme.text2)
            if let left = state.secondsLeft {
                Text(SandboxStartWords.timeLeft(left)).font(Theme.ui(11.5)).foregroundStyle(Theme.text3)
            }
            Button {
                if let url = URL(string: SandboxStartWords.codexSettingsURL) { openURL(url) }
            } label: {
                Text(SandboxStartWords.codexDeviceNote + " ↗").font(Theme.ui(11.5)).foregroundColor(Ink.link)
            }
            .buttonStyle(.plain)
            .pointerStyle(.link)
            .accessibilityIdentifier("start.sandbox.deviceCode")
            buttons { EmptyView() }
        }
    }

    /// Cancel, always, and what goes with it at this step; Esc is Cancel.
    private func buttons<Extra: View>(@ViewBuilder _ extra: () -> Extra) -> some View {
        HStack(spacing: Theme.size(8)) {
            Spacer()
            ActionButton(title: SandboxStartWords.cancel, key: "Esc", prominent: false, id: "start.sandbox.cancel", action: step.cancel)
                .keyboardShortcut(.cancelAction)
            extra()
        }
        .frame(width: Theme.size(width))
    }

    private func submit() {
        guard !code.isEmpty else { return }
        step.submit(code: code)
        code = ""
    }
}
