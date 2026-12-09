import Foundation

/// Which model picker both apps draw: `-CC_PICKER_OPTION <0…5>` in a debug build, 0 (the picker as it ships) when
/// absent, out of range, and in every release build.
public enum PickerOption {
    public static var current: Int {
        #if DEBUG
            let option = UserDefaults.standard.integer(forKey: "CC_PICKER_OPTION")
            return (0...5).contains(option) ? option : 0
        #else
            return 0
        #endif
    }
}

/// One agent's models that a search kept, in the agent's own order.
public struct ModelMatches: Hashable, Sendable {
    public let agent: StartAgent
    public let models: [StartModel]
}

/// The model picker's search, over every agent's models at once.
public enum ModelFilter {
    /// The agents with a model the query matches, in the order given, each with its matching models; with `agent`,
    /// that agent's alone. A model matches when every word of the query is in its label, value or detail, in any
    /// case; a query of no words matches every model.
    public static func groups(_ agents: [StartAgentStatus], query: String, agent: StartAgent? = nil) -> [ModelMatches] {
        let words = query.split(whereSeparator: \.isWhitespace)
        return agents.filter { agent == nil || $0.agent == agent }.compactMap { status in
            let models = status.models.filter { model in
                let text = [model.label, model.value, model.detail ?? ""].joined(separator: "\n")
                return words.allSatisfy { text.range(of: $0, options: .caseInsensitive) != nil }
            }
            return models.isEmpty ? nil : ModelMatches(agent: status.agent, models: models)
        }
    }

    /// How many of each agent's models the query matches, every agent given counted, 0 included.
    public static func counts(_ agents: [StartAgentStatus], query: String) -> [StartAgent: Int] {
        let found = Dictionary(uniqueKeysWithValues: groups(agents, query: query).map { ($0.agent, $0.models.count) })
        return Dictionary(uniqueKeysWithValues: agents.map { ($0.agent, found[$0.agent] ?? 0) })
    }
}
