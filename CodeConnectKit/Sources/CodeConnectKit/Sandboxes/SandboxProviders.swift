import Foundation
import Observation

/// What Settings › Integrations says of each sandbox provider, in the words both apps say it in.
extension SandboxProvider {
    /// The row's name; the provider is named as it names itself elsewhere ("Vercel").
    public var listName: String { self == .vercel ? "Vercel Sandbox" : displayName }

    /// The two letters at most in the row's round mark.
    public var mark: String {
        switch self {
        case .e2b: "E2"
        case .daytona: "D"
        case .vercel: "V"
        }
    }

    /// The one fact that matters when choosing, under the name.
    public var fact: String {
        switch self {
        case .e2b: "Runs 1 hour at a time on the free plan."
        case .daytona: "Can’t notify you until Tier 3."
        case .vercel: "Runs 45 minutes at a time on the free plan."
        }
    }

    /// Where to make the key, under the API key field: the words, the page named as a link, and what follows it.
    public var keyStep: KeyStep {
        switch self {
        case .e2b:
            KeyStep(before: "Copy an API key from the ", link: "E2B Console › API keys", url: "https://console.e2b.dev/?tab=keys",
                    after: ". New accounts get $100 of free credit.")
        case .daytona:
            KeyStep(before: "Create a key on Daytona’s ", link: "Dashboard › API Keys", url: "https://app.daytona.io/dashboard/keys",
                    after: ": give it a name and an expiry, and tick Sandboxes and Snapshots (write and delete).")
        case .vercel:
            KeyStep(before: "Create a token on Vercel’s ", link: "Account Settings › Tokens", url: "https://vercel.com/account/tokens",
                    after: ": under Scope pick your team (not Full Account), then All Projects, and choose an expiry.")
        }
    }

    /// The provider's own page for what the sandboxes cost, in dollars.
    public var billingURL: String {
        switch self {
        case .e2b: "https://console.e2b.dev/?tab=billing"
        case .daytona: "https://app.daytona.io/dashboard/billing"
        case .vercel: "https://vercel.com/dashboard/usage"
        }
    }

    public struct KeyStep: Sendable, Hashable {
        public let before: String
        public let link: String
        public let url: String
        public let after: String
    }
}

public enum SandboxWords {
    public static let group = "Sandboxes"
    public static let groupLine = "A cloud computer for one session, on your own key. Moves use the Default; Start offers it first."
    public static let defaultTag = "Default"
    public static let addKey = "Add Key"
    public static let apiKey = "API key"
    public static let monthlyCap = "Monthly cap"
    public static let capUnit = "vCPU-hours"
    public static let keptInKeychain = "Kept in your iCloud Keychain."
    public static let changeCap = "Change Cap"
    public static let replaceKey = "Replace Key"
    public static let capOnTheMac = "Change the cap on a Mac"

    public static func billing(_ provider: SandboxProvider) -> String { "Usage and Billing on \(provider.displayName)" }
    public static func remove(_ provider: SandboxProvider) -> String { "Remove \(provider.displayName)" }
    public static func addTitle(_ provider: SandboxProvider) -> String { "Add \(provider.displayName)" }
    public static func replaceTitle(_ provider: SandboxProvider) -> String { "Replace \(provider.displayName)’s key" }
    public static func capTitle(_ provider: SandboxProvider) -> String { "\(provider.displayName)’s monthly cap" }
    public static func billedTo(_ provider: SandboxProvider) -> String {
        "Sessions you send to \(provider.displayName) are billed to that account."
    }
    public static func capNote(_ provider: SandboxProvider) -> String {
        "vCPUs × running time. At the cap, \(provider.displayName) sessions pause and ask you."
    }

    /// Why Remove waits: sandboxes the provider still holds for sessions, whatever state they are in (LC7).
    public static func onProvider(_ count: Int, _ provider: SandboxProvider) -> String {
        count == 1 ? "1 session is on \(provider.displayName)" : "\(count) sessions are on \(provider.displayName)"
    }

    /// Removing a provider's key and cap from this device, in the words both apps ask with.
    public static func removal(_ provider: SandboxProvider) -> AskWords {
        AskWords(
            title: "Remove \(provider.displayName)?",
            items: [.init(mark: "key", words: "Your devices forget its key and cap")],
            note: "You can add it again with Add Key.", cancel: "Cancel", confirm: "Remove")
    }

    /// This month's use against the cap, as the row says it.
    public static func use(_ budget: SandboxBudget) -> String {
        let used = number(budget.used.rounded(.down))
        return budget.hasCap ? "\(used) of \(number(budget.cap)) \(capUnit)" : "\(used) \(capUnit)"
    }

    private static func number(_ value: Double) -> String {
        value == value.rounded() ? String(Int(value)) : String(format: "%.1f", value)
    }

    /// The cap as the person typed it: nothing for none, hours otherwise, and anything else is not a cap.
    public enum CapEntry: Equatable, Sendable {
        case none
        case hours(Double)
        case invalid
    }

    public static func capEntry(_ text: String) -> CapEntry {
        let words = text.trimmingCharacters(in: .whitespaces)
        if words.isEmpty { return .none }
        guard let hours = Double(words), hours.isFinite, hours > 0, hours < SandboxBudget.unlimited else { return .invalid }
        return .hours(hours)
    }
}

/// The Sandboxes group of Settings › Integrations: a row for each provider, its key, cap and use, the Default, and
/// what adding, changing and removing a provider does. The keys, caps and Default live in the synced store, so every
/// device of the person's shows the same.
@MainActor @Observable
public final class SandboxProviders {
    /// The synced store, as the page reads and writes it.
    public struct Store: Sendable {
        var key: @Sendable (SandboxProvider) -> String?
        var setKey: @Sendable (SandboxProvider, String?) throws -> Void
        var budget: @Sendable (SandboxProvider) -> SandboxBudget
        var setCap: @Sendable (SandboxProvider, Double?) throws -> Void
        var chosen: @Sendable () -> SandboxProvider?
        var choose: @Sendable (SandboxProvider?) throws -> Void
        var place: @Sendable () -> AgentPlace?
        var setPlace: @Sendable (AgentPlace) throws -> Void

        public static let synced = Store(
            key: { SandboxRecords.key(for: $0) }, setKey: { try SandboxRecords.setKey($1, for: $0) },
            budget: { .current(for: $0) }, setCap: { try SandboxBudget.setCap($1, for: $0) },
            chosen: { SandboxRecords.chosenProvider() }, choose: { try SandboxRecords.choose($0) },
            place: { SandboxRecords.agentPlace() }, setPlace: { try SandboxRecords.setAgentPlace($0) })

        public init(
            key: @escaping @Sendable (SandboxProvider) -> String?,
            setKey: @escaping @Sendable (SandboxProvider, String?) throws -> Void,
            budget: @escaping @Sendable (SandboxProvider) -> SandboxBudget,
            setCap: @escaping @Sendable (SandboxProvider, Double?) throws -> Void,
            chosen: @escaping @Sendable () -> SandboxProvider?,
            choose: @escaping @Sendable (SandboxProvider?) throws -> Void,
            place: @escaping @Sendable () -> AgentPlace? = { nil },
            setPlace: @escaping @Sendable (AgentPlace) throws -> Void = { _ in }
        ) {
            self.key = key
            self.setKey = setKey
            self.budget = budget
            self.setCap = setCap
            self.chosen = chosen
            self.choose = choose
            self.place = place
            self.setPlace = setPlace
        }
    }

    /// What asks the provider: whether it takes a key, and how many sandboxes it holds for sessions.
    public struct Provider: Sendable {
        var verify: @Sendable (SandboxProvider, String) async throws -> Void
        var held: @Sendable (SandboxProvider, String) async throws -> Int
        /// What a provider gets ready once its key is kept, so a first start need not: E2B builds its template.
        var prepare: @Sendable (SandboxProvider, String) async -> Void

        public static let live = Provider(
            verify: { try await $0.verify(key: $1) }, held: { try await $0.held(key: $1) },
            prepare: { provider, key in
                guard provider == .e2b else { return }
                try? await E2B(key: key, release: .app()).checkKey()
            })

        public init(verify: @escaping @Sendable (SandboxProvider, String) async throws -> Void,
                    held: @escaping @Sendable (SandboxProvider, String) async throws -> Int,
                    prepare: @escaping @Sendable (SandboxProvider, String) async -> Void = { _, _ in }) {
            self.verify = verify
            self.held = held
            self.prepare = prepare
        }
    }

    public struct Row: Identifiable, Sendable {
        public let provider: SandboxProvider
        public let added: Bool
        public let isDefault: Bool
        public let budget: SandboxBudget
        public var id: SandboxProvider { provider }
    }

    private static let synced = SandboxProviders()

    /// The providers an app draws: the synced store and the providers themselves, one instance for every screen, so a
    /// Default or a key changed in Settings is what the fleet and Start read at once; or, in a Debug build launched with
    /// `-CC_FIXTURE_SANDBOXES YES`, `fixture()`.
    public static func app() -> SandboxProviders {
        #if DEBUG
            if UserDefaults.standard.bool(forKey: "CC_FIXTURE_SANDBOXES") { return fixture() }
        #endif
        return synced
    }

    /// What a provider added where the cap is not asked (the iPhone) starts at, in vCPU-hours.
    public static let startingCap = 500.0

    public private(set) var agentPlace = AgentPlace.ask

    public func choose(_ place: AgentPlace) throws {
        try store.setPlace(place)
        agentPlace = place
    }

    private let store: Store
    private let asks: Provider
    public private(set) var rows: [Row] = []
    /// Told when a provider's key is replaced, so the links held to its sandboxes, which carry the old key, are dialled
    /// again with the new.
    @ObservationIgnored public var keyReplaced: (SandboxProvider) -> Void = { _ in }
    /// Told when a provider's cap is changed, so a session paused at the old cap carries on once its budget has room.
    @ObservationIgnored public var capChanged: (SandboxProvider) -> Void = { _ in }

    public init(store: Store = .synced, provider: Provider = .live) {
        self.store = store
        self.asks = provider
        reload()
    }

    /// Reads the store again: another device may have written it.
    public func reload() {
        agentPlace = store.place() ?? agentPlace
        let chosen = store.chosen()
        rows = SandboxProvider.allCases.sorted { $0.listName < $1.listName }.map { provider in
            let added = store.key(provider) != nil
            return Row(provider: provider, added: added, isDefault: added && chosen == provider, budget: store.budget(provider))
        }
    }

    /// Adds `provider` on `key`, which the provider must take, with its monthly cap: `cap` nil for none. The first
    /// provider added becomes the Default. Throws the provider's own words when it refuses the key.
    public func add(_ provider: SandboxProvider, key: String, cap: Double?) async throws {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        try await asks.verify(provider, key)
        let first = !rows.contains { $0.added }
        try store.setKey(provider, key)
        try store.setCap(provider, cap ?? SandboxBudget.unlimited)
        if first { try store.choose(provider) }
        reload()
        let prepare = asks.prepare
        Task { await prepare(provider, key) }
    }

    /// Replaces the key, kept as the cap and the Default were.
    public func replaceKey(_ provider: SandboxProvider, key: String) async throws {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        try await asks.verify(provider, key)
        try store.setKey(provider, key)
        reload()
        keyReplaced(provider)
    }

    public func setCap(_ provider: SandboxProvider, cap: Double?) throws {
        try store.setCap(provider, cap ?? SandboxBudget.unlimited)
        reload()
        capChanged(provider)
    }

    /// Makes `provider` the one moves use; nothing starts paying on another account without this click.
    public func makeDefault(_ provider: SandboxProvider) throws {
        guard rows.first(where: { $0.provider == provider })?.added == true else { return }
        try store.choose(provider)
        reload()
    }

    /// How many sandboxes the provider holds for sessions: paused, failed, waiting for deletion or still being made, on
    /// any device (LC7). Throws when the provider cannot be asked.
    public func held(by provider: SandboxProvider) async throws -> Int {
        guard let key = store.key(provider) else { return 0 }
        return try await asks.held(provider, key)
    }

    /// Forgets the provider's key and cap. Removing the Default leaves none.
    public func remove(_ provider: SandboxProvider) throws {
        try store.setKey(provider, nil)
        try store.setCap(provider, nil)
        if store.chosen() == provider { try store.choose(nil) }
        reload()
    }
}

extension SandboxProvider {
    /// Asks the provider with `key` for one cheap fact, so a key it refuses is known before it is kept. Vercel: the
    /// token's scopes, which must be one team's; the team's CodeConnect project is made the first time and kept.
    func verify(key: String) async throws {
        let release = SandboxRelease(version: "", image: "", installer: Data(), versions: Data())
        switch self {
        case .e2b: _ = try await E2B(key: key, release: release).list()
        case .daytona: try await Daytona(key: key, release: release).checkKey()
        case .vercel:
            let client = try await client(key: key, release: release, project: SandboxRecords.project(for: self))
            if let project = client.project { try SandboxRecords.setProject(project, for: self) }
        }
    }

    func held(key: String) async throws -> Int {
        let release = SandboxRelease(version: "", image: "", installer: Data(), versions: Data())
        return try await SandboxCleanup.inventory(of: client(key: key, release: release, project: SandboxRecords.project(for: self))).count
    }
}

#if DEBUG
    extension SandboxProviders {
        private final class Memory: @unchecked Sendable {
            private let lock = NSLock()
            private var keys: [SandboxProvider: String] = [.daytona: "daytona-key", .e2b: "e2b-key"]
            private var caps: [SandboxProvider: Double] = [.daytona: 500, .e2b: 500]
            private var chosen: SandboxProvider? = .e2b
            private var place: AgentPlace?

            func read<T>(_ body: (Memory) -> T) -> T { lock.withLock { body(self) } }
            func write(_ body: (Memory) -> Void) { lock.withLock { body(self) } }

            var store: Store {
                Store(
                    key: { p in self.read { $0.keys[p] } }, setKey: { p, key in self.write { $0.keys[p] = key } },
                    budget: { p in self.read { SandboxBudget(cap: $0.caps[p] ?? 500, used: p == .e2b ? 38.4 : 0) } },
                    setCap: { p, cap in self.write { $0.caps[p] = cap } },
                    chosen: { self.read { $0.chosen } }, choose: { p in self.write { $0.chosen = p } },
                    place: { self.read { $0.place } }, setPlace: { p in self.write { $0.place = p } })
            }
        }

        /// Daytona and E2B added, E2B the Default, Vercel not, as the boards draw the page. A provider takes any key
        /// but one that reads "refused", and holds `held` sandboxes for sessions.
        public static func fixture(held: Int = 0) -> SandboxProviders {
            SandboxProviders(
                store: Memory().store,
                provider: Provider(
                    verify: { _, key in
                        if key == "refused" { throw SandboxError.refused(401, "Invalid API key.") }
                    },
                    held: { _, _ in held }))
        }
    }
#endif
