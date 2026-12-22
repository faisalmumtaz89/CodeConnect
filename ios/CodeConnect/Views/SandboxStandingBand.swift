import CodeConnectKit
import SwiftUI

/// What a session in a sandbox says over its reply box while it waits (C10, C13, C14), as the Mac's band does: that it is
/// paused, with Resume; at the provider's monthly cap, the cap and what to do (the cap is raised on a Mac, or the session moves
/// home); or, when its agent's sign-in was refused, Sign In Again, which shows the sign-in step here, on any device. A
/// session another device is starting in a sandbox shows its sign-in step here (C5).
struct SandboxStandingBand: View {
    let row: FleetRow
    @Environment(Machines.self) private var machines
    @State private var providers = SandboxProviders.app()
    @State private var moving: FleetRow?
    @State private var note: String?

    var body: some View {
        if let standing = machines.standing(session: row.id) {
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
            .movesSession($moving, providers: providers) { _ in }
            .ccConfirmation($note) { note in
                CCConfirmation(
                    title: SandboxStateWords.signInTitle(standing.agent), message: note,
                    answers: [.init(title: "OK", kind: .ok, id: "session-standing-ok")])
            }
        }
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
        ResumeControl(session: row.id, standing: standing).padding(.leading, 22)
    }

    @ViewBuilder
    private func fix(_ band: SandboxStanding.Band, _ standing: SandboxStanding) -> some View {
        let block = machines.sandboxBlock(for: row, providers: providers)
        let flow = machines.flows[row.id].flatMap { $0.kind == .signInAgain && $0.outcome == .running ? $0 : nil }
        let start = machines.startSignIn(session: row.id)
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
            Text(
                band == .cap ? SandboxStateWords.capTitle(standing.provider)
                    : start != nil ? SandboxStartWords.headline(.signingIn, agent: standing.agent, folder: row.label.project)
                    : SandboxStateWords.signInTitle(standing.agent)
            )
            .ccType(CC.type.footnote).fontWeight(.semibold).foregroundStyle(CC.text.primary)
                .fixedSize(horizontal: false, vertical: true)
            if standing.offersResume {
                Spacer(minLength: CC.space.sm)
                ResumeControl(session: row.id, standing: standing).fixedSize()
            }
        }
        if band == .cap {
            Text(SandboxStateWords.capUse(SandboxBudget.current(for: standing.provider), resets: SandboxStateWords.monthEnd()))
                .ccType(CC.type.footnote).foregroundStyle(CC.text.secondary).padding(.leading, 22)
        }
        if let flow {
            SandboxFlowSteps(flow: flow, asRows: true)
        } else if let start {
            SandboxSignInView(step: start).padding(.leading, 22)
            // Cancel stands beside Sign In while Claude waits for its code, and on its own otherwise.
            if start.signIn?.step != .waiting || start.signIn?.needsCode != true {
                CCButton(SandboxStartWords.cancel, variant: .secondary) { start.cancel() }
                    .padding(.leading, 22)
                    .accessibilityIdentifier("sandbox-start-cancel")
            }
        } else {
            Text(band == .cap ? SandboxStateWords.capLine(standing.provider) : SandboxStateWords.signInLine(standing.agent))
                .ccType(CC.type.footnote).foregroundStyle(CC.text.secondary).padding(.leading, 22)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: CC.space.sm) {
                if let block {
                    CCButton(
                        block.move.title, variant: .secondary,
                        disabledReason: block.move.unavailable.map(CCDisabledReason.init)
                    ) { moving = row }
                    .accessibilityIdentifier("session-standing-move")
                }
                if band == .cap {
                    CCButton(
                        SandboxStateWords.raiseCap, variant: .secondary,
                        disabledReason: CCDisabledReason(SandboxStateWords.raiseCapOnMac)
                    ) {}
                    .accessibilityIdentifier("session-standing-raise-cap")
                } else {
                    CCButton(SandboxStateWords.signInAgain, variant: .secondary) {
                        do { try machines.signInAgain(row) } catch { note = error.localizedDescription }
                    }
                    .accessibilityIdentifier("session-standing-sign-in")
                }
            }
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
