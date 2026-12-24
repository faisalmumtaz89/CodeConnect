import CodeConnectKit
import SwiftUI

/// The model button on the bar, and its menu: the model picker (`ModelPickerCard`) over every agent's models,
/// opening upward over the form from the button's leading edge. What each agent holds and every word the app adds are
/// Kit's (`StartContext.models`); a model's label is the agent's own name for it, shown as sent.
struct ModelButton: View {
    let context: StartContext
    let pick: StartModelChoice?
    /// The start goes to a sandbox, whose agent picks its own default: the menu is the sandbox's (`StartContext.models`).
    let inSandbox: Bool
    /// The effort chosen for the model held; nil starts at the agent's own default.
    let effort: String?
    @Binding var open: Bool
    let choose: (StartModelChoice) -> Void
    /// The effort chosen for the model held; nil is Default, which sends none.
    let chooseEffort: (String?) -> Void

    @Environment(\.startBox) private var startBox
    /// The button, in `StartForm.space`.
    @State private var chip: CGRect = .zero
    /// The effort footer of the open picker, which stands under the field and the list within the height they are given.
    @State private var footerHeight: CGFloat = 0
    /// The menu, the picker's width or the box's, from the button's leading edge and inside the box.
    private var placed: (x: CGFloat, width: CGFloat) {
        PanelPlace.place(widest: ModelPickerMetrics.width, leading: chip.minX, box: startBox)
    }

    private var checking: Bool { context.startAgents.contains { context.models($0) == .checking } }

    var body: some View {
        Button {
            open.toggle()
        } label: {
            HStack(spacing: Theme.size(5)) {
                if let pick { AgentMark(agent: AgentKind(pick.agent), diameter: 16) }
                Text(name).foregroundStyle(pick == nil ? Theme.text3 : Theme.text).fadingLine()
                if let effortLabel { Text("· \(effortLabel)").fixedSize() }
                StartGlyph.chevron
            }
            .font(InputBoxChip.font)
            .foregroundStyle(pick == nil ? Theme.text3 : Theme.text2)
            .inputBoxChip(open: open, bordered: true)
        }
        .buttonStyle(.hover(radius: InputBoxMetrics.start.chipRadius, fades: checking || context.modelChoices.isEmpty, id: "start.model"))
        .help(label)
        .accessibilityLabel(label)
        // Nothing to choose while the computer is asked, or when no agent can start here (the form says why).
        .disabled(checking || context.modelChoices.isEmpty)
        .accessibilityIdentifier("start.model")
        .accessibilityValue(open ? "open" : "closed")
        // Above the button, clear of it by the panels' one gap.
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(StartForm.space)) } action: { chip = $0 }
        .overlay(alignment: .bottomLeading) {
            if open { menu.openPanel().offset(x: placed.x - chip.minX, y: -(InputBoxMetrics.start.chipHeight + Theme.panelGap)) }
        }
        .closesPanel($open)
    }

    /// The model held, or why there is none.
    private var name: String { checking ? StartContext.checkingTitle : pick.map(context.title) ?? StartContext.noAgentTitle }
    private var effortLabel: String? { checking ? nil : pick?.listed(effort).map { EffortChoice($0).label } }
    private var label: String { effortLabel.map { "\(name) · \($0)" } ?? name }

    /// The picker, as tall as what fits above the composer, up to 360 pt.
    private var menu: some View {
        ModelPickerCard(
            choices: context.modelChoices(inSandbox: inSandbox), chosen: { $0 == pick },
            id: { "start.model.\($0.agent.rawValue).\($0.isDefault ? "default" : $0.model ?? "default")" },
            width: placed.width,
            // Its top 8 pt inside the pane (before the button is measured, its tallest), the card's inset round it and the
            // effort footer's height under the field and the list.
            most: chip.minY > 0
                ? min(Theme.size(360), chip.minY - Theme.panelGap - PanelPlace.margin - 2 * MenuMetrics.inset - footerHeight)
                : Theme.size(360),
            choose: { choice in
                choose(choice)
                open = false
            },
            close: { open = false }
        ) { first in
            if let pick, context.takesStartEffort {
                EffortPills(
                    levels: pick.efforts.map(EffortChoice.init), marked: pick.listed(effort),
                    defaultLabel: pick.defaultEffortLabel,
                    chooseDefault: {
                        chooseEffort(nil)
                        open = false
                    },
                    firstRow: first,
                    choose: { level in
                        chooseEffort(level.value)
                        open = false
                    }
                )
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { footerHeight = $0 }
                .onDisappear { footerHeight = 0 }
            }
        }
    }
}

/// The Start pane's model menu (31) as the Start ask draws it: a section an agent, each that offers its models or hasn't
/// answered yet, its models one row each, the panel's rows from 0 in the menu's order (`rows`), as a start in a sandbox
/// offers them when `inSandbox` (`StartContext.models`). `chosen` is the checked row; `detail` what stands beside a
/// row's label, the row's own words (`StartModelChoice.rowDetail`) unless the caller says.
struct StartModelSections: View {
    let context: StartContext
    var inSandbox = false
    let chosen: (StartModelChoice) -> Bool
    var detail: (StartModelChoice) -> String? = { $0.rowDetail }
    var detailSize: CGFloat = 11.5
    var isStartAsk = false
    let id: (StartModelChoice) -> String
    let choose: (StartModelChoice) -> Void

    /// The rows a choice can be, in the menu's order: each agent's that has its models.
    var rows: [StartModelChoice] {
        context.startAgents.flatMap { agent -> [StartModelChoice] in
            guard case .choices(let choices) = context.models(agent, inSandbox: inSandbox) else { return [] }
            return choices.filter { !isStartAsk || $0.model != nil || choices.count == 1 || chosen($0) }
        }
    }

    /// The agents the menu has a section for: each that offers its models, or hasn't answered yet.
    private var shownAgents: [StartAgent] {
        context.startAgents.filter {
            switch context.models($0) {
            case .checking, .choices: true
            case .missing, .signedOut: false
            }
        }
    }

    var body: some View {
        let order = rows
        VStack(alignment: .leading, spacing: 0) {
            // An agent that can't start here is left out (screen 31); the form says why under the folder where it
            // concerns the person (`AgentNotice`).
            ForEach(Array(shownAgents.enumerated()), id: \.element) { index, agent in
                if index > 0 { MenuDivider().padding(.vertical, Theme.size(5)) }
                MenuHeader(text: agent.displayName, agent: isStartAsk ? nil : AgentKind(agent))
                if let warning = agent.runsWithoutAsking { NoAskWarning(text: warning) }
                if context.models(agent) == .checking {
                    note(StartContext.checkingTitle)
                } else {
                    ForEach(order.filter { $0.agent == agent }, id: \.self) { choice in
                        row(choice, index: order.firstIndex(of: choice) ?? 0)
                    }
                }
            }
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(Theme.ui(12)).foregroundStyle(Theme.text3)
            .padding(.horizontal, Theme.size(12))
            .padding(.vertical, Theme.size(4))
            .fixedSize(horizontal: false, vertical: true)
    }

    /// The model's name, and its description beside it: the menu's row `index`.
    private func row(_ choice: StartModelChoice, index: Int) -> some View {
        let rowID = id(choice)
        let marked = chosen(choice)
        let select = { choose(choice) }
        return Button(action: select) {
            MenuRow(chosen: marked) {
                Text(choice.label).font(Theme.ui(12.5)).foregroundStyle(Theme.text).lineLimit(1).fixedSize()
                if let detail = detail(choice) {
                    ModelDetail(text: detail, size: detailSize)
                }
            }
        }
        .buttonStyle(.panelRow)
        .panelRow(index, id: rowID, choose: select)
        .accessibilityIdentifier(rowID)
        .accessibilityAddTraits(marked ? .isSelected : [])
    }
}

/// Under an agent's header, for an agent that runs commands without asking.
struct NoAskWarning: View {
    let text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.size(5)) {
            Image(systemName: "exclamationmark.triangle").font(.system(size: Theme.size(10.5))).foregroundStyle(Theme.amber)
                .accessibilityHidden(true)
            Text(text).font(Theme.ui(12)).foregroundStyle(Theme.text2)
        }
        .padding(.horizontal, Theme.size(12))
        .padding(.bottom, Theme.size(3))
        .accessibilityIdentifier("model.menu.no-ask")
    }
}
