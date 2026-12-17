import CodeConnectKit
import SwiftUI

/// The model picker's measures.
enum ModelPickerMetrics {
    /// The card's width: the rail and the list beside it.
    static var width: CGFloat { Theme.size(440) }
    /// The rail's: an agent's mark in a plate, 5 pt in from each side.
    static var railWidth: CGFloat { Theme.size(44) }
    /// The field and the rule under it, which the card's height holds besides its list.
    static var chrome: CGFloat { Theme.size(39) }
}

/// The model picker, on the Start form and in a run's reply box: a search field above a rail of marks and the list of
/// models they choose. The rail's first mark is All, chosen as the card opens: the list holds every agent's models,
/// each agent's under its heading. Below it stands one mark for each agent that can start here (`choices` holds only
/// those: a computer's signed-out or missing agent offers none, `StartContext.models`); one chosen narrows the list to
/// that agent. The field takes the keyboard as the card opens. What is typed searches every agent's models: the list then
/// holds each agent's matches under its heading and the rail marks the agents that have some (the others dimmed), a mark
/// chosen taking the list to its agent. ↑ ↓ light a model and ↩ chooses it (with none lit, the first); ← and → move
/// between the list and the rail, where ↑ ↓ choose the mark; Esc closes. Under the list, `footer` (a run's efforts) is
/// given the number of the list's rows.
/// `choices` are every agent's, in the menu's order; `note` says under an agent's name what choosing its model does;
/// `detail` is what stands beside a row's label, the model's own description unless the caller says.
struct ModelPickerCard<Footer: View>: View {
    let choices: [StartModelChoice]
    let chosen: (StartModelChoice) -> Bool
    var note: (StartAgent) -> String? = { _ in nil }
    var detail: (StartModelChoice) -> String? = { $0.detail }
    let id: (StartModelChoice) -> String
    let width: CGFloat
    /// The most the field and the list stand, before the list scrolls.
    let most: CGFloat
    let choose: (StartModelChoice) -> Void
    let close: () -> Void
    @ViewBuilder let footer: (Int) -> Footer

    @State private var query = ""
    /// The agent chosen on the rail; nil is All.
    @State private var agent: StartAgent?
    /// Whether ↑ ↓ move the rail's choice rather than the list's light.
    @State private var onRail = false
    @FocusState private var focused: Bool
    @Environment(\.panelLight) private var light

    private var everyone: [ModelMatches] { ModelFilter.groups(choices, query: "") }
    private var found: [ModelMatches] { ModelFilter.groups(choices, query: query) }
    private var searching: Bool { !query.trimmingCharacters(in: .whitespaces).isEmpty }

    /// The rail's choice: the agent chosen, while it has a model the search keeps, else All (nil).
    private var shown: StartAgent? { found.contains { $0.agent == agent } ? agent : nil }

    /// The list: every agent's models under All, the agent chosen alone, or while searching every agent that has a match.
    private var listed: [ModelMatches] { searching || shown == nil ? found : found.filter { $0.agent == shown } }

    var body: some View {
        let rows = listed.flatMap(\.choices)
        ScrollViewReader { reader in
            VStack(alignment: .leading, spacing: 0) {
                field(rows)
                MenuDivider().padding(.top, Theme.size(6))
                HStack(alignment: .top, spacing: 0) {
                    rail
                    Rectangle().fill(Theme.hairline).frame(width: 1)
                    list(rows).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                }
                .frame(height: most - ModelPickerMetrics.chrome)
                footer(rows.count)
            }
            // With words typed the list holds every agent's matches: the agent chosen on the rail, by click or by key,
            // is where it scrolls to, All the first agent's.
            .onChange(of: agent) { _, chosen in
                guard searching, let target = chosen ?? found.first?.agent else { return }
                withAnimation(.snappy(duration: 0.15)) { reader.scrollTo("agent.\(target.rawValue)", anchor: .top) }
            }
        }
        .frame(width: width - 2 * MenuMetrics.inset)
        .menuCard()
        // Every click inside the card is the card's, as every panel's.
        .contentShape(RoundedRectangle(cornerRadius: MenuMetrics.cardRadius))
        .onTapGesture {}
        #if DEBUG
            .onAppear { agent = RenderWindow.pickerProvider }
        #endif
        .onChange(of: query) {
            light?.unlight()
            onRail = false
        }
        .onChange(of: light?.light.lit) { _, lit in if lit != nil { onRail = false } }
        #if DEBUG
            .task {
                // The words a test launch asks for (`-CC_PICKER_QUERY`), typed a moment after the field takes the
                // keyboard, as a person types, so the field doesn't select them.
                guard let typed = RenderWindow.pickerQuery else { return }
                try? await Task.sleep(for: .milliseconds(300))
                query = typed
            }
        #endif
    }

    // MARK: The search

    private func field(_ rows: [StartModelChoice]) -> some View {
        HStack(spacing: Theme.size(7)) {
            Image(systemName: "magnifyingglass").font(.system(size: Theme.size(11.5))).foregroundStyle(Theme.text3)
                .accessibilityHidden(true)
            TextField("", text: $query, prompt: Text("Search models").foregroundStyle(Theme.text3))
                .textFieldStyle(.plain)
                .font(Theme.ui(12.5))
                .foregroundStyle(Theme.text)
                .accessibilityLabel("Search models")
                .accessibilityIdentifier("picker.search")
                .onKeyPress(keys: [.upArrow, .downArrow, .leftArrow, .rightArrow, .return], phases: .down) { press in
                    // An arrow key arrives flagged as a numeric-pad key; ⌘, ⌃, ⌥ and ⇧ held leave the key to the field.
                    guard press.modifiers.isDisjoint(with: [.command, .control, .option, .shift]) else { return .ignored }
                    key(press.key, rows)
                    return .handled
                }
                .onExitCommand(perform: close)
                .takesKeyboardWhenShown($focused)
                .panelField($focused)
        }
        .menuField()
    }

    /// ↑ ↓ ↩ move the list's light and choose its model, or on the rail move its choice; ← goes to the rail and → back.
    private func key(_ key: KeyEquivalent, _ rows: [StartModelChoice]) {
        switch key {
        case .leftArrow:
            light?.unlight()
            onRail = true
        case .rightArrow:
            onRail = false
        case .upArrow where onRail, .downArrow where onRail:
            step(key == .downArrow ? 1 : -1)
        case .return where onRail:
            onRail = false
        case .return where light?.light.lit == nil:
            if let first = rows.first { pick(first) }
        default:
            let pressed: MenuLight.Key = key == .upArrow ? .up : key == .downArrow ? .down : .return
            if light?.press(pressed) == .close { close() }
        }
    }

    /// The rail's choice moved `by` places among All and the agents that have a match.
    private func step(_ by: Int) {
        let stops: [StartAgent?] = [nil] + found.map(\.agent)
        guard let at = stops.firstIndex(where: { $0 == shown }) else { return }
        select(stops[min(max(at + by, 0), stops.count - 1)])
    }

    // MARK: The rail

    private var rail: some View {
        let kept = Set(found.map(\.agent))
        return ScrollView {
            VStack(spacing: 0) {
                mark(nil, kept: !kept.isEmpty)
                MenuDivider().padding(.vertical, Theme.size(4))
                ForEach(everyone.map(\.agent)) { agent in
                    mark(agent, kept: kept.contains(agent))
                }
            }
            .padding(.top, Theme.size(4))
            .padding(.horizontal, Theme.size(5))
        }
        .frame(width: ModelPickerMetrics.railWidth)
    }

    /// A mark of the rail, its name the tooltip and the VoiceOver label: the agent's own, or for All (nil) the grid of
    /// squares; plated when chosen, dimmed with no match.
    private func mark(_ agent: StartAgent?, kept: Bool) -> some View {
        let isOn = shown == agent
        let shape = RoundedRectangle(cornerRadius: MenuMetrics.rowRadius)
        let name = agent?.displayName ?? "All providers"
        let tag = agent?.rawValue ?? "all"
        return Button {
            select(agent)
        } label: {
            Group {
                if let agent {
                    AgentIcon(AgentKind(agent), size: Theme.size(15))
                } else {
                    Image(systemName: "square.grid.2x2").font(.system(size: Theme.size(13), weight: .medium))
                }
            }
            .foregroundStyle(Theme.text2)
            .frame(maxWidth: .infinity)
            .frame(height: MenuMetrics.rowHeight)
            .background(isOn ? Theme.selected : .clear, in: shape)
            .overlay(shape.strokeBorder(isOn ? Theme.selectedBorder : .clear))
        }
        .buttonStyle(.hover(radius: MenuMetrics.rowRadius, id: "picker.rail.\(tag)"))
        .disabled(!kept)
        .padding(.top, MenuMetrics.rowGap)
        .help(name)
        .accessibilityLabel(name)
        .accessibilityAddTraits(isOn ? .isSelected : [])
        .accessibilityIdentifier("picker.rail.\(tag)")
    }

    /// The rail's choice: the list is the agent's alone, or all, or, with words typed, scrolls to the agent's matches.
    private func select(_ agent: StartAgent?) { self.agent = agent }

    // MARK: The list

    private func list(_ rows: [StartModelChoice]) -> some View {
        PanelScroll {
            VStack(alignment: .leading, spacing: 0) {
                if rows.isEmpty {
                    Text("No models match “\(query.trimmingCharacters(in: .whitespaces))”")
                        .font(Theme.ui(12)).foregroundStyle(Theme.text3)
                        .padding(.horizontal, Theme.size(10))
                        .padding(.vertical, Theme.size(10))
                        .accessibilityIdentifier("picker.none")
                }
                // Each row is its place in the whole list, which the panel's light and the keys count by.
                let firsts = listed.reduce(into: [0]) { $0.append($0.last! + $1.choices.count) }
                ForEach(Array(listed.enumerated()), id: \.element.agent) { offset, group in
                    if offset > 0 { MenuDivider().padding(.vertical, Theme.size(5)) }
                    header(group.agent).id("agent.\(group.agent.rawValue)")
                    ForEach(Array(group.choices.enumerated()), id: \.offset) { place, choice in
                        row(choice, index: firsts[offset] + place)
                    }
                }
            }
            .padding(.bottom, Theme.size(2))
        }
    }

    /// The agent's name and mark over its models, and what choosing one of them does, said; an agent that runs commands
    /// without asking says so under its name, as wherever the agent is chosen (`StartAgent.runsWithoutAsking`).
    private func header(_ agent: StartAgent) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                MenuHeader(text: agent.displayName, agent: AgentKind(agent))
                Spacer(minLength: 0)
                if let words = note(agent) {
                    Text(words).font(Theme.ui(11)).foregroundStyle(Theme.text3)
                        .padding(.trailing, Theme.size(10))
                }
            }
            if let warning = agent.runsWithoutAsking { NoAskWarning(text: warning) }
        }
    }

    /// The model's label, and the agent's description beside it: the list's row `index`.
    private func row(_ choice: StartModelChoice, index: Int) -> some View {
        let rowID = id(choice)
        let marked = chosen(choice)
        let act = { pick(choice) }
        return Button(action: act) {
            MenuRow(chosen: marked) {
                Text(choice.label).font(Theme.ui(12.5)).foregroundStyle(Theme.text).fadingLine().layoutPriority(1)
                if let detail = detail(choice) { ModelDetail(text: detail, size: 12) }
            }
        }
        .buttonStyle(.panelRow)
        // The model already chosen is the run's fact: not lit, no pointing hand, not reached by the keys; a click only closes.
        .panelRow(index, id: rowID, choosable: !marked, choose: act)
        .accessibilityIdentifier(rowID)
        .accessibilityAddTraits(marked ? .isSelected : [])
    }

    /// The model already chosen only closes the card.
    private func pick(_ choice: StartModelChoice) {
        if chosen(choice) { close() } else { choose(choice) }
    }
}

extension ModelPickerCard where Footer == EmptyView {
    init(
        choices: [StartModelChoice], chosen: @escaping (StartModelChoice) -> Bool,
        id: @escaping (StartModelChoice) -> String, width: CGFloat, most: CGFloat,
        choose: @escaping (StartModelChoice) -> Void, close: @escaping () -> Void
    ) {
        self.init(
            choices: choices, chosen: chosen, id: id, width: width, most: most, choose: choose, close: close
        ) { _ in EmptyView() }
    }
}
