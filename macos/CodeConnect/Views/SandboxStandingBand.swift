import CodeConnectKit
import SwiftUI

/// Opens Settings › Integrations with a provider's Change Cap sheet over it: what Raise Cap does in the main window.
struct OpenSandboxSettings: Equatable {
    let open: (SandboxProvider) -> Void
    func callAsFunction(_ provider: SandboxProvider) { open(provider) }
    static func == (lhs: OpenSandboxSettings, rhs: OpenSandboxSettings) -> Bool { true }
}

extension EnvironmentValues {
    @Entry var openSandboxSettings = OpenSandboxSettings { _ in }
}

/// What a session in a sandbox says over its reply box while it waits (C10, C13, C14): that it is paused, with Resume; at
/// the provider's monthly cap, the cap and what to do (Raise Cap, or move the session home); or, when its agent's sign-in
/// was refused, Sign In Again, which shows the sign-in step here, on any device. A session another device is starting in a
/// sandbox shows its sign-in step here (C5). The timeline above it carries the notice the sandbox filed; this is the fix.
struct SandboxStandingBand: View {
    let row: FleetRow
    /// The changes panel is open and holds Resume, so one Resume stands at a time.
    let panelOpen: Bool
    @Environment(Machines.self) private var machines
    @Environment(\.openSandboxSettings) private var openSettings
    @State private var providers = SandboxProviders.app()
    @State private var moving: FleetRow?
    @State private var note: String?

    var body: some View {
        if let standing = machines.standing(session: row.id) {
            VStack(spacing: 0) {
                if let band = standing.band {
                    fix(band, standing)
                } else if standing.paused {
                    pause(standing)
                }
            }
            .movesSession($moving, providers: providers) { _ in }
            .confirmation($note) { note in
                Confirmation(
                    title: SandboxStateWords.signInTitle(standing.agent), message: note,
                    answers: [.init(title: "OK", kind: .ok, id: "session.standing.ok")])
            }
        }
    }

    /// The pause, then what resuming costs and Resume, which the open panel holds instead.
    private func pause(_ standing: SandboxStanding) -> some View {
        VStack(alignment: .leading, spacing: Theme.size(10)) {
            HStack(spacing: Theme.size(8)) {
                Image(systemName: "pause.circle").font(.system(size: Theme.size(13))).foregroundStyle(Theme.text3)
                    .frame(width: Theme.size(13)).accessibilityHidden(true)
                Text(standing.pauseLine).font(Theme.ui(12.5, .medium)).foregroundStyle(Theme.text)
                Spacer(minLength: 0)
            }
            if !panelOpen {
                HStack(alignment: .firstTextBaseline, spacing: Theme.size(8)) {
                    if let cost = standing.resumeCost {
                        Text(cost).font(Theme.ui(12)).foregroundStyle(Theme.text3)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.leading, Theme.size(21))
                    }
                    Spacer(minLength: Theme.size(8))
                    ResumeButton(session: row.id, standing: standing)
                }
            }
        }
        .padding(.horizontal, Theme.size(24))
        .padding(.top, Theme.size(15))
        .padding(.bottom, Theme.size(7))
        .overlay(alignment: .top) { Rectangle().fill(Theme.hairline).frame(height: 1) }
        .padding(.horizontal, Theme.size(4))
        .onConversationColumn()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("session.standing.paused")
    }

    private func fix(_ band: SandboxStanding.Band, _ standing: SandboxStanding) -> some View {
        let block = machines.sandboxBlock(for: row, providers: providers)
        let flow = machines.flows[row.id].flatMap { $0.kind == .signInAgain && $0.outcome == .running ? $0 : nil }
        let start = machines.startSignIn(session: row.id)
        let step: (any SandboxSignInApproval)? = flow ?? start
        return VStack(alignment: .leading, spacing: Theme.size(10)) {
            HStack(spacing: Theme.size(8)) {
                if band == .cap {
                    UsageRing(percent: 100, red: true)
                } else {
                    StateIcon(status: .blocked)
                }
                Text(
                    band == .cap ? SandboxStateWords.capTitle(standing.provider)
                        : start != nil ? SandboxStartWords.headline(.signingIn, agent: standing.agent, folder: row.label.project)
                        : SandboxStateWords.signInTitle(standing.agent)
                )
                .font(Theme.ui(12.5, .medium)).foregroundStyle(Theme.text)
                Spacer(minLength: Theme.size(12))
                if band == .cap {
                    Text(SandboxStateWords.capUse(SandboxBudget.current(for: standing.provider), resets: SandboxStateWords.monthEnd()))
                        .font(Theme.ui(12)).foregroundStyle(Theme.text3).fadingLine()
                }
            }
            if let step {
                // Under the title's words, past its 13 pt mark and the row's 8 pt gap.
                SandboxSignInView(step: step, width: 432).padding(.leading, Theme.size(21))
            } else {
                HStack(spacing: Theme.size(8)) {
                    Text(band == .cap ? SandboxStateWords.capLine(standing.provider) : SandboxStateWords.signInLine(standing.agent))
                        .font(Theme.ui(12)).foregroundStyle(Theme.text3).fadingLine()
                    Spacer(minLength: Theme.size(8))
                    if standing.offersResume, !panelOpen { ResumeButton(session: row.id, standing: standing) }
                    if let block {
                        ActionButton(
                            title: block.move.title, key: nil, prominent: false, usesTitleStyle: false, id: "session.standing.move"
                        ) { moving = row }
                        .disabled(block.move.unavailable != nil)
                        .help(block.move.unavailable ?? "")
                    }
                    if band == .cap {
                        ActionButton(title: SandboxStateWords.raiseCap, key: nil, prominent: false, id: "session.standing.raiseCap") {
                            openSettings(standing.provider)
                        }
                    } else {
                        ActionButton(title: SandboxStateWords.signInAgain, key: nil, prominent: false, id: "session.standing.signIn") {
                            do { try machines.signInAgain(row) } catch { note = error.localizedDescription }
                        }
                    }
                }
            }
        }
        .padding(.horizontal, Theme.size(24))
        .padding(.top, Theme.size(15))
        .padding(.bottom, Theme.size(7))
        .overlay(alignment: .top) { Rectangle().fill(Theme.hairline).frame(height: 1) }
        .padding(.horizontal, Theme.size(4))
        .onConversationColumn()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("session.standing")
    }
}

/// Wakes a paused sandbox with nothing sent: off, as "Resuming", while it wakes, and off at the provider's monthly cap.
struct ResumeButton: View {
    let session: String
    let standing: SandboxStanding
    @Environment(Machines.self) private var machines

    var body: some View {
        ActionButton(
            title: standing.resumeTitle, key: nil, prominent: false, sizedFor: SandboxStateWords.resuming,
            usesTitleStyle: false, id: "session.standing.resume"
        ) { machines.resume(session: session) }
        .disabled(standing.waking || standing.capped)
        .help(standing.resumeHelp)
    }
}
