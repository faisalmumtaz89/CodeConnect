import Foundation

/// **A model's effort levels as every picker lists them**: the levels from the weakest to the strongest, without the
/// agent's own "default" level, which is no strength (a picker's Default stands for it). The agents name levels in
/// their own order (some strongest first), so the order is the app's: none and off, minimal, low, medium, high, xhigh,
/// max, ultra. A name with no rank keeps the slot it had among the others, so an unknown level is never moved past a
/// known one.
public struct EffortScale: Sendable, Hashable {
    /// The level an agent names its own default by, and what a run is sent to go back to it (`protocol::DEFAULT_EFFORT`).
    public static let defaultLevel = "default"

    /// How an effort control words its Default, the same in both apps: "Default", and "Default · Medium" where the
    /// model's wire names the level it runs at by default (`level`) and lists it (`listed`).
    public static func defaultLabel(level: String?, listed: [String]) -> String {
        guard let level, listed.contains(level) else { return "Default" }
        return "Default · \(EffortConfirmation.label(for: level))"
    }

    /// The strengths, weakest first.
    public let steps: [EffortChoice]

    public init(_ levels: [EffortChoice]) {
        let strengths = levels.filter { $0.value.lowercased() != Self.defaultLevel }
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
