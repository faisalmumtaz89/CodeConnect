import CodeConnectKit
import SwiftUI

/// What a session in a sandbox says over its reply box while it waits (C10, C13, C14), as the Mac's band does: that it is
/// paused, with Resume; at the provider's monthly cap, the cap and what to do (the cap is raised on a Mac, or the session moves
/// home); or that its agent's sign-in ran out and what to do.
struct SandboxStandingBand: View {
    let session: String
    @Environment(Machines.self) private var machines
    @State private var providers = SandboxProviders.app()
    @State private var moving: FleetRow?
    /// The Claude account the person is asked to allow again.
    @State private var allowing: String?

    var body: some View {
        // The windows hang on this place, not on what stands here: a link that drops while the person approves takes the
        // band away for a moment, and must not take the window.
        VStack(spacing: 0) {
            if let standing = machines.standing(session: session) {
                VStack(alignment: .leading, spacing: CC.space.sm) {
                    if let band = standing.band {
                        fix(band, standing)
                    } else if standing.paused {
                        pause(standing)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, CC.space.md)
                .padding(.top, CC.space.sm)
            }
        }
        .movesSession($moving, providers: providers) { _ in }
        .allowsInSandboxes($allowing)
    }

    /// The pause, then what resuming costs, then Resume, on the title's column.
    @ViewBuilder
    private func pause(_ standing: SandboxStanding) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            CCIcon("info", size: 14, weight: .medium).foregroundStyle(CC.text.secondary).frame(width: 14, height: 14)
            Text(standing.pauseLine).ccType(CC.type.footnote).fontWeight(.semibold).foregroundStyle(CC.text.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("session-standing-paused")
        ResumeControl(session: session, standing: standing).padding(.leading, 22)
    }

    @ViewBuilder
    private func fix(_ band: SandboxStanding.Band, _ standing: SandboxStanding) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if band == .cap {
                UsageRing(percent: 100, red: true)
            } else {
                ZStack {
                    Circle().strokeBorder(CC.color.warning, lineWidth: 2)
                    Circle().fill(CC.color.warning).padding(4)
                }
                .frame(width: 14, height: 14)
            }
            Text(standing.title(band)).ccType(CC.type.footnote).fontWeight(.semibold).foregroundStyle(CC.text.primary)
                .fixedSize(horizontal: false, vertical: true)
            if standing.offersResume {
                Spacer(minLength: CC.space.sm)
                ResumeControl(session: session, standing: standing).fixedSize()
            }
        }
        if band == .cap {
            Text(SandboxStateWords.capUse(SandboxBudget.current(for: standing.provider), resets: SandboxStateWords.monthEnd()))
                .ccType(CC.type.footnote).foregroundStyle(CC.text.secondary).padding(.leading, 22)
        }
        Text(standing.line(band))
            .ccType(CC.type.footnote).foregroundStyle(CC.text.secondary).padding(.leading, 22)
            .fixedSize(horizontal: false, vertical: true)
        if band == .cap {
            HStack(spacing: CC.space.sm) {
                if let row = machines.fleet.first(where: { $0.id == session }),
                    let block = machines.sandboxBlock(for: row, providers: providers) {
                    CCButton(
                        block.move.title, variant: .secondary,
                        disabledReason: block.move.unavailable.map(CCDisabledReason.init)
                    ) { moving = row }
                    .accessibilityIdentifier("session-standing-move")
                }
                CCButton(
                    SandboxStateWords.raiseCap, variant: .secondary,
                    disabledReason: CCDisabledReason(SandboxStateWords.raiseCapOnMac)
                ) {}
                .accessibilityIdentifier("session-standing-raise-cap")
            }
            .padding(.leading, 22)
        } else if case .signIn(.allow(let account)) = band {
            CCButton(SandboxStateWords.allowAgain, variant: .secondary) { allowing = account }
                .accessibilityIdentifier("session-standing-allow")
                .padding(.leading, 22)
        }
    }
}

/// What resuming a paused sandbox costs, and Resume, which wakes it with nothing sent: busy, as "Resuming", while it wakes,
/// and off at the provider's monthly cap, whose band says why.
struct ResumeControl: View {
    let session: String
    let standing: SandboxStanding
    var alignment: HorizontalAlignment = .leading
    @Environment(Machines.self) private var machines

    var body: some View {
        VStack(alignment: alignment, spacing: CC.space.sm) {
            if let cost = standing.resumeCost {
                Text(cost).ccType(CC.type.footnote).foregroundStyle(CC.text.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            CCButton(standing.resumeTitle, variant: .secondary, size: .sm, isLoading: standing.waking) {
                machines.resume(session: session)
            }
            .disabled(standing.waking || standing.capped)
            .accessibilityHint(standing.resumeHelp)
            .accessibilityIdentifier("session-standing-resume")
        }
    }
}
