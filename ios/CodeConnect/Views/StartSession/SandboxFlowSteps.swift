import CodeConnectKit
import SwiftUI

/// The steps of a sandbox flow, ticking off, and at the sign-in step what the person does to approve the agent there:
/// shown by a start's page and, as a move's rows, in the session itself. Cancel stays until home has the code.
struct SandboxFlowSteps: View {
    let flow: SandboxFlow
    /// A move's rows land as its steps are reached and tick off with the plain check (C9); a start's page lists them all
    /// (C5).
    var asRows = false

    var body: some View {
        VStack(alignment: .leading, spacing: CC.space.lg) {
            VStack(alignment: .leading, spacing: CC.space.sm) {
                ForEach(flow.lines.filter { !asRows || $0.mark != .waiting }) { line in
                    step(line)
                    if line.id == .signingIn, line.mark == .needsYou || line.mark == .running, flow.signIn != nil {
                        SandboxSignInView(step: flow).padding(.leading, TimelineSpine.content)
                    }
                }
            }
            if flow.canCancel, flow.signIn?.step != .waiting || flow.signIn?.needsCode != true {
                cancel
            }
        }
    }

    private static let markSize = CCProgressRing.Size.sm.rawValue

    private func step(_ line: SandboxFlow.Line) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: TimelineSpine.gap) {
            Group {
                switch line.mark {
                case .done where asRows:
                    CCIcon("check", size: Self.markSize, maxSize: Self.markSize).foregroundStyle(CC.text.tertiary)
                case .done:
                    CCIcon("check-circle-fill", size: Self.markSize, maxSize: Self.markSize).foregroundStyle(CC.color.success)
                case .running:
                    CCProgressRing()
                case .needsYou:
                    ZStack {
                        Circle().strokeBorder(CC.color.warning, lineWidth: 2)
                        Circle().fill(CC.color.warning).padding(4)
                    }
                    .frame(width: Self.markSize, height: Self.markSize)
                case .waiting:
                    CCIcon("circle-dashed", size: Self.markSize, maxSize: Self.markSize).foregroundStyle(CC.text.tertiary)
                }
            }
            .ccMark(beside: CC.type.body)
            .ccGutterMark()
            Text(line.text)
                .ccType(CC.type.body)
                .foregroundStyle(line.mark == .done ? CC.text.secondary : CC.text.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityIdentifier("sandbox-start-step-\(line.id.rawValue)")
    }

    private var cancel: some View {
        CCButton(SandboxStartWords.cancel, variant: .secondary) { flow.cancel() }
            .padding(.leading, TimelineSpine.content)
            .accessibilityIdentifier("sandbox-start-cancel")
    }
}

/// What the person does to approve the agent at a sandbox's sign-in step (C5), wherever the step shows: a start's page, a
/// move's rows, another device's start in its session. Claude's link and the code its page shows, with Cancel beside Sign
/// In; Codex's page and the code entered there; a refused or run-out sign-in in the agent's words, with Try Again.
struct SandboxSignInView: View {
    let step: any SandboxSignInApproval
    @State private var code = ""

    var body: some View {
        if let state = step.signIn { signIn(state) }
    }

    @ViewBuilder
    private func signIn(_ state: SandboxSignInState) -> some View {
        switch state.step {
        case .waiting where state.needsCode:
            VStack(alignment: .leading, spacing: CC.space.sm) {
                Text(linked(SandboxStartWords.claudeBefore, state.link, SandboxStartWords.claudeLink, SandboxStartWords.claudeAfter))
                    .ccType(CC.type.footnote)
                    .foregroundStyle(CC.text.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                CCField(
                    label: nil, text: $code, placeholder: SandboxStartWords.codePlaceholder, autocapitalization: .never,
                    disableAutocorrection: true)
                    .accessibilityIdentifier("sandbox-start-code")
                // The pair as every two-button ask on the iPhone has it (Deny and Allow): side by side, one height, the
                // one that acts filled. Sign In is off while the box is empty, which its placeholder already says.
                CCAdaptiveStack(horizontalSpacing: CC.space.sm, verticalSpacing: CC.space.sm) {
                    CCButton(SandboxStartWords.cancel, variant: .secondary, size: .md, fullWidth: true) { step.cancel() }
                        .accessibilityIdentifier("sandbox-start-cancel")
                    CCButton(SandboxStartWords.signIn, variant: .primary, size: .md, fullWidth: true) {
                        let sent = code.trimmingCharacters(in: .whitespaces)
                        code = ""
                        step.submit(code: sent)
                    }
                    .disabled(code.trimmingCharacters(in: .whitespaces).isEmpty)
                    .accessibilityIdentifier("sandbox-start-sign-in")
                }
            }
        case .waiting:
            if let link = state.link, let userCode = state.userCode {
                let host = (link.host() ?? "") + link.path()
                VStack(alignment: .leading, spacing: CC.space.xs) {
                    Text(codex(link, host: host, code: userCode))
                        .ccType(CC.type.footnote)
                        .foregroundStyle(CC.text.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let left = state.secondsLeft {
                        Text(SandboxStartWords.timeLeft(left))
                            .ccType(CC.type.footnote)
                            .foregroundStyle(CC.text.tertiary)
                    }
                    Text(linked("", URL(string: SandboxStartWords.codexSettingsURL), SandboxStartWords.codexDeviceNote, ""))
                        .ccType(CC.type.footnote)
                        .foregroundStyle(CC.text.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        case .checking:
            EmptyView()
        case .failed, .expired:
            VStack(alignment: .leading, spacing: CC.space.sm) {
                if let message = state.message {
                    Text(message)
                        .ccType(CC.type.footnote)
                        .foregroundStyle(CC.color.danger)
                        .fixedSize(horizontal: false, vertical: true)
                }
                CCButton(SandboxStartWords.tryAgain, variant: .filled) { step.tryAgain() }
                    .accessibilityIdentifier("sandbox-start-try-again")
            }
        case .signedIn, .cancelled:
            EmptyView()
        }
    }

    /// A page named as a link, as the Mac and the key sheet name one: in the boards' link colour, with ↗.
    private func linked(_ before: String, _ url: URL?, _ link: String, _ after: String) -> AttributedString {
        var text = AttributedString(before)
        var run = AttributedString(link + " ↗")
        if let url {
            run.link = url
            run.foregroundColor = ToolCallTokens.link.color(isDark: true)
        }
        text.append(run)
        text.append(AttributedString(after))
        return text
    }

    private func codex(_ link: URL, host: String, code: String) -> AttributedString {
        var text = AttributedString(SandboxStartWords.codexOpen(host + " ↗", code: code))
        if let range = text.range(of: host + " ↗") {
            text[range].link = link
            text[range].foregroundColor = ToolCallTokens.link.color(isDark: true)
        }
        return text
    }
}

/// A session's move between a computer and a sandbox, as the steps above its reply box (C9, C11): where it is going and
/// when the person asked, the steps ticking off, and the agent's sign-in there waiting on the person. Once the session is
/// there the steps fold into one line; a move that failed says so in the step's words. Each line stands as the timeline's
/// notices do, its mark in the gutter and its words on the content column, where the steps' words are.
struct SandboxMoveSteps: View {
    let flow: SandboxFlow
    /// The notice of a failed move was read.
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: CC.space.sm) {
            switch flow.outcome {
            case .cancelled:
                EmptyView()
            case .failed(let words):
                line("warning", CC.color.danger, SandboxMoveWords.failed(flow, words), CC.color.danger)
                CCButton("OK", variant: .secondary, action: dismiss)
                    .padding(.leading, TimelineSpine.content)
                    .accessibilityIdentifier("session-move-ok")
            case .opened:
                line("check-circle", CC.text.tertiary, SandboxMoveWords.folded(flow), CC.text.tertiary)
            case .running:
                line("info", CC.text.tertiary, SandboxMoveWords.header(flow), CC.text.secondary)
                SandboxFlowSteps(flow: flow, asRows: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, CC.space.md)
        .padding(.top, CC.space.sm)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("session-move")
    }

    private func line(_ mark: String, _ markColor: Color, _ words: String, _ color: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: TimelineSpine.gap) {
            CCIcon(mark, size: TimelineSpine.mark, weight: .medium, maxSize: CCColumn.markMaxSize)
                .foregroundStyle(markColor)
                .ccGutterMark()
                .ccMark(beside: CC.type.footnote)
            Text(words).ccType(CC.type.footnote).foregroundStyle(color).fixedSize(horizontal: false, vertical: true)
        }
    }
}
