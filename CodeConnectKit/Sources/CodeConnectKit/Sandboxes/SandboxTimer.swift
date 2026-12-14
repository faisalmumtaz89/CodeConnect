import Foundation

/// This month's provider cap and use, in vCPU-hours.
public struct SandboxBudget: Sendable {
    public let cap: Double
    public let used: Double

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
    let quiet: Bool
    let capped: Bool
    let vcpu_ms: UInt64
}

struct SandboxTimer: Encodable {
    let type = "sandbox_timer"
    let deadline_ms: Int64
    let allowance_seconds: Int?
    let cpus: Int
    let warning: String
}

@MainActor
final class SandboxLink {
    let client: any SandboxClient
    let record: SandboxRecord
    let budget: () -> SandboxBudget
    var box: ActiveSandbox?
    var token: String
    var pausing = false

    init(client: any SandboxClient, record: SandboxRecord, budget: @escaping () -> SandboxBudget) {
        self.client = client
        self.record = record
        self.budget = budget
        token = record.secret
    }

    func open(wake: Bool) async throws -> URL? {
        guard record.project == client.project, budget().seconds(cpus: record.size.cpus) > 0 else { return nil }
        if !wake {
            guard let listed = try await client.list().first(where: { $0.id == record.id }) else {
                throw SandboxError.invalidResponse
            }
            if record.provider.paused(listed.state) { return nil }
        }
        let active = try await client.wake(record.id)
        try await client.connect(active, record: record) { box in
            _ = try await self.client.command("pgrep -x ccd", in: box)
        }
        box = active
        return active.address.replacingSchemeWithWSS
    }

    func refresh(_ socket: URLSessionWebSocketTask, starting: Bool) async throws {
        guard let box, !pausing else { return }
        let deadline = try await client.deadline(box)
        let warning: String
        switch record.provider {
        case .e2b where box.timerSeconds == 3600: warning = "Paused at E2B's 1-hour limit · open to continue"
        case .vercel where box.timerSeconds == 2700: warning = "Paused at Vercel's 45-minute limit · open to continue"
        default: warning = "Sandbox paused · open to continue"
        }
        let cpus = record.size.cpus
        let timer = SandboxTimer(deadline_ms: Int64(deadline.timeIntervalSince1970 * 1000),
                                 allowance_seconds: starting ? budget().seconds(cpus: cpus) : nil,
                                 cpus: cpus, warning: warning)
        try await socket.send(.string(String(decoding: JSONEncoder().encode(timer), as: UTF8.self)))
    }
}

private extension URL {
    var replacingSchemeWithWSS: URL? {
        var parts = URLComponents(url: self, resolvingAgainstBaseURL: false)
        parts?.scheme = "wss"
        return parts?.url
    }
}
