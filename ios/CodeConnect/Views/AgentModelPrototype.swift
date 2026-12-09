#if DEBUG
    import CodeConnectKit
    import SwiftUI

    /// **The "Agent and model" sheet as the owner drew it, and five proposed designs of it** (debug builds only).
    ///
    /// `-CC_AGENT_MODEL_OPTION <0…5>` shows the New Session screen (Cancel, the title, the draft prompt) with the sheet
    /// over it instead of the home. 0 is the sheet as drawn: a plain list, an agent's mark and name over each agent's
    /// models, a title and a subtitle to a row, the chosen one checked, and an Effort row at the foot that opens a menu.
    /// 1…5 keep that layout and add a search, a way to narrow to one provider (All, and the providers that can start
    /// on this computer: `StartContext.modelChoices` holds no signed-out or missing agent) and an effort control of
    /// their own. `-CC_AGENT_MODEL_PICK <agent>:<model>` opens with that model chosen.
    ///
    /// Efforts come from `PickerEfforts`: a start's wire carries none yet, a run's menus do.
    enum AgentModelPrototype {
        static var option: Int? {
            guard let raw = UserDefaults.standard.string(forKey: "CC_AGENT_MODEL_OPTION"), let option = Int(raw),
                (0...5).contains(option)
            else { return nil }
            return option
        }

        /// The model `-CC_AGENT_MODEL_PICK agent:model` names, which the sheet opens with chosen.
        static func picked(from choices: [StartModelChoice]) -> StartModelChoice? {
            guard let raw = UserDefaults.standard.string(forKey: "CC_AGENT_MODEL_PICK"),
                let colon = raw.firstIndex(of: ":")
            else { return nil }
            let agent = String(raw[..<colon])
            let model = String(raw[raw.index(after: colon)...])
            return choices.first { $0.agent.rawValue == agent && $0.model == model }
        }
    }

    /// The New Session screen under the sheet: Cancel, the title, and the draft prompt in its rounded box.
    struct AgentModelHost: View {
        let option: Int
        @Environment(AppModel.self) private var model
        @State private var presented = true
        @State private var detent: PresentationDetent

        init(option: Int) {
            self.option = option
            // The sheet as drawn stands over the lower part of the screen; the proposals, with more to hold, open tall.
            _detent = State(initialValue: option == 0 ? .medium : CCSheetDetents.expanded)
        }

        @Environment(Machines.self) private var machines

        /// The computer a start would use: the first that can start, once the link says so.
        private var context: StartContext { machines.startContexts.first ?? StartContext(model: model) }

        var body: some View {
            VStack(spacing: CC.space.md) {
                ZStack {
                    Text("New Session").ccType(CC.type.headline).foregroundStyle(CC.text.primary)
                    HStack {
                        Text("Cancel").ccType(CC.type.body).foregroundStyle(CC.text.primary)
                        Spacer()
                    }
                }
                .frame(minHeight: CC.size.hitTarget)
                Text("Show the reset time next to each usage ring in the reply bar")
                    .ccType(CC.type.body)
                    .foregroundStyle(CC.text.primary)
                    .frame(maxWidth: .infinity, minHeight: 120, alignment: .topLeading)
                    .padding(CC.space.md)
                    .background(CC.color.surface, in: RoundedRectangle(cornerRadius: CC.radius.lg, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: CC.radius.lg, style: .continuous).strokeBorder(CC.color.border))
                Spacer()
            }
            .padding(.horizontal, CC.space.md)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(CC.color.bg)
            .sheet(isPresented: $presented) {
                AgentModelSheet(option: option, context: context, done: { presented = false })
                    .ccResizableSheet(selection: $detent)
            }
            .onChange(of: machines.startContexts.map(\.id), initial: true) { _, _ in
                for context in machines.startContexts { context.load() }
            }
        }
    }

    /// The sheet: its header, the controls over the list, the list, and the effort control at its foot.
    struct AgentModelSheet: View {
        let option: Int
        let context: StartContext
        let done: () -> Void

        @State private var query = ""
        /// The provider the list is narrowed to; nil is All.
        @State private var provider: StartAgent?
        @State private var picked: StartModelChoice?
        @State private var effort = "default"
        /// Option 1's inline levels and option 4's levels sheet.
        @State private var effortOpen = false
        /// Option 5's open provider.
        @State private var opened: StartAgent?
        @FocusState private var searching: Bool

        private var choices: [StartModelChoice] { context.modelChoices }
        private var current: StartModelChoice? {
            picked ?? AgentModelPrototype.picked(from: choices) ?? context.defaultChoice(for: nil)
        }

        /// The providers that can start here, in the menu's order.
        private var agents: [StartAgent] { ModelFilter.groups(choices, query: "").map(\.agent) }
        private var found: [ModelMatches] { ModelFilter.groups(choices, query: query) }
        private var isSearching: Bool { !query.trimmingCharacters(in: .whitespaces).isEmpty }
        private var groups: [ModelMatches] { found.filter { provider == nil || $0.agent == provider } }
        private func count(_ agent: StartAgent) -> Int { found.first { $0.agent == agent }?.choices.count ?? 0 }

        /// The efforts of the chosen model, Default first; none when it offers none.
        private var levels: [EffortChoice] {
            current.map { PickerEfforts.levels(agent: $0.agent, model: $0.model) } ?? []
        }

        private var effortLabel: String { levels.first { $0.value == effort }?.label ?? "Default" }

        var body: some View {
            VStack(spacing: 0) {
                header
                controls
                list
                effortArea
            }
            .background(CC.color.surfaceOverlay)
            .presentationBackground(CC.color.surfaceOverlay)
            .presentationDragIndicator(.visible)
            .onChange(of: current) { _, _ in
                // A model that does not offer the effort in force takes the model's own.
                if !levels.contains(where: { $0.value == effort }) { effort = "default" }
            }
        }

        // MARK: Header

        private var header: some View {
            ZStack {
                Text("Agent and model").ccType(CC.type.headline).foregroundStyle(CC.text.primary)
                HStack {
                    Spacer()
                    Button(action: done) {
                        Text("Done").ccType(CC.type.headline).foregroundStyle(CC.text.primary).ccHitTarget()
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("agent-model-done")
                }
            }
            .padding(.horizontal, CC.space.md)
            .padding(.top, CC.space.lg)
            .frame(minHeight: CC.size.hitTarget + CC.space.lg)
        }

        // MARK: Controls over the list

        @ViewBuilder private var controls: some View {
            switch option {
            case 1:
                VStack(spacing: CC.space.sm) {
                    searchField
                    providerChips
                }
                .padding(.horizontal, CC.space.md)
                .padding(.bottom, CC.space.sm)
            case 2:
                searchField.padding(.horizontal, CC.space.md).padding(.bottom, CC.space.sm)
            case 3:
                VStack(spacing: CC.space.xs) {
                    searchField.padding(.horizontal, CC.space.md)
                    providerTabs
                }
            case 4:
                filterField.padding(.horizontal, CC.space.md).padding(.bottom, CC.space.sm)
            case 5:
                searchField.padding(.horizontal, CC.space.md).padding(.bottom, CC.space.sm)
            default:
                EmptyView()
            }
        }

        private var searchField: some View {
            HStack(spacing: CC.space.xs) {
                CCIcon("magnifying-glass", size: 18).foregroundStyle(CC.text.tertiary)
                TextField("", text: $query, prompt: Text("Search models").foregroundStyle(CC.text.placeholder))
                    .ccType(CC.type.body)
                    .foregroundStyle(CC.text.primary)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .focused($searching)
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

        // MARK: Option 1: chips

        private var providerChips: some View {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: CC.space.xs) {
                    chip(nil)
                    ForEach(agents) { chip($0) }
                }
            }
            .scrollClipDisabled()
        }

        private func chip(_ agent: StartAgent?) -> some View {
            let isOn = provider == agent
            let name = agent?.shortName ?? "All"
            let shown = agent.map(count) ?? found.reduce(0) { $0 + $1.choices.count }
            return Button { provider = agent } label: {
                HStack(spacing: 6) {
                    if let agent { AgentIcon(AgentKind(agent), size: 13) } else { allMark }
                    Text(name).ccType(CC.type.footnote).fontWeight(.medium)
                    Text("\(shown)").ccType(CC.type.monoSmall).foregroundStyle(CC.text.tertiary)
                }
                .foregroundStyle(isOn ? CC.text.primary : CC.text.secondary)
                .padding(.horizontal, CC.space.sm)
                .frame(minHeight: CC.size.chip)
                .background(isOn ? Color.white.opacity(0.12) : Color.white.opacity(0.05), in: Capsule())
                .overlay(Capsule().strokeBorder(isOn ? Color.white.opacity(0.25) : .clear))
                .opacity(shown == 0 && !isOn ? 0.4 : 1)
                .fixedSize()
            }
            .buttonStyle(.plain)
            .accessibilityLabel(agent?.displayName ?? "All providers")
            .accessibilityAddTraits(isOn ? .isSelected : [])
            .accessibilityIdentifier("agent-model-provider-\(agent?.rawValue ?? "all")")
        }

        private var allMark: some View {
            Image(systemName: "square.grid.2x2").font(.system(size: 12, weight: .medium)).accessibilityHidden(true)
        }

        // MARK: Option 3: scope tabs

        private var providerTabs: some View {
            ScrollViewReader { reader in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: CC.space.md) {
                        tab(nil).id("all")
                        ForEach(agents) { tab($0).id($0.rawValue) }
                    }
                    .padding(.horizontal, CC.space.md)
                }
                .overlay(alignment: .bottom) { CCHairline() }
                .onChange(of: provider) { _, chosen in
                    withAnimation(CC.motion.medium) { reader.scrollTo(chosen?.rawValue ?? "all", anchor: .center) }
                }
            }
        }

        private func tab(_ agent: StartAgent?) -> some View {
            let isOn = provider == agent
            let shown = agent.map(count) ?? found.reduce(0) { $0 + $1.choices.count }
            return Button { provider = agent } label: {
                VStack(spacing: 6) {
                    HStack(spacing: 6) {
                        if let agent { AgentIcon(AgentKind(agent), size: 13) } else { allMark }
                        Text(agent?.shortName ?? "All").ccType(CC.type.footnote).fontWeight(.medium)
                        Text("\(shown)").ccType(CC.type.monoSmall).foregroundStyle(CC.text.tertiary)
                    }
                    .foregroundStyle(isOn ? CC.text.primary : CC.text.tertiary)
                    .fixedSize()
                    Rectangle().fill(isOn ? CC.text.primary : .clear).frame(height: 2)
                }
                .padding(.top, CC.space.xs)
                .opacity(shown == 0 && !isOn ? 0.4 : 1)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(agent?.displayName ?? "All providers")
            .accessibilityAddTraits(isOn ? .isSelected : [])
            .accessibilityIdentifier("agent-model-provider-\(agent?.rawValue ?? "all")")
        }

        // MARK: Option 4: a filter menu beside the field, the provider a token in it

        private var filterField: some View {
            HStack(spacing: CC.space.xs) {
                HStack(spacing: CC.space.xs) {
                    CCIcon("magnifying-glass", size: 18).foregroundStyle(CC.text.tertiary)
                    if let provider {
                        Button { self.provider = nil } label: {
                            HStack(spacing: 5) {
                                AgentIcon(AgentKind(provider), size: 12)
                                Text(provider.shortName).ccType(CC.type.footnote).fontWeight(.medium)
                                Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).accessibilityHidden(true)
                            }
                            .foregroundStyle(CC.text.primary)
                            .padding(.horizontal, CC.space.xs)
                            .frame(minHeight: 26)
                            .background(Color.white.opacity(0.12), in: Capsule())
                            .fixedSize()
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(provider.displayName), remove filter")
                        .accessibilityIdentifier("agent-model-token")
                    }
                    TextField("", text: $query, prompt: Text(provider == nil ? "Search models" : "Search").foregroundStyle(CC.text.placeholder))
                        .ccType(CC.type.body)
                        .foregroundStyle(CC.text.primary)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.search)
                        .focused($searching)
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
                Menu {
                    Picker("Provider", selection: $provider) {
                        Text("All providers · \(found.reduce(0) { $0 + $1.choices.count })").tag(StartAgent?.none)
                        ForEach(agents) { agent in
                            Text("\(agent.displayName) · \(count(agent))").tag(StartAgent?.some(agent))
                        }
                    }
                } label: {
                    Image(systemName: provider == nil ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                        .font(.system(size: 24, weight: .regular))
                        .foregroundStyle(provider == nil ? CC.text.secondary : CC.text.primary)
                        .frame(width: CC.size.hitTarget, height: CC.size.controlMd)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Filter by provider")
                .accessibilityValue(provider?.displayName ?? "All providers")
                .accessibilityIdentifier("agent-model-filter")
            }
        }

        // MARK: The list

        @ViewBuilder private var list: some View {
            switch option {
            case 2: indexedList
            case 5: accordion
            default: sections(groups)
            }
        }

        /// The plain list: each agent's mark and name, then its models, one row each.
        private func sections(_ groups: [ModelMatches]) -> some View {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if groups.isEmpty { none }
                    ForEach(groups, id: \.agent) { group in
                        agentLabel(group.agent)
                        ForEach(Array(group.choices.enumerated()), id: \.offset) { index, choice in
                            row(choice, last: index == group.choices.count - 1)
                                .id("\(group.agent.rawValue).\(index)")
                        }
                    }
                }
                // A provider chosen starts the list again from its top, with rows of its own.
                .id(provider?.rawValue ?? "all")
                .padding(.bottom, CC.space.md)
            }
            .scrollDismissesKeyboard(.interactively)
            .scrollBounceBehavior(.basedOnSize)
        }

        private var none: some View {
            Text("No model matches “\(query.trimmingCharacters(in: .whitespaces))”.")
                .ccType(CC.type.footnote)
                .foregroundStyle(CC.text.tertiary)
                .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                .padding(.horizontal, CC.space.md)
        }

        private func agentLabel(_ agent: StartAgent) -> some View {
            HStack(spacing: 6) {
                AgentIcon(AgentKind(agent), size: 13)
                Text(agent.displayName).ccType(CC.type.footnote)
            }
            .foregroundStyle(CC.text.tertiary)
            .padding(.horizontal, CC.space.md)
            .padding(.top, CC.space.sm)
            .padding(.bottom, CC.space.xs)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
        }

        private func subtitle(_ choice: StartModelChoice) -> String {
            choice.detail ?? (choice.isDefault ? "\(choice.agent.displayName)’s own choice" : choice.model ?? "")
        }

        private func row(_ choice: StartModelChoice, last: Bool) -> some View {
            let isChosen = current == choice
            return Button { picked = choice } label: {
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

        // MARK: Option 2: an index strip of marks at the trailing edge

        private var indexedList: some View {
            sections(groups)
                .safeAreaPadding(.trailing, 34)
                .overlay(alignment: .trailing) { indexStrip }
        }

        private var indexStrip: some View {
            let stops: [StartAgent?] = [nil] + agents
            let cell: CGFloat = 34
            return VStack(spacing: 0) {
                ForEach(Array(stops.enumerated()), id: \.offset) { _, agent in
                    let isOn = provider == agent
                    let hasMatch = agent.map { count($0) > 0 } ?? !found.isEmpty
                    Group {
                        if let agent { AgentIcon(AgentKind(agent), size: 14) } else { allMark }
                    }
                    .foregroundStyle(isOn ? CC.text.primary : CC.text.tertiary)
                    .frame(width: 28, height: cell)
                    .background(isOn ? Color.white.opacity(0.14) : .clear, in: Capsule())
                    .opacity(hasMatch || isOn ? 1 : 0.35)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(agent?.displayName ?? "All providers")
                    .accessibilityAddTraits(isOn ? [.isButton, .isSelected] : .isButton)
                    .accessibilityIdentifier("agent-model-provider-\(agent?.rawValue ?? "all")")
                    .accessibilityAction { provider = agent }
                }
            }
            .padding(.vertical, 4)
            .frame(width: 32)
            .background(Color.white.opacity(0.05), in: Capsule())
            .contentShape(Capsule())
            // A finger drawn down the strip chooses each mark it crosses, as an index's does.
            .gesture(
                DragGesture(minimumDistance: 0).onChanged { drag in
                    let at = Int((drag.location.y - 4) / cell)
                    if stops.indices.contains(at), provider != stops[at] { provider = stops[at] }
                }
            )
            .padding(.trailing, 4)
            .padding(.bottom, CC.space.sm)
            .frame(maxHeight: .infinity, alignment: .center)
        }

        // MARK: Option 5: providers folded, one open at a time

        private var accordion: some View {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if found.isEmpty { none }
                    ForEach(found, id: \.agent) { group in
                        let isOpen = isSearching || opened == group.agent
                        providerRow(group, open: isOpen)
                        if isOpen {
                            openRows(group)
                        }
                    }
                }
                .padding(.bottom, CC.space.md)
            }
            .scrollDismissesKeyboard(.interactively)
            .scrollBounceBehavior(.basedOnSize)
            .onAppear { opened = current?.agent }
        }

        /// The open provider's models in a scroll area of their own, 288 pt at most, so the providers under it stay in
        /// sight; while searching every provider with a match is open and the page scrolls.
        @ViewBuilder private func openRows(_ group: ModelMatches) -> some View {
            let rows = VStack(spacing: 0) {
                ForEach(Array(group.choices.enumerated()), id: \.offset) { index, choice in
                    row(choice, last: index == group.choices.count - 1)
                }
            }
            if isSearching {
                rows
            } else {
                ScrollView { rows }
                    .frame(height: min(CGFloat(group.choices.count) * 57, 288))
                    .scrollBounceBehavior(.basedOnSize)
            }
        }

        /// A provider's row: its mark and name, the chosen model's name beside them when it is this provider's, how many
        /// models it has, and the caret that says whether it is open.
        private func providerRow(_ group: ModelMatches, open: Bool) -> some View {
            Button {
                withAnimation(CC.motion.medium) { opened = opened == group.agent ? nil : group.agent }
            } label: {
                HStack(spacing: CC.space.sm) {
                    AgentIcon(AgentKind(group.agent), size: 16).foregroundStyle(CC.text.secondary)
                    Text(group.agent.displayName).ccType(CC.type.callout).foregroundStyle(CC.text.primary).ccFade()
                    Spacer(minLength: CC.space.xs)
                    if !open, current?.agent == group.agent, let current {
                        Text(current.label).ccType(CC.type.footnote).foregroundStyle(CC.text.tertiary).ccFade()
                            .frame(maxWidth: 120, alignment: .trailing)
                    }
                    CCCountChip(group.choices.count)
                    CCIcon(open ? "caret-down" : "caret-right", size: 14, weight: .semibold)
                        .foregroundStyle(CC.text.tertiary)
                }
                .padding(.horizontal, CC.space.md)
                .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
                .background(Color.white.opacity(0.04))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(open ? [.isButton, .isSelected] : .isButton)
            .accessibilityIdentifier("agent-model-provider-\(group.agent.rawValue)")
        }

        // MARK: The effort control

        @ViewBuilder private var effortArea: some View {
            VStack(spacing: 0) {
                CCHairline()
                if levels.isEmpty {
                    quietEffort
                } else {
                    switch option {
                    case 1: inlineEffort
                    case 2: EffortStepper(levels: levels, selection: $effort)
                    case 3: EffortSlider(levels: levels, selection: $effort)
                    case 4: sheetEffort
                    case 5: EffortPills(levels: levels, selection: $effort)
                    default: menuEffort
                    }
                }
            }
            .background(CC.color.surfaceOverlay)
        }

        /// A model that offers no effort: the row stays, so the sheet does not change height as models are chosen, and
        /// says so quietly.
        private var quietEffort: some View {
            HStack {
                Text("Effort").ccType(CC.type.callout).foregroundStyle(CC.text.tertiary)
                Spacer()
                Text("Not offered by \(current?.agent.displayName ?? "this agent")").ccType(CC.type.footnote)
                    .foregroundStyle(CC.text.tertiary).ccFade()
            }
            .padding(.horizontal, CC.space.md)
            .frame(minHeight: 56)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("agent-model-effort")
        }

        /// As drawn: the row's label left, the level and an up-down chevron right, a menu of the levels.
        private var menuEffort: some View {
            Menu {
                Picker("Effort", selection: $effort) {
                    ForEach(levels, id: \.value) { Text($0.label).tag($0.value) }
                }
            } label: {
                effortRowLabel(chevron: "chevron.up.chevron.down")
            }
            .accessibilityLabel("Effort")
            .accessibilityValue(effortLabel)
            .accessibilityIdentifier("agent-model-effort")
        }

        private func effortRowLabel(chevron: String) -> some View {
            HStack(spacing: CC.space.xs) {
                Text("Effort").ccType(CC.type.callout).foregroundStyle(CC.text.primary)
                Spacer()
                Text(effortLabel).ccType(CC.type.callout).foregroundStyle(CC.text.secondary)
                Image(systemName: chevron).font(.system(size: 13, weight: .semibold)).foregroundStyle(CC.text.tertiary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, CC.space.md)
            .frame(minHeight: 56)
            .contentShape(Rectangle())
        }

        /// Option 1: the row opens the levels in place, as one segmented row under it.
        private var inlineEffort: some View {
            VStack(spacing: 0) {
                Button {
                    withAnimation(CC.motion.medium) { effortOpen.toggle() }
                } label: {
                    effortRowLabel(chevron: effortOpen ? "chevron.up" : "chevron.down")
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(.isButton)
                .accessibilityLabel("Effort")
                .accessibilityValue(effortLabel)
                .accessibilityIdentifier("agent-model-effort")
                if effortOpen {
                    EffortSegments(levels: levels, selection: $effort)
                        .padding(.horizontal, CC.space.md)
                        .padding(.bottom, CC.space.sm)
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                }
            }
        }

        /// Option 4: the row opens a short sheet that names each level.
        private var sheetEffort: some View {
            Button { effortOpen = true } label: {
                effortRowLabel(chevron: "chevron.right")
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Effort")
            .accessibilityValue(effortLabel)
            .accessibilityIdentifier("agent-model-effort")
            .sheet(isPresented: $effortOpen) {
                EffortLevelsSheet(
                    model: current.map { "\($0.agent.displayName) · \($0.label)" } ?? "this model", levels: levels, selection: $effort)
                    .ccFittedSheet()
            }
        }
    }
#endif
