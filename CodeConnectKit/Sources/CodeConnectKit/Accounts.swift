import Foundation

/// One account an agent can start on, kept by the computer (`accounts`, minor 48): its id, its agent, the name the
/// person gave it, and whether its agent says it is signed in.
public struct AgentAccount: Decodable, Hashable, Sendable, Identifiable {
    /// The computer's own id for it.
    public let id: String
    /// The agent as the computer names it; one this build does not know is kept and shown nowhere.
    public let agent: String
    public let providerID: String?
    public let sameAs: String?
    public let label: String
    /// Whether its agent says it is signed in; nil when the computer does not know.
    public let signedIn: Bool?
    /// A sign-in for it is going on the computer, waiting on the browser.
    public let signingIn: Bool
    /// The verified address kept while the account is signed out.
    public let email: String?
    /// What its agent says of it; nil until the computer has read it.
    public let facts: AccountFacts?
    public let factsPending: Bool
    /// The person allowed this Claude account in sandboxes (minor 102).
    public let sandboxes: Bool

    public var reconnectRequired: Bool {
        guard agent == "claude", let providerID, let live = facts?.providerID else { return false }
        return live != providerID
    }

    public var displayName: String {
        if reconnectRequired { return email ?? label }
        if agent == "claude", facts?.providerID != nil { return facts?.email ?? email ?? label }
        return email ?? facts?.email ?? label
    }

    /// What a row calls it: the label the person gave it, or its address when it has no label of its own.
    public var rowTitle: String {
        label.isEmpty || label == displayName ? displayName : label
    }

    /// Under its name on a row: its address, when the name is a label, and its plan, as "fm@example.com · Max"; a row that
    /// needs signing in says nothing of a plan.
    public var rowDetail: String? {
        let address = rowTitle == displayName ? nil : displayName
        let plan = needsSignIn ? nil : facts?.plan.flatMap { $0.isEmpty ? nil : $0 }
        let parts = [address, plan].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Its agent has to be signed in to it again before it can be used: signed out, or signed in as another person.
    public var needsSignIn: Bool { signedOut || reconnectRequired }

    /// Signed out, as a row says it: its agent says it isn't signed in, and no sign-in for it is going on (the computer
    /// says `signed_in: false` while the person is still in the browser). A pending check has no signed-out status.
    public var signedOut: Bool { signedIn == false && !signingIn }

    private enum CodingKeys: String, CodingKey {
        case id, agent, label, facts, sandboxes
        case signedIn = "signed_in"
        case signingIn = "signing_in"
        case factsPending = "facts_pending"
        case email
        case providerID = "provider_id"
        case sameAs = "same_as"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        agent = try c.decode(String.self, forKey: .agent)
        label = try c.decode(String.self, forKey: .label)
        signedIn = try c.decodeIfPresent(Bool.self, forKey: .signedIn)
        // Each omitted when false.
        signingIn = try c.decodeIfPresent(Bool.self, forKey: .signingIn) ?? false
        sameAs = try c.decodeIfPresent(String.self, forKey: .sameAs)
        providerID = try c.decodeIfPresent(String.self, forKey: .providerID)
        email = try c.decodeIfPresent(String.self, forKey: .email)
        factsPending = try c.decodeIfPresent(Bool.self, forKey: .factsPending) ?? false
        sandboxes = try c.decodeIfPresent(Bool.self, forKey: .sandboxes) ?? false
        facts = try c.decodeIfPresent(AccountFacts.self, forKey: .facts)
    }
}

/// What an agent says of one of its accounts, read by the computer on demand and held in its memory only: the address,
/// the plan in the agent's own word, and each usage window it names (a window it doesn't name is absent; of
/// Antigravity's, only the Gemini models' week).
public struct AccountFacts: Decodable, Hashable, Sendable {
    public let email: String?
    public let providerID: String?
    public let plan: String?
    public let windows: [UsageWindow]
    /// Whether plan limits apply to this sign-in, as the agent says: false for one with none ("No plan limits"); nil
    /// while not reported.
    public let limitsAvailable: Bool?
    /// When the computer read them (RFC 3339), for an "as of".
    public let readAt: String

    private enum CodingKeys: String, CodingKey {
        case email, plan, windows
        case providerID = "provider_id"
        case limitsAvailable = "limits_available"
        case readAt = "read_at"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        providerID = try c.decodeIfPresent(String.self, forKey: .providerID)
        email = try c.decodeIfPresent(String.self, forKey: .email)
        plan = try c.decodeIfPresent(String.self, forKey: .plan)
        windows = try c.decodeIfPresent([UsageWindow].self, forKey: .windows) ?? []
        limitsAvailable = try c.decodeIfPresent(Bool.self, forKey: .limitsAvailable)
        readAt = try c.decode(String.self, forKey: .readAt)
    }
}

/// One usage window as the agent names it: the share used, its length, when it resets.
public struct UsageWindow: Decodable, Hashable, Sendable {
    public let usedPercent: Int
    public let windowMinutes: Int
    /// Unix seconds; 0 for a window the agent has not opened yet (Antigravity's, unused).
    public let resetsAt: Int

    public init(usedPercent: Int, windowMinutes: Int, resetsAt: Int) {
        self.usedPercent = usedPercent
        self.windowMinutes = windowMinutes
        self.resetsAt = resetsAt
    }

    private enum CodingKeys: String, CodingKey {
        case usedPercent = "used_percent"
        case windowMinutes = "window_minutes"
        case resetsAt = "resets_at"
    }
}

/// The account an agent's new starts use.
public struct ActiveAccount: Decodable, Hashable, Sendable {
    public let agent: String
    public let accountID: String

    private enum CodingKeys: String, CodingKey {
        case agent
        case accountID = "account_id"
    }
}

public struct AccountPlacement: Decodable, Hashable, Sendable {
    public let accountID: String
    public let enabled: Bool

    private enum CodingKeys: String, CodingKey {
        case accountID = "account_id"
        case enabled
    }
}

public struct AgentAccountSettings: Decodable, Hashable, Sendable {
    public let agent: String
    public let spread: Bool
    public let rows: [AccountPlacement]
}

/// Each agent's accounts on one computer, oldest first, and the one its new starts use (`accounts` reply). An agent
/// missing from `active` has no selected account.
public struct AccountBook: Hashable, Sendable {
    let factsRetryAfterMS: Int?
    public let signedInAccountID: String?
    public let accounts: [AgentAccount]
    public let active: [ActiveAccount]
    public let settings: [AgentAccountSettings]

    public init(accounts: [AgentAccount], active: [ActiveAccount], settings: [AgentAccountSettings] = [], signedInAccountID: String? = nil, factsRetryAfterMS: Int? = nil) {
        self.factsRetryAfterMS = factsRetryAfterMS
        self.signedInAccountID = signedInAccountID
        self.accounts = accounts
        self.active = active
        self.settings = settings
    }

    public func canStart(on agent: StartAgent) -> Bool {
        let prefs = placement(for: agent)
        let active = activeID(for: agent)
        return accounts(for: agent).contains { row in
            guard !row.signedOut, !row.reconnectRequired, !row.signingIn else { return false }
            if prefs.spread { return prefs.rows.contains { $0.accountID == row.id && $0.enabled } }
            return row.id == active
        }
    }

    /// Whether `agent`'s new starts use `row`: the account in use, or, with Spread usage on, an enabled one. An account
    /// that needs signing in again, or is being signed in, is never used.
    public func usesForNewSessions(_ row: AgentAccount, for agent: StartAgent) -> Bool {
        guard !row.needsSignIn, !row.signingIn else { return false }
        let prefs = placement(for: agent)
        if prefs.spread { return prefs.rows.contains { $0.accountID == row.id && $0.enabled } }
        return activeID(for: agent) == row.id
    }

    /// Whether `row` wears the Active tag: it is the account in use, and Spread usage is off, since with it on several
    /// accounts are in use and none is the one.
    public func showsActive(_ row: AgentAccount, for agent: StartAgent) -> Bool {
        !placement(for: agent).spread && usesForNewSessions(row, for: agent)
    }

    /// The usage window lengths, in minutes, that `agent`'s accounts report, shortest first: the columns of its group. An
    /// account that needs signing in again shows no figures, so its windows make no column.
    public func usageColumns(for agent: StartAgent) -> [Int] {
        Set(accounts(for: agent).filter { !$0.needsSignIn }.flatMap { $0.facts?.windows.map(\.windowMinutes) ?? [] }).sorted()
    }

    /// Whether every agent with more than one account spreads its usage, there being at least one such agent: then the
    /// Accounts page's intro speaks of checked accounts. An agent with one account counts for neither.
    public var everyAgentSpreads: Bool {
        let several = StartAgent.allCases.filter { accounts(for: $0).count > 1 }
        return !several.isEmpty && several.allSatisfy { placement(for: $0).spread }
    }

    public func placement(for agent: StartAgent) -> AgentAccountSettings {
        if let saved = settings.first(where: { $0.agent == agent.rawValue }) { return saved }
        return AgentAccountSettings(agent: agent.rawValue, spread: false,
            rows: accounts(for: agent).map { AccountPlacement(accountID: $0.id, enabled: true) })
    }

    public func facts(for agent: StartAgent, accountID: String?) -> AccountFacts? {
        guard let accountID else { return nil }
        return accounts.first { $0.id == accountID && $0.agent == agent.rawValue }?.facts
    }

    /// `agent`'s accounts, oldest first.
    public func accounts(for agent: StartAgent) -> [AgentAccount] {
        accounts.filter { $0.agent == agent.rawValue }
    }

    /// The account `agent`'s next starts use; nil when none is selected.
    public func activeID(for agent: StartAgent) -> String? {
        active.first { $0.agent == agent.rawValue }?.accountID
    }
}

/// An accounts request the computer refused, in its own words (`accounts_refused`, naming the request).
public struct AccountLogin: Sendable {
    public let requestID: String
    public let events: AsyncThrowingStream<AccountLoginEvent, Error>
}

public enum AccountLoginEvent: Sendable {
    case started(link: URL, needsCode: Bool, hint: String, userCode: String?)
    case finished(accountID: String, book: AccountBook)
}

public struct AccountsRefusal: LocalizedError, Sendable, Equatable {
    public var code: String? = nil
    public let message: String
    public var errorDescription: String? { message }
}

/// The Accounts page's words for a switch in progress and for a row's quiet second line (design A). A switch is lazy:
/// each open session moves with its next message, once nothing is running in it.
public enum AccountSwitchWords {
    /// Under the page's title: what a click on a row does, or, while every agent of several accounts spreads its usage
    /// (`AccountBook.everyAgentSpreads`), what the checks mean.
    public static func intro(spreading: Bool) -> String {
        spreading
            ? "Each agent spreads its sessions across its checked accounts."
            : "Each agent uses its Active account. Click another to move its sessions to it."
    }

    /// Under the group while sessions are due to move to `target`, each with its next message; nil with none.
    public static func sentence(to target: String, waiting: Int, moved: Int) -> String? {
        guard waiting + moved > 0 else { return nil }
        return "Open sessions move to \(target) with their next message."
    }

    /// In amber under the group: the sessions that couldn't switch, named when one; nil with none. No account is
    /// named: the one a session failed on may since be removed or replaced, and its conversation says which and what
    /// to do (the service keeps no raw reason there).
    public static func failure(sessions: [String]) -> String? {
        switch sessions.count {
        case 0: return nil
        case 1: return "\(sessions[0]) couldn't switch accounts. Its conversation says what to do."
        default: return "\(sessions.count) sessions couldn't switch accounts. Their conversations say what to do."
        }
    }

    /// A usage window's caption, from its own length as the service names it.
    public static func caption(minutes: Int) -> String {
        switch minutes {
        case 300: "5-hour"
        case 10080: "Weekly"
        case let m where m % 1440 == 0: "\(m / 1440)-day"
        case let m where m % 60 == 0: "\(m / 60)-hour"
        default: "\(minutes)-minute"
        }
    }

    /// Beneath a window's figure, how long until it resets: "resets in Nd Hh" from two days on (whole hours, rounded
    /// down; "resets in 3d" on the day), "resets in Nh Mm" from an hour ("resets in 5h" on the hour), "resets in N min" under an hour (at least 1);
    /// nil once the time has come, until the computer reads the window again.
    public static func resets(_ window: UsageWindow, now: Date) -> String? {
        if window.resetsAt == 0 { return "not started" }
        return countdown(window, now: now).map { "resets \($0)" }
    }

    /// How long until a window resets, as `resets` says it after "resets ": "in 2h 10m"; nil once it has.
    public static func countdown(_ window: UsageWindow, now: Date) -> String? {
        let left = window.resetsAt - Int(now.timeIntervalSince1970.rounded(.down))
        guard left > 0 else { return nil }
        if left >= 2 * 86400 {
            let hours = left % 86400 / 3600
            return "in \(left / 86400)d" + (hours > 0 ? " \(hours)h" : "")
        }
        if left >= 3600 {
            let minutes = left % 3600 / 60
            return "in \(left / 3600)h" + (minutes > 0 ? " \(minutes)m" : "")
        }
        return "in \(max(1, left / 60)) min"
    }

    /// In a row's figures' place: its agent says the plan has no limits.
    public static let noPlanLimits = "No plan limits"

    /// Where an account's usage would be: said for an agent that has no usage to report (a plan alone, or nothing).
    /// For any other, no figures is a read in progress or one that failed, which says nothing.
    public static func noUsageNote(for agent: StartAgent) -> String? {
        guard [.qwenCode, .grok, .hermes].contains(agent) else { return nil }
        return "Usage isn’t reported by \(agent.displayName)"
    }
}

/// A switch in progress for one agent's sessions on a computer: the account the due and moving ones go to (its email
/// where its agent says it, else its name), how many are due to move with their next message, how many are moving,
/// and the ones that couldn't switch, by their folder's name, whatever account they tried.
public struct AccountSwitch: Equatable, Sendable {
    public let target: String
    public let waiting: Int
    public let moved: Int
    public let failed: [String]

    public init(target: String, waiting: Int, moved: Int, failed: [String]) {
        self.target = target
        self.waiting = waiting
        self.moved = moved
        self.failed = failed
    }

    public var sentence: String? { AccountSwitchWords.sentence(to: target, waiting: waiting, moved: moved) }
    public var failure: String? { AccountSwitchWords.failure(sessions: failed) }
}
