import CodeConnectKit
import SwiftUI

/// The model button at the bar's end, and its menu: a section an agent, opening upward over the form with its trailing
/// edge on the button's (screen 31), as a menu at the window's edge does.
/// What each section holds and every word the app adds are Kit's (`StartContext.models`); a model's label is the
/// agent's own name for it, shown as sent.
struct ModelButton: View {
    let context: StartContext
    let pick: StartModelChoice?
    @Binding var open: Bool
    let choose: (StartModelChoice) -> Void

    @Environment(\.startBox) private var startBox
    /// The button, in `StartForm.space`.
    @State private var chip: CGRect = .zero
    /// Picker option 5's agent chip and whether its menu is open.
    @State private var agentChip: CGRect = .zero
    @State private var agentOpen = false
    /// The model picker drawn (`PickerOption`): 0 is the menu as it ships.
    private var option: Int { PickerOption.current }
    /// The menu, 340 pt (an option's own width) or the box's width, its trailing edge on the button's and inside the
    /// box; option 3's palette at the box's middle.
    private var placed: (x: CGFloat, width: CGFloat) {
        let widest = option == 0 ? Theme.size(340) : PickerLayout.width(option)
        let width = startBox.width > 0 ? min(widest, startBox.width) : widest
        if option == 3, startBox.width > 0 { return (startBox.midX - width / 2, width) }
        return (max(startBox.minX, chip.maxX - width), width)
    }

    private var checking: Bool { context.startAgents.contains { context.models($0) == .checking } }
    /// The most the menu stands: what fits above the composer, up to 360 pt.
    private var most: CGFloat {
        chip.minY > 0 ? min(Theme.size(360), chip.minY - Theme.panelGap - PanelPlace.margin) : Theme.size(360)
    }

    var body: some View {
        if option == 5 {
            HStack(spacing: InputBoxMetrics.start.barSpacing) {
                agentButton
                modelButton
            }
        } else {
            modelButton
        }
    }

    /// Picker option 5's agent chip: the chosen model's agent, and its menu of agents.
    private var agentButton: some View {
        let agent = pick.map { AgentKind($0.agent) }
        return Button {
            agentOpen.toggle()
        } label: {
            HStack(spacing: Theme.size(5)) {
                if let agent { AgentMark(agent: agent, diameter: 16) }
                Text(pick?.agent.displayName ?? StartContext.noAgentTitle).font(InputBoxChip.font).fadingLine()
                StartGlyph.chevron
            }
            .foregroundStyle(pick == nil ? Theme.text3 : Theme.text2)
            .inputBoxChip(open: agentOpen, bordered: true)
        }
        .buttonStyle(.hover(radius: InputBoxMetrics.start.chipRadius, id: "start.agent"))
        .disabled(checking || context.modelChoices.isEmpty)
        .accessibilityIdentifier("start.agent")
        .accessibilityValue(agentOpen ? "open" : "closed")
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(StartForm.space)) } action: { agentChip = $0 }
        .overlay(alignment: .bottomLeading) {
            if agentOpen {
                let width = Theme.size(260)
                PickerAgents(context: context, run: nil, current: pick?.agent, width: width) { _, first in
                    choose(first)
                    agentOpen = false
                    open = true
                } close: {
                    agentOpen = false
                }
                .openPanel()
                .offset(
                    x: max(startBox.minX, agentChip.maxX - width) - agentChip.minX,
                    y: -(InputBoxMetrics.start.chipHeight + Theme.panelGap))
            }
        }
        .closesPanel($agentOpen)
    }

    private var modelButton: some View {
        Button {
            open.toggle()
        } label: {
            HStack(spacing: Theme.size(5)) {
                if let pick, option != 5 { AgentMark(agent: AgentKind(pick.agent), diameter: 16) }
                Text(label).font(InputBoxChip.font).fadingLine()
                StartGlyph.chevron
            }
            .foregroundStyle(pick == nil ? Theme.text3 : Theme.text2)
            .inputBoxChip(open: open, bordered: true)
        }
        .buttonStyle(.hover(radius: InputBoxMetrics.start.chipRadius, fades: checking || context.modelChoices.isEmpty, id: "start.model"))
        .help(label)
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

    private var label: String {
        if checking { return StartContext.checkingTitle }
        guard let pick else { return StartContext.noAgentTitle }
        if option == 5 { return pick.isDefault ? "Default" : pick.name }
        return context.title(pick)
    }

    /// As tall as its entries, up to what fits above the composer; longer, it scrolls.
    @ViewBuilder private var menu: some View {
        if option == 0 { sections } else { pickerCard }
    }

    /// A picker option's card (`PickerCard`).
    private var pickerCard: some View {
        PickerCard(
            layout: PickerLayout.of(option, agent: pick?.agent ?? .claude), context: context, run: nil, home: pick?.agent,
            chosen: { $0 == pick }, width: placed.width, most: most
        ) { choice in
            choose(choice)
            open = false
        } close: {
            open = false
        } footer: { _ in
            EmptyView()
        }
    }

    private var sections: some View {
        ScrollViewReader { proxy in
            PanelScroll {
                StartModelSections(
                    context: context, chosen: { $0 == pick }, detailSize: 12,
                    id: { "start.model.\($0.agent.rawValue).\($0.isDefault ? "default" : $0.model ?? "default")" }
                ) { choice in
                    choose(choice)
                    open = false
                }
            }
            #if DEBUG
                // `-CC_PICKER_PROVIDER <agent>`: the menu opens scrolled to that agent's section.
                .task {
                    guard let agent = RenderWindow.pickerProvider else { return }
                    try? await Task.sleep(for: .seconds(1))
                    proxy.scrollTo("section.\(agent.rawValue)", anchor: .top)
                }
            #endif
        }
        // The card's own inset each side within its width, as every panel's.
        .frame(width: placed.width - 2 * MenuMetrics.inset)
        // Its top 8 pt inside the pane (before the button is measured, its tallest).
        .frame(maxHeight: most)
        .fixedSize(horizontal: false, vertical: true)
        .menuCard()
    }
}

/// The Start pane's model menu (31), every panel that offers it: a section an agent, each that offers its models or
/// hasn't answered yet, its models one row each, the panel's rows from 0 in the menu's order (`rows`). `chosen` is the
/// checked row; `detail` what stands beside a row's label, the model's own description unless the caller says.
struct StartModelSections: View {
    let context: StartContext
    let chosen: (StartModelChoice) -> Bool
    var detail: (StartModelChoice) -> String? = { $0.detail }
    var detailSize: CGFloat = 11.5
    var isStartAsk = false
    let id: (StartModelChoice) -> String
    let choose: (StartModelChoice) -> Void

    /// The rows a choice can be, in the menu's order: each agent's that has its models.
    var rows: [StartModelChoice] {
        context.startAgents.flatMap { agent -> [StartModelChoice] in
            guard case .choices(let choices) = context.models(agent) else { return [] }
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
                    .id("section.\(agent.rawValue)")
                if let warning = agent.runsWithoutAsking { warn(warning) }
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

    /// Under the agent's header, for an agent that runs commands without asking.
    private func warn(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.size(5)) {
            Image(systemName: "exclamationmark.triangle").font(.system(size: Theme.size(10.5))).foregroundStyle(Theme.amber)
                .accessibilityHidden(true)
            Text(text).font(Theme.ui(12)).foregroundStyle(Theme.text2)
        }
        .padding(.horizontal, Theme.size(12))
        .padding(.bottom, Theme.size(3))
        .accessibilityIdentifier("model.menu.no-ask")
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

// MARK: The picker options (`PickerOption.current` 1…5, debug builds)

/// How an option's model card lays out what the search keeps: today's sections under a row of agent chips (1), an
/// agent rail beside one agent's models (2), one list across every agent that `@agent` narrows (3), one folded row an
/// agent with one open at a time (4), or one agent's models alone, the agent chosen on its own chip (5).
enum PickerLayout: Equatable {
    case chips, rail, palette, folds
    case single(StartAgent)

    /// The one agent a single layout lists.
    var agent: StartAgent? { if case .single(let agent) = self { agent } else { nil } }

    /// The layout of `option`'s card; option 5's is its model chip's, for `agent`.
    static func of(_ option: Int, agent: StartAgent) -> PickerLayout {
        switch option {
        case 1: .chips
        case 2: .rail
        case 3: .palette
        case 4: .folds
        default: .single(agent)
        }
    }

    /// The card's width: today's 340 for a list, wider for a rail beside it or a palette's tagged rows.
    static func width(_ option: Int) -> CGFloat {
        switch option {
        case 2: Theme.size(560)
        case 3: Theme.size(520)
        case 1, 4: Theme.size(360)
        default: Theme.size(340)
        }
    }
}

/// One agent's choices a search kept.
struct PickerGroup: Hashable {
    let agent: StartAgent
    let choices: [StartModelChoice]
    /// Its models, Default rows that name none left out.
    var models: Int { choices.filter { $0.model != nil }.count }
}

/// The options' one search, Kit's (`ModelFilter`), over a computer's models as the menu offers them.
@MainActor
enum PickerSearch {
    /// The agents that offer their models here, in the menu's order, `first` ahead of the rest.
    static func agents(_ context: StartContext, first: StartAgent?) -> [StartAgent] {
        let offering = context.startAgents.filter {
            if case .choices = context.models($0) { true } else { false }
        }
        guard let first, offering.contains(first) else { return offering }
        return [first] + offering.filter { $0 != first }
    }

    /// Each of `agents` with a choice the words keep, and those choices in the menu's order: with no words every choice,
    /// Default rows included; with words, the models `ModelFilter` matches. `leaves` are never offered.
    static func groups(
        _ context: StartContext, agents: [StartAgent], words: String, leaves: (StartModelChoice) -> Bool
    ) -> [PickerGroup] {
        let words = words.trimmingCharacters(in: .whitespaces)
        let matched = Dictionary(
            ModelFilter.groups(context.starter.agents, query: words).map { ($0.agent, Set($0.models.map(\.value))) },
            uniquingKeysWith: { $1 })
        return agents.compactMap { agent in
            guard case .choices(let all) = context.models(agent) else { return nil }
            let kept = all.filter { choice in
                !leaves(choice) && (words.isEmpty || choice.model.map { matched[agent]?.contains($0) == true } == true)
            }
            return kept.isEmpty ? nil : PickerGroup(agent: agent, choices: kept)
        }
    }

    /// Option 3's words: `@` and the start of an agent's name (or its id) keep that agent's models alone; the other
    /// words are the search. An `@` that names none of `agents` keeps nothing (`unknown`).
    static func scoped(_ text: String, agents: [StartAgent]) -> (agent: StartAgent?, unknown: Bool, words: String) {
        var agent: StartAgent?
        var unknown = false
        var words: [Substring] = []
        for word in text.split(whereSeparator: \.isWhitespace) {
            guard word.hasPrefix("@"), agent == nil, !unknown else {
                words.append(word)
                continue
            }
            let name = word.dropFirst().lowercased()
            guard !name.isEmpty else { continue }
            agent = agents.first {
                $0.displayName.lowercased().replacingOccurrences(of: " ", with: "").hasPrefix(name)
                    || $0.rawValue.hasPrefix(name)
            }
            unknown = agent == nil
        }
        return (agent, unknown, words.joined(separator: " "))
    }
}

/// The model card of options 1…5, on the start form and in a run's reply box: a search field that takes the keyboard
/// as the card opens (↑ ↓ ↩ move and choose the card's rows, Esc empties it, then closes the card), the agents' models
/// the search keeps as `layout` lays them out, and under them `footer` (a run's efforts), given its first row.
/// In a run (`run`), that agent's section comes first and every other agent's says it starts a new session.
struct PickerCard<Footer: View>: View {
    let layout: PickerLayout
    let context: StartContext
    /// The agent of the run the card is in; nil on the start form.
    let run: StartAgent?
    /// The checked choice's agent: the rail's and the folds' first agent.
    let home: StartAgent?
    let chosen: (StartModelChoice) -> Bool
    /// Choices never offered (a run's own Default, which names no model it could switch to).
    let leaves: (StartModelChoice) -> Bool
    let width: CGFloat
    /// The most its list stands before it scrolls.
    let most: CGFloat
    let choose: (StartModelChoice) -> Void
    let close: () -> Void
    let footer: (Int) -> Footer

    @State private var query = ""
    /// Words a test launch types into the search once it has the keyboard (`-CC_PICKER_QUERY`).
    private let typed: String
    /// The agent chosen on a chip, on the rail, or unfolded; nil is every agent (chips) or none open (folds).
    @State private var provider: StartAgent?
    @FocusState private var focused: Bool
    @Environment(\.panelLight) private var light

    init(
        layout: PickerLayout, context: StartContext, run: StartAgent?, home: StartAgent?,
        chosen: @escaping (StartModelChoice) -> Bool, leaves: @escaping (StartModelChoice) -> Bool = { _ in false },
        width: CGFloat, most: CGFloat, choose: @escaping (StartModelChoice) -> Void, close: @escaping () -> Void,
        @ViewBuilder footer: @escaping (Int) -> Footer
    ) {
        self.layout = layout
        self.context = context
        self.run = run
        self.home = home
        self.chosen = chosen
        self.leaves = leaves
        self.width = width
        self.most = most
        self.choose = choose
        self.close = close
        self.footer = footer
        var query = ""
        var provider: StartAgent? = layout == .chips ? nil : home
        #if DEBUG
            query = RenderWindow.pickerQuery ?? ""
            if let given = RenderWindow.pickerProvider {
                provider = given
                if layout == .palette {
                    query = "@\(given.displayName.lowercased().replacingOccurrences(of: " ", with: "")) " + query
                }
            }
        #endif
        typed = query
        _provider = State(initialValue: provider)
    }

    /// One line of the card's list: an agent's heading, a divider between sections, an agent's fold, or a model.
    private enum Item: Hashable {
        case header(StartAgent), divider(StartAgent), fold(StartAgent), model(StartModelChoice)
    }

    private var agents: [StartAgent] { PickerSearch.agents(context, first: run) }
    private var scope: (agent: StartAgent?, unknown: Bool, words: String) {
        layout == .palette ? PickerSearch.scoped(query, agents: agents) : (nil, false, query)
    }
    /// Every agent's choices the words keep, whatever agent is chosen.
    private var all: [PickerGroup] {
        let scope = scope
        if scope.unknown { return [] }
        let only: [StartAgent] =
            switch layout {
            case .single(let agent): [agent]
            case .palette: scope.agent.map { [$0] } ?? agents
            default: agents
            }
        return PickerSearch.groups(context, agents: only, words: scope.words, leaves: leaves)
    }
    private var searching: Bool { !scope.words.trimmingCharacters(in: .whitespaces).isEmpty }
    /// The rail's agent: the one chosen while it has a match, else the first that has.
    private var railAgent: StartAgent? {
        let groups = all
        return groups.contains { $0.agent == provider } ? provider : groups.first?.agent
    }

    private var items: [Item] {
        let groups = all
        switch layout {
        case .chips:
            let shown = groups.filter { provider == nil || $0.agent == provider }
            return shown.enumerated().flatMap { index, group in
                (index > 0 ? [Item.divider(group.agent)] : []) + [Item.header(group.agent)] + group.choices.map(Item.model)
            }
        case .rail:
            guard let agent = railAgent, let group = groups.first(where: { $0.agent == agent }) else { return [] }
            return [Item.header(agent)] + group.choices.map(Item.model)
        case .palette, .single:
            return groups.flatMap { $0.choices.map(Item.model) }
        case .folds:
            return groups.flatMap { group in
                [Item.fold(group.agent)] + (unfolded(group.agent) ? group.choices.map(Item.model) : [])
            }
        }
    }

    private func unfolded(_ agent: StartAgent) -> Bool { searching || provider == agent }

    var body: some View {
        let items = items
        VStack(alignment: .leading, spacing: 0) {
            field(items)
            if layout == .chips { chips.padding(.top, Theme.size(6)) }
            if let agent = layout == .palette ? scope.agent : layout.agent, let note = note(agent) {
                Text(note).font(Theme.ui(11)).foregroundStyle(Theme.text3)
                    .padding(.horizontal, Theme.size(10)).padding(.top, Theme.size(8))
            }
            MenuDivider().padding(.top, Theme.size(6))
            if layout == .rail {
                HStack(alignment: .top, spacing: 0) {
                    rail
                    Rectangle().fill(Theme.hairline).frame(width: 1)
                    list(items).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                }
                .frame(height: most)
            } else {
                list(items).frame(maxHeight: most).fixedSize(horizontal: false, vertical: true)
            }
            footer(items.count)
        }
        .frame(width: width - 2 * MenuMetrics.inset)
        .menuCard()
        // Typed a moment after the field takes the keyboard, as a person types, so the field doesn't select it.
        .task {
            guard !typed.isEmpty else { return }
            try? await Task.sleep(for: .milliseconds(300))
            query = typed
        }
        // Every click inside the card is the card's, as every panel's.
        .contentShape(RoundedRectangle(cornerRadius: MenuMetrics.cardRadius))
        .onTapGesture {}
    }

    // MARK: The search

    private var prompt: String {
        switch layout {
        case .palette: "Search every model, or @ an agent"
        case .single(let agent): "Search \(agent.displayName)’s models"
        default: "Search models"
        }
    }

    private func field(_ items: [Item]) -> some View {
        HStack(spacing: Theme.size(7)) {
            Image(systemName: "magnifyingglass").font(.system(size: Theme.size(11.5))).foregroundStyle(Theme.text3)
                .accessibilityHidden(true)
            TextField("", text: $query, prompt: Text(prompt).foregroundStyle(Theme.text3))
                .textFieldStyle(.plain)
                .font(Theme.ui(12.5))
                .foregroundStyle(Theme.text)
                .accessibilityLabel(prompt)
                .accessibilityIdentifier("picker.search")
                .onKeyPress(keys: [.upArrow, .downArrow, .return], phases: .down) { press in
                    guard press.modifiers.isEmpty else { return .ignored }
                    return key(press.key, items: items)
                }
                .onExitCommand { if query.isEmpty { close() } else { query = "" } }
                .takesKeyboardWhenShown($focused)
                .panelField($focused)
            if let agent = scope.agent {
                HStack(spacing: Theme.size(4)) {
                    AgentIcon(AgentKind(agent), size: Theme.size(11))
                    Text(agent.displayName)
                }
                .font(Theme.ui(11, .medium))
                .foregroundStyle(Theme.text2)
                .padding(.horizontal, Theme.size(6))
                .frame(height: Theme.size(20))
                .background(Theme.selected, in: RoundedRectangle(cornerRadius: Theme.size(5)))
                .fixedSize()
                .accessibilityIdentifier("picker.scope")
            }
        }
        .menuField()
    }

    /// ↑ ↓ ↩ in the field move and choose the card's light; ↩ with none lit chooses the first model.
    private func key(_ key: KeyEquivalent, items: [Item]) -> KeyPress.Result {
        let pressed: MenuLight.Key = key == .upArrow ? .up : key == .downArrow ? .down : .return
        if case .return = pressed, light?.light.lit == nil {
            for case .model(let choice) in items {
                pick(choice)
                break
            }
            return .handled
        }
        if light?.press(pressed) == .close { close() }
        return .handled
    }

    // MARK: Agents

    /// Each agent's models the words keep; with no words, its whole list.
    private func count(_ agent: StartAgent) -> Int { all.first { $0.agent == agent }?.models ?? 0 }

    /// The note an agent's section carries in a run: a model of another agent starts a new session.
    private func note(_ agent: StartAgent) -> String? {
        run != nil && agent != run ? "Starts a new session" : nil
    }

    /// Option 1's chips: every agent, then each agent with its count, in lines as wide as the card; the chosen one
    /// filled.
    private var chips: some View {
        ChipLines(spacing: Theme.size(4)) {
            chip(nil, count: all.reduce(0) { $0 + $1.models })
            ForEach(agents) { agent in chip(agent, count: count(agent)) }
        }
    }

    private func chip(_ agent: StartAgent?, count: Int) -> some View {
        let isOn = provider == agent
        let shape = RoundedRectangle(cornerRadius: Theme.size(6))
        return Button {
            provider = agent
        } label: {
            HStack(spacing: Theme.size(5)) {
                if let agent { AgentIcon(AgentKind(agent), size: Theme.size(11)) }
                Text(agent?.shortName ?? "All").foregroundStyle(isOn ? Theme.text : Theme.text2)
                Text("\(count)").monospacedDigit().foregroundStyle(Theme.text3)
            }
            .font(Theme.ui(11.5, .medium))
            .foregroundStyle(Theme.text2)
            .padding(.horizontal, Theme.size(8))
            .frame(height: Theme.size(24))
            .background(isOn ? Theme.selected : .clear, in: shape)
            .overlay(shape.strokeBorder(isOn ? Theme.selectedBorder : Theme.hairline))
            .opacity(count == 0 && !isOn ? Theme.disabledOpacity : 1)
        }
        .buttonStyle(.hover(radius: Theme.size(6), id: "picker.chip.\(agent?.rawValue ?? "all")"))
        .accessibilityAddTraits(isOn ? .isSelected : [])
        .accessibilityIdentifier("picker.chip.\(agent?.rawValue ?? "all")")
    }

    /// Option 2's rail: each agent and how many of its models the words keep; the shown one filled.
    private var rail: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(agents) { agent in
                    railRow(agent)
                }
            }
            .padding(.top, Theme.size(4))
            .padding(.trailing, Theme.size(5))
        }
        .frame(width: Theme.size(184))
    }

    private func railRow(_ agent: StartAgent) -> some View {
        let isOn = railAgent == agent
        let found = count(agent)
        return Button {
            provider = agent
        } label: {
            HStack(spacing: Theme.size(8)) {
                AgentIcon(AgentKind(agent), size: Theme.size(13)).foregroundStyle(Theme.text2)
                Text(agent.displayName).font(Theme.ui(12.5)).foregroundStyle(Theme.text).fadingLine()
                Spacer(minLength: Theme.size(4))
                Text("\(found)").font(Theme.ui(11.5)).monospacedDigit().foregroundStyle(Theme.text3)
            }
            .padding(.horizontal, Theme.size(10))
            .frame(height: MenuMetrics.rowHeight)
            .background(isOn ? Theme.selected : .clear, in: RoundedRectangle(cornerRadius: MenuMetrics.rowRadius))
            .opacity(found == 0 ? Theme.disabledOpacity : 1)
        }
        .buttonStyle(.hover(radius: MenuMetrics.rowRadius, id: "picker.rail.\(agent.rawValue)"))
        .disabled(found == 0)
        .padding(.top, MenuMetrics.rowGap)
        .accessibilityAddTraits(isOn ? .isSelected : [])
        .accessibilityIdentifier("picker.rail.\(agent.rawValue)")
    }

    // MARK: The list

    private func list(_ items: [Item]) -> some View {
        PanelScroll {
            VStack(alignment: .leading, spacing: 0) {
                if items.isEmpty {
                    Text(scope.unknown ? "No agent is named so" : "No models match “\(scope.words)”")
                        .font(Theme.ui(12)).foregroundStyle(Theme.text3)
                        .padding(.horizontal, Theme.size(10))
                        .padding(.vertical, Theme.size(10))
                        .accessibilityIdentifier("picker.none")
                }
                if layout == .folds && !searching {
                    folded(items)
                } else {
                    ForEach(Array(items.enumerated()), id: \.element) { index, item in line(item, index: index) }
                }
            }
            .padding(.bottom, Theme.size(2))
        }
    }

    @ViewBuilder private func line(_ item: Item, index: Int) -> some View {
        switch item {
        case .header(let agent): header(agent)
        case .divider: MenuDivider().padding(.vertical, Theme.size(5))
        case .fold(let agent): fold(agent, index: index)
        case .model(let choice): row(choice, index: index)
        }
    }

    /// Option 4 with nothing typed: every agent's row in sight, the open agent's models scrolling under its row from
    /// 200 pt, as paseo's phone caps an open section.
    private func folded(_ items: [Item]) -> some View {
        let lines = Array(items.enumerated())
        let opened = lines.filter { if case .model = $0.element { true } else { false } }
        let before = Array(lines.prefix { if case .model = $0.element { false } else { true } })
        let after = lines.dropFirst(before.count + opened.count)
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(before, id: \.element) { index, item in line(item, index: index) }
            if !opened.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(opened, id: \.element) { index, item in line(item, index: index) }
                    }
                }
                .frame(maxHeight: Theme.size(200))
                .fixedSize(horizontal: false, vertical: true)
                if !after.isEmpty { MenuDivider().padding(.vertical, Theme.size(4)) }
            }
            ForEach(Array(after), id: \.element) { index, item in line(item, index: index) }
        }
    }

    private func header(_ agent: StartAgent) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            MenuHeader(text: agent.displayName, agent: AgentKind(agent))
            Spacer(minLength: 0)
            if let note = note(agent) {
                Text(note).font(Theme.ui(11)).foregroundStyle(Theme.text3).padding(.trailing, Theme.size(10))
            }
        }
    }

    /// Option 4's agent row: it unfolds the agent, and folds the one open; while words are typed every agent with a
    /// match is open.
    private func fold(_ agent: StartAgent, index: Int) -> some View {
        let open = unfolded(agent)
        let act = { provider = provider == agent ? nil : agent }
        return Button(action: act) {
            MenuRow {
                PanelGlyph(open ? "chevron.down" : "chevron.right", size: 9).foregroundStyle(Theme.text3)
                    .frame(width: Theme.size(10))
                AgentIcon(AgentKind(agent), size: Theme.size(13)).foregroundStyle(Theme.text2)
                Text(agent.displayName).font(Theme.ui(12.5, .medium)).foregroundStyle(Theme.text).fadingLine()
            } trailing: {
                HStack(spacing: Theme.size(8)) {
                    if open, let note = note(agent) { Text(note).foregroundStyle(Theme.text3) }
                    Text("\(count(agent))").monospacedDigit().foregroundStyle(Theme.text3)
                }
                .font(Theme.ui(11.5))
            }
        }
        .buttonStyle(.panelRow)
        .panelRow(index, id: "picker.fold.\(agent.rawValue)", choosable: !searching, choose: act)
        .accessibilityAddTraits(open ? .isSelected : [])
        .accessibilityIdentifier("picker.fold.\(agent.rawValue)")
    }

    /// A model: its label and the agent's description beside it; in the palette, its agent's mark ahead and name after.
    private func row(_ choice: StartModelChoice, index: Int) -> some View {
        let id = "picker.model.\(choice.agent.rawValue).\(choice.model ?? "default")"
        let marked = chosen(choice)
        let tagged = layout == .palette && scope.agent == nil
        let act = { pick(choice) }
        return Button(action: act) {
            MenuRow(chosen: marked) {
                if tagged {
                    AgentIcon(AgentKind(choice.agent), size: Theme.size(12)).foregroundStyle(Theme.text3)
                }
                Text(choice.label).font(Theme.ui(12.5)).foregroundStyle(Theme.text).fadingLine().layoutPriority(1)
                if let detail = choice.detail { ModelDetail(text: detail, size: 12) }
            } trailing: {
                if tagged {
                    Text(choice.agent.displayName).font(Theme.ui(11.5)).foregroundStyle(Theme.text3).fixedSize()
                }
            }
        }
        .buttonStyle(.panelRow)
        .panelRow(index, id: id, choose: act)
        .accessibilityIdentifier(id)
        .accessibilityAddTraits(marked ? .isSelected : [])
    }

    private func pick(_ choice: StartModelChoice) {
        if chosen(choice) { close() } else { choose(choice) }
    }
}

/// Option 5's agent menu: every agent that offers its models here and how many it has, the chosen one checked; typed
/// words keep the agents with a model they match, counted. Choosing one hands it on with its first model the words
/// keep (its Default with none typed).
struct PickerAgents: View {
    let context: StartContext
    let run: StartAgent?
    let current: StartAgent?
    var leaves: (StartModelChoice) -> Bool = { _ in false }
    let width: CGFloat
    let choose: (StartAgent, StartModelChoice) -> Void
    let close: () -> Void

    @State private var query = ""
    @FocusState private var focused: Bool
    @Environment(\.panelLight) private var light

    private var groups: [PickerGroup] {
        PickerSearch.groups(context, agents: PickerSearch.agents(context, first: run), words: query, leaves: leaves)
    }

    var body: some View {
        let groups = groups
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Theme.size(7)) {
                Image(systemName: "magnifyingglass").font(.system(size: Theme.size(11.5))).foregroundStyle(Theme.text3)
                    .accessibilityHidden(true)
                TextField("", text: $query, prompt: Text("Search every agent’s models").foregroundStyle(Theme.text3))
                    .textFieldStyle(.plain)
                    .font(Theme.ui(12.5))
                    .foregroundStyle(Theme.text)
                    .accessibilityIdentifier("picker.agents.search")
                    .onKeyPress(keys: [.upArrow, .downArrow, .return], phases: .down) { press in
                        guard press.modifiers.isEmpty else { return .ignored }
                        let key: MenuLight.Key = press.key == .upArrow ? .up : press.key == .downArrow ? .down : .return
                        if case .return = key, light?.light.lit == nil, let first = groups.first {
                            choose(first.agent, first.choices[0])
                        } else if light?.press(key) == .close {
                            close()
                        }
                        return .handled
                    }
                    .onExitCommand { if query.isEmpty { close() } else { query = "" } }
                    .takesKeyboardWhenShown($focused)
                    .panelField($focused)
            }
            .menuField()
            MenuDivider().padding(.top, Theme.size(6))
            if groups.isEmpty {
                Text("No models match “\(query)”").font(Theme.ui(12)).foregroundStyle(Theme.text3)
                    .padding(.horizontal, Theme.size(10)).padding(.vertical, Theme.size(10))
            }
            ForEach(Array(groups.enumerated()), id: \.element.agent) { index, group in
                agentRow(group, index: index)
            }
        }
        .padding(.bottom, Theme.size(2))
        .frame(width: width - 2 * MenuMetrics.inset)
        .menuCard()
        .contentShape(RoundedRectangle(cornerRadius: MenuMetrics.cardRadius))
        .onTapGesture {}
    }

    private func agentRow(_ group: PickerGroup, index: Int) -> some View {
        let act = { choose(group.agent, group.choices[0]) }
        return Button(action: act) {
            MenuRow(chosen: group.agent == current) {
                AgentIcon(AgentKind(group.agent), size: Theme.size(13)).foregroundStyle(Theme.text2)
                Text(group.agent.displayName).font(Theme.ui(12.5)).foregroundStyle(Theme.text).fadingLine()
            } trailing: {
                Text("\(group.models)").font(Theme.ui(11.5)).monospacedDigit().foregroundStyle(Theme.text3)
            }
        }
        .buttonStyle(.panelRow)
        .panelRow(index, id: "picker.agent.\(group.agent.rawValue)", choose: act)
        .accessibilityIdentifier("picker.agent.\(group.agent.rawValue)")
    }
}

/// Chips in lines: as many on a line as fit the width offered, the next on the line under it.
private struct ChipLines: Layout {
    let spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        let places = place(subviews, width: width)
        return CGSize(width: proposal.width ?? places.map(\.maxX).max() ?? 0, height: places.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, frame) in zip(subviews, place(subviews, width: bounds.width)) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), proposal: .unspecified)
        }
    }

    private func place(_ subviews: Subviews, width: CGFloat) -> [CGRect] {
        var frames: [CGRect] = []
        var point = CGPoint.zero
        var lineHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if point.x > 0, point.x + size.width > width {
                point = CGPoint(x: 0, y: point.y + lineHeight + spacing)
                lineHeight = 0
            }
            frames.append(CGRect(origin: point, size: size))
            point.x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
        return frames
    }
}

/// A choice in a run's model card of another agent: the window's start form opens on that computer with it chosen.
struct StartsNewSession: Equatable {
    let start: (StartModelChoice, String) -> Void
    func callAsFunction(_ choice: StartModelChoice, on computer: String) { start(choice, computer) }
    static func == (lhs: StartsNewSession, rhs: StartsNewSession) -> Bool { true }
}

extension EnvironmentValues {
    @Entry var startsNewSession = StartsNewSession { _, _ in }
}
