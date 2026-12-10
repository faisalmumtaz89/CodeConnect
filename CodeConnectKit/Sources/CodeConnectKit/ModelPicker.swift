import Foundation

/// One agent's choices that a model search kept, in the order the picker lists them.
public struct ModelMatches: Hashable, Sendable {
    public let agent: StartAgent
    public let choices: [StartModelChoice]
}

/// The model picker's search, the same in both apps, over every agent's choices at once.
public enum ModelFilter {
    /// The agents with a choice the query matches, each with its matching choices, both in the order `choices` lists
    /// them. A choice matches when every word of the query is in its agent's name, label, model or description, in any
    /// case; a query of no words matches every choice.
    public static func groups(_ choices: [StartModelChoice], query: String) -> [ModelMatches] {
        let words = query.split(whereSeparator: \.isWhitespace)
        var agents: [StartAgent] = []
        var kept: [StartAgent: [StartModelChoice]] = [:]
        for choice in choices {
            let text = [choice.agent.displayName, choice.label, choice.model ?? "", choice.detail ?? ""]
                .joined(separator: "\n")
            guard words.allSatisfy({ text.range(of: $0, options: .caseInsensitive) != nil }) else { continue }
            if kept[choice.agent] == nil { agents.append(choice.agent) }
            kept[choice.agent, default: []].append(choice)
        }
        return agents.map { ModelMatches(agent: $0, choices: kept[$0] ?? []) }
    }
}

extension StartModelChoice {
    /// A model of a run's own menus, as the run's model picker lists it beside every other agent's.
    public init(running agent: StartAgent, model: MenuModel) {
        self.init(agent: agent, model: model.value, label: model.label, detail: model.detail)
    }
}
