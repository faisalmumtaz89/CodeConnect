import Foundation

/// What the Mac's session list keeps across launches, per Mac: the sessions pinned (first first), the projects hidden
/// (by key, with the name each had when hidden), the parents whose sub-sessions are unfolded, and how the list is
/// grouped and sorted.
public struct ListKept: Equatable, Sendable {
    public var pinned: [String] = []
    public var hidden: [String: String] = [:]
    public var opened: Set<String> = []
    public var grouping: SessionList.Grouping = .project
    public var sort: SessionList.Sort = .latestActivity

    private static let pinnedKey = "sessions.pinned"
    private static let hiddenKey = "projects.hidden"
    private static let openedKey = "sessions.opened"
    private static let groupingKey = "sessions.grouping"
    private static let sortKey = "sessions.sort"

    public init(
        pinned: [String] = [], hidden: [String: String] = [:], opened: Set<String> = [],
        grouping: SessionList.Grouping = .project, sort: SessionList.Sort = .latestActivity
    ) {
        self.pinned = pinned
        self.hidden = hidden
        self.opened = opened
        self.grouping = grouping
        self.sort = sort
    }

    /// As `defaults` last kept it; what it never kept, or keeps in a shape this build does not read, as new.
    public init(_ defaults: UserDefaults) {
        pinned = defaults.stringArray(forKey: Self.pinnedKey) ?? []
        hidden = defaults.dictionary(forKey: Self.hiddenKey) as? [String: String] ?? [:]
        opened = Set(defaults.stringArray(forKey: Self.openedKey) ?? [])
        grouping = defaults.string(forKey: Self.groupingKey).flatMap(SessionList.Grouping.init(rawValue:)) ?? .project
        sort = defaults.string(forKey: Self.sortKey).flatMap(SessionList.Sort.init(rawValue:)) ?? .latestActivity
    }

    public func keep(in defaults: UserDefaults) {
        defaults.set(pinned, forKey: Self.pinnedKey)
        defaults.set(hidden, forKey: Self.hiddenKey)
        defaults.set(opened.sorted(), forKey: Self.openedKey)
        defaults.set(grouping.rawValue, forKey: Self.groupingKey)
        defaults.set(sort.rawValue, forKey: Self.sortKey)
    }
}
