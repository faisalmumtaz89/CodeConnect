import CodeConnectKit
import SwiftUI

/// **The model choice of the This session sheet**: a search field on top, then a rail of the agents' marks down the
/// left and the models of the agent chosen on it beside it. What is typed searches every agent's models: the list then
/// holds each agent's matches under its pinned heading, the rail marks the agents that have some (the others dimmed),
/// and a mark chosen takes the list to its agent. The sheet's other settings (`above`) stand over the picker while it is
/// at rest; once the field has the keyboard, words are typed or another agent is chosen, the picker takes the sheet, its
/// rail kept in place while the list scrolls.
///
/// `choices` are every agent's, this session's agent first, in the menu's order (`StartContext.modelChoices`, the run's own
/// menus in its place); `row` draws one of them, given whether it ends its card.
struct HostedModelPicker<Above: View, Heading: View, Row: View>: View {
    let choices: [StartModelChoice]
    /// This session's agent, chosen on the rail while the picker is at rest.
    let home: StartAgent
    @ViewBuilder let above: () -> Above
    /// An agent's group heading.
    let heading: (StartAgent) -> Heading
    let row: (StartModelChoice, Bool) -> Row

    @State private var query = ""
    @State private var chosenAgent: StartAgent?
    @FocusState private var searching: Bool

    private var everyone: [ModelMatches] { ModelFilter.groups(choices, query: "") }
    private var found: [ModelMatches] { ModelFilter.groups(choices, query: query) }
    private var isSearching: Bool { !query.trimmingCharacters(in: .whitespaces).isEmpty }

    /// The rail's choice: the agent chosen, while it has a model the search keeps, else the first that has.
    private var shown: StartAgent? {
        let kept = found
        let wanted = chosenAgent ?? home
        return kept.contains { $0.agent == wanted } ? wanted : kept.first?.agent
    }

    private var listed: [ModelMatches] { isSearching ? found : found.filter { $0.agent == shown } }

    /// The picker has the reader's attention: the list takes the sheet.
    private var narrowed: Bool { searching || isSearching || shown != home }

    var body: some View {
        VStack(spacing: 0) {
            field
                .padding([.horizontal, .top], CC.space.md)
                .padding(.bottom, CC.space.sm)
            if narrowed {
                ScrollViewReader { reader in
                    HStack(alignment: .top, spacing: 0) {
                        rail(reader)
                        ScrollView { listColumn.padding(.trailing, CC.space.md).padding(.bottom, CC.space.md) }
                            .scrollDismissesKeyboard(.interactively)
                    }
                }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: CC.space.md) {
                        above().padding(.horizontal, CC.space.md)
                        HStack(alignment: .top, spacing: 0) {
                            rail(nil)
                            listColumn.padding(.trailing, CC.space.md)
                        }
                    }
                    .padding(.bottom, CC.space.md)
                }
                .scrollBounceBehavior(.basedOnSize)
                .scrollDismissesKeyboard(.interactively)
            }
        }
        .animation(CC.motion.medium, value: narrowed)
    }

    // MARK: Search

    private var field: some View {
        HStack(spacing: CC.space.xs) {
            CCIcon("magnifying-glass", size: 18)
                .foregroundStyle(CC.text.tertiary)
            TextField("", text: $query, prompt: Text("Search models").foregroundStyle(CC.text.placeholder))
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

    // MARK: Rail

    /// The agents' marks down the left edge, each as tall as a tap needs; its name is the VoiceOver label.
    private func rail(_ reader: ScrollViewProxy?) -> some View {
        let kept = Set(found.map(\.agent))
        return ScrollView {
            VStack(spacing: CC.space.xs) {
                ForEach(everyone.map(\.agent)) { agent in
                    mark(agent, kept: kept.contains(agent), reader: reader)
                }
            }
            .padding(.horizontal, CC.space.sm)
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize)
        .frame(width: CC.size.hitTarget + 2 * CC.space.sm)
        .fixedSize(horizontal: false, vertical: !narrowed)
    }

    private func mark(_ agent: StartAgent, kept: Bool, reader: ScrollViewProxy?) -> some View {
        let isOn = shown == agent
        return Button {
            chosenAgent = agent
            if isSearching { withAnimation(CC.motion.medium) { reader?.scrollTo(agent, anchor: .top) } }
        } label: {
            CCAgentMark(agent: AgentKind(agent))
                .frame(width: CC.size.hitTarget, height: CC.size.hitTarget)
                .background(
                    isOn ? Color.white.opacity(0.1) : .clear, in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                )
                .opacity(kept ? 1 : 0.35)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!kept)
        .accessibilityLabel(agent.displayName)
        .accessibilityAddTraits(isOn ? .isSelected : [])
        .accessibilityIdentifier("picker-provider-\(agent.rawValue)")
    }

    // MARK: List

    /// Each agent's matches under its heading, the heading pinned while they scroll.
    private var listColumn: some View {
        LazyVStack(alignment: .leading, spacing: CC.space.md, pinnedViews: [.sectionHeaders]) {
            if listed.isEmpty {
                Text("No model matches “\(query.trimmingCharacters(in: .whitespaces))”.")
                    .ccType(CC.type.footnote)
                    .foregroundStyle(CC.text.tertiary)
                    .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
            }
            ForEach(listed, id: \.agent) { group in
                Section {
                    CCCard(padding: 0) {
                        VStack(spacing: 0) {
                            ForEach(Array(group.choices.enumerated()), id: \.element) { index, choice in
                                row(choice, index == group.choices.count - 1)
                            }
                        }
                    }
                } header: {
                    heading(group.agent)
                }
                .id(group.agent)
            }
        }
    }
}
