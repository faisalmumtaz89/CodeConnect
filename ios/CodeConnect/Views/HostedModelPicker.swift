import CodeConnectKit
import SwiftUI

/// **The model choice of the This session sheet, drawn as one of the proposed pickers** (`PickerOption.current`
/// 1…5; 0 is the sheet as it ships and never reaches this view). Every agent on this computer with its whole model
/// list, filtered through `ModelFilter`:
///
/// 1. a search field and one chip per provider with its live count;
/// 2. the providers with their counts, a tap drills into one, typing searches every provider (or the one drilled into);
/// 3. search first: the field takes the keyboard at once, one flat list tagged with each model's agent, `@provider`
///    narrows it;
/// 4. one folded section per provider, one open at a time; typing opens every provider with a match;
/// 5. one tab per provider over that provider's models alone; a search that matches elsewhere names where.
///
/// The field and the provider controls stay pinned above the list. The sheet's other settings (`above`) show only
/// while the picker is at rest: once the field has the keyboard, a query is typed or another provider is chosen, the
/// list takes their place so the results sit under the field.
struct HostedModelPicker<Above: View, Heading: View, Row: View>: View {
    let option: Int
    /// Every agent on this computer with its models, this session's first.
    let agents: [StartAgentStatus]
    /// This session's agent, which option 4 opens and option 5 shows first.
    let home: StartAgent?
    @ViewBuilder let above: () -> Above
    /// An agent's group heading.
    let heading: (StartAgent) -> Heading
    /// One model's row: its agent, the model, whether it ends its card, and whether it names its agent.
    let row: (StartAgent, StartModel, Bool, Bool) -> Row

    @State private var query = ""
    /// The chosen chip (1), the provider drilled into (2), the open fold (4), the tab (5).
    @State private var provider: StartAgent?
    @FocusState private var searching: Bool

    init(
        option: Int, agents: [StartAgentStatus], home: StartAgent?, @ViewBuilder above: @escaping () -> Above,
        heading: @escaping (StartAgent) -> Heading, row: @escaping (StartAgent, StartModel, Bool, Bool) -> Row
    ) {
        self.option = option
        self.agents = agents
        self.home = home
        self.above = above
        self.heading = heading
        self.row = row
        _provider = State(initialValue: Self.resting(option, home))
    }

    /// The provider a picker opens on: this session's for the fold and the tabs, none for the others.
    private static func resting(_ option: Int, _ home: StartAgent?) -> StartAgent? {
        option == 4 || option == 5 ? home : nil
    }

    private var total: Int { agents.reduce(0) { $0 + $1.models.count } }

    /// The picker has the reader's attention: the list takes the sheet.
    private var narrowed: Bool {
        option == 3 || searching || !query.isEmpty || provider != Self.resting(option, home)
    }

    var body: some View {
        VStack(spacing: 0) {
            controls
                .padding(.horizontal, CC.space.md)
                .padding(.top, CC.space.sm)
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: CC.space.md, pinnedViews: [.sectionHeaders]) {
                        if !narrowed { above() }
                        list
                    }
                    .padding([.horizontal, .bottom], CC.space.md)
                    .padding(.top, CC.space.md - CC.space.sm)
                }
                // A fold scrolled to the top stops this far under the field.
                .safeAreaPadding(.top, CC.space.sm)
                .scrollDismissesKeyboard(.interactively)
                .scrollBounceBehavior(.basedOnSize)
                // A fold that opens is brought to the top, its row first, rather than left wherever the list stood.
                .onChange(of: provider) { _, opened in
                    guard option == 4, let opened else { return }
                    withAnimation(CC.motion.medium) { reader.scrollTo(opened, anchor: .top) }
                }
            }
        }
        .animation(CC.motion.medium, value: narrowed)
        .onAppear { if option == 3 { searching = true } }
    }

    // MARK: Controls

    @ViewBuilder
    private var controls: some View {
        VStack(alignment: .leading, spacing: CC.space.sm) {
            switch option {
            case 1:
                field
                chips
            case 2:
                field
                if let provider { back(from: provider) }
            case 5:
                tabs
                field
            default:
                field
            }
        }
    }

    private var placeholder: String {
        switch option {
        case 2: return provider.map { "Search \($0.displayName)" } ?? "Search \(total) models"
        case 3: return "Search \(total) models, or @provider"
        case 5: return provider.map { "Search \($0.displayName)" } ?? "Search"
        default: return "Search \(total) models"
        }
    }

    private var field: some View {
        HStack(spacing: CC.space.xs) {
            CCIcon("magnifying-glass", size: 18)
                .foregroundStyle(CC.text.tertiary)
            TextField("", text: $query, prompt: Text(placeholder).foregroundStyle(CC.text.placeholder))
                .ccType(CC.type.body)
                .foregroundStyle(CC.text.primary)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .focused($searching)
                .accessibilityIdentifier("picker-search")
            if !query.isEmpty {
                Button { query = "" } label: {
                    CCIcon("x-circle-fill", size: 16)
                        .foregroundStyle(CC.text.tertiary)
                        .ccHitTarget()
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear")
            }
        }
        .padding(.leading, CC.space.sm)
        .frame(minHeight: CC.size.controlMd)
        .ccSurface(fill: CC.color.surface, radius: CC.radius.lg, border: CC.color.border)
    }

    /// Option 1: All, then one chip per provider with how many of its models the query keeps.
    private var chips: some View {
        let counts = ModelFilter.counts(agents, query: query)
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: CC.space.xs) {
                CCBadge("All \(counts.values.reduce(0, +))", isSelected: provider == nil) { provider = nil }
                    .accessibilityIdentifier("picker-provider-all")
                ForEach(agents, id: \.agent) { status in
                    CCBadge(
                        "\(status.agent.displayName) \(counts[status.agent] ?? 0)",
                        isSelected: provider == status.agent
                    ) { provider = provider == status.agent ? nil : status.agent }
                    .accessibilityIdentifier("picker-provider-\(status.agent.rawValue)")
                }
            }
        }
        .scrollClipDisabled()
    }

    /// Option 2: back out of a provider to all of them.
    private func back(from agent: StartAgent) -> some View {
        Button { provider = nil } label: {
            HStack(spacing: CC.space.xs) {
                CCIcon("arrow-left", size: 14, weight: .semibold)
                Text("All providers").ccType(CC.type.footnote).fontWeight(.medium)
            }
            .foregroundStyle(CC.text.secondary)
            .ccHitTarget(minWidth: 0)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("picker-back")
    }

    /// Option 5: one tab per provider, the chosen one underlined, scrolled into view when chosen.
    private var tabs: some View {
        ScrollViewReader { reader in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: CC.space.md) {
                    ForEach(agents, id: \.agent) { status in
                        tab(status).id(status.agent)
                    }
                }
            }
            .scrollClipDisabled()
            .overlay(alignment: .bottom) { CCHairline() }
            .onChange(of: provider) { _, chosen in
                withAnimation(CC.motion.medium) { reader.scrollTo(chosen, anchor: .center) }
            }
        }
    }

    private func tab(_ status: StartAgentStatus) -> some View {
        let chosen = provider == status.agent
        return Button { provider = status.agent } label: {
            VStack(spacing: CC.space.xs) {
                HStack(spacing: 6) {
                    CCAgentMark(agent: AgentKind(status.agent))
                    Text(status.agent.displayName).ccType(CC.type.footnote).fontWeight(.medium)
                        .foregroundStyle(chosen ? CC.text.primary : CC.text.tertiary)
                    Text("\(status.models.count)").ccType(CC.type.monoSmall).foregroundStyle(CC.text.tertiary)
                }
                .fixedSize()
                Rectangle().fill(chosen ? CC.text.primary : .clear).frame(height: 2)
            }
            .padding(.top, CC.space.xs)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(chosen ? [.isSelected] : [])
        .accessibilityIdentifier("picker-provider-\(status.agent.rawValue)")
    }

    // MARK: List

    @ViewBuilder
    private var list: some View {
        switch option {
        case 2 where provider == nil && query.isEmpty:
            providers
        case 3:
            flat
        case 4:
            folds
        case 5:
            tabbed
        default:
            grouped(ModelFilter.groups(agents, query: query, agent: provider))
        }
    }

    /// Each agent's matches under its heading, its heading pinned while they scroll.
    @ViewBuilder
    private func grouped(_ groups: [ModelMatches]) -> some View {
        if groups.isEmpty { empty }
        ForEach(groups, id: \.agent) { group in
            Section {
                rows(group)
            } header: {
                heading(group.agent)
            }
        }
    }

    private func rows(_ group: ModelMatches, marked: Bool = false) -> some View {
        CCCard(padding: 0) {
            VStack(spacing: 0) {
                ForEach(Array(group.models.enumerated()), id: \.element.value) { index, entry in
                    row(group.agent, entry, index == group.models.count - 1, marked)
                }
            }
        }
    }

    private var empty: some View {
        Text("No model matches “\(query.trimmingCharacters(in: .whitespaces))”.")
            .ccType(CC.type.footnote)
            .foregroundStyle(CC.text.tertiary)
            .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
    }

    /// Option 2 at rest: one row per provider with how many models it has; a tap drills in.
    private var providers: some View {
        CCCard(padding: 0) {
            VStack(spacing: 0) {
                ForEach(Array(agents.enumerated()), id: \.element.agent) { index, status in
                    providerRow(status.agent, count: status.models.count, open: nil, isLast: index == agents.count - 1)
                    {
                        provider = status.agent
                    }
                }
            }
        }
    }

    /// A provider's row: its mark, its name, this session's note, its count, and a caret that says what a tap does —
    /// right to drill in (`open` nil), down while its fold is open.
    private func providerRow(
        _ agent: StartAgent, count: Int, open: Bool?, isLast: Bool, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                CCAgentMark(agent: AgentKind(agent))
                Text(agent.displayName).ccType(CC.type.callout).foregroundStyle(CC.text.primary).ccFade()
                if agent == home {
                    Text("This session").ccType(CC.type.footnote).foregroundStyle(CC.text.tertiary).fixedSize()
                }
                Spacer(minLength: CC.space.xs)
                CCCountChip(count)
                CCIcon(open == true ? "caret-down" : "caret-right", size: 14, weight: .semibold)
                    .foregroundStyle(CC.text.tertiary)
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay(alignment: .bottom) {
            if !isLast { Rectangle().fill(Color.white.opacity(0.06)).frame(height: 1).padding(.leading, 14) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(open == true ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("picker-provider-\(agent.rawValue)")
    }

    /// Option 3: `@name` as the query's first word keeps the provider whose name or id starts with it.
    private var scope: (agent: StartAgent?, words: String, unknown: Bool) {
        let words = query.split(whereSeparator: \.isWhitespace)
        guard let first = words.first, first.hasPrefix("@") else { return (nil, query, false) }
        let rest = words.dropFirst().joined(separator: " ")
        let name = first.dropFirst().lowercased()
        guard !name.isEmpty else { return (nil, rest, false) }
        let agent = agents.map(\.agent).first {
            $0.displayName.lowercased().replacingOccurrences(of: " ", with: "").hasPrefix(name)
                || $0.rawValue.hasPrefix(name)
        }
        return (agent, rest, agent == nil)
    }

    /// Option 3: every match in one list, in the agents' order, each row naming its agent unless `@` named it.
    @ViewBuilder
    private var flat: some View {
        let scope = scope
        let groups = scope.unknown ? [] : ModelFilter.groups(agents, query: scope.words, agent: scope.agent)
        let count = groups.reduce(0) { $0 + $1.models.count }
        if groups.isEmpty {
            empty
        } else {
            CCSectionHeader(scope.agent?.displayName ?? "All providers", count: count)
            CCCard(padding: 0) {
                VStack(spacing: 0) {
                    ForEach(groups, id: \.agent) { group in
                        ForEach(Array(group.models.enumerated()), id: \.element.value) { index, entry in
                            row(
                                group.agent, entry,
                                group.agent == groups.last?.agent && index == group.models.count - 1,
                                scope.agent == nil)
                        }
                    }
                }
            }
        }
    }

    /// Option 4: one card per provider, folded; the open one, or while searching every one with a match, shows its
    /// models under its row.
    @ViewBuilder
    private var folds: some View {
        let searched = query.trimmingCharacters(in: .whitespaces).isEmpty ? nil : ModelFilter.groups(agents, query: query)
        if searched?.isEmpty == true { empty }
        ForEach(agents, id: \.agent) { status in
            let match = searched?.first { $0.agent == status.agent }
            if searched == nil || match != nil {
                let open = match != nil || provider == status.agent
                let models = match?.models ?? status.models
                CCCard(padding: 0) {
                    VStack(spacing: 0) {
                        providerRow(status.agent, count: models.count, open: open, isLast: !open) {
                            provider = provider == status.agent ? nil : status.agent
                        }
                        if open {
                            ForEach(Array(models.enumerated()), id: \.element.value) { index, entry in
                                row(status.agent, entry, index == models.count - 1, false)
                            }
                        }
                    }
                }
                .id(status.agent)
            }
        }
    }

    /// Option 5: the chosen tab's models; a query that matches other providers first says which, above the keyboard,
    /// a tap moving there.
    @ViewBuilder
    private var tabbed: some View {
        if let provider {
            let elsewhere = query.trimmingCharacters(in: .whitespaces).isEmpty
                ? [] : ModelFilter.groups(agents, query: query).filter { $0.agent != provider }
            if !elsewhere.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: CC.space.xs) {
                        Text("Also in").ccType(CC.type.footnote).foregroundStyle(CC.text.tertiary).fixedSize()
                        ForEach(elsewhere, id: \.agent) { group in
                            CCBadge("\(group.agent.displayName) \(group.models.count)") { self.provider = group.agent }
                                .accessibilityIdentifier("picker-elsewhere-\(group.agent.rawValue)")
                        }
                    }
                }
                .scrollClipDisabled()
            }
            if let group = ModelFilter.groups(agents, query: query, agent: provider).first {
                Section {
                    rows(group)
                } header: {
                    heading(provider)
                }
            } else {
                empty
            }
        }
    }
}
