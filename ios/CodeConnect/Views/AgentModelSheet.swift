import CodeConnectKit
import SwiftUI

/// **The effort control at the foot of `AgentModelSheet`**, as the Mac's pills take it (`EffortPills`): the levels of the
/// model in force from the weakest to the strongest, the one marked, and what choosing one does. Default stands for the
/// agent's own level and is marked while no level is.
struct EffortSetting {
    let levels: [EffortChoice]
    /// The level marked; nil while the effort is the agent's own default, which Default stands for.
    let marked: String?
    /// The words of Default: it names the level the model starts at where its agent names one.
    let defaultLabel: String
    /// Choosing Default, or nil where it cannot be chosen: a running agent whose computer has no way back to it.
    let chooseDefault: (() -> Void)?
    let choose: (EffortChoice) -> Void
}

/// **The permission control at the foot of `AgentModelSheet`**: the modes the agent offers in its own words, the one in
/// force, and what choosing one does. A mode that lets the agent work without asking is drawn in red.
struct PermissionSetting {
    let modes: [MenuMode]
    /// The value of the mode chosen or stated; nil while none is, when the agent runs in the first of its `modes`: its
    /// own starting mode, the asking default (`RunSettings.standingMode`), which the row then names and checks.
    let selected: String?
    let choose: (MenuMode) -> Void
    /// A run that plans while its mode reads another (`HostedSettings.planMark`): "Plan" is marked beside the mode.
    var planMark = false

    /// The mode in force: the one chosen or stated, else the first the agent lists.
    var current: MenuMode? { modes.first { $0.value == selected } ?? modes.first }
}

struct WarningLine: View {
    let text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: CC.space.xs) {
            CCIcon("warning", size: 13, weight: .semibold, relativeTo: .footnote)
                .foregroundStyle(CC.color.warning)
            Text(text)
                .ccType(CC.type.footnote)
                .foregroundStyle(CC.text.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, CC.space.md)
        .padding(.vertical, CC.space.sm)
        .accessibilityElement(children: .combine)
    }
}

/// **"Agent and model", one sheet for a start and for a session**: a search and a chip for All and each provider on top,
/// one plain list of every model grouped by its agent, a row that adds an account when an agent is signed out, and the
/// Effort row at the foot, which opens the system menu of the levels the model in force lists: Default first, then the
/// weakest to the strongest (`EffortScale`). Its Permission row stands under it, a menu of the same kind, where the
/// agent in force lists modes.
///
/// `choices` are every model on offer, each agent's in its own order; `chosen` is the one in force. Choosing a model is
/// the caller's: a start moves on, a session sets it or starts another agent's.
struct AgentModelSheet: View {
    let choices: [StartModelChoice]
    let chosen: StartModelChoice?
    let effort: EffortSetting
    /// The agents signed out here that an account can be added for, and what adding one does.
    var addable: [StartAgent] = []
    var addAccount: (StartAgent) -> Void = { _ in }
    /// What stands at the end of an agent's heading.
    var note: (StartAgent) -> String? = { _ in nil }
    /// Why an agent of the computer's can't start, in its own words, under the models.
    var notices: [StartContext.AgentNotice] = []
    /// Why the list is empty when nothing is typed.
    let emptyWords: String
    let choose: (StartModelChoice) -> Void
    /// The Permission row; nil where the agent in force lists no modes.
    var permission: PermissionSetting?

    @State private var query = ""
    /// The provider the list is narrowed to; nil is All.
    @State private var provider: StartAgent?

    private var agents: [StartAgent] { ModelFilter.groups(choices, query: "").map(\.agent) }
    private var found: [ModelMatches] { ModelFilter.groups(choices, query: query) }
    private var typed: String { query.trimmingCharacters(in: .whitespaces) }
    private var selected: StartAgent? { found.contains { $0.agent == provider } ? provider : nil }
    private var groups: [ModelMatches] {
        guard let selected else { return found }
        return found.filter { $0.agent == selected }
    }
    private func count(_ agent: StartAgent) -> Int { found.first { $0.agent == agent }?.choices.count ?? 0 }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: CC.space.sm) {
                searchField
                chips
            }
            .padding(.horizontal, CC.space.md)
            .padding(.bottom, CC.space.sm)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if groups.isEmpty { empty }
                    ForEach(groups, id: \.agent) { group in
                        heading(group.agent)
                        ForEach(group.choices, id: \.self) { choice in
                            row(choice, last: choice == group.choices.last)
                        }
                    }
                    ForEach(notices, id: \.agent) { WarningLine(text: $0.sentence) }
                    if !addable.isEmpty { addAccountRow }
                }
                // A provider chosen starts the list again from its top.
                .id(selected?.rawValue ?? "all")
                .padding(.bottom, CC.space.md)
            }
            .scrollDismissesKeyboard(.interactively)
            .scrollBounceBehavior(.basedOnSize)
            foot
        }
    }

    // MARK: Search and chips

    private var searchField: some View {
        HStack(spacing: CC.space.xs) {
            CCIcon("magnifying-glass", size: 18).foregroundStyle(CC.text.tertiary)
            TextField("", text: $query, prompt: Text("Search models").foregroundStyle(CC.text.placeholder))
                .ccType(CC.type.body)
                .foregroundStyle(CC.text.primary)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .accessibilityIdentifier("agent-model-search")
            if !query.isEmpty {
                Button { query = "" } label: {
                    CCIcon("x-circle-fill", size: 16).foregroundStyle(CC.text.tertiary).ccHitTarget()
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear")
            }
        }
        .padding(.leading, CC.space.sm)
        .frame(minHeight: CC.size.controlMd)
        .ccSurface(fill: CC.color.surface, radius: CC.radius.lg, border: CC.color.border)
    }

    private var chips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: CC.space.xs) {
                chip(nil)
                ForEach(agents) { chip($0) }
            }
        }
        .scrollClipDisabled()
    }

    private func chip(_ agent: StartAgent?) -> some View {
        let isOn = selected == agent
        let shown = agent.map(count) ?? found.reduce(0) { $0 + $1.choices.count }
        return Button {
            CCHaptic.light.fire()
            provider = agent
        } label: {
            HStack(spacing: 6) {
                if let agent {
                    AgentIcon(AgentKind(agent), size: 13)
                } else {
                    Image(systemName: "square.grid.2x2").font(.system(size: 12, weight: .medium)).accessibilityHidden(true)
                }
                Text(agent?.shortName ?? "All").ccType(CC.type.footnote).fontWeight(.medium)
                Text("\(shown)").ccType(CC.type.footnote).foregroundStyle(CC.text.tertiary)
            }
            .foregroundStyle(isOn ? CC.text.primary : CC.text.secondary)
            .padding(.horizontal, CC.space.sm)
            .frame(minHeight: CC.size.chip)
            .background(isOn ? Color.white.opacity(0.12) : Color.white.opacity(0.05), in: Capsule())
            .overlay(Capsule().strokeBorder(isOn ? Color.white.opacity(0.25) : .clear))
            .fixedSize()
            .ccHitTarget(minWidth: 0)
        }
        .buttonStyle(.plain)
        .disabled(shown == 0 && !isOn)
        .accessibilityLabel(agent?.displayName ?? "All providers")
        .accessibilityAddTraits(isOn ? .isSelected : [])
        .accessibilityIdentifier("agent-model-provider-\(agent?.rawValue ?? "all")")
    }

    // MARK: List

    private var empty: some View {
        Text(typed.isEmpty ? emptyWords : "No model matches “\(typed)”.")
            .ccType(CC.type.footnote)
            .foregroundStyle(CC.text.tertiary)
            .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
            .padding(.horizontal, CC.space.md)
    }

    @ViewBuilder private func heading(_ agent: StartAgent) -> some View {
        HStack(spacing: 6) {
            AgentIcon(AgentKind(agent), size: 13)
            Text(agent.displayName).ccType(CC.type.footnote)
            Spacer(minLength: CC.space.sm)
            if let note = note(agent) { Text(note).ccType(CC.type.footnote) }
        }
        .foregroundStyle(CC.text.tertiary)
        .padding(.horizontal, CC.space.md)
        .padding(.top, CC.space.sm)
        .padding(.bottom, CC.space.xs)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
        if let warning = agent.runsWithoutAsking { WarningLine(text: warning) }
    }

    private func subtitle(_ choice: StartModelChoice) -> String {
        choice.rowDetail ?? choice.model ?? ""
    }

    private func row(_ choice: StartModelChoice, last: Bool) -> some View {
        let isChosen = chosen == choice
        return Button { choose(choice) } label: {
            HStack(spacing: CC.space.sm) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(choice.label).ccType(CC.type.callout).foregroundStyle(CC.text.primary).ccFade()
                    Text(subtitle(choice)).ccType(CC.type.footnote).foregroundStyle(CC.text.tertiary).ccFade()
                }
                Spacer(minLength: 0)
                if isChosen {
                    Image(systemName: "checkmark").font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(CC.text.primary)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, CC.space.md)
            .padding(.vertical, CC.space.xs)
            .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay(alignment: .bottom) {
            if !last { Rectangle().fill(Color.white.opacity(0.08)).frame(height: 1).padding(.leading, CC.space.md) }
        }
        .accessibilityAddTraits(isChosen ? .isSelected : [])
        .accessibilityIdentifier("agent-model-row-\(choice.agent.rawValue)-\(choice.model ?? "default")")
    }

    /// One row at the bottom of the list: the one signed-out agent's account is added by a tap, several by a menu of them.
    @ViewBuilder private var addAccountRow: some View {
        let label = HStack(spacing: CC.space.sm) {
            Image(systemName: "plus").font(.system(size: 14, weight: .semibold)).accessibilityHidden(true)
            Text("Add an account").ccType(CC.type.callout)
            Spacer(minLength: 0)
        }
        .foregroundStyle(CC.text.primary)
        .padding(.horizontal, CC.space.md)
        .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
        .contentShape(Rectangle())
        if let only = addable.first, addable.count == 1 {
            Button { addAccount(only) } label: { label }
                .buttonStyle(.plain)
                .accessibilityIdentifier("agent-model-add-account")
        } else {
            Menu {
                ForEach(addable) { agent in
                    Button(agent.displayName) { addAccount(agent) }
                        .accessibilityIdentifier("agent-model-add-account-\(agent.rawValue)")
                }
            } label: { label }
                .accessibilityIdentifier("agent-model-add-account")
        }
    }

    // MARK: Foot

    private var foot: some View {
        VStack(spacing: 0) {
            CCHairline()
            effortRow
            if let permission { permissionRow(permission) }
        }
    }

    private var effortRow: some View {
        VStack(spacing: 0) {
            if effort.levels.isEmpty {
                HStack {
                    Text("Effort").ccType(CC.type.callout).foregroundStyle(CC.text.tertiary)
                    Spacer()
                    Text("No effort levels").ccType(CC.type.footnote).foregroundStyle(CC.text.tertiary)
                }
                .padding(.horizontal, CC.space.md)
                .frame(minHeight: 56)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("agent-model-effort")
            } else {
                effortMenu(EffortScale(effort.levels))
            }
        }
    }

    private func effortMenu(_ scale: EffortScale) -> some View {
        let shown = scale.steps.first { $0.value == effort.marked }?.label ?? effort.defaultLabel
        return Menu {
            Button {
                if effort.marked != nil { effort.chooseDefault?() }
            } label: {
                if effort.marked == nil {
                    Label(effort.defaultLabel, systemImage: "checkmark")
                } else {
                    Text(effort.defaultLabel)
                }
            }
            .disabled(effort.chooseDefault == nil)
            .accessibilityIdentifier("agent-model-level-default")
            Divider()
            ForEach(scale.steps, id: \.value) { level($0) }
        } label: {
            HStack(spacing: CC.space.xs) {
                Text("Effort").ccType(CC.type.callout).foregroundStyle(CC.text.primary)
                Spacer()
                Text(shown).ccType(CC.type.callout).foregroundStyle(CC.text.secondary)
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(CC.text.tertiary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, CC.space.md)
            .frame(minHeight: 56)
            .contentShape(Rectangle())
        }
        // Opening upward from the foot, the menu would list the first level nearest the row: the levels read top down.
        .menuOrder(.fixed)
        .accessibilityLabel("Effort")
        .accessibilityValue(shown)
        .accessibilityIdentifier("agent-model-effort")
    }

    private func permissionRow(_ setting: PermissionSetting) -> some View {
        let current = setting.current
        let shown = current?.label ?? ""
        return Menu {
            ForEach(setting.modes, id: \.value) { mode in
                Button(role: mode.confirm ? .destructive : nil) {
                    // The mode in force is chosen again when the run plans under it: that leaves Plan.
                    if mode.value != current?.value || setting.planMark { setting.choose(mode) }
                } label: {
                    if mode.value == current?.value {
                        Label(mode.label, systemImage: "checkmark")
                    } else {
                        Text(mode.label)
                    }
                }
                .accessibilityIdentifier("agent-model-mode-\(mode.value)")
            }
        } label: {
            HStack(spacing: CC.space.xs) {
                Text("Permission").ccType(CC.type.callout).foregroundStyle(CC.text.primary)
                Spacer()
                Text(shown).ccType(CC.type.callout)
                    .foregroundStyle(current?.confirm == true ? CC.color.danger : CC.text.secondary)
                if setting.planMark {
                    PlanMark()
                }
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(CC.text.tertiary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, CC.space.md)
            .frame(minHeight: 56)
            .contentShape(Rectangle())
        }
        .menuOrder(.fixed)
        .accessibilityLabel("Permission")
        .accessibilityValue(setting.planMark ? "\(shown), \(RunSettingWords.planMark)" : shown)
        .accessibilityIdentifier("agent-model-permission")
    }

    private func level(_ level: EffortChoice) -> some View {
        Button {
            if level.value != effort.marked { effort.choose(level) }
        } label: {
            if level.value == effort.marked {
                Label(level.label, systemImage: "checkmark")
            } else {
                Text(level.label)
            }
        }
        .accessibilityIdentifier("agent-model-level-\(level.value)")
    }
}

struct PlanMark: View {
    var body: some View {
        Text(RunSettingWords.planMark).ccType(CC.type.footnote)
            .foregroundStyle(CC.text.secondary)
            .padding(.horizontal, CC.space.xs)
            .overlay(Capsule().strokeBorder(CC.color.border, lineWidth: CC.stroke.hairline))
            .accessibilityHidden(true)
    }
}
