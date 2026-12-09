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

/// The model picker, on the Start form and in a run's reply box: a search field above a rail of the agents' marks and
/// the list of the models of the agent chosen on it. The field takes the keyboard as the card opens. What is typed
/// searches every agent's models: the list then holds each agent's matches under its heading and the rail marks the
/// agents that have some (the others dimmed), a mark chosen taking the list to its agent. ↑ ↓ light a model and ↩
/// chooses it (with none lit, the first); ← and → move between the list and the rail, where ↑ ↓ choose the agent; Esc
/// closes. Under the list, `footer` (a run's efforts) is given the number of the list's rows.
/// `choices` are every agent's, in the menu's order; `startsNew` names an agent whose choice starts a new session.
struct ModelPickerCard<Footer: View>: View {
    let choices: [StartModelChoice]
    let chosen: (StartModelChoice) -> Bool
    var startsNew: (StartAgent) -> Bool = { _ in false }
    let id: (StartModelChoice) -> String
    let width: CGFloat
    /// The most the field and the list stand, before the list scrolls.
    let most: CGFloat
    let choose: (StartModelChoice) -> Void
    let close: () -> Void
    @ViewBuilder let footer: (Int) -> Footer

    @State private var query = ""
    /// The agent chosen on the rail: the checked model's to begin with.
    @State private var agent: StartAgent?
    /// Whether ↑ ↓ move the rail's choice rather than the list's light.
    @State private var onRail = false
    @FocusState private var focused: Bool
    @Environment(\.panelLight) private var light

    private var everyone: [ModelMatches] { ModelFilter.groups(choices, query: "") }
    private var found: [ModelMatches] { ModelFilter.groups(choices, query: query) }
    private var searching: Bool { !query.trimmingCharacters(in: .whitespaces).isEmpty }

    /// The rail's choice: the agent chosen, while it has a model the search keeps, else the first that has.
    private var shown: StartAgent? {
        let kept = found
        return kept.contains { $0.agent == agent } ? agent : kept.first?.agent
    }

    /// The list: the agent chosen alone, or while searching every agent that has a match.
    private var listed: [ModelMatches] { searching ? found : found.filter { $0.agent == shown } }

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
            // is where it scrolls to.
            .onChange(of: agent) { _, chosen in
                guard searching, let chosen else { return }
                withAnimation(.snappy(duration: 0.15)) { reader.scrollTo("agent.\(chosen.rawValue)", anchor: .top) }
            }
        }
        .frame(width: width - 2 * MenuMetrics.inset)
        .menuCard()
        // Every click inside the card is the card's, as every panel's.
        .contentShape(RoundedRectangle(cornerRadius: MenuMetrics.cardRadius))
        .onTapGesture {}
        .onAppear {
            agent = choices.first(where: chosen)?.agent ?? everyone.first?.agent
            #if DEBUG
                agent = RenderWindow.pickerProvider ?? agent
            #endif
        }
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

    /// The rail's choice moved `by` places among the agents that have a match.
    private func step(_ by: Int) {
        let kept = found.map(\.agent)
        guard let at = kept.firstIndex(where: { $0 == shown }) else { return }
        select(kept[min(max(at + by, 0), kept.count - 1)])
    }

    // MARK: The rail

    private var rail: some View {
        let kept = Set(found.map(\.agent))
        return ScrollView {
            VStack(spacing: 0) {
                ForEach(everyone.map(\.agent)) { agent in
                    mark(agent, kept: kept.contains(agent)) { select(agent) }
                }
            }
            .padding(.top, Theme.size(4))
            .padding(.horizontal, Theme.size(5))
        }
        .frame(width: ModelPickerMetrics.railWidth)
    }

    /// The agent's mark, its name the tooltip and the VoiceOver label: plated when chosen, dimmed with no match.
    private func mark(_ agent: StartAgent, kept: Bool, select: @escaping () -> Void) -> some View {
        let isOn = shown == agent
        let shape = RoundedRectangle(cornerRadius: MenuMetrics.rowRadius)
        return Button(action: select) {
            AgentIcon(AgentKind(agent), size: Theme.size(15)).foregroundStyle(Theme.text2)
                .frame(maxWidth: .infinity)
                .frame(height: MenuMetrics.rowHeight)
                .background(isOn ? Theme.selected : .clear, in: shape)
                .overlay(shape.strokeBorder(isOn ? Theme.selectedBorder : .clear))
                .opacity(kept ? 1 : Theme.disabledOpacity)
        }
        .buttonStyle(.hover(radius: MenuMetrics.rowRadius, id: "picker.rail.\(agent.rawValue)"))
        .disabled(!kept)
        .padding(.top, MenuMetrics.rowGap)
        .help(agent.displayName)
        .accessibilityLabel(agent.displayName)
        .accessibilityAddTraits(isOn ? .isSelected : [])
        .accessibilityIdentifier("picker.rail.\(agent.rawValue)")
    }

    /// The rail's choice: the list is the agent's alone, or, with words typed, scrolls to the agent's matches.
    private func select(_ agent: StartAgent) { self.agent = agent }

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
                ForEach(Array(listed.enumerated()), id: \.element.agent) { offset, group in
                    if offset > 0 { MenuDivider().padding(.vertical, Theme.size(5)) }
                    header(group.agent).id("agent.\(group.agent.rawValue)")
                    ForEach(group.choices, id: \.self) { choice in
                        row(choice, index: rows.firstIndex(of: choice) ?? 0)
                    }
                }
            }
            .padding(.bottom, Theme.size(2))
        }
    }

    /// The agent's name and mark over its models, and where its choice starts a new session, said.
    private func header(_ agent: StartAgent) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            MenuHeader(text: agent.displayName, agent: AgentKind(agent))
            Spacer(minLength: 0)
            if startsNew(agent) {
                Text("Starts a new session").font(Theme.ui(11)).foregroundStyle(Theme.text3)
                    .padding(.trailing, Theme.size(10))
            }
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
                if let detail = choice.detail { ModelDetail(text: detail, size: 12) }
            }
        }
        .buttonStyle(.panelRow)
        .panelRow(index, id: rowID, choose: act)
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
