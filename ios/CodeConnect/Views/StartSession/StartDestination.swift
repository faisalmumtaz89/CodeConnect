import CodeConnectKit
import SwiftUI

// MARK: - Where it runs

/// The step that chooses where a session runs: its home computer, or one of the sandboxes the person added. A sandbox
/// is a destination, never a computer: the computer chosen on the first step stays the session's home (SR9).
struct StartDestinationList: View {
    let home: String
    let offer: StartSandboxes
    /// The provider chosen; nil is the home computer.
    let chosen: SandboxProvider?
    let choose: (SandboxProvider?) -> Void
    let openSettings: () -> Void

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                Button { choose(nil) } label: {
                    row(title: home, detail: nil, tag: nil, mark: nil, selected: chosen == nil, disabled: false)
                }
                .buttonStyle(StartRowStyle())
                .accessibilityIdentifier("start-destination-home")
                CCHairline().padding(.leading, CC.space.md)
                CCSectionHeader(StartSandboxWords.group)
                    .padding(.horizontal, CC.space.md)
                    .padding(.top, CC.space.md)
                ForEach(offer.rows) { sandbox in
                    Button { choose(sandbox.provider) } label: {
                        row(
                            title: sandbox.name, detail: sandbox.unavailable ?? sandbox.size,
                            tag: sandbox.isDefault ? SandboxWords.defaultTag : nil, mark: sandbox.provider,
                            selected: chosen == sandbox.provider, disabled: sandbox.unavailable != nil)
                    }
                    .buttonStyle(StartRowStyle())
                    .disabled(sandbox.unavailable != nil)
                    .accessibilityIdentifier("start-destination-\(sandbox.provider.rawValue)")
                    CCHairline().padding(.leading, CC.space.md)
                }
                Text(offer.line)
                    .ccType(CC.type.footnote)
                    .foregroundStyle(CC.text.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, CC.space.md)
                    .padding(.vertical, CC.space.sm)
                    .accessibilityIdentifier("start-destination-line")
                Button(action: openSettings) {
                    StartStepRow(title: offer.rows.isEmpty ? StartSandboxWords.setUp : StartSandboxWords.settings)
                }
                .buttonStyle(StartRowStyle())
                .accessibilityIdentifier("start-destination-settings")
            }
        }
        .accessibilityIdentifier("start-list")
    }

    private func row(title: String, detail: String?, tag: String?, mark: SandboxProvider?, selected: Bool, disabled: Bool)
        -> some View
    {
        HStack(alignment: .center, spacing: CC.space.sm) {
            if let mark { SandboxMark(provider: mark) }
            VStack(alignment: .leading, spacing: CC.space.xxs) {
                HStack(alignment: .firstTextBaseline, spacing: CC.space.xs) {
                    Text(verbatim: title)
                        .ccType(CC.type.rowTitle)
                        .foregroundStyle(disabled ? CC.text.secondary : CC.text.primary)
                        .ccFade()
                    if let tag { CCSelectedTag(tag) }
                }
                if let detail {
                    Text(detail)
                        .ccType(CC.type.footnote)
                        .foregroundStyle(disabled ? CC.text.tertiary : CC.text.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if selected { CCIcon("check", size: 16, weight: .semibold).foregroundStyle(CC.text.primary) }
        }
        .padding(.horizontal, CC.space.md)
        .padding(.vertical, CC.space.sm)
        .frame(minHeight: CC.size.rowMin)
        .contentShape(Rectangle())
    }
}

// MARK: - The start's page

/// Where a start in a sandbox lands the moment it is sent: its steps ticking off, and at the sign-in step what the
/// person does to approve the agent's sign-in (C5). The session opens in its place once it is there.
struct SandboxStartingView: View {
    let flow: SandboxStartFlow
    /// The session is open in its sandbox: show its screen.
    let onLive: (_ key: String) -> Void
    /// Back to choosing, from a start that failed or was cancelled.
    let onChooseAgain: () -> Void

    @State private var code = ""

    var body: some View {
        Group {
            if case .failed(let words) = flow.outcome {
                failure(words)
            } else {
                steps
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(CC.color.bg)
        .ccNavigationChrome()
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden()
        .onChange(of: flow.outcome, initial: true) { _, outcome in
            switch outcome {
            case .opened(let session): onLive(session)
            case .cancelled: onChooseAgain()
            case .running, .failed: break
            }
        }
    }

    private static var titleStyle: CCTextStyle {
        var style = CC.type.title
        style.maxSize = nil
        return style
    }

    private var steps: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: CC.space.lg) {
                Text(flow.headline)
                    .ccType(Self.titleStyle)
                    .foregroundStyle(CC.text.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, TimelineSpine.content)
                    .accessibilityIdentifier("sandbox-start-headline")
                VStack(alignment: .leading, spacing: CC.space.sm) {
                    ForEach(flow.lines) { line in
                        step(line)
                        if line.id == .signingIn, line.mark == .needsYou || line.mark == .running, let state = flow.signIn {
                            signIn(state).padding(.leading, TimelineSpine.content)
                        }
                    }
                }
                if flow.step != .signingIn || flow.signIn?.step != .waiting || flow.signIn?.needsCode != true {
                    cancel
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, CC.space.md)
            .padding(.top, CC.space.xl)
        }
    }

    private static let markSize = CCProgressRing.Size.sm.rawValue

    private func step(_ line: SandboxStartFlow.Line) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: TimelineSpine.gap) {
            Group {
                switch line.mark {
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

    // MARK: Sign in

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
                    disableAutocorrection: true, isMono: true)
                    .accessibilityIdentifier("sandbox-start-code")
                HStack(spacing: CC.space.sm) {
                    CCButton(SandboxStartWords.cancel, variant: .secondary) { flow.cancel() }
                        .accessibilityIdentifier("sandbox-start-cancel")
                    CCButton(
                        SandboxStartWords.signIn, variant: .filled,
                        disabledReason: code.trimmingCharacters(in: .whitespaces).isEmpty ? .init(SandboxStartWords.codePlaceholder) : nil
                    ) {
                        let sent = code.trimmingCharacters(in: .whitespaces)
                        code = ""
                        flow.submit(code: sent)
                    }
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
                CCButton(SandboxStartWords.tryAgain, variant: .filled) { flow.tryAgain() }
                    .accessibilityIdentifier("sandbox-start-try-again")
            }
        case .signedIn, .cancelled:
            EmptyView()
        }
    }

    private func linked(_ before: String, _ url: URL?, _ link: String, _ after: String) -> AttributedString {
        var text = AttributedString(before)
        var run = AttributedString(link)
        if let url {
            run.link = url
            run.foregroundColor = CC.color.accent
        }
        text.append(run)
        text.append(AttributedString(after))
        return text
    }

    private func codex(_ link: URL, host: String, code: String) -> AttributedString {
        var text = AttributedString(SandboxStartWords.codexOpen(host, code: code))
        if let range = text.range(of: host) {
            text[range].link = link
            text[range].foregroundColor = CC.color.accent
        }
        return text
    }

    private var cancel: some View {
        CCButton(SandboxStartWords.cancel, variant: .secondary) { flow.cancel() }
            .padding(.leading, TimelineSpine.content)
            .accessibilityIdentifier("sandbox-start-cancel")
    }

    // MARK: Failed

    private func failure(_ words: String) -> some View {
        ScrollView {
            CCEmptyState(
                glyph: "warning", title: SandboxStartWords.failedTitle(flow.agent, in: flow.provider), message: words, tone: .danger,
                actionTitle: SandboxStartWords.startAgain, action: onChooseAgain)
                .padding(.top, CC.space.xxl)
        }
    }
}

#if DEBUG
    extension SandboxStartFlow {
        /// A start standing at a state the renders name: `claude` and `codex` at the sign-in step, `refused` (Claude's
        /// code not accepted), `failed` (no sandbox made) and `making`.
        static func render(_ state: String) -> SandboxStartFlow {
            let claude = URL(string: "https://claude.ai/oauth/authorize?x=1")!
            switch state {
            case "codex":
                return .fixture(
                    agent: .codex, step: .signingIn,
                    signIn: SandboxSignInState(
                        agent: "codex", step: .waiting, link: URL(string: "https://auth.openai.com/codex/device")!,
                        userCode: "AB12-CD34", secondsLeft: 899))
            case "refused":
                return .fixture(
                    step: .signingIn,
                    signIn: SandboxSignInState(
                        agent: "claude", step: .failed,
                        message: "Couldn’t log in: That code wasn’t accepted. It may be incomplete, expired, already used, or from an earlier sign-in attempt."))
            case "failed":
                return .fixture(step: .making, outcome: .failed("E2B refused its key."))
            case "making":
                return .fixture(step: .making)
            default:
                return .fixture(step: .signingIn, signIn: SandboxSignInState(agent: "claude", step: .waiting, link: claude, needsCode: true))
            }
        }
    }
#endif
