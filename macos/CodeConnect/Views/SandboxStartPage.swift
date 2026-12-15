import CodeConnectKit
import SwiftUI

/// The page of a session begun in a sandbox, in the form's place: the step under way as its heading, the steps with
/// their marks, and at the sign-in step what the person does to approve the agent there (Cancel stops the start from the
/// first step on). When the session opens the page gives way to it.
struct SandboxStartPage: View {
    let flow: SandboxStartFlow
    /// Back to the form from a start that failed or was cancelled.
    let close: () -> Void
    let started: (String) -> Void
    /// The code Claude's page showed, held only while it is typed or pasted.
    #if DEBUG
        @State private var code = UserDefaults.standard.string(forKey: "CC_SANDBOX_CODE") ?? ""
    #else
        @State private var code = ""
    #endif
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if case .failed(let words) = flow.outcome {
                failed(words)
            } else {
                starting
            }
        }
        .onChange(of: flow.outcome) { _, outcome in finish(outcome) }
        .task { finish(flow.outcome) }
    }

    private func finish(_ outcome: SandboxStartFlow.Outcome) {
        switch outcome {
        case .opened(let uid): started(uid)
        case .cancelled: close()
        case .running, .failed: break
        }
    }

    private var starting: some View {
        VStack(alignment: .leading, spacing: Theme.size(14)) {
            Text(flow.headline).font(Theme.ui(15, .semibold)).foregroundStyle(Theme.text)
            VStack(alignment: .leading, spacing: Theme.size(8)) {
                ForEach(flow.lines) { line in
                    step(line)
                    if line.id == .signingIn, line.mark == .needsYou { signIn.padding(.leading, Theme.size(20)) }
                }
            }
        }
        .frame(width: Theme.size(440), alignment: .leading)
        .padding(.vertical, Theme.size(18))
    }

    private func step(_ line: SandboxStartFlow.Line) -> some View {
        HStack(spacing: Theme.size(6)) {
            mark(line.mark).frame(width: Theme.size(14), height: Theme.size(14))
            Text(line.text).font(Theme.ui(12.5)).foregroundStyle(line.mark == .done ? Theme.text2 : Theme.text)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("start.sandbox.step.\(line.id.rawValue)")
    }

    @ViewBuilder private func mark(_ mark: SandboxStartFlow.Line.Mark) -> some View {
        switch mark {
        case .done:
            Image(systemName: "checkmark.circle.fill").font(.system(size: Theme.size(12))).foregroundStyle(Theme.text2)
        case .running:
            ProgressView().controlSize(.small).scaleEffect(0.7)
        case .waiting:
            Image(systemName: "circle.dashed").font(.system(size: Theme.size(12))).foregroundStyle(Theme.text3)
        case .needsYou:
            StateIcon(status: .blocked)
        }
    }

    // MARK: Signing in

    /// What approves the agent in the sandbox: Claude's link and the code its page shows, or Codex's page and the code
    /// entered there. A refused or run-out sign-in says so in the agent's words and offers Try Again.
    private var signIn: some View {
        VStack(alignment: .leading, spacing: Theme.size(8)) {
            if let state = flow.signIn {
                switch state.step {
                case .failed, .expired:
                    Text(state.message ?? "").font(Theme.ui(12.5)).foregroundStyle(Theme.text2)
                        .fixedSize(horizontal: false, vertical: true)
                    buttons { ActionButton(title: SandboxStartWords.tryAgain, key: nil, prominent: true, id: "start.sandbox.tryAgain", action: flow.tryAgain) }
                default:
                    if state.needsCode { claude(state) } else if let user = state.userCode { codex(state, code: user) }
                }
            }
        }
    }

    private func link(_ name: String, _ url: URL?) -> Text {
        Text(name + " ↗").foregroundColor(Ink.link)
    }

    private func claude(_ state: SandboxSignInState) -> some View {
        VStack(alignment: .leading, spacing: Theme.size(8)) {
            HStack(spacing: 0) {
                Text(SandboxStartWords.claudeBefore)
                Button { if let url = state.link { openURL(url) } } label: { link(SandboxStartWords.claudeLink, state.link) }
                    .buttonStyle(.plain).accessibilityIdentifier("start.sandbox.link")
                Text(SandboxStartWords.claudeAfter)
            }
            .font(Theme.ui(12.5)).foregroundStyle(Theme.text2)
            TextField("", text: $code)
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
                (Text(SandboxStartWords.codexDeviceNote) + Text(" ↗")).font(Theme.ui(11.5)).foregroundColor(Ink.link)
            }
            .buttonStyle(.plain)
            buttons { EmptyView() }
        }
    }

    /// Cancel, always, and what goes with it at this step; Esc is Cancel.
    private func buttons<Extra: View>(@ViewBuilder _ extra: () -> Extra) -> some View {
        HStack(spacing: Theme.size(8)) {
            Spacer()
            ActionButton(title: SandboxStartWords.cancel, key: "Esc", prominent: false, id: "start.sandbox.cancel", action: flow.cancel)
                .keyboardShortcut(.cancelAction)
            extra()
        }
        .frame(width: Theme.size(440))
    }

    private func submit() {
        guard !code.isEmpty else { return }
        flow.submit(code: code)
        code = ""
    }

    // MARK: Failed

    private func failed(_ words: String) -> some View {
        VStack(alignment: .leading, spacing: Theme.size(10)) {
            Text(SandboxStartWords.failedTitle(flow.provider)).font(Theme.ui(19, .semibold)).foregroundStyle(Theme.text)
                .fixedSize(horizontal: false, vertical: true)
            Text(words).font(Theme.ui(13.5)).foregroundStyle(Theme.text2).fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            HStack {
                ActionButton(title: SandboxStartWords.close, key: nil, prominent: false, id: "start.sandbox.close", action: close)
            }
            .padding(.top, Theme.size(6))
        }
        .padding(18)
    }
}
