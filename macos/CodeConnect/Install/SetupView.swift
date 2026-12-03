import CodeConnectKit
import SwiftUI

/// The setup checklist: what CodeConnect needs on this Mac, each row answered as it is found. The
/// agents are never bundled. Plain words only, no command: the line Set up adds to the Terminal's start-up file
/// is in that button's help. Once the checklist has its answers, if a row needs the person, Try Again runs it again.
struct SetupView: View {
    @Environment(Setup.self) private var setup
    @Environment(Machines.self) private var machines
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: Theme.size(6)) {
                Text("Set up CodeConnect").font(Theme.ui(17, .semibold)).foregroundStyle(Theme.text)
                Text("Everything this Mac needs to run agents you can follow from anywhere.")
                    .font(Theme.ui(12.5)).foregroundStyle(Theme.text2)
            }
            .padding(.horizontal, Theme.size(24))
            .padding(.top, Theme.size(22))
            .padding(.bottom, Theme.size(16))
            VStack(spacing: 0) {
                row("Background service", setup.service, id: "setup.service")
                row("Claude Code", setup.agent(.claude, in: machines), id: "setup.claude", agent: true)
                row("Codex", setup.agent(.codex, in: machines), id: "setup.codex", agent: true)
                row("Antigravity", setup.agent(.antigravity, in: machines), id: "setup.antigravity", agent: true)
                commandLine
            }
            .background(Theme.boxFill, in: RoundedRectangle(cornerRadius: Theme.boxRadius))
            .overlay(RoundedRectangle(cornerRadius: Theme.boxRadius).strokeBorder(Theme.hairline))
            .padding(.horizontal, Theme.size(24))
            .padding(.bottom, Theme.size(24))
            VStack(spacing: 0) {
                Rectangle().fill(Theme.hairline).frame(height: Theme.size(1))
                HStack(spacing: Theme.size(8)) {
                    Spacer()
                    if setup.settled, setup.needsAttention(machines) {
                        ActionButton(title: "Try Again", key: nil, prominent: false, id: "setup.tryAgain") {
                            setup.reopen(machines: machines)
                        }
                    }
                    ActionButton(title: "Done", key: nil, prominent: true, id: "setup.done") { dismiss() }
                        .keyboardShortcut(.defaultAction)
                }
                // Its buttons end on the content's edge.
                .padding(.horizontal, Theme.size(24))
                .frame(height: Theme.size(52))
            }
        }
        .frame(width: Theme.size(560))
        .background(Theme.sheet)
        // The agents' rows are this Mac's service's answer: asked for once its link is up, while the checklist is open.
        .task(id: machines.startContexts.map(\.id)) { setup.thisMacContext(in: machines)?.load() }
    }

    /// A row's answer: a word beside its name, or, for a row that isn't ready, its sentence under it. An agent's
    /// missing row is amber only while no agent can start (`SetupAttention.agentLacking`); one agent is enough.
    private func row(_ title: String, _ state: Setup.Row, id: String, agent: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: Theme.size(5)) {
            HStack(alignment: .firstTextBaseline, spacing: Theme.size(10)) {
                mark(
                    state, id: id,
                    lacking: !agent
                        || SetupAttention.agentLacking(
                            missing: state.isMissing, serviceMissing: setup.service.isMissing,
                            agentsMissing: StartAgent.allCases.map { setup.agent($0, in: machines).isMissing }))
                Text(title).font(Theme.ui(12.5, .medium)).foregroundStyle(Theme.text)
                Spacer(minLength: Theme.size(12))
                if !state.isMissing {
                    Text(detail(state)).font(Theme.ui(12)).foregroundStyle(Theme.text2).lineLimit(1)
                }
            }
            if state.isMissing {
                Text(detail(state))
                    .font(Theme.ui(11.5))
                    .foregroundStyle(Theme.text2)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, Theme.size(24))
            }
        }
        .padding(.horizontal, Theme.rowInset)
        .padding(.vertical, Theme.size(11))
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.hairline).frame(height: Theme.size(1)) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(id)
    }

    /// CodeConnect in a new Terminal window: set up only when the person chooses Set up.
    @ViewBuilder private var commandLine: some View {
        VStack(alignment: .leading, spacing: Theme.size(5)) {
            HStack(alignment: .firstTextBaseline, spacing: Theme.size(10)) {
                mark(setup.commandLine, id: "setup.commandLine")
                Text("Use CodeConnect from Terminal").font(Theme.ui(12.5, .medium)).foregroundStyle(Theme.text)
                Spacer(minLength: Theme.size(12))
                if !setup.commandLine.isMissing {
                    Text(detail(setup.commandLine)).font(Theme.ui(12)).foregroundStyle(Theme.text2)
                }
            }
            // A row that needs the person says why under its name, as every row above does.
            if setup.commandLine.isMissing {
                Text(detail(setup.commandLine))
                    .font(Theme.ui(11.5))
                    .foregroundStyle(Theme.text2)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, Theme.size(24))
            }
            if case .missing = setup.commandLine, let installer = setup.installer {
                HStack(alignment: .firstTextBaseline, spacing: Theme.size(10)) {
                    Text("Set up puts the codeconnect command on the PATH of new Terminal windows.")
                        .font(Theme.ui(11.5)).foregroundStyle(Theme.text3)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    ActionButton(title: "Set up", key: nil, prominent: false, id: "setup.setUp") { setup.addPathBlock() }
                        .help("Adds to ~/.zprofile: \(PathBlock.line(home: installer.home, bin: installer.bin))")
                }
                .padding(.leading, Theme.size(24))
            }
        }
        .padding(.horizontal, Theme.rowInset)
        .padding(.vertical, Theme.size(11))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("setup.commandLine")
    }

    /// Grey but for a row the computer lacks: an i for an agent on offer, as the Tailscale note draws one.
    private func mark(_ state: Setup.Row, id: String, lacking: Bool = true) -> some View {
        Group {
            switch state {
            case .checking: Image(systemName: "circle.dotted").foregroundStyle(Theme.text3)
            case .ready: Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.text2)
            case .missing where !lacking: Image(systemName: "info.circle").foregroundStyle(Theme.text3)
            case .missing: Image(systemName: "exclamationmark.circle.fill").foregroundStyle(Theme.amber)
            }
        }
        .font(.system(size: Theme.size(12)))
        .frame(width: Theme.size(14))
        // The row's state, in the same words on every row.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(word(state))
        .accessibilityIdentifier("\(id).state")
    }

    private func word(_ state: Setup.Row) -> String {
        switch state {
        case .checking: "Checking"
        case .ready: "Ready"
        case .missing: "Not ready"
        }
    }

    private func detail(_ state: Setup.Row) -> String {
        switch state {
        case .checking: "Checking…"
        case .ready(let text), .missing(let text): text
        }
    }
}
