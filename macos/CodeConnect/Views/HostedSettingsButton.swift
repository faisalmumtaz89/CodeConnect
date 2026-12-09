import AppKit
import CodeConnectKit
import SwiftUI

/// Which of a run's settings panels is open: the model's (its models and efforts), the mode's, or "⋯" (Compact and
/// Clear).
enum SettingsPanel {
    case model, mode, more
}

/// A Claude or Codex run started from the app: its settings as the reply box's controls, built from the run's own menus
/// (Kit's `HostedSettings`). The model button, with the run's agent mark and the setting's name, opens the model picker
/// (`ModelPickerCard`) over every agent's models, the run's own agent chosen on its rail, and the selected model's
/// efforts as one row of segments. A model of another agent starts a new session with it. The mode button names the run's mode at all
/// times, a mode the menu marks `confirm` (one that lets the agent work without asking) in red; its list draws such a
/// mode in red and asks first in the reply box's confirmation. On a Claude run "⋯" holds Compact and
/// Clear, which type Claude Code's commands; a Codex run takes neither and has no "⋯". One panel is open at a time,
/// above the controls, its leading edge on the button that opened it and inside the reply box's content (`PanelPlace`);
/// Esc or a click anywhere else closes it. The checks follow the run's facts, never a guess between a click and its
/// answer; while one of its calls is in flight every control is disabled and a small spinner
/// stands in the model button's chevron, and what became of the call is the reply box's note line.
struct HostedSettingsButton: View {
    let model: AppModel
    let key: String
    let agent: AgentKind
    let settings: HostedSettings
    /// Why the controls are disabled, for their tooltips; `nil` when they work.
    let blocked: String?
    @Binding var open: SettingsPanel?
    /// A setting was chosen: the `/model` or `/effort` that opened the list has been answered.
    let chose: () -> Void
    let compact: () -> Void
    let clear: () -> Void
    /// A mode the menu marks `confirm` was chosen: nothing is sent until the reply box's confirmation is.
    let confirmMode: (MenuMode) -> Void
    /// The reply box's content, in these controls' coordinates: no panel reaches past its sides. Empty until measured.
    let box: CGRect

    /// Each control's leading edge, in these controls' coordinates, where its panel starts.
    @State private var leading: [SettingsPanel: CGFloat] = [:]
    private nonisolated static let space = "hosted.controls"
    @Environment(\.startsNewSession) private var startsNewSession
    #if DEBUG
        /// The effort a prototype's control last chose, which the run's own fact catches up with.
        @State private var pendingEffort: String?
    #endif

    /// The run's agent as a start names it, and this computer as a start sees it.
    private var runAgent: StartAgent? { StartAgent(rawValue: agent.rawValue) }
    private var context: StartContext { StartContext(model: model) }

    private var name: String { settings.modelDisplay.isEmpty ? "Model" : settings.modelDisplay }
    /// The effort in use beside the model, by Kit's one rule (`RunSettings.effortName`).
    private var effort: String? { model.shownSummary(for: key).flatMap(RunSettings.effortName) }

    var body: some View {
        BarLayout(spacing: Theme.size(6)) {
            // Short of room, the model's words cut before the mode's.
            modelButton.yields(0)
            if !settings.modes.isEmpty { modeButton.yields(1) }
            if agent == .claude
                || (agent.isAcp && agent.compactCommand(using: model.daemonProfile.descriptor(for: agent)) != nil)
            { moreButton }
        }
        .coordinateSpace(.named(Self.space))
        .overlay(alignment: .bottomLeading) {
            if let open {
                panel(open)
                    .openPanel()
                    // Clear of the bar's chips by the panels' one gap.
                    .offset(x: placed(open).x, y: -(InputBoxMetrics.reply.chipHeight + Theme.panelGap))
            }
        }
        .closesPanel(Binding(get: { open != nil }, set: { if !$0 { open = nil } }))
        // The run's menus went away (it ended, or its link is down): nothing of them stays open.
        .onDisappear { open = nil }
        // The model picker offers every agent this computer lists, which it is asked for each time (`StartContext.load`).
        .onChange(of: open) { _, panel in if panel == .model { context.load() } }
    }

    // MARK: The controls

    private var modelButton: some View {
        control(
            .model, id: "session.composer.commands", label: effort.map { "\(name), \($0) effort" } ?? name,
            help: "Model and effort: " + (effort.map { "\(name) · \($0)" } ?? name)
        ) {
            HStack(spacing: Theme.size(5)) {
                AgentMark(agent: agent, iconSize: 9)
                // The agent's own report of the model (an id) in code type; a menu row's label in the app's.
                Text(name).font(settings.modelDisplayReported ? Theme.mono(11.5) : InputBoxChip.font)
                    .foregroundStyle(Theme.text)
                    .fadingLine()
                if let effort { Text("· \(effort)").foregroundStyle(Theme.text2).fixedSize() }
                if settings.inFlight {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                } else {
                    chevron
                }
            }
        }
    }

    /// The run's mode as its fact names it, "Permission mode" when the fact names none of the listed modes.
    private var modeButton: some View {
        let label = settings.selectedMode?.label ?? RunSettingWords.permissionMode
        return control(
            .mode, id: "session.composer.modes", label: label, help: "\(RunSettingWords.permissionMode): \(label)"
        ) {
            HStack(spacing: Theme.size(5)) {
                Text(label).foregroundStyle(settings.selectedMode?.confirm == true ? Theme.red : Theme.text)
                    .fadingLine()
                chevron
            }
        }
    }

    private var moreButton: some View {
        control(
            .more, id: "session.composer.more", label: "More",
            help: agent == .claude ? RunSettingWords.compactOrClear : RunSettingWords.compactOnly
        ) {
            Image(systemName: "ellipsis").font(.system(size: Theme.size(9), weight: .semibold))
                .frame(width: Theme.size(11))
        }
    }

    private var chevron: some View {
        Image(systemName: "chevron.down").font(.system(size: Theme.size(8), weight: .semibold))
    }

    /// One control of the reply box's bar, which opens its panel.
    private func control<Label: View>(
        _ which: SettingsPanel, id: String, label: String, help: String, @ViewBuilder content: () -> Label
    ) -> some View {
        let isOpen = open == which
        return Button {
            open = isOpen ? nil : which
        } label: {
            content()
                .font(InputBoxChip.font)
                .foregroundStyle(Theme.text2)
                .inputBoxChip(open: false, side: which == .more ? Theme.size(6) : nil)
        }
        .buttonStyle(.hover(radius: Theme.size(8), id: id))
        .help(blocked ?? help)
        .accessibilityLabel(label)
        .accessibilityIdentifier(id)
        .accessibilityValue(isOpen ? "open" : "closed")
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(Self.space)).minX } action: { leading[which] = $0 }
    }

    // MARK: The panels

    @ViewBuilder
    private func panel(_ which: SettingsPanel) -> some View {
        switch which {
        case .model: modelPanel
        case .mode: card(.mode) { modeRows }
        case .more:
            card(.more) {
                PanelItem(index: 0, title: "Compact", symbol: PanelSymbol.compact, id: "session.composer.compact") {
                    open = nil
                    compact()
                }
                // agy has no clear: Antigravity's "…" holds Compact alone.
                if agent == .claude {
                    PanelItem(
                        index: 1, title: "Clear", symbol: PanelSymbol.clear, destructive: true,
                        id: "session.composer.clear"
                    ) {
                        open = nil
                        clear()
                    }
                }
            }
        }
    }

    /// The model picker over every agent's models, the run's own first, then the selected model's efforts.
    @ViewBuilder
    private var modelPanel: some View {
        if let own = runAgent {
            ModelPickerCard(
                choices: settings.models.map { StartModelChoice(running: own, model: $0) }
                    + context.modelChoices.filter { $0.agent != own },
                chosen: { $0.agent == own && $0.model == settings.selectedModel?.value },
                startsNew: { $0 != own },
                id: {
                    $0.agent == own
                        ? "session.composer.model.\($0.model ?? "default")"
                        : "session.composer.model.\($0.agent.rawValue).\($0.isDefault ? "default" : $0.model ?? "default")"
                },
                width: placed(.model).width, most: Theme.size(360), choose: pickModel, close: { open = nil }
            ) { first in
                effortFooter(first)
            }
            .disabled(settings.inFlight)
        }
    }

    /// Under the model list, the selected model's efforts: today's row of segments, or with `-CC_EFFORT_OPTION` a
    /// prototype (`EffortControl`), which keeps the panel open as a level is chosen.
    @ViewBuilder
    private func effortFooter(_ first: Int) -> some View {
        #if DEBUG
            if EffortOption.current != 0 {
                EffortControl(
                    levels: settings.efforts.map { EffortLevel(value: $0.value, label: $0.label) },
                    chosen: pendingEffort ?? settings.selectedEffort?.value,
                    isDefault: pendingEffort == nil && (settings.selectedEffort == nil || settings.effortIsDefault),
                    firstRow: first
                ) { value in
                    pendingEffort = value
                    Task { _ = await model.setEffort(for: key, effortValue: value) }
                }
            } else {
                todaysEfforts(first)
            }
        #else
            todaysEfforts(first)
        #endif
    }

    @ViewBuilder
    private func todaysEfforts(_ first: Int) -> some View {
        if !settings.efforts.isEmpty {
            divider
            header(settings.selectedEffort == nil || settings.effortIsDefault ? "Effort · Default" : "Effort")
            efforts(from: first)
        }
    }

    /// A model of the run's own agent is set on the run; another agent's starts a new session with it.
    private func pickModel(_ choice: StartModelChoice) {
        if let value = choice.model, choice.agent == runAgent {
            choose { _ = await model.setModel(for: key, modelValue: value) }
        } else {
            open = nil
            startsNewSession(choice, on: context.id)
        }
    }

    /// The selected model's efforts as one row of segments, the selected one filled; to the keys, the rows after the
    /// picker's `first` rows, left to right.
    private func efforts(from first: Int) -> some View {
        SegmentedTrack(
            options: settings.efforts, chosen: settings.selectedEffort, fill: Theme.palette.effortTrackFill,
            firstPanelRow: first,
            id: { "session.composer.effort.\($0.value)" },
            offers: settings.offers,
            choose: { effort in choose { _ = await model.setEffort(for: key, effortValue: effort.value) } },
            radius: Theme.size(6), spacing: 0, border: nil
        ) { effort, chosen in
            Text(effort.label).font(Theme.ui(11.5, chosen ? .medium : .regular)).fadingLine()
                .foregroundStyle(chosen ? Theme.text : Theme.text3)
                .padding(.horizontal, Theme.size(5))
                .frame(minHeight: Theme.size(22))
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Effort")
        .padding(.horizontal, Theme.size(6))
        .padding(.top, Theme.size(4))
        .padding(.bottom, Theme.size(5))
    }

    private var modeRows: some View {
        ForEach(Array(settings.modes.enumerated()), id: \.element.value) { index, mode in
            if mode.confirm, index > 0, !settings.modes[index - 1].confirm { divider }
            row(index, mode.label, marked: mode == settings.selectedMode,
                id: "session.composer.mode.\(mode.value)", asksFirst: mode.confirm) {
                if mode.confirm {
                    confirmMode(mode)
                } else {
                    _ = await model.setMode(for: key, modeValue: mode.value)
                }
            }
        }
    }

    /// Where `which`'s panel stands, and how wide it is: at most its own width, inside the box.
    private func placed(_ which: SettingsPanel) -> (x: CGFloat, width: CGFloat) {
        let widest: CGFloat =
            switch which {
            case .model: ModelPickerMetrics.width
            case .mode: 220
            case .more: 180
            }
        return PanelPlace.place(widest: widest, leading: leading[which] ?? 0, box: box)
    }

    /// `which`'s panel: the menus' one card (`menuCard`).
    private func card<Content: View>(_ which: SettingsPanel, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 0) { content() }
            .disabled(settings.inFlight)
            .frame(width: placed(which).width - 2 * (MenuMetrics.inset + 1))
            .fixedSize(horizontal: false, vertical: true)
            .padding(1)
            .menuCard()
            // The card takes every click inside it: one on a disabled row, a header or a gap does nothing, rather
            // than reaching the reply box or the conversation under it.
            .contentShape(RoundedRectangle(cornerRadius: MenuMetrics.cardRadius))
            .onTapGesture {}
    }

    private func header(_ text: String) -> some View {
        MenuHeader(text: text)
    }

    private var divider: some View {
        MenuDivider().padding(.vertical, Theme.size(5))
    }

    /// The panel closes and Kit sends the choice, one call at a time; one that asks first answers the draft that
    /// opened the list only once it is confirmed.
    private func choose(asksFirst: Bool = false, _ set: @escaping () async -> Void) {
        open = nil
        if !asksFirst { chose() }
        Task { await set() }
    }

    /// Choice `index` of its panel. The checked one is the run's fact already: drawn in full with its check, never lit or
    /// reached by the keys, and a click on it only closes the panel. One that asks first (`asksFirst`) is drawn in red, as
    /// every act that asks is.
    private func row(
        _ index: Int, _ title: String, marked: Bool, id: String, asksFirst: Bool = false,
        set: @escaping () async -> Void
    ) -> some View {
        let act = { if marked { open = nil } else { choose(asksFirst: asksFirst, set) } }
        return Button(action: act) {
            rowLabel(title, marked: marked, red: asksFirst)
        }
        .buttonStyle(.panelRow)
        .panelRow(index, id: id, choosable: !marked, gap: index > 0 && !asksFirst ? MenuMetrics.rowGap : 0, choose: act)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(id)
        .accessibilityAddTraits(marked ? .isSelected : [])
    }

    private func rowLabel(_ title: String, marked: Bool, red: Bool) -> some View {
        MenuRow(chosen: marked) {
            Text(title).font(Theme.ui(12.5))
                .foregroundStyle(settings.inFlight ? Theme.text3 : red ? Theme.red : Theme.text)
                .fadingLine()
                .layoutPriority(1)
        }
    }
}

/// A Claude or Codex run started from the app that offers no menus (its link is down, it has ended or is starting, or
/// its computer's CodeConnect is older): no list, the run's agent mark and its model, by its menu's name when the
/// daemon gives one, else as the run's fact names it.
struct ModelFactLabel: View {
    let agent: AgentKind
    let fact: RunModelName?
    /// The effort the agent named, if it named one (`RunSettings.effortName`).
    let effort: String?

    var body: some View {
        HStack(spacing: Theme.size(5)) {
            AgentMark(agent: agent, iconSize: 9)
            // By its menu's name, or as the run reported it in code type; "Model" while it has reported none.
            Text(fact?.text ?? "Model").font(fact?.reported == true ? Theme.mono(11.5) : InputBoxChip.font)
                .foregroundStyle(Theme.text)
                .fadingLine()
            if let effort { Text("· \(effort)").foregroundStyle(Theme.text2).fixedSize() }
        }
        .font(InputBoxChip.font)
        .inputBoxChip(open: false)
        .help(effort.map { "\(fact?.text ?? "Model") · \($0)" } ?? fact?.text ?? "Model")
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("session.composer.model")
    }
}

extension SettingOutcome.Tone {
    /// A setting's answer on the reply box's note line, drawn as its other notes are: a change from the next message
    /// with the info mark.
    var composeTone: ComposeProse.Tone {
        switch self {
        case .success: .success
        case .neutral: .info
        case .warning: .warning
        }
    }
}

/// A model's description beside its label in a model menu (the reply box's and Start's): the agent's own words as
/// sent, quieter, on the label's line, cut at the end.
struct ModelDetail: View {
    let text: String
    var size: CGFloat = 12

    var body: some View {
        Text(text).font(Theme.ui(size)).foregroundStyle(Theme.text3).fadingLine()
    }
}
