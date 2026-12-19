import CodeConnectKit
import SwiftUI

// MARK: - Where it runs

/// The step that chooses where a session runs: its home computer, or one of the sandboxes the person added. A sandbox
/// is a destination, never a computer: the computer chosen on the first step stays the session's home (SR9). As the Mac's
/// place menu marks them, every row leads with its mark (Sandbox Settings with its Integrations page's), the computer is
/// checked as the home, and a sandbox chosen as the place.
struct StartDestinationList: View {
    let home: String
    /// The home computer's system, which its mark draws; one that hasn't said draws as a Mac, as on the Mac.
    let homeOS: String?
    let offer: StartSandboxes
    /// The provider chosen; nil is the home computer.
    let chosen: SandboxProvider?
    let choose: (SandboxProvider?) -> Void
    let openSettings: () -> Void
    /// The side of a row's mark, at the text size in use, as `ComputerKindMark` scales its own.
    @ScaledMetric(relativeTo: .footnote) private var markSide: CGFloat = 16

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                Button { choose(nil) } label: {
                    row(title: home, detail: nil, tag: nil, selected: true, disabled: false) {
                        ComputerKindMark(os: homeOS ?? "macos", size: 16)
                    }
                }
                .buttonStyle(StartRowStyle())
                .accessibilityAddTraits(.isSelected)
                .accessibilityIdentifier("start-destination-home")
                CCHairline().padding(.leading, CC.space.md)
                CCSectionHeader(StartSandboxWords.group)
                    .padding(.horizontal, CC.space.md)
                    .padding(.top, CC.space.md)
                ForEach(offer.rows) { sandbox in
                    Button { choose(sandbox.provider) } label: {
                        row(
                            title: sandbox.name, detail: sandbox.unavailable ?? sandbox.size,
                            tag: sandbox.isDefault ? SandboxWords.defaultTag : nil,
                            selected: chosen == sandbox.provider, disabled: sandbox.unavailable != nil
                        ) { ComputerKindMark(os: "sandbox", size: 16) }
                    }
                    .buttonStyle(StartRowStyle())
                    .disabled(sandbox.unavailable != nil)
                    .accessibilityAddTraits(chosen == sandbox.provider ? .isSelected : [])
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
                    // The mark of the Settings page it opens, Integrations, as the Mac's place menu marks it.
                    row(
                        title: offer.rows.isEmpty ? StartSandboxWords.setUp : StartSandboxWords.settings, detail: nil,
                        tag: nil, selected: false, disabled: false, opens: true
                    ) {
                        Image(systemName: "puzzlepiece.extension").resizable().scaledToFit()
                            .frame(width: markSide, height: markSide)
                    }
                }
                .buttonStyle(StartRowStyle())
                .accessibilityIdentifier("start-destination-settings")
            }
        }
        .accessibilityIdentifier("start-list")
    }

    /// A row of the step, led by its `mark` (a place's, as the list's rows draw it), its words on one column whatever
    /// the text size; checked when `selected`, with a chevron when it `opens` another page.
    private func row<Mark: View>(
        title: String, detail: String?, tag: String?, selected: Bool, disabled: Bool, opens: Bool = false,
        @ViewBuilder mark: () -> Mark
    ) -> some View {
        HStack(alignment: .center, spacing: CC.space.sm) {
            mark().foregroundStyle(CC.text.secondary).accessibilityHidden(true).frame(minWidth: 22, minHeight: 22)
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
            if opens { CCIcon("caret-right", size: 16).foregroundStyle(CC.text.tertiary) }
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
    let flow: SandboxFlow
    /// The session is open in its sandbox: show its screen.
    let onLive: (_ key: String) -> Void
    /// Back to choosing, from a start that failed or was cancelled.
    let onChooseAgain: () -> Void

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
                SandboxFlowSteps(flow: flow)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, CC.space.md)
            .padding(.top, CC.space.xl)
        }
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
    extension SandboxFlow {
        /// A start standing at a state the renders name: `claude` and `codex` at the sign-in step, `refused` (Claude's
        /// code not accepted), `failed` (no sandbox made) and `making`.
        static func render(_ state: String) -> SandboxFlow {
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
