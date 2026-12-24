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
/// the provider's monthly cap, the cap and what to do (Raise Cap, or move the session home); or that its agent's sign-in
/// ran out and what to do. The timeline above it carries the notice the sandbox filed; this is the fix.
struct SandboxStandingBand: View {
    let row: FleetRow
    /// The changes panel is open and holds Resume, so one Resume stands at a time.
    let panelOpen: Bool
    @Environment(Machines.self) private var machines
    @Environment(\.openSandboxSettings) private var openSettings
    @State private var providers = SandboxProviders.app()
    @State private var moving: FleetRow?
    /// The Claude account the person is asked to allow again.
    @State private var allowing: String?

    var body: some View {
        // The windows hang on this place, not on what stands here: a link that drops while the person approves takes the
        // band away for a moment, and must not take the window.
        VStack(spacing: 0) {
            if let standing = machines.standing(session: row.id) {
                if let band = standing.band {
                    fix(band, standing)
                } else if standing.paused {
                    pause(standing)
                }
            }
        }
        .movesSession($moving, providers: providers) { _ in }
        .allowsInSandboxes($allowing)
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
        VStack(alignment: .leading, spacing: Theme.size(10)) {
            HStack(spacing: Theme.size(8)) {
                if band == .cap {
                    UsageRing(percent: 100, red: true)
                } else {
                    StateIcon(status: .blocked)
                }
                Text(standing.title(band)).font(Theme.ui(12.5, .medium)).foregroundStyle(Theme.text)
                Spacer(minLength: Theme.size(12))
                if band == .cap {
                    Text(SandboxStateWords.capUse(SandboxBudget.current(for: standing.provider), resets: SandboxStateWords.monthEnd()))
                        .font(Theme.ui(12)).foregroundStyle(Theme.text3).fadingLine()
                }
            }
            HStack(spacing: Theme.size(8)) {
                Text(standing.line(band)).font(Theme.ui(12)).foregroundStyle(Theme.text3).fadingLine()
                Spacer(minLength: Theme.size(8))
                if standing.offersResume, !panelOpen { ResumeButton(session: row.id, standing: standing) }
                if band == .cap {
                    if let block = machines.sandboxBlock(for: row, providers: providers) {
                        ActionButton(
                            title: block.move.title, key: nil, prominent: false, usesTitleStyle: false, id: "session.standing.move"
                        ) { moving = row }
                        .disabled(block.move.unavailable != nil)
                        .help(block.move.unavailable ?? "")
                    }
                    ActionButton(title: SandboxStateWords.raiseCap, key: nil, prominent: false, id: "session.standing.raiseCap") {
                        openSettings(standing.provider)
                    }
                } else if case .signIn(.allow(let account)) = band {
                    ActionButton(title: SandboxStateWords.allowAgain, key: nil, prominent: false, id: "session.standing.allow") {
                        allowing = account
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
