import Foundation

// The devices paired with a computer's own daemon, as its local socket lists them (`codeconnect devices`), the
// requests that block one and allow one again, and the words a device list says. The Mac asks its own daemon;
// fixtures/wire/devices.json is the daemon's own frames.

/// A device paired with this computer (`DeviceSummary`): a phone, or another computer, by one pairing.
public struct PairedDevice: Decodable, Hashable, Sendable, Identifiable {
    public let deviceID: String
    public let name: String
    public let createdAt: String
    public let lastSeenAt: String?
    public let revokedAt: String?
    /// The Tailscale device it last connected from. Pairings that share one are one phone or one computer, and
    /// blocking any of them blocks them all.
    public let tailnetNode: String?
    /// Paired before the daemon recorded Tailscale devices.
    public let pairedBeforeNodes: Bool
    /// The kind of device, by the app its last hello named; nil until one has, and from a daemon below minor 68.
    public let kind: AnsweredOn?

    public var id: String { deviceID }
    public var isBlocked: Bool { revokedAt != nil }
    /// Blocked with no Tailscale device to name: while it is listed, the daemon asks every new device for a code.
    public var holdsNewDevices: Bool { isBlocked && tailnetNode == nil && pairedBeforeNodes }

    enum CodingKeys: String, CodingKey {
        case deviceID = "device_id"
        case name
        case createdAt = "created_at"
        case lastSeenAt = "last_seen_at"
        case revokedAt = "revoked_at"
        case tailnetNode = "tailnet_node"
        case pairedBeforeNodes = "paired_before_nodes"
        case kind
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        deviceID = try c.decode(String.self, forKey: .deviceID)
        name = try c.decode(String.self, forKey: .name)
        createdAt = try c.decode(String.self, forKey: .createdAt)
        lastSeenAt = try c.decodeIfPresent(String.self, forKey: .lastSeenAt)
        revokedAt = try c.decodeIfPresent(String.self, forKey: .revokedAt)
        tailnetNode = try c.decodeIfPresent(String.self, forKey: .tailnetNode)
        // Sent only when true.
        pairedBeforeNodes = try c.decodeIfPresent(Bool.self, forKey: .pairedBeforeNodes) ?? false
        kind = try c.decodeIfPresent(AnsweredOn.self, forKey: .kind)
    }
}

/// One phone or one computer: the pairings that share a Tailscale device, as blocking treats them, or one pairing
/// with none, alone. Allowed and blocked pairings are never one group.
public struct DeviceGroup: Hashable, Sendable, Identifiable {
    /// The most recently seen first.
    public let devices: [PairedDevice]

    public var id: String { devices[0].tailnetNode ?? devices[0].deviceID }
    public var name: String { devices[0].name }
    public var isBlocked: Bool { devices[0].isBlocked }
    public var holdsNewDevices: Bool { devices.contains(where: \.holdsNewDevices) }
    /// A Mac or an iPhone, by its newest pairing that a hello marked; nil while none has been.
    public var kind: AnsweredOn? { devices.lazy.compactMap(\.kind).first }

    /// When this phone or computer last reached the computer.
    public var lastSeen: Date? { devices.compactMap { $0.lastSeenAt.flatMap(ISO8601.parse) }.max() }
    public var blockedAt: Date? { devices.compactMap { $0.revokedAt.flatMap(ISO8601.parse) }.max() }

    /// The allowed groups, then the blocked ones, each in the order it was paired, oldest first: a device that keeps
    /// reaching the computer moves its last-seen time, not its place in the list.
    public static func groups(_ devices: [PairedDevice]) -> (allowed: [DeviceGroup], blocked: [DeviceGroup]) {
        func grouped(_ devices: [PairedDevice]) -> [DeviceGroup] {
            var order: [String] = []
            var members: [String: [PairedDevice]] = [:]
            for device in devices {
                let key = device.tailnetNode ?? device.deviceID
                if members[key] == nil { order.append(key) }
                members[key, default: []].append(device)
            }
            return order.map { key in
                DeviceGroup(devices: members[key]!.sorted { seen($0) > seen($1) })
            }
            .sorted { paired($0) < paired($1) }
        }
        return (grouped(devices.filter { !$0.isBlocked }), grouped(devices.filter(\.isBlocked)))
    }

    private static func seen(_ device: PairedDevice) -> Date {
        device.lastSeenAt.flatMap(ISO8601.parse) ?? .distantPast
    }

    /// When the group's first pairing was made.
    private static func paired(_ group: DeviceGroup) -> Date {
        group.devices.compactMap { ISO8601.parse($0.createdAt) }.min() ?? .distantPast
    }

    // MARK: Words

    /// The Mac's Settings › Computers group that shows this list.
    public static let title = "Can reach this Mac"
    public static let intro = "The phones and computers that can open this Mac’s sessions. Block one to shut it out without unpairing anything."
    public static let blockedTitle = "Blocked"
    public static let empty = "No phone or other computer has been added yet."
    public static let reading = "Reading this computer’s devices…"
    public static let unreachable = "This computer’s CodeConnect isn’t answering, so its devices can’t be shown."
    public static let blockAction = "Block"
    public static let allowAction = "Allow Again"

    /// What it is, by its mark: "iPhone" or "macOS"; nil while no hello has said.
    public var kindWord: String? { kind.map { $0 == .iphone ? "iPhone" : "macOS" } }

    /// Its row's line, as of `now`: what it is, then when it was last seen or blocked ("iPhone · last seen 2m ago").
    public func line(now: Date = Date()) -> String {
        let said = isBlocked ? blockedLine(now: now) : seenLine(now: now)
        guard let kindWord else { return said }
        return "\(kindWord) · \(said.prefix(1).lowercased())\(said.dropFirst())"
    }

    /// Under an allowed device, as of `now`: connected while it was seen in the last 30 seconds (a connected app pings
    /// every 10), else when it last reached this computer.
    public func seenLine(now: Date = Date()) -> String {
        guard let lastSeen else { return "Not seen yet" }
        if now.timeIntervalSince(lastSeen) < 30 { return "Connected" }
        return "Last seen \(Format.age(since: lastSeen, now: now)) ago"
    }

    /// Under a blocked device, as of `now`, and, for one blocked by an older CodeConnect, what that does to new
    /// devices.
    public func blockedLine(now: Date = Date()) -> String {
        holdsNewDevices
            ? "Blocked by an older CodeConnect. While it’s listed, any new device needs a code to join."
            : "Blocked \(Format.age(since: blockedAt, now: now)) ago"
    }

    public var blockQuestion: String { "Block \(name)?" }
    public var blockSentence: String { "Blocks \(name) and its messages to this computer." }
    public var allowQuestion: String { "Allow \(name) again?" }
    public var allowSentence: String { "\(name) can reach this computer again." }
}

/// What a device list asks this computer's daemon, one JSON line each (`ClientFrame`).
public enum DeviceRequest: Encodable, Sendable {
    case list
    /// Blocks this pairing, and every pairing of the same Tailscale device.
    case block(deviceID: String)
    /// Lets a blocked pairing back in, and every blocked one of the same Tailscale device, each with its own token.
    case allow(deviceID: String)

    enum CodingKeys: String, CodingKey {
        case type, device
        case sshOnly = "ssh_only"
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .list:
            try c.encode("list_devices", forKey: .type)
        case .block(let id):
            try c.encode("revoke_device", forKey: .type)
            try c.encode(id, forKey: .device)
            try c.encode(false, forKey: .sshOnly)
        case .allow(let id):
            try c.encode("unblock_device", forKey: .type)
            try c.encode(id, forKey: .device)
        }
    }
}

/// The daemon's answer to a `DeviceRequest`.
public enum DeviceReply: Decodable, Sendable, Equatable {
    case devices([PairedDevice])
    case blocked(PairedDevice)
    case allowed(PairedDevice)
    /// A refusal, in the daemon's words.
    case refused(String)

    enum CodingKeys: String, CodingKey {
        case type, devices, device, message
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .type) {
        case "devices": self = .devices(try c.decode([PairedDevice].self, forKey: .devices))
        case "revoked": self = .blocked(try c.decode(PairedDevice.self, forKey: .device))
        case "unblocked": self = .allowed(try c.decode(PairedDevice.self, forKey: .device))
        case "error": self = .refused(try c.decode(String.self, forKey: .message))
        case let other:
            throw DecodingError.dataCorruptedError(
                forKey: .type, in: c, debugDescription: "not a device answer: \(other)")
        }
    }
}
