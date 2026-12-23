import Foundation

/// This month's provider cap and use, in vCPU-hours.
public struct SandboxBudget: Sendable {
    public let cap: Double
    public let used: Double

    private var readings: [String: UInt64] = [:]

    /// Each reading is cumulative for one sandbox, so a redial never counts an interval twice.
    public static func current(for provider: SandboxProvider, at date: Date = .now) -> Self {
        let month = String(date.ISO8601Format().prefix(7))
        let readings = usage(provider, month)
        var cap = 500.0
        if case .value(let data) = SyncedKeychain.entry("cap." + provider.rawValue),
           let saved = try? JSONDecoder().decode(Double.self, from: data) { cap = saved }
        var budget = Self(cap: cap, used: readings.values.reduce(0.0) { $0 + Double($1) } / 3_600_000)
        budget.readings = readings
        return budget
    }

    /// The cap of a provider whose person left the Monthly cap empty: more vCPU-hours than a month holds.
    public static let unlimited = 1_000_000_000.0

    public var hasCap: Bool { cap < Self.unlimited }

    /// Keeps `cap` for the provider; nil forgets it, which reads as the 500 a provider starts at.
    public static func setCap(_ cap: Double?, for provider: SandboxProvider) throws {
        if let cap {
            try SyncedKeychain.set(JSONEncoder().encode(cap), for: "cap." + provider.rawValue)
        } else {
            try SyncedKeychain.remove("cap." + provider.rawValue)
        }
    }

    private static func usage(_ provider: SandboxProvider, _ month: String) -> [String: UInt64] {
        guard case .value(let data) = SyncedKeychain.entry("usage.\(provider.rawValue).\(month)") else { return [:] }
        return (try? JSONDecoder().decode([String: UInt64].self, from: data)) ?? [:]
    }

    static func record(month: String, vcpuMS: UInt64, for box: SandboxRecord) throws {
        var readings = usage(box.provider, month)
        guard readings[box.id, default: 0] < vcpuMS else { return }
        readings[box.id] = vcpuMS
        try SyncedKeychain.set(JSONEncoder().encode(readings), for: "usage.\(box.provider.rawValue).\(month)")
    }

    func observed(_ id: String) -> UInt64 { readings[id, default: 0] }

    public init(cap: Double = 500, used: Double) {
        self.cap = cap
        self.used = used
    }

    func seconds(cpus: Int) -> Int {
        let left = (cap - used) * 3600 / Double(cpus)
        guard cpus > 0, left.isFinite, left > 0, left < Double(Int.max) else { return 0 }
        return Int(left)
    }
}

extension SandboxProvider {
    func paused(_ state: String) -> Bool {
        switch self {
        case .e2b: return state == "paused"
        case .daytona: return ["stopped", "stopping", "archived", "archiving"].contains(state)
        case .vercel: return ["stopped", "stopping", "snapshotting", "paused"].contains(state)
        }
    }
}

struct SandboxTime: Decodable {
    let type: String
    let month: String
    let quiet: Bool
    let capped: Bool
    let vcpu_ms: UInt64
}

public struct SandboxTimer: Encodable, Sendable {
    let type = "sandbox_timer"
    let starts_turn: Bool
    let resumed: Bool
    let observed_ms: UInt64
    let deadline_ms: Int64
    let allowance_seconds: Int?
    let cpus: Int
    let waiting: Bool?
    let warning: String

    init(record: SandboxRecord, box: ActiveSandbox, deadline: Date, budget: SandboxBudget?, startsTurn: Bool = false, waiting: Bool = false, resumed: Bool = false) {
        self.resumed = resumed
        observed_ms = budget?.observed(record.id) ?? 0
        self.waiting = waiting ? true : nil
        starts_turn = startsTurn
        deadline_ms = Int64(deadline.timeIntervalSince1970 * 1000)
        cpus = record.size.cpus
        allowance_seconds = budget?.seconds(cpus: cpus)
        switch record.provider {
        case .e2b where box.timerSeconds == 3600: warning = "Paused at E2B's 1-hour limit · open to continue"
        case .vercel where box.timerSeconds == 2700: warning = "Paused at Vercel's 45-minute limit · open to continue"
        default: warning = "Sandbox paused · open to continue"
        }
    }
}

@MainActor
final class SandboxLink {
    let client: any SandboxClient
    let record: SandboxRecord
    let budget: () -> SandboxBudget
    var box: ActiveSandbox?
    var token: String
    var pausing = false
    /// The provider's cap was reached when it was last opened.
    private(set) var atCap = false
    private var resumed = false
    private var currentDeadline: Date?
    private var month = ""

    /// Whether this device only attaches to the sandbox's daemon, never starting or updating it: while another device
    /// starts the session there, its daemon is that device's to start, and the link waits for it to answer.
    let attachOnly: () -> Bool
    /// When the sandbox was paused for being quiet, as its record or this link last knew it; nil once it is woken.
    private(set) var quietAt: Date?
    /// Keeps that time, or nil, on the sandbox's synced record.
    private let keepQuietAt: (Date?) -> Void

    init(client: any SandboxClient, record: SandboxRecord, budget: @escaping () -> SandboxBudget,
         attachOnly: @escaping () -> Bool = { false }, keepQuietAt: ((Date?) -> Void)? = nil) {
        self.client = client
        self.record = record
        self.budget = budget
        self.attachOnly = attachOnly
        self.keepQuietAt = keepQuietAt ?? { try? SandboxRecords.keep(quietAt: $0, of: record) }
        token = record.secret
        quietAt = record.quietAt
    }

    func open(wake: Bool) async throws -> URL? {
        guard record.project == client.project else { throw SandboxError.invalidResponse }
        atCap = budget().seconds(cpus: record.size.cpus) == 0
        guard !atCap else { return nil }
        guard let listed = try await client.list().first(where: { $0.id == record.id }) else {
            throw SandboxError.gone(record.provider)
        }
        if record.provider.paused(listed.state) {
            // When it was paused, as the session's record says now: another device may have paused it since.
            guard wake else {
                if let kept = (try? SandboxRecords.load(record.sessionID)) ?? nil, kept.id == record.id { quietAt = kept.quietAt }
                return nil
            }
            resumed = true
        }
        let active = try await client.wake(record.id)
        quietAt = nil
        keepQuietAt(nil)
        box = active
        if !attachOnly() {
            try await client.connect(active, record: record) { @Sendable [client] box in
                _ = try await client.command("pgrep -x ccd", in: box)
            }
        }
        return active.address.replacingSchemeWithWSS
    }

    /// Pause the sandbox, for being quiet or at the provider's cap, and keep when it was paused for being quiet (nil
    /// at the cap) on its record. That time.
    func pause(capped: Bool) async throws -> Date? {
        try await client.pause(record.id)
        pausing = true
        quietAt = capped ? nil : Date()
        keepQuietAt(quietAt)
        return quietAt
    }

    func refresh(_ socket: URLSessionWebSocketTask, starting: Bool, startsTurn: Bool = false, work: FleetStatus? = nil,
                 renew: Bool = true) async throws {
        guard let box, !pausing else { return }
        if renew { currentDeadline = try await client.deadline(box) }
        guard let deadline = currentDeadline else { return }
        let period = String(Date.now.ISO8601Format().prefix(7))
        let allowance = starting || month != period ? budget() : nil
        let timer = SandboxTimer(record: record, box: box, deadline: deadline, budget: allowance,
                                 startsTurn: startsTurn || work == .running, waiting: work == .blocked, resumed: resumed)
        try await socket.send(.string(String(decoding: JSONEncoder().encode(timer), as: UTF8.self)))
        resumed = false
        month = period
    }
}

private extension URL {
    var replacingSchemeWithWSS: URL? {
        var parts = URLComponents(url: self, resolvingAgainstBaseURL: false)
        parts?.scheme = "wss"
        return parts?.url
    }
}
