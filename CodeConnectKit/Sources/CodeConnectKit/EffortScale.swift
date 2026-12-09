import Foundation

/// **A model's effort levels as every picker lists them**: the agent's own "default" level apart, then the levels from
/// the weakest to the strongest. The agents name levels in their own order (some strongest first), so the order is
/// the app's: none and off, minimal, low, medium, high, xhigh, max, ultra. A name with no rank keeps the slot it had
/// among the others, so an unknown level is never moved past a known one.
public struct EffortScale: Sendable, Hashable {
    /// The agent's own default as a level to choose, when it lists one; it is no strength.
    public let auto: EffortChoice?
    /// The strengths, weakest first.
    public let steps: [EffortChoice]

    public init(_ levels: [EffortChoice]) {
        auto = levels.first { $0.value.lowercased() == "default" }
        let strengths = levels.filter { $0.value.lowercased() != "default" }
        let ranked = strengths.enumerated()
            .compactMap { at, level in Self.rank(level).map { (rank: $0, at: at, level: level) } }
            .sorted { ($0.rank, $0.at) < ($1.rank, $1.at) }
            .map(\.level)
        var next = 0
        steps = strengths.map { level in
            guard Self.rank(level) != nil else { return level }
            defer { next += 1 }
            return ranked[next]
        }
    }

    private static let ranks = [
        "none": 0, "off": 0, "minimal": 1, "low": 2, "medium": 3, "high": 4, "xhigh": 5, "max": 6, "ultra": 7,
    ]

    private static func rank(_ level: EffortChoice) -> Int? { ranks[level.value.lowercased()] }
}
