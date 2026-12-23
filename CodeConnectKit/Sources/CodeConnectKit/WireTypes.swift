import Foundation

#if canImport(UIKit)
    import UIKit
#else
    import AppKit
#endif

/// Swift mirror of `mac/protocol/src/{ws,event,ipc}.rs`.
///
/// Hand-written `Codable` conformances throughout, for two reasons:
///   * the Rust enums are internally tagged (`type` / `status` / `mode`), which
///     Swift's synthesised conformance cannot express; and
///   * `JSONDecoder.keyDecodingStrategy` also rewrites the keys of
///     `[String: JSONValue]`, which would silently mangle every event payload —
///     so every key is spelled out instead.
public enum Wire {
    public static let protocolVersion: UInt32 = 2
    /// First daemon minor that verifies each file still matches its preview.
    static let confirmedRewindFilesMinor: UInt32 = 81
    static let accountLoginMinor: UInt32 = 84
    static let accountSettingsMinor: UInt32 = 83
    /// First daemon minor that lists a start's efforts and starts at the one a start names.
    static let startEffortMinor: UInt32 = 86
    /// First daemon minor that takes `default` as a running Claude Code or Codex run's way back to its own default effort.
    static let defaultEffortMinor: UInt32 = 87
    /// First daemon minor that starts an agent in the permission mode a start names.
    static let startModeMinor: UInt32 = 88
    /// First daemon minor that can make an account the one new starts use without moving running sessions to it.
    static let newSessionsOnlyMinor: UInt32 = 91
    /// First daemon minor that begins a session in a sandbox and moves it there and back, signed in by the person.
    public static let sandboxStartMinor: UInt32 = 100
    public static let workspaceMinor: UInt32 = 101
    /// Matches `MAX_CLIENT_MESSAGE_BYTES`; the daemon closes anything larger.
    public static let maxClientMessageBytes = 1024 * 1024
    /// `MAX_COMPOSE_BYTES` (`ws.rs`), enforced at the Mac on `text.len()` —
    /// **bytes, not characters**. Mirrored here so the composer can refuse
    /// before sending rather than learning it from a round trip.
    public static let maxComposeBytes = 8192
}

// MARK: - Scalars

/// How this connection's daemon delivers push, normalized from the wire's two
/// raw flags. Computed once per handshake by `Capabilities.pushMode` and read
/// everywhere a push decision is made, so `push` and `pushRelay` are never
/// consulted directly outside that one property.
///
/// - `direct`: the daemon holds its own APNs key and sends straight to Apple; a
///   plain token registration is all it needs, and the relay is never contacted.
/// - `relay`: the daemon sends through the CodeConnect relay, which requires an
///   App Attest-enrolled credential bound to this phone's `(token, environment)`.
/// - `none`: this connection does not send push (off, or a bootstrap/static
///   connection that has no device row).
public enum PushMode: Equatable, Sendable {
    case none
    case direct
    case relay
}

/// Where an event came from — a *provenance*, so an unrecognised source must
/// never inherit the trusted `.daemon` label. `.daemon` used to be the
/// fallback, which meant a newer daemon's source this build had never heard of
/// was silently attributed to the daemon itself. Modelled on `AnswerPath`: a
/// tagged single-value string with the unknown retained in its own case.
public enum EventSource: Sendable, Hashable {
    case hook, transcript, daemon, pty
    /// The Codex control link: every timeline event the adapter emits for a
    /// Codex session carries it (`event.rs`). Named rather than left to
    /// `.unknown` because provenance is read on screen — an unnamed source is
    /// rendered as one this build cannot account for, which a Codex session's
    /// entire timeline is not.
    case codex
    /// A Claude run driven through the Agent SDK: the messages its agent host
    /// forwards (`Source::Sdk`, `event.rs`). Named for the same reason as `.codex`.
    case sdk
    /// An Antigravity run's `agy acp` messages, which its agent host forwards (`Source::Acp`). Named for the same
    /// reason as `.codex`.
    case acp
    /// A source a newer daemon knows about and this build does not. Retained
    /// rather than coerced, so nothing reads it as the trusted `.daemon`.
    case unknown(String)

    var rawValue: String {
        switch self {
        case .hook: return "hook"
        case .transcript: return "transcript"
        case .daemon: return "daemon"
        case .pty: return "pty"
        case .codex: return "codex"
        case .sdk: return "sdk"
        case .acp: return "acp"
        case .unknown(let raw): return raw
        }
    }
}

/// The `notification_type` values of the notifications the engine files itself
/// (`protocol::event::notice`), beside the ones Claude's own notifications carry.
public enum EngineNotice {
    /// `/clear` reset the conversation; the run's Claude session id changes.
    public static let conversationCleared = "conversation_cleared"
    /// The content-free line that wakes an idle agent to read its mail.
    public static let mailNudge = "mail_nudge"
    /// An effort an app set on a hosted run, which claude took (`{effort}`): claude echoes nothing for it.
    public static let modelSet = "model_set"
    /// The agent host confirmed a permission-mode change.
    public static let modeSet = "mode_set"
    /// Claude compacted the conversation (`/compact`, or on its own).
    public static let compacted = "compacted"
    /// A run moving to another account could not start there (`{message, switched_to}`, minor 48).
    public static let switchFailed = "switch_failed"
    /// A commit made from the run's Changes panel (minor 59): its `files` and `oid`.
    public static let committed = "committed"
    /// A main's ask started sessions (Release 3): the commit they start from, when it was approved, and their uids.
    public static let sessionsStarted = "sessions_started"
    /// A started session's report on its main (Release 3): who, how its turn ended, when, and its words.
    public static let report = "report"
    /// A started session's turn finished in its sandbox and it is coming home (minor 100): its uid and when.
    public static let comingHome = "coming_home"
    /// This run's work came home on a branch of its own (`{branch}`): home's copy changed while it was in a sandbox, so
    /// the work came back on that branch in a new worktree.
    public static let cameBack = "came_back"
    /// This run sent a message (minor 74), filed once, before it goes anywhere.
    public static let mailSent = "mail_sent"
    /// A message this run sent now stands at a new state (minor 74), each change once.
    public static let mailState = "mail_state"
    /// This run read a message (minor 74), one per message in the order read.
    public static let mailReceived = "mail_received"
    /// A session started by another's ask (Release 3): that session, and when the ask was approved.
    public static let startedBy = "started_by"
    /// A run archived from its Changes panel (minor 67): its `worktree` removed and its local `branch` deleted.
    public static let archived = "archived"
    /// A run moved onto an account whose plan lacks its model, going on with that plan's default (`{from_model,
    /// from_label, to_model, to_label, account}`, minor 48).
    public static let modelUnavailable = "model_unavailable"
    /// This run's conversation was rewound to before an earlier message (`{op_id, target_prompt_seq, rewind_epoch, cut}`,
    /// minor 77).
    public static let rewound = "rewound"
    /// A sandbox's agent stopped at the provider's monthly cap (`{message}`).
    public static let sandboxCap = "sandbox_cap"
    /// A sandbox's agent was refused its sign-in (`{message}`).
    public static let sandboxSignIn = "sandbox_sign_in"
    /// This conversation went on with another agent, or came from one (`{message, direction, session_uid, agent}`,
    /// minor 89).
    public static let providerHandoff = "provider_handoff"
}

/// The lines ccd sends to wake an idle Codex agent for its messages
/// (`protocol::ipc::MAIL_NUDGE_ACT` / `MAIL_NUDGE_SHOW`). Codex's app-server
/// reports each back as the turn's user message, so the timeline draws it as
/// the messages notice — never the person's words. A computer sends either pair:
/// `act` and `show` until its CodeConnect names them messages, `messagesAct` and
/// `messagesShow` from then on.
public enum MailNudge {
    public static let act =
        "You have CodeConnect mail: call the codeconnect read_messages tool, then handle each message as its sender asks."
    public static let show =
        "You have CodeConnect mail: call the codeconnect read_messages tool and show the messages to the person; do not act on them."
    public static let messagesAct =
        "You have CodeConnect messages: call the codeconnect msg_read tool, then handle each message as its sender asks."
    public static let messagesShow =
        "You have CodeConnect messages: call the codeconnect msg_read tool and show the messages to the person; do not act on them."

    /// Every wake line a computer may send.
    static let all: Set<String> = [act, show, messagesAct, messagesShow]
}

extension EventSource: Codable {
    public init(from decoder: Decoder) throws {
        switch try decoder.singleValueContainer().decode(String.self) {
        case "hook": self = .hook
        case "transcript": self = .transcript
        case "daemon": self = .daemon
        case "pty": self = .pty
        case "codex": self = .codex
        case "sdk": self = .sdk
        case "acp": self = .acp
        case let other: self = .unknown(other)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

public enum Lifecycle: String, Codable, Sendable, Hashable {
    /// `stopping` (minor 35): the run was asked to end and has not ended yet.
    case starting, live, stopping, exited, failed, unknown

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = Lifecycle(rawValue: raw) ?? .unknown
    }
}

/// Freshness of *our observation*, never the agent's state: `detached` means
/// this app has lost sight of the session, not that the agent stopped working.
/// The two must never be conflated on any surface.
public enum Link: String, Codable, Sendable, Hashable {
    case attached, detached

    /// An unrecognised link word reads as detached rather than pretending to be
    /// attached — claiming liveness we cannot justify is the one thing this enum
    /// exists to prevent.
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = Link(rawValue: raw) ?? .detached
    }
}

public enum ResolvedBy: String, Codable, Sendable, Hashable {
    case phone, timeout
    /// A resolver this build does not name, from a newer daemon or an earlier
    /// one's record. Said so, never read as one of the others.
    case unknown

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = ResolvedBy(rawValue: raw) ?? .unknown
    }
}

/// The kind of paired device an answer came from (`answered_on`, minor 34), by
/// the name its app says hello with. Attribution only: it chooses words.
public enum AnsweredOn: String, Codable, Sendable, Hashable {
    case iphone, mac

    /// The kind of device `host` is.
    init(_ host: HostDevice) {
        self = host == .mac ? .mac : .iphone
    }
}

/// Underlying integration protocol for a daemon-hosted agent (minor 75).
public enum AgentProtocol: String, Codable, Sendable, Hashable {
    case claudeSdk = "claude_sdk"
    case codexAppServer = "codex_app_server"
    case acp = "acp"
}

/// Authoritative per-agent metadata advertised in `Capabilities.agents` (minor 75), matching
/// `protocol::ws::AgentDescriptor` in Rust.
public struct AgentDescriptor: Codable, Sendable, Hashable, Identifiable {
    public let id: String
    public let displayName: String
    public let productName: String
    public let agentProtocol: AgentProtocol
    public let supportsAccounts: Bool
    public let supportsMcpBridge: Bool
    public let asksFolderTrust: Bool
    public let safeModes: [String]
    public let compactCommand: String?

    public init(
        id: String, displayName: String, productName: String, agentProtocol: AgentProtocol,
        supportsAccounts: Bool = false,
        supportsMcpBridge: Bool = false, asksFolderTrust: Bool = true,
        safeModes: [String] = [], compactCommand: String? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.productName = productName
        self.agentProtocol = agentProtocol
        self.supportsAccounts = supportsAccounts
        self.supportsMcpBridge = supportsMcpBridge
        self.asksFolderTrust = asksFolderTrust
        self.safeModes = safeModes
        self.compactCommand = compactCommand
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case displayName = "display_name"
        case productName = "product_name"
        case agentProtocol = "protocol"
        case supportsAccounts = "supports_accounts"
        case supportsMcpBridge = "supports_mcp_bridge"
        case asksFolderTrust = "asks_folder_trust"
        case safeModes = "safe_modes"
        case compactCommand = "compact_command"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        displayName = try c.decode(String.self, forKey: .displayName)
        productName = try c.decode(String.self, forKey: .productName)
        agentProtocol = try c.decode(AgentProtocol.self, forKey: .agentProtocol)
        supportsAccounts = try c.decodeIfPresent(Bool.self, forKey: .supportsAccounts) ?? false
        supportsMcpBridge = try c.decodeIfPresent(Bool.self, forKey: .supportsMcpBridge) ?? false
        asksFolderTrust = try c.decodeIfPresent(Bool.self, forKey: .asksFolderTrust) ?? true
        safeModes = try c.decodeIfPresent([String].self, forKey: .safeModes) ?? []
        compactCommand = try c.decodeIfPresent(String.self, forKey: .compactCommand)
    }

    /// Decode directly from a `Capabilities` `JSONValue` entry without round-tripping through `Data`.
    init?(json: JSONValue) {
        guard let id = json["id"]?.stringValue, !id.isEmpty,
            let displayName = json["display_name"]?.stringValue, !displayName.isEmpty,
            let productName = json["product_name"]?.stringValue, !productName.isEmpty,
            let protoRaw = json["protocol"]?.stringValue,
            let agentProtocol = AgentProtocol(rawValue: protoRaw)
        else { return nil }
        self.id = id
        self.displayName = displayName
        self.productName = productName
        self.agentProtocol = agentProtocol
        self.supportsAccounts = json["supports_accounts"]?.boolValue ?? false
        self.supportsMcpBridge = json["supports_mcp_bridge"]?.boolValue ?? false
        self.asksFolderTrust = json["asks_folder_trust"]?.boolValue ?? true
        self.safeModes = (json["safe_modes"]?.arrayValue ?? []).compactMap(\.stringValue)
        self.compactCommand = json["compact_command"]?.stringValue
    }
}

/// Which agent is running in a session.
///
/// `protocol/src/agent.rs`: `#[derive(Default)] Claude` plus `Acp(AcpProvider)` plus
/// `#[serde(untagged)] Unsupported(String)`. Two consequences the phone must
/// honour exactly, and they pull in opposite directions:
///
///   * an **absent** `agent` is `claude` — every daemon below minor 15 sends
///     none, and every session it describes really is a Claude session;
///   * an unknown *present* string is **retained**, never coerced. Reading
///     `"gemini"` as Claude would offer a Claude session's whole vocabulary —
///     `send_text`, the slash palette, Allow/Deny — to an agent that answers
///     none of it.
public enum AgentKind: Sendable, Hashable {
    case claude
    case codex
    /// Any known ACP-hosted agent (`antigravity`, `opencode`, `hermes`, `omp`, `grok`,
    /// `copilot`, `qwen-code`), which the computer runs on its agent host as it
    /// runs Claude Code. Unknown wire names decode as `.unsupported`.
    case acp(String)
    /// An agent a newer daemon hosts and this build does not know how to drive.
    case unsupported(String)

    public static let antigravity: AgentKind = .acp("antigravity")
    public static let opencode: AgentKind = .acp("opencode")
    public static let hermes: AgentKind = .acp("hermes")
    public static let omp: AgentKind = .acp("omp")
    public static let grok: AgentKind = .acp("grok")
    public static let copilot: AgentKind = .acp("copilot")
    public static let qwenCode: AgentKind = .acp("qwen-code")

    /// True when this session runs over ACP inside `cc-agent-host`.
    public var isAcp: Bool {
        if case .acp = self { return true }
        return false
    }

    /// True when this session is driven by `cc-agent-host` (Claude Code or any ACP provider).
    public var runsInAgentHost: Bool {
        self == .claude || isAcp
    }

    public var rawValue: String {
        switch self {
        case .claude: return "claude"
        case .codex: return "codex"
        case .acp(let raw): return raw
        case .unsupported(let raw): return raw
        }
    }

    /// What to call it on screen. An unsupported agent is named verbatim: the
    /// daemon's own word is the only true thing the phone can say about it.
    public var displayName: String {
        switch self {
        case .claude: return "Claude"
        case .codex: return "Codex"
        case .acp(let raw): return StartAgent(rawValue: raw)?.shortName ?? raw
        case .unsupported(let raw): return raw
        }
    }

    /// Authoritative display name from a daemon-supplied descriptor when available.
    public func displayName(using descriptor: AgentDescriptor?) -> String {
        descriptor?.displayName ?? displayName
    }

    /// The product a run runs, where a label names it rather than a sentence addressing it: "Claude Code", as the
    /// start menu names it (`StartAgent.displayName`).
    public var productName: String {
        switch self {
        case .claude: return StartAgent.claude.displayName
        case .codex: return StartAgent.codex.displayName
        case .acp(let raw): return StartAgent(rawValue: raw)?.displayName ?? raw
        case .unsupported(let raw): return raw
        }
    }

    /// Authoritative product name from a daemon-supplied descriptor when available.
    public func productName(using descriptor: AgentDescriptor?) -> String {
        descriptor?.productName ?? productName
    }

    /// Slash command sent for context compaction, preferring the daemon's `AgentDescriptor` when
    /// advertised (minor 75) and falling back to built-in defaults for minor <75 daemons.
    public func compactCommand(using descriptor: AgentDescriptor?) -> String? {
        if let descriptor { return descriptor.compactCommand }
        switch self {
        case .claude, .acp("antigravity"), .acp("opencode"), .acp("omp"), .acp("grok"),
            .acp("copilot"):
            return "/compact"
        case .acp("hermes"), .acp("qwen-code"):
            return "/compress"
        case .codex, .acp, .unsupported:
            return nil
        }
    }

    /// An agent's mark, as both apps draw it (`AgentIcon`): its own icon from the Kit's `AgentIcons` catalog where this
    /// build carries one, otherwise an SF Symbol, bold, at its own point size in an 18 pt circle.
    public struct Mark: Equatable, Sendable {
        public let symbol: String
        public let size: Double
        /// The catalog image named for the agent's wire id, `agent-<id>`; nil when the catalog has none.
        public var icon: String? = nil

        /// `agent-<wire id>` where the Kit's catalog has that image: a lookup in the bundle, safe from any thread.
        static func icon(for wireID: String) -> String? {
            let name = "agent-\(wireID)"
            #if canImport(UIKit)
            return UIImage(named: name, in: .module, with: nil) == nil ? nil : name
            #else
            return Bundle.module.image(forResource: name) == nil ? nil : name
            #endif
        }
    }

    /// The agent's own icon, keyed by its wire id, so any agent the daemon names gets its icon once the catalog has it.
    /// The symbols stay for an agent without one: Claude's asterisk, Codex's code chevron, a symbol for each ACP provider,
    /// and a question mark for an agent this build does not know.
    public var mark: Mark {
        var mark: Mark
        switch self {
        case .claude: mark = Mark(symbol: "asterisk", size: 9)
        case .codex: mark = Mark(symbol: "chevron.left.forwardslash.chevron.right", size: 7.5)
        case .acp("antigravity"): mark = Mark(symbol: "sparkle", size: 8.5)
        case .acp("copilot"): mark = Mark(symbol: "airplane", size: 8.5)
        case .acp("grok"): mark = Mark(symbol: "bolt", size: 8.5)
        case .acp("opencode"): mark = Mark(symbol: "terminal", size: 8)
        case .acp("hermes"): mark = Mark(symbol: "paperplane", size: 8)
        case .acp("qwen-code"): mark = Mark(symbol: "wand.and.stars", size: 8.5)
        case .acp("omp"): mark = Mark(symbol: "function", size: 8.5)
        case .acp: mark = Mark(symbol: "sparkles", size: 8.5)
        case .unsupported: mark = Mark(symbol: "questionmark", size: 8)
        }
        mark.icon = Mark.icon(for: rawValue)
        return mark
    }

    /// Whether a Deny on this agent's card takes the person's words, "What should <Agent> do instead?": Claude's carries
    /// them in the denial; Codex's and ACP providers' denials carry none, so `AppModel.answer` sends them as the session's
    /// next message once the Deny is applied. Only on a card answered Allow or Deny.
    public var takesDenyReason: Bool {
        if case .unsupported = self { return false }
        return true
    }

    /// The agent a start of `agent` runs.
    public init(_ agent: StartAgent) {
        self.init(wire: agent.rawValue)
    }

    init(wire raw: String) {
        switch raw {
        case "claude": self = .claude
        case "codex": self = .codex
        default:
            if StartAgent(rawValue: raw) != nil {
                self = .acp(raw)
            } else {
                self = .unsupported(raw)
            }
        }
    }
}

extension AgentKind: Codable {
    public init(from decoder: Decoder) throws {
        self.init(wire: try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// **Whether this Mac can actuate on this Codex session right now** — the one
/// fact `codex_thread_id` could never carry, because a thread id reads the same
/// whether or not the run is being watched.
///
/// **Cross-checked against the Rust**: `event.rs`'s `CodexLink` is
/// `subscribed | bound_not_started | none`, and `#[derive(Default)] None` — so a
/// summary that carries no such field decodes as `none`.
///
/// **The whole rule, in one line: `subscribed` actuates both verbs;
/// `bound_not_started` actuates compose only; everything else neither.** The Mac
/// has proved a `bound_not_started` thread has never run a turn, so a first one
/// can be started on it and there is none to stop. Every other state greys Stop
/// and Compose **with the reason**, and the daemon's own refusal sentence is what
/// the operator reads if they ask anyway.
///
/// **`bound_not_started` is protocol minor 20**; `subscribed` and `none` are minor
/// 19, which build 72 shipped on 2026-09-08. So this decoder reads a strictly
/// newer daemon than that build does, and a daemon that predates the word simply
/// never sends it. The `unknown` arm below is what makes the reverse direction —
/// this build meeting a word a newer daemon adds — safe rather than lucky.
///
/// An unrecognised word is retained rather than read as `subscribed`: this enum
/// gates two mutations, and the only safe direction for a value this build
/// cannot interpret is "not offered".
public enum CodexLinkState: Sendable, Hashable {
    /// Watching this session's thread. The only state that can actuate.
    case subscribed
    /// **Bound to a thread the Mac has PROVED has never run a turn** (protocol
    /// minor 20), and therefore the one un-subscribed state a first message may
    /// be sent into.
    ///
    /// The daemon publishes it only when its own `thread/resume` for this
    /// thread was refused with the measured "no rollout" answer. No rollout
    /// means no turn has ever run, which means none is running, which means a
    /// first turn cannot collide with one.
    ///
    /// It exists because of a dead end: on a fresh Codex session the thread has
    /// no rollout until its first turn, and a composer gated on `subscribed`
    /// could never send the message that would start one.
    ///
    /// **Compose, and only compose.** There is no turn to stop, so Stop is not
    /// offered here — see `blockedReason(for:)`.
    case boundNotStarted
    /// There is no Codex control link for this session — including every
    /// Claude session and every daemon predating the field.
    case none
    /// A state a newer daemon names and this build does not.
    case unknown(String)

    var rawValue: String {
        switch self {
        case .subscribed: return "subscribed"
        case .boundNotStarted: return "bound_not_started"
        case .none: return "none"
        case .unknown(let raw): return raw
        }
    }

    /// **What is being asked of the link.** The two mutations this enum gates,
    /// which stopped having one answer the moment `boundNotStarted` existed:
    /// a first turn can be *started* on a thread that has never run one, and
    /// there is nothing there to *stop*.
    public enum Ask: Sendable, Hashable {
        /// Say something — the daemon decides at the write whether the words
        /// start a turn or join one.
        case compose
        /// Stop the turn this session is running.
        case stop
    }

    /// **The single gate. Nothing else in the app may re-derive it.**
    ///
    /// It takes the ask now, and that is the extension rather than a second
    /// gate: the rule still lives in exactly one type, and a caller is made to
    /// say which mutation it is asking about instead of guessing from a Bool
    /// that no longer has one meaning.
    func canActuate(_ ask: Ask) -> Bool { blockedReason(for: ask) == nil }

    /// Why not, in the phone's own words, or nil when it can.
    ///
    /// Deliberately shorter than the daemon's sentence and deliberately not a
    /// paraphrase of it: this is what a *disabled control* says before anything
    /// has been sent, and the daemon's own sentences are what a *refusal* says
    /// afterwards. Both are shown, in that order, and neither pretends to be
    /// the other.
    public func blockedReason(for ask: Ask) -> String? {
        switch self {
        case .subscribed: return nil
        // **The honest half of the new state.** It can be spoken to, and it
        // cannot be stopped: a thread with no rollout has never run a turn, so
        // there is no turn to name and the daemon would refuse one.
        case .boundNotStarted:
            switch ask {
            case .compose: return nil
            case .stop: return "This Codex session has not started a turn yet."
            }
        case .none: return "There is no live link to this Codex session."
        case .unknown: return "\(HostDevice.current.computer("The computer")) reports a link state this app does not recognise."
        }
    }

    init(wire raw: String) {
        switch raw {
        case "subscribed": self = .subscribed
        case "bound_not_started": self = .boundNotStarted
        case "none": self = .none
        case let other: self = .unknown(other)
        }
    }
}

extension CodexLinkState: Codable {
    public init(from decoder: Decoder) throws {
        self.init(wire: try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// How an answer was actually applied — an *actuation claim*, so an unknown
/// wire value must never collapse into a known one. Modelled on
/// `AnswerDecision`: a tagged single-value string, with the unknown retained in
/// its own case rather than folded into a known one.
public enum AnswerPath: Sendable, Hashable {
    /// Returned to Claude through a channel that confirms it: the hook Claude holds for the call, or, for a run
    /// started in an agent host, the host's return to the SDK's `canUseTool` request. The value names the
    /// confirmation, not the carrier.
    case hookReturn
    /// The Codex path (minor 16): the answer was written back as the response to
    /// the app-server's own approval request. A **real** actuation, and it has
    /// to be named — without the case every successful Codex answer decoded to
    /// `.unknown`, whose whole contract is that it never claims one, so a
    /// confirmed answer rendered as unvouchable.
    case codexResponse
    /// A path this build does not name — a newer daemon's, or an earlier one's
    /// `send_keys`. Never claims an actuation: this build cannot vouch for how
    /// the answer landed.
    case unknown(String)

    var rawValue: String {
        switch self {
        case .hookReturn: return "hook_return"
        case .codexResponse: return "codex_response"
        case .unknown(let raw): return raw
        }
    }

    /// An unrecognised value is retained, never coerced into a known one.
    init(wire raw: String) {
        switch raw {
        case "hook_return": self = .hookReturn
        case "codex_response": self = .codexResponse
        case let other: self = .unknown(other)
        }
    }
}

extension AnswerPath: Codable {
    public init(from decoder: Decoder) throws {
        self.init(wire: try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// `EventKind::Other` is load-bearing: an unknown kind from a newer daemon has
/// to survive a round-trip rather than being dropped.
public enum EventKind: Sendable, Hashable {
    case sessionStart, sessionEnd
    /// The end of a turn: the *turn* finished, the session lives on.
    case turnComplete
    case toolCall, toolResult
    case approvalRequest, approvalResolved
    case notification
    case userMessage, agentMessage, reasoning
    case usage, error
    case resync, linkState
    case other(String)

    var rawValue: String {
        switch self {
        case .sessionStart: return "session_start"
        case .sessionEnd: return "session_end"
        case .turnComplete: return "turn_complete"
        case .toolCall: return "tool_call"
        case .toolResult: return "tool_result"
        case .approvalRequest: return "approval_request"
        case .approvalResolved: return "approval_resolved"
        case .notification: return "notification"
        case .userMessage: return "user_message"
        case .agentMessage: return "agent_message"
        case .reasoning: return "reasoning"
        case .usage: return "usage"
        case .error: return "error"
        case .resync: return "resync"
        case .linkState: return "link_state"
        case .other(let raw): return raw
        }
    }

    init(rawValue: String) {
        switch rawValue {
        case "session_start": self = .sessionStart
        case "session_end": self = .sessionEnd
        case "turn_complete": self = .turnComplete
        case "tool_call": self = .toolCall
        case "tool_result": self = .toolResult
        case "approval_request": self = .approvalRequest
        case "approval_resolved": self = .approvalResolved
        case "notification": self = .notification
        case "user_message": self = .userMessage
        case "agent_message": self = .agentMessage
        case "reasoning": self = .reasoning
        case "usage": self = .usage
        case "error": self = .error
        case "resync": self = .resync
        case "link_state": self = .linkState
        default: self = .other(rawValue)
        }
    }
}

extension EventKind: Codable {
    public init(from decoder: Decoder) throws {
        self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

// MARK: - Event

public struct Event: Codable, Sendable, Hashable, Identifiable {
    public let seq: UInt64
    /// The run's identity — a ULID minted at spawn and never reused. Empty from
    /// a daemon older than protocol minor 2, which had no such concept.
    let sessionUID: String
    /// The run's name: its uid for a run CodeConnect started, a reused name
    /// (`cc-1`) on an older daemon. Display only: it is not an identity.
    public let sessionID: String
    let ts: String
    public let kind: EventKind
    public let payload: JSONValue
    public let source: EventSource
    public let sourceEventID: String?
    public let turnID: String?
    let itemID: String?

    enum CodingKeys: String, CodingKey {
        case seq
        case sessionUID = "session_uid"
        case sessionID = "session_id"
        case ts
        case kind
        case payload
        case source
        case sourceEventID = "source_event_id"
        case turnID = "turn_id"
        case itemID = "item_id"
    }

    /// Written by hand rather than synthesised because `session_uid` has to
    /// *default* rather than fail: `protocol/src/event.rs` marks it
    /// `#[serde(default)]`, an event logged before uids existed carries none,
    /// and a strict decode here would drop that event entirely.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        seq = try c.decode(UInt64.self, forKey: .seq)
        sessionUID = try c.decodeIfPresent(String.self, forKey: .sessionUID) ?? ""
        sessionID = try c.decode(String.self, forKey: .sessionID)
        ts = try c.decode(String.self, forKey: .ts)
        kind = try c.decode(EventKind.self, forKey: .kind)
        payload = try c.decode(JSONValue.self, forKey: .payload)
        source = try c.decode(EventSource.self, forKey: .source)
        sourceEventID = try c.decodeIfPresent(String.self, forKey: .sourceEventID)
        turnID = try c.decodeIfPresent(String.self, forKey: .turnID)
        itemID = try c.decodeIfPresent(String.self, forKey: .itemID)
    }

    /// Which run this event belongs to, in the app's own stores.
    ///
    /// Derived from the event itself rather than from a capability flag held
    /// somewhere else: one frame can then never be filed under a different key
    /// than the next, whatever the connection believes about the daemon. A
    /// daemon that mints uids puts one on every event, so the fallback is only
    /// ever taken for a whole daemon at a time, never for one event in a stream.
    public var sessionKey: String { sessionUID.isEmpty ? sessionID : sessionUID }

    /// `seq` alone is not unique for the daemon's `Resync` marker, which is sent
    /// with `seq: 0` precisely so it cannot be mistaken for a logged fact. The
    /// *key* rather than the name, so two runs that shared `cc-1` cannot produce
    /// two different events with one id.
    public var id: String { "\(sessionKey)#\(seq)#\(ts)#\(kind.rawValue)" }

    public var date: Date { ISO8601.parse(ts) ?? .distantPast }
}

// MARK: - Session summary

public struct SessionSummary: Codable, Sendable, Hashable, Identifiable {
    /// The run's identity, minted once at spawn. Empty on a daemon older than
    /// protocol minor 2. Two entries in one `sessions` list can share a
    /// `sessionID` when a tmux name has been reused, and only this tells them
    /// apart — see the "Session identity" section of `mac/README.md`.
    public let sessionUID: String
    /// The run's name. A run CodeConnect started is named by its uid.
    public let sessionID: String
    public let cwd: String
    public let lifecycle: Lifecycle
    public let link: Link
    public let claudeSessionID: String?
    let transcriptPath: String?
    public let lastSeq: UInt64
    public let createdAt: String
    let updatedAt: String
    public let blockedOn: [String]
    /// **What to call this run out loud**, resolved by the daemon (minor 11).
    ///
    /// The final component of the run's working directory — the project someone
    /// is working in. Empty when the daemon could not name one, and empty from
    /// any daemon below minor 11, which is the same thing as far as a reader is
    /// concerned: nobody has said what this project is.
    ///
    /// **The only name the screens use** — see `RunLabel`, which is the one
    /// place that turns this into what a reader sees. Nothing in this app
    /// derives a second one from `cwd`: two rules produce two names for one
    /// run, and a notification cannot derive anything at all, since the phone
    /// may not be running when it is composed.
    public let projectLabel: String
    /// **Which agent is running here** (minor 15). Absent ⇒ `.claude`, which is
    /// what every daemon below minor 15 means by sending nothing.
    ///
    /// The first thing every Codex affordance is scoped by: the two agents share
    /// a fleet, a timeline and a decision card, and almost nothing else. Sending
    /// Claude's vocabulary to a Codex session is refused by name at the Mac, and
    /// the reverse likewise — so this field, not a capability flag, is what
    /// decides which controls a session gets.
    public let agent: AgentKind
    /// The Codex thread this run is bound to. **Opaque** — for correlation and
    /// for rendering, never parsed. Absent for a Claude session.
    ///
    /// It says nothing about whether the link can actuate: `codex_link` is that
    /// field, and a thread id is present in three of its four states.
    let codexThreadID: String?
    /// Whether this Mac can stop or speak to this Codex session **right now**.
    /// Defaulted to `.none` so a daemon predating the field still parses.
    public let codexLink: CodexLinkState
    /// **The daemon's own answer to "does the next message relaunch this run?"** (protocol minor
    /// 42), for both agents. Optional: a daemon predating it sends nothing, and the read falls back
    /// to the Codex-only `codexLink` signal.
    public let relaunchable: Bool?
    /// Every card in this run still waiting on a human, by reference (minor
    /// 23): the seq of each one's `approval_request`, so a phone holding only
    /// the newest events can fetch the event that carries the card. Empty from
    /// an older daemon and on a run with nothing open.
    public let pending: [PendingRef]
    /// The model this run last confirmed, with the event that confirmed it
    /// (minor 23). `nil` until something has said.
    public let model: SessionFact?
    /// The permission mode the main agent last reported, with the event that
    /// reported it (minor 23). `nil` until something has said.
    public let permissionMode: SessionFact?
    /// The effort this run last took, with the seq of the event that recorded it
    /// (minor 39). `nil` until something has said.
    public let effort: SessionFact?
    /// The model, effort and mode menus an app may set this run to (minor 39):
    /// present on a **live hosted Claude run this app started, once its start is
    /// answered**, and `nil` for every other run — a terminal or Codex run, one
    /// that has ended or detached, before its start is answered, and from a daemon
    /// below minor 39. The one field that decides whether the model/effort/mode
    /// controls are drawn at all.
    public let menus: RunMenus?
    /// The menu's name for the run's model (minor 46), sent for a Claude run CodeConnect started that is sent
    /// no `menus` (it is not live): the label of the entry the run's model is, by the rule `RunSettings.modelName`
    /// names a live run's by. `nil` for any other run, for a model no entry runs, and from an older daemon.
    public let modelLabel: String?
    /// The account the run's process runs on (minor 48), as recorded at its start or newest relaunch: a run due to move
    /// names the old one until a message starts it on the new one. `nil` for a run CodeConnect did not start, for an
    /// account since removed, and from an older daemon.
    public let account: RunAccount?
    /// A move to another account under way (minor 48): its agent's active account changed and this run has not yet
    /// started on it. `nil` when none is pending, from an older daemon, and for a value this build does not know.
    public let switching: RunSwitching?
    /// The usage limit the run stopped at (minor 65), as its agent said it: `nil` while it is at none, from the run's
    /// next turn on, and from an older daemon. An ended run keeps its last one.
    public let limit: RunLimit?
    /// The run works in a worktree of its own (its folder `.claude/worktrees/<name>`), so its folder and branch stay
    /// when it ends (minor 69); never an archived run. False from a daemon below 69.
    public let inWorktree: Bool
    /// The branch checked out in `cwd` (minor 31), as git read it when a turn
    /// last ended. `nil` outside a repository, on a detached head, before the
    /// first read, and from an older daemon.
    public let gitBranch: String?
    /// Lines added and removed against `HEAD` (minor 31), read at the same moments: from minor 53 the sum of a
    /// diff's `files`' counted lines, untracked files' included; tracked files only before. `nil` outside a
    /// repository, before the first read, when there were more untracked files than the daemon lists at once, and
    /// from an older daemon.
    public internal(set) var diffStat: DiffStat?
    /// The run's title (minor 63): the first line of the first message the person sent it through CodeConnect, until an
    /// AI writes a better one from that message (minor 78, `ServerMessage.sessionTitle`). `nil` for a run with none yet
    /// (one started at its computer) and from an older daemon; read through `FleetRow.title`.
    public internal(set) var title: String?
    /// The run was archived (minor 67): it ended, and its worktree and local branch are gone, so it has no folder to
    /// pick up again. False from an older daemon.
    public let archived: Bool
    /// The repository `cwd` is in (minor 71), kept for the run once read. `nil` outside a repository, before the first
    /// read, and from an older daemon.
    public let repo: RepoFact?
    /// The session that started this one (minor 73), while that session is listed and not archived; its branch is then
    /// this run's base. `nil` for every other run, and from an older daemon.
    public let startedBy: StartedBy?
    /// Canonical sorted, disjoint inclusive sequence intervals logically excised by committed rewinds (minor 77).
    /// Empty when this run has never been rewound, or from an older daemon.
    public let activeCuts: [RewindCut]
    /// Monotonic counter incremented on every committed rewind of this run (minor 77). Zero when never rewound.
    public let rewindEpoch: UInt64
    /// Whether this run can be rewound now (minor 77); nil from an older daemon.
    public let rewind: SessionRewindState?
    /// Where a run that has moved is (minor 94): nil for one that never left its home, and from an older daemon.
    public let place: SessionPlace?

    enum CodingKeys: String, CodingKey {
        case sessionUID = "session_uid"
        case sessionID = "session_id"
        case cwd
        case lifecycle
        case link
        case claudeSessionID = "claude_session_id"
        case transcriptPath = "transcript_path"
        case lastSeq = "last_seq"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case blockedOn = "blocked_on"
        case projectLabel = "project_label"
        case agent
        case codexThreadID = "codex_thread_id"
        case codexLink = "codex_link"
        case relaunchable
        case pending
        case model
        case permissionMode = "permission_mode"
        case effort
        case menus
        case modelLabel = "model_label"
        case account
        case switching
        case limit
        case gitBranch = "git_branch"
        case diffStat = "diff_stat"
        case title
        case archived
        case inWorktree = "in_worktree"
        case repo
        case startedBy = "started_by"
        case activeCuts = "active_cuts"
        case rewindEpoch = "rewind_epoch"
        case rewind
        case place
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sessionUID = try c.decodeIfPresent(String.self, forKey: .sessionUID) ?? ""
        sessionID = try c.decode(String.self, forKey: .sessionID)
        cwd = try c.decode(String.self, forKey: .cwd)
        lifecycle = try c.decode(Lifecycle.self, forKey: .lifecycle)
        link = try c.decode(Link.self, forKey: .link)
        claudeSessionID = try c.decodeIfPresent(String.self, forKey: .claudeSessionID)
        transcriptPath = try c.decodeIfPresent(String.self, forKey: .transcriptPath)
        lastSeq = try c.decode(UInt64.self, forKey: .lastSeq)
        createdAt = try c.decode(String.self, forKey: .createdAt)
        updatedAt = try c.decode(String.self, forKey: .updatedAt)
        blockedOn = try c.decodeIfPresent([String].self, forKey: .blockedOn) ?? []
        projectLabel = try c.decodeIfPresent(String.self, forKey: .projectLabel) ?? ""
        agent = try c.decodeIfPresent(AgentKind.self, forKey: .agent) ?? .claude
        codexThreadID = try c.decodeIfPresent(String.self, forKey: .codexThreadID)
        codexLink = try c.decodeIfPresent(CodexLinkState.self, forKey: .codexLink) ?? .none
        relaunchable = try c.decodeIfPresent(Bool.self, forKey: .relaunchable)
        pending = try c.decodeIfPresent([PendingRef].self, forKey: .pending) ?? []
        model = try c.decodeIfPresent(SessionFact.self, forKey: .model)
        permissionMode = try c.decodeIfPresent(SessionFact.self, forKey: .permissionMode)
        effort = try c.decodeIfPresent(SessionFact.self, forKey: .effort)
        menus = try c.decodeIfPresent(RunMenus.self, forKey: .menus)
        modelLabel = try c.decodeIfPresent(String.self, forKey: .modelLabel)
        account = try c.decodeIfPresent(RunAccount.self, forKey: .account)
        switching = try c.decodeIfPresent(String.self, forKey: .switching).flatMap(RunSwitching.init(rawValue:))
        limit = try c.decodeIfPresent(RunLimit.self, forKey: .limit)
        inWorktree = try c.decodeIfPresent(Bool.self, forKey: .inWorktree) ?? false
        gitBranch = try c.decodeIfPresent(String.self, forKey: .gitBranch)
        diffStat = try c.decodeIfPresent(DiffStat.self, forKey: .diffStat)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        archived = try c.decodeIfPresent(Bool.self, forKey: .archived) ?? false
        repo = try c.decodeIfPresent(RepoFact.self, forKey: .repo)
        startedBy = try c.decodeIfPresent(StartedBy.self, forKey: .startedBy)
        activeCuts = RewindCut.normalize(try c.decodeIfPresent([RewindCut].self, forKey: .activeCuts) ?? [])
        rewindEpoch = try c.decodeIfPresent(UInt64.self, forKey: .rewindEpoch) ?? 0
        rewind = try c.decodeIfPresent(SessionRewindState.self, forKey: .rewind)
        place = try c.decodeIfPresent(SessionPlace.self, forKey: .place)
    }

    /// Whether the Codex vocabulary applies here. The one place the question is
    /// asked, so a future agent cannot accidentally inherit it.
    public var isCodex: Bool { agent == .codex }

    /// A copy of a run another place writes now (`place.here` false): the daemon that lists it refuses every change to
    /// it.
    public var isCopy: Bool { place?.here == false }

    /// **The daemon says the next message relaunches this run** (decision 210): its agent's process is
    /// gone, so a message brings it back and continues the conversation — unlike a failed start. One
    /// agent-neutral read for both agents: the daemon's own `relaunchable` field (protocol minor 42)
    /// answers it. A daemon predating the field sends nothing, so the read falls back to the Codex-only
    /// `codexLink` signal — a thread bound but not yet run, on a run that has exited.
    public var relaunchesOnMessage: Bool {
        relaunchable ?? (lifecycle == .exited && codexLink == .boundNotStarted)
    }

    /// **The run takes no reply**: its process is gone (or never started) and the next message would not relaunch it, so
    /// both apps show it no reply box, only that it cannot be resumed here (`SessionWords.cannotResume`).
    public var takesNoReply: Bool {
        (lifecycle == .exited || lifecycle == .failed) && !relaunchesOnMessage
    }

    /// The `claude --resume` session id to offer at the computer for a run whose process is gone, or nil. **Not offered
    /// for a run the next message relaunches**: that run is picked up in the app by sending it a
    /// message, so the manual command would be a second, worse path beside the open composer. Also nil for
    /// a run still running, or one the daemon recorded no session id for.
    public var resumeSessionID: String? {
        guard lifecycle == .exited, !relaunchesOnMessage, let id = claudeSessionID, !id.isEmpty else {
            return nil
        }
        return id
    }

    /// What this app files the run's events, subscriptions and marks under, and
    /// what it sends when it has to name the run on the wire. See
    /// `Event.sessionKey` for why it is read off the data rather than off a flag.
    public var sessionKey: String { sessionUID.isEmpty ? sessionID : sessionUID }

    public var id: String { sessionKey }
    public var updatedDate: Date { ISO8601.parse(updatedAt) ?? .distantPast }
    public var createdDate: Date { ISO8601.parse(createdAt) ?? .distantPast }
}

/// Where a run that has moved runs (`SessionSummary.place`, minor 94).
public struct SessionPlace: Codable, Sendable, Hashable {
    /// Where it runs: "home", or the sandbox provider's name ("E2B", "Daytona", "Vercel"); for a session beginning in a
    /// sandbox, the sandbox it goes to.
    public let at: String
    /// The daemon that lists it writes it. False on a copy another place writes now.
    public let here: Bool
    /// The move under way, claimed and not over; nil for none, and for a direction this build does not know.
    public let moving: MoveDirection?
    /// The move under way, as its device named it (minor 97).
    public let moveID: String?
    /// The flips home's record of the session has made (minor 100): what a device names when it asks home for the
    /// session's GitHub. Nil from a daemon before it.
    public let epoch: UInt64?
    /// The sandbox a move out goes to, named as `at` names one, from its claim until the move is over. Nil from an older
    /// daemon.
    public let goingTo: String?

    enum CodingKeys: String, CodingKey {
        case at, here, moving, epoch
        case moveID = "move_id"
        case goingTo = "going_to"
    }

    public init(
        at: String, here: Bool, moving: MoveDirection? = nil, moveID: String? = nil, epoch: UInt64? = nil, goingTo: String? = nil
    ) {
        self.at = at
        self.here = here
        self.moving = moving
        self.moveID = moveID
        self.epoch = epoch
        self.goingTo = goingTo
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        at = try c.decode(String.self, forKey: .at)
        here = try c.decode(Bool.self, forKey: .here)
        moving = try c.decodeIfPresent(String.self, forKey: .moving).flatMap(MoveDirection.init(rawValue:))
        moveID = try c.decodeIfPresent(String.self, forKey: .moveID)
        epoch = try c.decodeIfPresent(UInt64.self, forKey: .epoch)
        goingTo = try c.decodeIfPresent(String.self, forKey: .goingTo)
    }
}

/// How much a working tree has changed, in lines (`SessionSummary.diffStat`).
public struct DiffStat: Codable, Sendable, Hashable {
    public let added: UInt64
    public let removed: UInt64
}

/// The repository a run works in (`SessionSummary.repo`, minor 71).
public struct RepoFact: Codable, Sendable, Hashable {
    /// The last folder name of `mainPath`.
    public let name: String
    /// Its `origin` on GitHub as `github.com/<owner>/<name>`, in lower case; `nil` with none, or on another host.
    public let remote: String?
    /// Its main checkout: the checkout a worktree belongs to, the run's folder's top otherwise.
    public let mainPath: String

    enum CodingKeys: String, CodingKey {
        case name
        case remote
        case mainPath = "main_path"
    }
}

/// The session a run was started by (`SessionSummary.startedBy`, minor 73).
public struct StartedBy: Codable, Sendable, Hashable {
    /// That session's own `SessionSummary.sessionUID`.
    public let sessionUID: String
    /// It has a last message (mid-turn included) its main hasn't been sent yet, which an End reports (`report_pending`,
    /// absent: false).
    public var reportPending = false

    enum CodingKeys: String, CodingKey {
        case sessionUID = "session_uid"
        case reportPending = "report_pending"
    }
}

extension StartedBy {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sessionUID = try c.decode(String.self, forKey: .sessionUID)
        reportPending = try c.decodeIfPresent(Bool.self, forKey: .reportPending) ?? false
    }
}

/// One open card, named without its body (`SessionSummary.pending`).
public struct PendingRef: Codable, Sendable, Hashable {
    public let requestID: String
    /// The seq of the card's `approval_request` event.
    public let seq: UInt64
    /// The card's hold as it stands now. Absent on a card that has none, which
    /// is every Codex card.
    public let hold: QuestionHold?
    /// The turn a Codex card belongs to. Absent on a Claude card.
    let turnID: String?

    enum CodingKeys: String, CodingKey {
        case requestID = "request_id"
        case seq
        case hold
        case turnID = "turn_id"
    }
}

/// A fact and the seq of the event that decided it, so the phone can keep
/// whichever of this and its own events is newer.
public struct SessionFact: Codable, Sendable, Hashable {
    public let value: String
    public let seq: UInt64
}

/// The settings an app may choose for a live hosted Claude run (minor 39), as its agent offers
/// them — see `SessionSummary.menus`. Drawn exactly as the daemon sends it; no family list of this
/// app's own, so a model the agent adds or drops needs no release here.
public struct RunMenus: Codable, Sendable, Hashable {
    public let models: [MenuModel]
    public let modes: [MenuMode]
    /// The menu model `value` the daemon says is chosen now (minor 39). The daemon states it because
    /// only it and claude know which alias a run's model fact resolves to — the fact at every turn's
    /// init is claude's full id, not a menu value. Absent from an older daemon, or when the fact
    /// matches no entry. **Display only** — it changes nothing on the run. Effort and mode need no such
    /// field: their facts already carry the menu's own words.
    public let selectedModel: String?

    enum CodingKeys: String, CodingKey {
        case models, modes
        case selectedModel = "selected_model"
    }
}

/// Where a run's move to another account stands (`SessionSummary.switching`, minor 48).
public enum RunSwitching: String, Codable, Sendable, Hashable {
    /// Due to move: the person's next message moves it if nothing is running in it (minor 52; before, it moved once
    /// idle).
    case waiting
    /// A message of the person's is ending its process to start it on the new account (minor 52; before, its process
    /// had ended at an idle point and its next message started it there).
    case moved
    /// Its start on the new account was refused: it reads as the relaunchable end it is, its own line says why.
    case failed
}

/// The usage limit a run stopped at (`SessionSummary.limit`, minor 65).
public struct RunLimit: Codable, Sendable, Hashable {
    public let which: LimitKind
    /// When the agent said so (RFC 3339).
    public let at: String
    public var nextAccount: RunAccount? = nil

    private enum CodingKeys: String, CodingKey {
        case at, which
        case nextAccount = "next_account"
    }
}

/// Which usage limit a run stopped at (`RunLimit.which`). A word this build does not know is `unknown`.
public enum LimitKind: String, Codable, Sendable, Hashable {
    case fiveHour = "five_hour"
    case weekly
    case weeklyOpus = "weekly_opus"
    case weeklySonnet = "weekly_sonnet"
    case extraUsage = "extra_usage"
    case credits
    case workspace
    case unknown

    public init(from decoder: Decoder) throws {
        self = LimitKind(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
    }

    /// The length of the run's account's usage window (`UsageWindow.windowMinutes`) whose `resetsAt` is this limit's
    /// reset; `nil` for a limit with no such window.
    public var windowMinutes: Int? {
        switch self {
        case .fiveHour: 300
        case .weekly: 10080
        default: nil
        }
    }
}

/// An account a run runs on, as the daemon names it (`SessionSummary.account`, minor 48).
public struct RunAccount: Codable, Sendable, Hashable {
    public let id: String
    public let label: String
}

/// One model of a run's menu: the agent's own `value` (what a `set_model` carries), its label and its
/// description, each exactly as the agent sends it, and the efforts this model takes.
public struct MenuModel: Codable, Sendable, Hashable {
    public let value: String
    public let label: String
    public let efforts: [String]
    /// The agent's own description of the model, as sent (Claude Code's carries the model's version); absent
    /// when it gives none.
    public let detail: String?
    /// The model id the agent says this entry runs now (minor 45; Claude Code's `resolvedModel`), absent from a
    /// Codex entry, whose `value` is the model, and from a daemon below 45.
    public let resolvedModel: String?
    /// The effort this model runs at when none is chosen, as the daemon names it (`default_effort`): Codex's own
    /// `defaultReasoningEffort`; absent when the agent names none, and for a Claude entry (decision 345: Claude Code
    /// reports none; a daemon of 0.19.13 to 0.19.16 sent the default its documentation names).
    public let defaultEffort: String?

    enum CodingKeys: String, CodingKey {
        case value, label, efforts, detail
        case resolvedModel = "resolved_model"
        case defaultEffort = "default_effort"
    }

    public init(
        value: String, label: String, efforts: [String], detail: String? = nil, resolvedModel: String? = nil,
        defaultEffort: String? = nil
    ) {
        self.value = value
        self.label = label
        self.efforts = efforts
        self.detail = detail
        self.resolvedModel = resolvedModel
        self.defaultEffort = defaultEffort
    }

    /// The name an app shows for a model: the agent's own label, except its default entry, which is "Default" for
    /// every agent (Claude Code's own reads "Default (recommended)"; the model's name is enough).
    public static func shownLabel(value: String, label: String) -> String { value == "default" ? "Default" : label }

    /// This model with the label an app shows.
    var shown: MenuModel {
        MenuModel(
            value: value, label: Self.shownLabel(value: value, label: label), efforts: efforts, detail: detail,
            resolvedModel: resolvedModel, defaultEffort: defaultEffort)
    }
}

/// One permission mode of a run's menu: the `value` a `set_mode` carries and the label it shows.
/// **The labels are the agent's** — this app hard-codes no mode names.
public struct MenuMode: Codable, Sendable, Hashable {
    public let value: String
    public let label: String
    /// Whether choosing this mode needs the person's confirmation first (minor 40), because it lets the
    /// agent work without asking. Absent reads false — a daemon below minor 40 marks nothing, and every
    /// mode is set without a confirmation, as before.
    public let confirm: Bool

    public init(value: String, label: String, confirm: Bool = false) {
        self.value = value
        self.label = label
        self.confirm = confirm
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        value = try c.decode(String.self, forKey: .value)
        label = try c.decode(String.self, forKey: .label)
        confirm = try c.decodeIfPresent(Bool.self, forKey: .confirm) ?? false
    }

    private enum CodingKeys: String, CodingKey { case value, label, confirm }
}

// MARK: - Capabilities

/// What CodeConnect can actually do, reported honestly rather than assumed —
/// the phone disables affordances it does not see advertised.
///
/// Decoding is deliberately total: every field has a conservative default and
/// the whole advertised map is kept verbatim in `advertised`. Two reasons, both
/// learned the hard way:
///
///   * a strict decode makes *one* renamed key fail the entire `hello_ack`,
///     which the UI can only render as "the daemon is unreachable" — a lie about
///     a daemon that is answering perfectly well; and
///   * capability keys are added additively and named on the Mac side, so a
///     build that only understands the names it was compiled with would go
///     silently blind to a feature that is actually there. `advertised` lets the
///     Link Health sheet list capabilities this build has never heard of.
///
/// Every default is "not available", so an unreadable field can only ever hide
/// an affordance, never invent one.
public struct Capabilities: Codable, Sendable, Hashable {
    public let canApproveReliably: Bool
    public let sendText: Bool
    let push: Bool
    /// A minor-14 relay daemon advertises this instead of `push`: it sends
    /// through the CodeConnect relay, which needs an enrolled credential the
    /// legacy token-only flow cannot supply. A relay daemon advertises `push =
    /// false` on purpose so an older app never prompts and registers a
    /// credential-less token. See `pushMode`.
    let pushRelay: Bool
    public let tls: Bool
    /// Exactly what arrived, unknown keys included.
    let advertised: [String: JSONValue]

    public init(
        canApproveReliably: Bool = false,
        sendText: Bool = false,
        push: Bool = false,
        pushRelay: Bool = false,
        tls: Bool = false,
        extra: [String: JSONValue] = [:]
    ) {
        self.canApproveReliably = canApproveReliably
        self.sendText = sendText
        self.push = push
        self.pushRelay = pushRelay
        self.tls = tls
        var map = extra
        map["can_approve_reliably"] = .bool(canApproveReliably)
        map["send_text"] = .bool(sendText)
        map["push"] = .bool(push)
        map["push_relay"] = .bool(pushRelay)
        map["tls"] = .bool(tls)
        advertised = map
    }

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode([String: JSONValue].self)
        advertised = raw
        canApproveReliably = raw["can_approve_reliably"]?.boolValue ?? false
        sendText = raw["send_text"]?.boolValue ?? false
        push = raw["push"]?.boolValue ?? false
        pushRelay = raw["push_relay"]?.boolValue ?? false
        tls = raw["tls"]?.boolValue ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(advertised)
    }

    /// True when *any* of `names` is advertised as a true flag.
    ///
    /// The keys below are the ones `protocol/src/ws.rs` actually ships; the
    /// synonyms cost one array literal each and mean a renamed key downgrades an
    /// affordance instead of making a working feature invisible. Unknown is
    /// always false, so this can only ever hide something, never invent it.
    func advertises(_ names: [String]) -> Bool {
        names.contains { advertised[$0]?.boolValue == true }
    }

    /// `get_diff` is answerable.
    public var servesDiff: Bool { advertises(["diff", "get_diff", "diffs"]) }
    /// `send_text` accepts `request_id` + `payload_hash` and replays a retry's
    /// original outcome instead of typing twice.
    var sendTextIdempotent: Bool { advertises(["send_text_idempotent"]) }
    /// `get_command_catalog` is answerable.
    var servesCommandCatalog: Bool { advertises(["command_catalog"]) }
    /// `list_projects` and `start_session` are answerable.
    public var startsSessions: Bool { advertises(["start_session"]) }
    /// `list_accounts`, `add_account` and `activate_account` are answerable (minor 48, paired devices only).
    public var keepsAccounts: Bool { advertises(["accounts"]) }
    /// `get_project_git` is answerable, and `start_session` takes a
    /// `worktree` (minor 29). Without it a `worktree` is ignored and the start
    /// runs in the folder, so none is sent.
    public var startsInWorktrees: Bool { advertises(["start_worktree"]) }
    /// `list_folder` and `create_folder` are answerable, and `start_session`
    /// takes any absolute folder (minor 30).
    public var browsesFolders: Bool { advertises(["browse_folders"]) }
    /// `get_machine_stats` is answerable (minor 31).
    public var reportsMachineStats: Bool { advertises(["machine_stats"]) }
    /// Approval cards carry a daemon-computed `risk` block.
    public var classifiesRisk: Bool { advertises(["risk_class", "risk", "risk_classes"]) }
    /// This connection is private, as the daemon judges it: TLS, its tailnet
    /// address or loopback (`private_transport`).
    public var isPrivateTransport: Bool { advertises(["private_transport"]) }
    /// The daemon said this connection is not private, rather than not saying at
    /// all as an older daemon does.
    public var saysNotPrivate: Bool { advertised["private_transport"]?.boolValue == false }
    /// The daemon accepts `delete_session`. Absent before minor 7, and unknown is
    /// false, so an older Mac simply does not offer the swipe rather than offering
    /// one that silently does nothing.
    public var deletesSessions: Bool { advertises(["delete_session"]) }
    /// `test_push` is answerable — distinct from `push`, which a minor-6 daemon
    /// advertises without understanding the test request.
    public var testsPush: Bool { advertises(["test_push"]) }
    /// The one push decision the rest of the app reads, normalized from the two
    /// raw flags with **direct precedence**: a daemon that somehow advertised
    /// both is a direct-key daemon, and the direct path needs no relay
    /// credential. Every push gate — eligibility, registration, the test button,
    /// the trust-screen row — keys off this, never off `push` or `pushRelay`
    /// alone, so the two flags cannot disagree anywhere downstream.
    public var pushMode: PushMode {
        if push { return .direct }
        if pushRelay { return .relay }
        return .none
    }
    /// This particular connection is encrypted — a different fact from `tls`,
    /// which only says the listener *holds* a certificate. The daemon accepts
    /// both schemes on one port during the migration, so the phone is entitled
    /// to both facts and must not conflate them.
    public var tlsActive: Bool { advertises(["tls_active"]) }
    /// Sessions and events carry a `session_uid`, and every message that names a
    /// session accepts one. False means a reused tmux name is the only identity
    /// there is, and two runs under one name will read as a single spliced
    /// timeline — which is exactly what this flag being true fixes.
    public var scopesSessionsByUID: Bool { advertises(["session_uid", "session_uids"]) }
    /// This daemon **honours** a stop for a Codex session whose control link is
    /// subscribed (minor 17). A minor-15/16 daemon decodes `interrupt` and
    /// answers a well-formed `Rejected` to every ask — legible, but guaranteed
    /// — so an unflagged daemon gets the button offered-and-silently-broken,
    /// which is why this gates the send and not only the control.
    public var codexInterrupt: Bool { advertises(["codex_interrupt"]) }
    /// This daemon **honours** a stop for a hosted Claude run (minor 37). Its own
    /// flag, not folded into `codexInterrupt`: a daemon can carry one Stop and not
    /// the other, and a Claude Stop sent to a daemon that only answers Codex would
    /// be the same offered-and-silently-broken control this gate exists to prevent.
    public var claudeInterrupt: Bool { advertises(["claude_interrupt"]) }
    /// Descriptors for every agent this daemon can host (minor 75); empty on minor <75 daemons.
    public var agents: [AgentDescriptor] {
        (advertised["agents"]?.arrayValue ?? []).compactMap(AgentDescriptor.init(json:))
    }
    /// The daemon's descriptor for `agent`, or nil when the daemon predates minor 75 or does not host it.
    public func descriptor(for agent: AgentKind) -> AgentDescriptor? {
        guard let list = advertised["agents"]?.arrayValue else { return nil }
        let target = agent.rawValue
        return list.first { $0["id"]?.stringValue == target }.flatMap(AgentDescriptor.init(json:))
    }
    /// This daemon **understands `compose` at all** (minor 18).
    ///
    /// **The load-bearing one.** A minor-17 daemon cannot decode the message and
    /// answers `Error{code:"bad_request"}` rather than a `ComposeResult`, so a
    /// phone that sent one would wait on a typed reply that is never coming.
    /// Hiding the button is not the same thing as not transmitting.
    public var codexCompose: Bool { advertises(["codex_compose"]) }
    /// This daemon files a stopped send's card as done (`settle_not_sent`, minor 75). Without it a card could never go,
    /// so none is shown, and nothing is sent.
    public var settlesNotSent: Bool { advertises(["settle_not_sent"]) }
    /// This daemon takes files for a session's agent (`put_file`, and `attachments` on `send_text` and `compose`, minor
    /// 50). An older one answers `put_file` with `bad_request`, so nothing is sent unless this is set.
    public var takesUploads: Bool { advertises(["uploads"]) }
    /// This daemon serves a run's shell (`terminal_open` and the terminal frames, minor 56), to this connection: a
    /// paired device on a transport nothing on the path can read. An older one answers `terminal_open` with
    /// `bad_request`, so nothing is sent unless this is set.
    public var servesRunTerminal: Bool { advertises(["run_terminal"]) }
    /// This daemon answers `get_run_git` (minor 58) for this paired device. An older one answers it with
    /// `bad_request`, so nothing is sent unless this is set.
    public var readsRunGit: Bool { advertises(["changes"]) }
    /// This daemon answers `get_conflicts` and `get_conflict` (minor 66) for this paired device. An older one answers
    /// them with `bad_request`, so nothing is sent unless this is set.
    public var readsConflicts: Bool { advertises(["conflicts"]) }
    /// This daemon commits a run's changes from its Changes panel for this paired device (`git_actions` naming
    /// `commit`, minor 59). An older one answers `git_action` with `bad_request`, so nothing is sent unless this is set.
    public var commitsChanges: Bool {
        advertised["git_actions"]?.arrayValue?.contains { $0.stringValue == "commit" } == true
    }
    /// This daemon opens a pull request from a run's branch for this paired device (`git_actions` naming `create_pr`,
    /// minor 61). An older one answers `git_action` with `bad_request`, so nothing is sent unless this is set.
    public var opensPullRequests: Bool {
        advertised["git_actions"]?.arrayValue?.contains { $0.stringValue == "create_pr" } == true
    }
    /// This daemon merges a run's pull request for this paired device (`git_actions` naming `merge`, minor 64). An older
    /// one answers `git_action` with `bad_request`, so nothing is sent unless this is set.
    public var mergesPullRequests: Bool {
        advertised["git_actions"]?.arrayValue?.contains { $0.stringValue == "merge" } == true
    }
    /// This daemon archives a run for this paired device (`git_actions` naming `archive`, minor 67). An older one
    /// answers `git_action` with `bad_request`, so nothing is sent unless this is set.
    public var archivesRuns: Bool {
        advertised["git_actions"]?.arrayValue?.contains { $0.stringValue == "archive" } == true
    }
    /// This daemon answers Claude's `AskUserQuestion` from the phone (minor
    /// 21): its question cards carry `question_hold` and it takes the
    /// `answers` and `decline` decisions. Absent is false — an older daemon
    /// shows the question as an ordinary approval.
    public var questionCard: Bool { advertises(["question_card"]) }
    /// This daemon answers every Claude card only through the hook Claude holds
    /// for that card's own call, and never types (minor 22). Absent is false:
    /// an older daemon types an approval's answer into whatever prompt is on
    /// screen, which can be another agent's, so its Claude approvals are shown
    /// read-only.
    public var hookOnlyApprovals: Bool { advertises(["hook_only_approvals"]) }
    /// This daemon serves earlier pages of a run's log (`history`) and puts each
    /// run's open cards, model and mode on its summary (minor 23). Absent is
    /// false: an older daemon answers `history` with `bad_request`.
    public var historyPages: Bool { advertises(["history_pages"]) }
    /// This daemon rewinds a session's conversation to before an earlier message (`rewind` and `history.skip_cut`,
    /// minor 77, paired devices only).
    /// Absent is false: an older daemon answers rewind messages with `bad_request`.
    public var supportsRewindFiles: Bool { advertises(["rewind_files"]) }
    public var supportsRewind: Bool { advertises(["rewind"]) }
    /// This daemon continues a conversation with another agent (`provider_handoff`, minor 89), for a paired device on
    /// a private connection. Absent is false.
    public var supportsProviderHandoff: Bool { advertises(["provider_handoff"]) }
    /// `get_github_account` is answerable (`github_account`, minor 90, paired devices only). Absent is false.
    public var readsGitHubAccount: Bool { advertises(["github_account"]) }
    /// Which agents this daemon hosts. **Omitted entirely while it would only
    /// name Claude** (`ws.rs`), so empty and absent both read as `["claude"]`.
    var supportedAgents: [String] {
        let named = advertised["supported_agents"]?.arrayValue?
            .compactMap(\.stringValue) ?? []
        return named.isEmpty ? ["claude"] : named
    }
    /// Whether this daemon says it hosts Codex sessions at all. Advisory: the
    /// per-session `agent` is what actually scopes an affordance, and this is
    /// the connection-wide fact the trust screen reports.
    var hostsCodex: Bool { supportedAgents.contains("codex") }
}

// MARK: - Answers

public enum AnswerDecision: Sendable, Hashable {
    case allow
    case deny
    /// Pick the nth option exactly as Claude numbered it (1-based).
    case option(index: UInt32)
    /// Pick an option by its stable id rather than its ordinal — the agent-seam
    /// shape, where Codex names options by id (`"acceptWithExecpolicyAmendment"`)
    /// rather than position. Additive to `option`.
    case optionId(String)
    case text(String)
    /// Answers to Claude's `AskUserQuestion`, one per question in card order
    /// (minor 21). The daemon builds Claude's answer from the question it
    /// stored and these indices; nothing is typed.
    case answers([QuestionAnswer])
    /// Decline an `AskUserQuestion` (minor 21): the daemon denies it through
    /// its held hook, or, for a run started from an app, through the run's
    /// agent host. The main conversation's question is denied with an
    /// interrupt, so the turn stops as Escape at its dialog does; a background
    /// agent's is denied without one.
    case decline
    /// Start the ask's sessions (`sessions_start`), its rows in the card's order as edited.
    case start([StartAsk.Row])
    /// A decision kind a newer daemon knows about and this build does not.
    /// Never sent — only received, inside a recorded outcome. Throwing here
    /// instead would make the *whole* `answer_result` frame undecodable, and the
    /// tap that is waiting on it would time out rather than learn what actually
    /// happened.
    case unrecognised(String)
}

extension AnswerDecision: Codable {
    private enum CodingKeys: String, CodingKey {
        case type, index, text, answers, sessions
        case optionId = "option_id"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .type) {
        case "allow": self = .allow
        case "deny": self = .deny
        case "option": self = .option(index: try c.decode(UInt32.self, forKey: .index))
        case "option_id": self = .optionId(try c.decode(String.self, forKey: .optionId))
        case "text": self = .text(try c.decode(String.self, forKey: .text))
        case "answers": self = .answers(try c.decode([QuestionAnswer].self, forKey: .answers))
        case "decline": self = .decline
        case "start": self = .start(try c.decode([StartAsk.Row].self, forKey: .sessions))
        case let other: self = .unrecognised(other)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .allow:
            try c.encode("allow", forKey: .type)
        case .deny:
            try c.encode("deny", forKey: .type)
        case .option(let index):
            try c.encode("option", forKey: .type)
            try c.encode(index, forKey: .index)
        case .optionId(let id):
            try c.encode("option_id", forKey: .type)
            try c.encode(id, forKey: .optionId)
        case .text(let text):
            try c.encode("text", forKey: .type)
            try c.encode(text, forKey: .text)
        case .answers(let answers):
            try c.encode("answers", forKey: .type)
            try c.encode(answers, forKey: .answers)
        case .decline:
            try c.encode("decline", forKey: .type)
        case .start(let rows):
            try c.encode("start", forKey: .type)
            try c.encode(rows, forKey: .sessions)
        case .unrecognised(let raw):
            try c.encode(raw, forKey: .type)
        }
    }

    public var label: String {
        switch self {
        case .allow: return "Allowed"
        case .deny: return "Denied"
        case .option(let index): return "Chose option \(index)"
        // "Allow for this session" is sent as this one option id, by a Claude
        // card that offered it and by the Codex MCP card alike; both mean the
        // same thing, so the resolved line reads it as the grant it was.
        case .optionId("acceptForSession"): return "Allowed for this session"
        case .optionId(let id): return "Chose option \(id)"
        case .text: return "Denied with a reason"
        case .answers: return "Answered"
        case .decline: return "Declined"
        case .start: return "Started"
        case .unrecognised(let raw): return "Answered (\(raw))"
        }
    }
}

/// One question's answer on an `AskUserQuestion` card — `protocol::ws::QuestionAnswer`.
///
/// `selected` is 0-based option indices **in the order they were chosen**, and
/// is omitted when empty, as the daemon writes it. Single-select: exactly one of
/// one index or `other`. Multi-select: indices plus at most one `other`. `notes`
/// only on a single-select question whose options carry a preview.
public struct QuestionAnswer: Codable, Sendable, Hashable {
    public var selected: [UInt32] = []
    public var other: String?
    public var notes: String?

    private enum CodingKeys: String, CodingKey { case selected, other, notes }

    public init(selected: [UInt32] = [], other: String? = nil, notes: String? = nil) {
        self.selected = selected
        self.other = other
        self.notes = notes
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        selected = try c.decodeIfPresent([UInt32].self, forKey: .selected) ?? []
        other = try c.decodeIfPresent(String.self, forKey: .other)
        notes = try c.decodeIfPresent(String.self, forKey: .notes)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        if !selected.isEmpty { try c.encode(selected, forKey: .selected) }
        try c.encodeIfPresent(other, forKey: .other)
        try c.encodeIfPresent(notes, forKey: .notes)
    }
}

/// Whether the phone can answer an `AskUserQuestion` card now (minor 21) —
/// `protocol::ws::QuestionHold`.
public enum QuestionHold: Sendable, Hashable {
    /// Claude is waiting on the daemon: the phone can answer. For the main
    /// conversation the Mac shows the same question, and the first complete
    /// answer wins.
    case held
    /// A word this build does not know. Never answerable.
    case unrecognised(String)

    init(wire: String) {
        switch wire {
        case "held": self = .held
        default: self = .unrecognised(wire)
        }
    }

    var wire: String {
        switch self {
        case .held: return "held"
        case .unrecognised(let raw): return raw
        }
    }
}

extension QuestionHold: Codable {
    public init(from decoder: Decoder) throws {
        self.init(wire: try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(wire)
    }
}

public struct AnswerOutcome: Codable, Sendable, Hashable {
    public let requestID: String
    /// The *name* of the run that was answered (`session.name` in ccd), not its
    /// uid. Display only; never key anything by it.
    let sessionID: String
    public let decision: AnswerDecision
    public let resolvedBy: ResolvedBy
    /// Which kind of device sent an answer from a paired device (minor 34). `nil`
    /// on every other outcome, from an older daemon, on an answer a restart
    /// settled, and for a kind this build does not know.
    public let answeredOn: AnsweredOn?
    public let appliedVia: AnswerPath
    public let resolvedAt: String
    public let detail: String?
    /// True when the daemon could not establish whether the answer landed at
    /// all — the agent-seam case: it asserts nothing about the write.
    /// Absent ⇒ false, mirroring the Rust `#[serde(default)]` bool.
    public let indeterminate: Bool

    enum CodingKeys: String, CodingKey {
        case requestID = "request_id"
        case sessionID = "session_id"
        case decision
        case resolvedBy = "resolved_by"
        case answeredOn = "answered_on"
        case appliedVia = "applied_via"
        case resolvedAt = "resolved_at"
        case detail
        case indeterminate
    }

    public init(
        requestID: String, sessionID: String, decision: AnswerDecision, resolvedBy: ResolvedBy,
        answeredOn: AnsweredOn? = nil, appliedVia: AnswerPath, resolvedAt: String, detail: String?,
        indeterminate: Bool = false
    ) {
        self.requestID = requestID
        self.sessionID = sessionID
        self.decision = decision
        self.resolvedBy = resolvedBy
        self.answeredOn = answeredOn
        self.appliedVia = appliedVia
        self.resolvedAt = resolvedAt
        self.detail = detail
        self.indeterminate = indeterminate
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        requestID = try c.decode(String.self, forKey: .requestID)
        sessionID = try c.decode(String.self, forKey: .sessionID)
        decision = try c.decode(AnswerDecision.self, forKey: .decision)
        resolvedBy = try c.decode(ResolvedBy.self, forKey: .resolvedBy)
        answeredOn = try c.decodeIfPresent(String.self, forKey: .answeredOn).flatMap(AnsweredOn.init(rawValue:))
        appliedVia = try c.decode(AnswerPath.self, forKey: .appliedVia)
        resolvedAt = try c.decode(String.self, forKey: .resolvedAt)
        detail = try c.decodeIfPresent(String.self, forKey: .detail)
        indeterminate = try c.decodeIfPresent(Bool.self, forKey: .indeterminate) ?? false
    }

    public var resolvedDate: Date { ISO8601.parse(resolvedAt) ?? .distantPast }

    /// How to describe this outcome without overclaiming. A `timeout` is how the
    /// daemon files a card nobody answered, closed when its run ended or its turn
    /// was stopped: its `deny` is nobody's decision, so it is "Closed".
    public var decisionLabel: String {
        if case .start = decision, let detail { return StartAskWords.nothingStarted(detail) }
        return resolvedBy == .timeout ? "Closed" : decision.label
    }

    /// The device a paired answer came from, by its kind, or nil where the
    /// iPhone's words stay as they were: where an iPhone answered, or the record
    /// does not say (an older daemon, an answer a restart settled). A Mac reading
    /// a record that names no device says "a paired device", which is all it
    /// knows. Never "this Mac" or "your iPhone": the record names a kind of
    /// device, not which one.
    static func answeringDevice(_ device: AnsweredOn?, on host: HostDevice) -> String? {
        switch device {
        case .mac: return "a Mac"
        case .iphone: return host == .mac ? "an iPhone" : nil
        case nil: return host == .mac ? "a paired device" : nil
        }
    }

    /// The daemon's words (`RUN_ENDED` and `STOPPED_BEFORE_ANSWER` in ccd) for a card
    /// closed, as a `timeout`, because its session ended or its turn was stopped. They
    /// are matched to choose a reason phrase rather than shown, because the two are not
    /// written as one grammatical shape; any other detail falls back to the timeout words.
    static let sessionEnded = "the session ended before anyone answered"
    static let turnStopped = "The turn was stopped before anyone answered."

    /// Where the answer came from, as far as the record proves it: `phone`
    /// names a paired device by its kind (`answeredOn`), and where the record
    /// does not say, "a phone" on the iPhone and "a paired device" on a Mac.
    public func provenance(on host: HostDevice = .current) -> String {
        switch resolvedBy {
        case .phone: return Self.answeringDevice(answeredOn, on: host).map { "from \($0)" } ?? "from a phone"
        case .unknown: return "by an answerer this app does not recognise"
        case .timeout where detail == Self.sessionEnded: return "when the session ended"
        case .timeout where detail == Self.turnStopped: return "when the turn was stopped"
        case .timeout: return "by timeout - nobody answered"
        }
    }
}

public enum AnswerResult: Sendable, Hashable {
    case applied(outcome: AnswerOutcome)
    /// Already resolved; carries the *original* outcome so a retried tap can
    /// never double-apply. Answering is idempotent: a repeat of a request that
    /// has already been decided reports what the first one decided, it does not
    /// decide again.
    case duplicate(outcome: AnswerOutcome, stalePayloadHash: Bool)
    case rejected(reason: String)
}

extension AnswerResult: Codable {
    private enum CodingKeys: String, CodingKey {
        case status, outcome, reason
        case stalePayloadHash = "stale_payload_hash"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .status) {
        case "applied":
            self = .applied(outcome: try c.decode(AnswerOutcome.self, forKey: .outcome))
        case "duplicate":
            self = .duplicate(
                outcome: try c.decode(AnswerOutcome.self, forKey: .outcome),
                stalePayloadHash: try c.decodeIfPresent(Bool.self, forKey: .stalePayloadHash)
                    ?? false)
        case "rejected":
            self = .rejected(reason: try c.decode(String.self, forKey: .reason))
        case let other:
            self = .rejected(reason: "unrecognised answer_result status: \(other)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .applied(let outcome):
            try c.encode("applied", forKey: .status)
            try c.encode(outcome, forKey: .outcome)
        case .duplicate(let outcome, let stale):
            try c.encode("duplicate", forKey: .status)
            try c.encode(outcome, forKey: .outcome)
            try c.encode(stale, forKey: .stalePayloadHash)
        case .rejected(let reason):
            try c.encode("rejected", forKey: .status)
            try c.encode(reason, forKey: .reason)
        }
    }
}

// MARK: - Codex resolution envelope

/// Who a Codex prompt was resolved by. Decode-only, and an unrecognised actor
/// is retained rather than coerced: nothing here may guess who acted.
public enum ResolutionActor: Decodable, Sendable, Hashable {
    case phone
    /// An actor a newer daemon names and this build does not.
    case unknown(String)

    public init(from decoder: Decoder) throws {
        switch try decoder.singleValueContainer().decode(String.self) {
        case "phone": self = .phone
        case let other: self = .unknown(other)
        }
    }
}

/// Why a Codex prompt was cleared without an answer. `turnAborted` is
/// load-bearing — it is how the app learns the turn itself went away — so it
/// must decode and be retained, never folded into the unknown fallback.
public enum ClearCause: Decodable, Sendable, Hashable {
    case turnAborted, turnCompleted, superseded
    /// **The item finished, and the turn is still running.** Deliberately not
    /// `turnCompleted` (`ws.rs`) — the two say opposite things about whether
    /// there is anything left to stop, and folding this one into the unknown
    /// bucket put it beside causes that mean the session is over.
    case itemCompleted
    /// A cause a newer daemon names and this build does not.
    case unknown(String)

    public init(from decoder: Decoder) throws {
        switch try decoder.singleValueContainer().decode(String.self) {
        case "turn_aborted": self = .turnAborted
        case "turn_completed": self = .turnCompleted
        case "superseded": self = .superseded
        case "item_completed": self = .itemCompleted
        case let other: self = .unknown(other)
        }
    }
}

/// How far a write got before the daemon lost sight of it, on the
/// `status:"unknown"` path. Each value is a strictly weaker claim than the
/// last, and an unrecognised stage is retained rather than assumed to be any
/// of them.
public enum WriteStage: Decodable, Sendable, Hashable {
    case claimedNotEnqueued, brokerIngressAccepted, upstreamWriteUnconfirmed
    /// A stage a newer daemon names and this build does not.
    case unknown(String)

    public init(from decoder: Decoder) throws {
        switch try decoder.singleValueContainer().decode(String.self) {
        case "claimed_not_enqueued": self = .claimedNotEnqueued
        case "broker_ingress_accepted": self = .brokerIngressAccepted
        case "upstream_write_unconfirmed": self = .upstreamWriteUnconfirmed
        case let other: self = .unknown(other)
        }
    }
}

/// What became of a Codex approval prompt at the agent seam, internally tagged
/// by `status`. **Decode-only** — nothing in the app sends one — and an
/// unrecognised status is kept in its own `unrecognisedStatus` case so a daemon
/// ahead of this build never collapses into `timeout` or any other real
/// outcome. Nothing renders these yet; they only need to decode and retain.
public enum CodexResolution: Decodable, Sendable, Hashable {
    /// The prompt was answered. `decision` is omitted when the daemon recorded
    /// no decision alongside the actor.
    case answered(by: ResolutionActor, decision: AnswerDecision?, answeredOn: AnsweredOn?)
    /// The prompt went away without an answer. `cause` says why.
    case cleared(cause: ClearCause)
    /// The prompt aged out.
    case timeout
    /// The wire's own `status:"unknown"` — the daemon attempted a write and
    /// could not confirm it. Distinct from an unrecognised status word.
    case unknown(
        attemptedBy: ResolutionActor, attemptedDecision: AnswerDecision?, writeStage: WriteStage,
        cause: String)
    /// A `status` word this build has never seen, retained verbatim. Kept apart
    /// from every real outcome so a future status can never be read as one.
    case unrecognisedStatus(String)

    private enum CodingKeys: String, CodingKey {
        case status, by, decision, cause
        case attemptedBy = "attempted_by"
        case attemptedDecision = "attempted_decision"
        case writeStage = "write_stage"
        case answeredOn = "answered_on"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .status) {
        case "answered":
            self = .answered(
                by: try c.decode(ResolutionActor.self, forKey: .by),
                decision: try c.decodeIfPresent(AnswerDecision.self, forKey: .decision),
                answeredOn: try c.decodeIfPresent(String.self, forKey: .answeredOn)
                    .flatMap(AnsweredOn.init(rawValue:)))
        case "cleared":
            self = .cleared(cause: try c.decode(ClearCause.self, forKey: .cause))
        case "timeout":
            self = .timeout
        case "unknown":
            self = .unknown(
                attemptedBy: try c.decode(ResolutionActor.self, forKey: .attemptedBy),
                attemptedDecision: try c.decodeIfPresent(
                    AnswerDecision.self, forKey: .attemptedDecision),
                writeStage: try c.decode(WriteStage.self, forKey: .writeStage),
                cause: try c.decode(String.self, forKey: .cause))
        case let other:
            self = .unrecognisedStatus(other)
        }
    }
}

/// What became of one `put_file` chunk (minor 50).
public enum PutFileResult: Decodable, Sendable, Hashable {
    /// Written: the bytes held so far, the next chunk's offset, or the file's size once it is complete.
    case received(Int)
    /// Refused, with the daemon's reason; nothing of the upload is kept, and the file goes again under a new id.
    case refused(String)

    private enum CodingKeys: String, CodingKey {
        case status, received, reason
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let status = try c.decode(String.self, forKey: .status)
        switch status {
        case "received": self = .received(try c.decode(Int.self, forKey: .received))
        case "refused": self = .refused(try c.decode(String.self, forKey: .reason))
        default: self = .refused("The computer answered “\(status)”.")
        }
    }
}

/// The `merge` action as the wire carries it.
private struct MergeAction: Encodable {
    let kind = "merge"
    let method: MergeMethod
    let headOID: String
    let number: UInt64

    private enum CodingKeys: String, CodingKey {
        case kind, method, number
        case headOID = "head_oid"
    }
}

/// What home does for a session in a sandbox from its Changes panel (`sandbox_github`, minor 99).
public enum SandboxGithubAction: Encodable, Sendable, Equatable {
    case createPullRequest
    /// Update the open pull request `number` only while its head is `headOID`, the commit the panel showed.
    case push(number: UInt64, headOID: String)
    case merge(number: UInt64, method: MergeMethod, headOID: String)

    private enum CodingKeys: String, CodingKey {
        case kind, number, method
        case headOID = "head_oid"
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .createPullRequest:
            try c.encode("create_pr", forKey: .kind)
        case .push(let number, let headOID):
            try c.encode("push", forKey: .kind)
            try c.encode(number, forKey: .number)
            try c.encode(headOID, forKey: .headOID)
        case .merge(let number, let method, let headOID):
            try c.encode("merge", forKey: .kind)
            try c.encode(number, forKey: .number)
            try c.encode(method, forKey: .method)
            try c.encode(headOID, forKey: .headOID)
        }
    }
}

/// The `archive` action as the wire carries it.
private struct ArchiveAction: Encodable {
    let kind = "archive"
    let branch: String
    let headOID: String

    private enum CodingKeys: String, CodingKey {
        case kind, branch
        case headOID = "head_oid"
    }
}

/// A way to merge a pull request (minor 64).
public enum MergeMethod: String, Codable, Sendable, Hashable, CaseIterable {
    case merge, squash, rebase
}

/// What became of an action on a run's repository (`git_action`, minor 59).
public enum GitActionResult: Decodable, Sendable, Hashable {
    /// Done; for a commit, the commit it made; for an archive (minor 67), none.
    case done(sha: String?)
    /// Done; for a pull request (`create_pr`, minor 61), the one opened, or the open one already there.
    case pullRequest(number: UInt64, url: String)
    /// Not done: `code` is one of the computer's codes (`busy`, `unmerged`, `nothing_to_commit`, `git_failed`,
    /// `indeterminate`, …), and `detail`, for some, git's own words, to be shown verbatim.
    case refused(code: String, detail: String?)
    /// A status this build has never seen: it claims neither that it was done nor that it was not.
    case unknown(status: String)

    private enum CodingKeys: String, CodingKey {
        case status, sha, pr, code, detail
    }

    private struct PullRequestLink: Decodable {
        let number: UInt64
        let url: String
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let status = try c.decode(String.self, forKey: .status)
        switch status {
        case "done":
            if let pr = try c.decodeIfPresent(PullRequestLink.self, forKey: .pr) {
                self = .pullRequest(number: pr.number, url: pr.url)
            } else {
                self = .done(sha: try c.decodeIfPresent(String.self, forKey: .sha))
            }
        case "refused":
            self = .refused(
                code: try c.decode(String.self, forKey: .code),
                detail: try c.decodeIfPresent(String.self, forKey: .detail))
        default: self = .unknown(status: status)
        }
    }
}

// MARK: - Codex mutations

/// What became of an `interrupt` — **four genuinely different pieces of news**,
/// and `ws.rs` says so in its own words: the turn reached its aborted boundary /
/// this exact ask already did that / nothing was actuated and here is why / the
/// stop was issued and this daemon did not live to see what it did.
///
/// Collapsing any pair of them would make the phone claim something it was not
/// told. Tagged on **`status`**, like every other result on this wire.
///
/// **Decode-only.** Nothing in the app constructs one to send.
public enum InterruptResult: Decodable, Sendable, Hashable {
    /// The turn reached its aborted boundary. `turnID` is the one the phone
    /// itself named, so returning it discloses nothing.
    case aborted(turnID: String)
    /// This exact request already did that. Idempotence, reported honestly
    /// rather than replayed as a fresh abort.
    case duplicate(turnID: String)
    /// Nothing was actuated, and `reason` says which condition failed. The
    /// daemon writes these sentences to be shown verbatim.
    case rejected(reason: String)
    /// The stop was issued and the daemon never learned what it did. **Not a
    /// refusal**: a refusal promises nothing happened, and this promises
    /// nothing at all — so it must never be offered a retry that re-sends.
    case indeterminate(reason: String)
    /// **A status this build has never seen.**
    ///
    /// Its own case, and it took a review to get here: it used to decode as
    /// `.indeterminate`, which is not a neutral fallback — `indeterminate`
    /// asserts *the mutation was issued*. A future `cancelled_before_send`
    /// would therefore have rendered "Sent, outcome unknown" and suppressed a
    /// retry that was perfectly safe. This case claims neither actuation nor
    /// non-actuation, which is the only honest reading of a word this build
    /// cannot interpret.
    case unknown(status: String)

    private enum CodingKeys: String, CodingKey {
        case status, reason
        case turnID = "turn_id"
    }

    /// The turn, on the two arms that carry one. `nil` on both refusal arms —
    /// the redaction contract, as a property rather than as a comment.
    var turnID: String? {
        switch self {
        case .aborted(let id), .duplicate(let id): return id
        case .rejected, .indeterminate, .unknown: return nil
        }
    }

    /// The reason received from the daemon, shown verbatim wherever it exists.
    var reason: String? {
        switch self {
        case .rejected(let reason), .indeterminate(let reason): return reason
        case .aborted, .duplicate, .unknown: return nil
        }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .status) {
        case "aborted": self = .aborted(turnID: try c.decode(String.self, forKey: .turnID))
        case "duplicate": self = .duplicate(turnID: try c.decode(String.self, forKey: .turnID))
        case "rejected": self = .rejected(reason: try c.decode(String.self, forKey: .reason))
        case "indeterminate":
            self = .indeterminate(reason: try c.decode(String.self, forKey: .reason))
        case let other:
            self = .unknown(status: other)
        }
    }
}

/// What became of a `compose` — five arms, and `started` and `steered` must not
/// be collapsed (`ws.rs`). Which one arrives is the answer to *"what did my
/// words do"*, and it is decided by what the session was doing at the instant
/// the daemon wrote, not by anything the phone could predict when it tapped.
///
/// **Decode-only.** Tagged on `status`.
public enum ComposeResult: Decodable, Sendable, Hashable {
    /// Codex was idle: the words began the turn it is running now.
    case started(turnID: String)
    /// Codex was mid-turn: the words joined it. **The same turn**, not a new
    /// one — a steer produces no `turn/started`.
    case steered(turnID: String)
    /// A replay of a request already claimed. `started` is **required** on the
    /// wire, no default: the route is snapshotted at the claim, so a retry after
    /// the session moved reports what actually happened rather than what would
    /// happen now, and a defaulted flag would report the wrong route.
    case duplicate(turnID: String, started: Bool)
    /// Nothing was sent, and `reason` says why. Verbatim.
    case rejected(reason: String)
    /// Written, outcome unknown, **never retried automatically**.
    case indeterminate(reason: String)
    /// A status this build has never seen — see `InterruptResult.unknown`. It
    /// claims neither that the words were said nor that they were not.
    case unknown(status: String)

    private enum CodingKeys: String, CodingKey {
        case status, reason, started
        case turnID = "turn_id"
    }

    var turnID: String? {
        switch self {
        case .started(let id), .steered(let id), .duplicate(let id, _): return id
        case .rejected, .indeterminate, .unknown: return nil
        }
    }

    var reason: String? {
        switch self {
        case .rejected(let reason), .indeterminate(let reason): return reason
        case .started, .steered, .duplicate, .unknown: return nil
        }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .status) {
        case "started": self = .started(turnID: try c.decode(String.self, forKey: .turnID))
        case "steered": self = .steered(turnID: try c.decode(String.self, forKey: .turnID))
        case "duplicate":
            self = .duplicate(
                turnID: try c.decode(String.self, forKey: .turnID),
                // Required, deliberately: `decode`, never `decodeIfPresent`.
                started: try c.decode(Bool.self, forKey: .started))
        case "rejected": self = .rejected(reason: try c.decode(String.self, forKey: .reason))
        case "indeterminate":
            self = .indeterminate(reason: try c.decode(String.self, forKey: .reason))
        case let other:
            self = .unknown(status: other)
        }
    }
}

/// What became of a `set_model` or `set_mode` (minor 39) — tagged on `status`, like every other
/// result on this wire. **Decode-only.** `effort` rides `set_model`, so its answer is one of these too.
public enum SettingResult: Decodable, Sendable, Hashable {
    /// The agent took it; `applies` says from when. Carries no sentence — the app words the applied
    /// case itself, naming the setting and the value.
    case applied(applies: SettingApplies)
    /// Nothing more was changed, and `reason` says why (verbatim, the agent's own words). When the
    /// model changed and the effort did not, `reason` says that.
    case refused(reason: String)
    /// Sent, and no answer came: it may or may not have been applied. Shown verbatim; **never**
    /// silently retried, exactly as `InterruptResult.indeterminate`.
    case indeterminate(reason: String)
    /// A status this build has never seen — see `InterruptResult.unknown`. Claims neither applied
    /// nor not.
    case unknown(status: String)

    private enum CodingKeys: String, CodingKey { case status, applies, reason }

    /// The agent's own sentence, where one was carried — refusals and the indeterminate case. `nil`
    /// on `applied` (the app words that) and on `unknown`.
    var reason: String? {
        switch self {
        case .refused(let reason), .indeterminate(let reason): return reason
        case .applied, .unknown: return nil
        }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .status) {
        case "applied": self = .applied(applies: try c.decode(SettingApplies.self, forKey: .applies))
        case "refused": self = .refused(reason: try c.decode(String.self, forKey: .reason))
        case "indeterminate":
            self = .indeterminate(reason: try c.decode(String.self, forKey: .reason))
        case let other:
            self = .unknown(status: other)
        }
    }
}

/// When a setting takes hold. A type of its own, decoded through `init(wire:)`, so a value this
/// build has not seen is read — as `.nextTurn` at the rendering, the conservative reading — rather
/// than refused.
public enum SettingApplies: Sendable, Hashable {
    /// The turn running now already reflects it.
    case now
    /// It applies no later than the next message: the running turn may or may not have it.
    case nextTurn
    /// A value this build has never seen.
    case unknown(String)

    init(wire: String) {
        switch wire {
        case "now": self = .now
        case "next_turn": self = .nextTurn
        default: self = .unknown(wire)
        }
    }
}

extension SettingApplies: Decodable {
    public init(from decoder: Decoder) throws {
        self.init(wire: try decoder.singleValueContainer().decode(String.self))
    }
}

public enum SendTextResult: Sendable, Hashable {
    /// `matched` is the prompt-presence needle that authorised the keystrokes.
    case sent(matched: String)
    case refused(reason: String)
    /// This exact mutation already landed once; the daemon replayed the
    /// original outcome instead of typing twice. Only reachable when the
    /// request carried an identity.
    case duplicate(matched: String, appliedAt: String)
    /// The daemon never found out whether the keystrokes landed. Not a
    /// refusal: a refusal promises nothing was typed, and this promises
    /// nothing at all.
    case indeterminate(reason: String)
}

extension SendTextResult: Codable {
    private enum CodingKeys: String, CodingKey {
        case status, matched, reason
        case appliedAt = "applied_at"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .status) {
        case "sent": self = .sent(matched: try c.decode(String.self, forKey: .matched))
        case "refused": self = .refused(reason: try c.decode(String.self, forKey: .reason))
        case "duplicate":
            self = .duplicate(
                matched: try c.decode(String.self, forKey: .matched),
                appliedAt: try c.decode(String.self, forKey: .appliedAt))
        case "indeterminate":
            self = .indeterminate(reason: try c.decode(String.self, forKey: .reason))
        case let other:
            // A status this build has never seen is a mutation result it
            // cannot vouch for. "Refused" would promise nothing was typed —
            // a promise on the daemon's behalf — so the unknown decodes as
            // the case that promises nothing.
            self = .indeterminate(reason: "unrecognised send_text status: \(other)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .sent(let matched):
            try c.encode("sent", forKey: .status)
            try c.encode(matched, forKey: .matched)
        case .refused(let reason):
            try c.encode("refused", forKey: .status)
            try c.encode(reason, forKey: .reason)
        case .duplicate(let matched, let appliedAt):
            try c.encode("duplicate", forKey: .status)
            try c.encode(matched, forKey: .matched)
            try c.encode(appliedAt, forKey: .appliedAt)
        case .indeterminate(let reason):
            try c.encode("indeterminate", forKey: .status)
            try c.encode(reason, forKey: .reason)
        }
    }
}

// MARK: - Approval card

/// Payload of an `approval_request` event, under the `card` key.
public struct ApprovalCard: Codable, Sendable, Hashable {
    public let requestID: String
    public let payloadHash: String
    public let toolName: String
    public let toolInput: JSONValue
    /// The exact text hashed into `payloadHash`.
    public let displayText: String
    let permissionSuggestions: JSONValue?
    public let permissionMode: String?
    /// The daemon's own classification, decided at the Mac where the repo, the
    /// worktree and the operator's rules are actually visible. Sent only from
    /// feature level 1; absent on older daemons. Interpreting it is
    /// `RiskAssessment`'s job, not this type's.
    public let risk: WireRisk?
    /// Whether the phone can answer it: on an `AskUserQuestion` card from a
    /// minor-21 daemon, and on every Claude card from minor 22.
    public var questionHold: QuestionHold? = nil
    /// Whether the computer offers "Allow for this session" on this card: a
    /// hosted Claude card whose permission suggestions include a session rule
    /// the daemon would apply. Absent — older daemons, or no such rule — reads
    /// as false; the phone then shows only Allow and Deny.
    public var allowForSession: Bool? = nil
    /// The read card's messages as the wire carries them (minor 74), read through `mail`. Kept as JSON so a batch this
    /// build can't read never costs the card itself.
    var mailWire: JSONValue? = nil

    /// On a read card (minor 74), the messages its read hands over, oldest first: exactly what Allow delivers. `[]`
    /// when none is waiting; nil on every other card, from an older daemon, or when any message can't be read, so a
    /// read card is never answered on a batch only partly shown. Outside `payloadHash`, as `risk` is.
    public var mail: [MailFact]? {
        guard let mailWire, mailWire != .null else { return nil }
        return mailWire.decoded([MailFact].self)
    }

    enum CodingKeys: String, CodingKey {
        case requestID = "request_id"
        case payloadHash = "payload_hash"
        case toolName = "tool_name"
        case toolInput = "tool_input"
        case displayText = "display_text"
        case permissionSuggestions = "permission_suggestions"
        case permissionMode = "permission_mode"
        case risk
        case questionHold = "question_hold"
        case allowForSession = "allow_for_session"
        case mailWire = "mail"
    }
}

/// Where a message a session sent stands (minor 74), latest only.
public enum MailLabel: String, Sendable, Hashable {
    /// Its computer isn't answering; it is offered again for a day.
    case notYetSent = "not_yet_sent"
    /// In the receiving session's mailbox.
    case sent
    /// The receiving session read it.
    case delivered
    /// Refused, never taken within a day, or its send card not allowed.
    case notSent = "not_sent"
    /// Taken but never read: expired, its session ended, or its read card not allowed.
    case notDelivered = "not_delivered"
}

/// One message as a session reads it (minor 74): on a read card (`ApprovalCard.mail`) and in a `mail_received` notice.
public struct MailFact: Decodable, Sendable, Hashable {
    public let messageID: String
    /// The session that sent it.
    public let fromUID: String
    /// The computer it was sent from, as its address names it: its Tailscale name, or `this.computer`.
    public let fromComputer: String
    /// The sending session's project.
    public let fromProject: String
    public let text: String
    /// When this computer took it.
    public let at: Date

    enum CodingKeys: String, CodingKey {
        case messageID = "message_id"
        case fromUID = "from_uid"
        case fromComputer = "from_computer"
        case fromProject = "from_project"
        case text
        case at
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        messageID = try c.decode(String.self, forKey: .messageID)
        fromUID = try c.decode(String.self, forKey: .fromUID)
        fromComputer = try c.decode(String.self, forKey: .fromComputer)
        fromProject = try c.decode(String.self, forKey: .fromProject)
        text = try c.decode(String.self, forKey: .text)
        let stamp = try c.decode(String.self, forKey: .at)
        guard let at = ISO8601.parse(stamp) else {
            throw DecodingError.dataCorruptedError(forKey: .at, in: c, debugDescription: "not RFC 3339: \(stamp)")
        }
        self.at = at
    }
}

/// `protocol::risk::RiskAssessment` — the class plus the rule that produced it.
///
/// `matchedPattern` is present on `high` and absent otherwise, by design at the
/// Mac: a classification you cannot see the reason for is a badge nobody trusts
/// twice, and the cases where it matters are the destructive ones.
public struct WireRisk: Codable, Sendable, Hashable {
    public let cls: String
    public let matchedPattern: String?

    enum CodingKeys: String, CodingKey {
        case cls = "class"
        case matchedPattern = "matched_pattern"
    }
}

// MARK: - Machine stats

/// One sample of a computer's load, as `machine_stats` carries it. Each value
/// is `nil` when the computer could not read it.
public struct MachineStats: Decodable, Sendable, Hashable {
    /// The share of all cores busy over half a second, from 0 to 1.
    public let cpu: Double?
    /// Bytes of memory not available for new work, and of physical memory.
    public let memoryUsed: UInt64?
    public let memoryTotal: UInt64?
    /// Bytes in use on the volume holding the daemon user's home folder, and
    /// its size.
    public let diskUsed: UInt64?
    public let diskTotal: UInt64?
    let capturedAt: String

    enum CodingKeys: String, CodingKey {
        case cpu
        case memoryUsed = "memory_used"
        case memoryTotal = "memory_total"
        case diskUsed = "disk_used"
        case diskTotal = "disk_total"
        case capturedAt = "captured_at"
    }

    public var capturedDate: Date? { ISO8601.parse(capturedAt) }
}

// MARK: - Peers

/// The owner's other computers a daemon can reach on Tailscale, and that
/// computer's own Tailscale state, as `peers` carries them. Every computer
/// listed is the same Tailscale user as the daemon's, untagged and online.
public struct PeerDirectory: Decodable, Sendable, Hashable {
    /// `running`, `not_running` or `not_installed`.
    public let tailnet: String
    /// The daemon's computer's Tailscale login, while Tailscale runs there.
    public let login: String?
    /// The daemon's computer is a tagged device, so every connection to it
    /// needs a code.
    public let tagged: Bool
    public let computers: [PeerComputer]
}

/// One computer in a `peers` frame: where its daemon listens.
public struct PeerComputer: Decodable, Sendable, Hashable {
    /// The first label of its MagicDNS name.
    public let name: String
    /// Its whole MagicDNS name, or its IPv4 address when it has none.
    public let host: String
    public let port: Int

    /// Where to ask its daemon to let this device in, with no credential.
    var endpoint: DaemonEndpoint {
        DaemonEndpoint(host: host, port: port, credential: .tailnet, useTLS: false)
    }
}

// MARK: - Diff

/// Answer to `get_diff`. On-demand only: a diff is a thing you ask for when you
/// are about to read it, never a thing that streams at you.
/// The answer to `get_run_git`: `git` is nil, with the computer's note saying why, outside a repository and when git
/// could not answer.
public struct RunGitReply: Sendable, Hashable {
    public let sessionID: String
    public let git: RunGit?
    public let note: String?
}

/// The answer to `get_conflicts`. `conflicts` nil, with the computer's note: nothing was compared. Both: the
/// comparison is with the base as last fetched, and the note says why it could not be fetched now.
public struct ConflictsReply: Sendable, Hashable {
    public let sessionID: String
    public let conflicts: RunConflicts?
    public let note: String?
}

/// A run's commit merged, in git only, with its base (minor 66): what was compared, and what conflicts.
public struct RunConflicts: Decodable, Sendable, Hashable {
    public let base: RunGit.Base
    public let baseOID: String
    /// The commit checked out; uncommitted changes are not in it.
    public let headOID: String
    /// When the computer fetched `baseOID`; nil when it is the base as last fetched before.
    public let fetchedAt: String?
    /// Git merges the two with no conflict. False with no `files` is a conflict git names no file for.
    public let clean: Bool
    /// The conflicted paths, from the repository's top, at most 100.
    public let files: [String]
    public let filesComplete: Bool
    public let readAt: String

    private enum CodingKeys: String, CodingKey {
        case base, clean, files
        case baseOID = "base_oid"
        case headOID = "head_oid"
        case fetchedAt = "fetched_at"
        case filesComplete = "files_complete"
        case readAt = "read_at"
    }
}

/// The answer to `get_conflict`. `hunks` empty: the file conflicts with no lines to show (binary, deleted on one side,
/// renamed); nil, with the note: it could not be read.
public struct ConflictReply: Sendable, Hashable {
    public let sessionID: String
    public let path: String
    public let hunks: [ConflictHunk]?
    /// False: these are the hunks that fit, in order, and the file has more.
    public let hunksComplete: Bool
    public let note: String?
}

/// One conflicting stretch of a file: the lines on the branch checked out, then the base's.
public struct ConflictHunk: Decodable, Sendable, Hashable {
    public var before: String? = nil
    public var after: String? = nil
    public let ours: String
    public let theirs: String
}

/// A run's repository, as `get_run_git` reads it (minor 58).
public struct RunGit: Decodable, Sendable, Hashable {
    /// Absent on a detached head.
    public let branch: String?
    /// Absent before the first commit.
    public let headOID: String?
    /// The branch this one is measured against; absent when the computer knows no remote default branch.
    public let base: Base?
    public let changed: Changed
    /// Commits on the head that are not on `base`; absent without a head or a base.
    public let ahead: UInt32?
    /// The remote this branch pushes to has the branch of this name at the commit checked out.
    public let pushed: Bool
    /// A merge is unresolved.
    public let unmerged: Bool
    public let readAt: String
    /// Whether the computer's `gh` can read the repository on GitHub (minor 60); nil from an older daemon and on a
    /// detached head.
    public let gh: GhState?
    /// e.g. `github.com`.
    public let ghHost: String?
    /// The branch's pull request: the open one from it, else a closed or merged one whose head is the commit checked out.
    public let pullRequest: PullRequest?
    /// When GitHub was asked; the computer asks at most every 30 s per commit. Nil when GitHub was not asked: no `gh`, no account in it, or its rate limit pausing reads.
    public let ghReadAt: String?
    /// The repository a pull request from this branch goes into, `owner/name` (minor 61): the state line names it
    /// before Create PR is pressed.
    public let ghRepo: String?
    /// What the branch changed from its base (minor 72), committed or not; `changed` keeps counting against the head,
    /// what a commit would take. Nil from an older daemon, and without a head, a base or a merge-base.
    public let fromBase: FromBase?

    public enum GhState: String, Decodable, Sendable, Hashable {
        case signedIn = "signed_in"
        case signedOut = "signed_out"
        /// No `gh` on the computer.
        case missing
        /// GitHub could not be reached or asked to wait, and a state this build does not name.
        case unknown
        /// The repository's remotes name no github.com repository.
        case noGithubRemote = "no_github_remote"

        public init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = GhState(rawValue: raw) ?? .unknown
        }
    }

    public struct PullRequest: Decodable, Sendable, Hashable {
        public let number: UInt64
        public let url: String
        public let state: State
        /// The branch it merges into.
        public let base: String
        public let headOID: String
        public let mergedAt: String?
        public let mergeOID: String?
        public var mergedMethod: MergeMethod? { mergedMethodName.flatMap(MergeMethod.init(rawValue:)) }
        private let mergedMethodName: String?
        /// The pull request's checks at its head (minor 62), failed first; nil when not read (closed without merging, an older
        /// daemon, GitHub not answering).
        public let checks: [Check]?
        /// False when there were more than 100, or the head moved while they were read.
        public let checksComplete: Bool?
        /// An open one's merge state as GitHub reports it (minor 64); nil when not read.
        public let mergeState: MergeState?
        /// The merge methods the repository allows (minor 64), in the order merge, squash, rebase; nil when not read.
        /// A method this build does not name is left out.
        public var mergeMethods: [MergeMethod]? { mergeMethodNames?.compactMap(MergeMethod.init(rawValue:)) }
        private let mergeMethodNames: [String]?
        /// An open one waits to be merged: a merge queue holds it, or GitHub's auto-merge will queue it (minor 64), as
        /// a merge on a branch whose queue is required leaves it. Nil when not read.
        public let mergeQueued: Bool?

        public enum MergeState: String, Decodable, Sendable, Hashable {
            case clean, blocked, behind, dirty, unstable, draft
            case hasHooks = "has_hooks"
            /// GitHub is still working it out, or a state this build does not name.
            case unknown

            public init(from decoder: Decoder) throws {
                let raw = try decoder.singleValueContainer().decode(String.self)
                self = MergeState(rawValue: raw) ?? .unknown
            }
        }

        public struct Check: Decodable, Sendable, Hashable {
            /// A check run's name, or a status's context.
            public let name: String
            public let state: State
            /// A check run's start; a status has none. Its duration runs to `completedAt`, or to now while it runs.
            public let startedAt: String?
            public let completedAt: String?
            /// Its log.
            public let url: String?
            /// A failed check run's first failure line, when it says more than the runner's exit code.
            public let failureLine: String?

            public enum State: String, Decodable, Sendable, Hashable {
                case fail, pending, cancelled, pass, skipped
                /// A state this build, or the computer, does not name.
                case unknown

                public init(from decoder: Decoder) throws {
                    let raw = try decoder.singleValueContainer().decode(String.self)
                    self = State(rawValue: raw) ?? .unknown
                }
            }

            private enum CodingKeys: String, CodingKey {
                case name, state, url
                case startedAt = "started_at"
                case completedAt = "completed_at"
                case failureLine = "failure_line"
            }
        }

        public enum State: String, Decodable, Sendable, Hashable {
            case open, merged, closed
            /// A state this build does not name, from a newer daemon. Said so, never read as one of the others.
            case unknown

            public init(from decoder: Decoder) throws {
                let raw = try decoder.singleValueContainer().decode(String.self)
                self = State(rawValue: raw) ?? .unknown
            }
        }

        private enum CodingKeys: String, CodingKey {
            case number, url, state, base
            case headOID = "head_oid"
            case mergeOID = "merge_oid"
            case mergedMethodName = "merged_method"
            case mergedAt = "merged_at"
            case checks
            case checksComplete = "checks_complete"
            case mergeState = "merge_state"
            case mergeMethodNames = "merge_methods"
            case mergeQueued = "merge_queued"
        }
    }

    public struct Base: Decodable, Sendable, Hashable {
        /// e.g. `main`.
        public let name: String
        /// e.g. `origin`.
        public let remote: String
        /// e.g. `refs/remotes/origin/main`.
        public let reference: String

        private enum CodingKeys: String, CodingKey {
            case name, remote
            case reference = "ref"
        }
    }

    /// The changed files, untracked ones included, as a diff's `files` count them.
    public struct Changed: Decodable, Sendable, Hashable {
        public let files: UInt64
        public let added: UInt64
        public let removed: UInt64
        /// False when the computer stopped short of listing or counting every file: the numbers are at least these.
        public let complete: Bool
    }

    /// The files against the merge-base of the head and the base, counted as `changed` is.
    public struct FromBase: Decodable, Sendable, Hashable {
        public let mergeBase: String
        public let changed: Changed

        private enum CodingKeys: String, CodingKey {
            case changed
            case mergeBase = "merge_base"
        }
    }

    private enum CodingKeys: String, CodingKey {
        case branch, base, changed, ahead, pushed, unmerged, gh
        case headOID = "head_oid"
        case readAt = "read_at"
        case ghHost = "gh_host"
        case pullRequest = "pr"
        case ghReadAt = "gh_read_at"
        case ghRepo = "gh_repo"
        case fromBase = "from_base"
    }
}

extension RunGit {
    /// A session in a sandbox as its own daemon read it, with the GitHub side as its home read it: the pull request,
    /// its checks, `gh`'s state, and whether the pull request has the head.
    func github(from home: RunGit) -> RunGit {
        RunGit(
            branch: branch, headOID: headOID, base: base, changed: changed, ahead: ahead, pushed: home.pushed,
            unmerged: unmerged, readAt: readAt, gh: home.gh, ghHost: home.ghHost, pullRequest: home.pullRequest,
            ghReadAt: home.ghReadAt, ghRepo: home.ghRepo, fromBase: fromBase)
    }
}

public struct SessionDiff: Sendable, Hashable {
    public let sessionID: String
    /// `git -C <cwd> diff HEAD` plus untracked names, exactly as the daemon
    /// captured it.
    public let unified: String
    /// The daemon cut the capture: the diff passed its 512KB cap, or the list of
    /// untracked names passed its own. Rendering a truncated diff as if it were
    /// whole is precisely the class of lie this flag exists to prevent.
    public let truncated: Bool
    let capturedAt: String
    /// Why the diff is empty when it is. `unified` is blank both for a clean
    /// tree and for a directory that was never a git repository, and the
    /// daemon's note is the only thing that tells those apart — rendering "no
    /// changes" for the second would be a claim the app cannot support.
    public let note: String?
    /// Every changed file with its lines (minor 53), whole even when `unified` was cut. Nil from an older daemon
    /// and when git could not list them.
    public let files: [DiffFile]?
    /// `files` stops short of the tree's changes.
    public let filesTruncated: Bool

    public init(
        sessionID: String, unified: String, truncated: Bool, capturedAt: String, note: String?,
        files: [DiffFile]? = nil, filesTruncated: Bool = false
    ) {
        self.sessionID = sessionID
        self.unified = unified
        self.truncated = truncated
        self.capturedAt = capturedAt
        self.note = note
        self.files = files
        self.filesTruncated = filesTruncated
    }

    public var capturedDate: Date? { ISO8601.parse(capturedAt) }
}

/// One changed file of a `diff` (minor 53), from the repository's top folder.
public struct DiffFile: Decodable, Sendable, Hashable {
    public enum Status: String, Decodable, Sendable {
        case added, modified, deleted, renamed, copied, untracked
        case typeChanged = "type_changed"
    }

    public let path: String
    /// Where a renamed or copied file came from.
    public let oldPath: String?
    public let status: Status
    /// Lines added and removed; an untracked file's every line is added. Nil for a binary file, an untracked one
    /// that is not a regular file, and one past the daemon's reading budget.
    public let added: UInt64?
    public let removed: UInt64?
    public let binary: Bool

    private enum CodingKeys: String, CodingKey {
        case path, status, added, removed, binary
        case oldPath = "old_path"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        path = try c.decode(String.self, forKey: .path)
        oldPath = try c.decodeIfPresent(String.self, forKey: .oldPath)
        status = try c.decode(Status.self, forKey: .status)
        added = try c.decodeIfPresent(UInt64.self, forKey: .added)
        removed = try c.decodeIfPresent(UInt64.self, forKey: .removed)
        binary = try c.decodeIfPresent(Bool.self, forKey: .binary) ?? false
    }
}

extension SessionDiff: Decodable {
    private enum CodingKeys: String, CodingKey {
        case sessionID = "session_id"
        case unified
        case truncated
        case capturedAt = "captured_at"
        case note
        case files
        case filesTruncated = "files_truncated"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sessionID = try c.decode(String.self, forKey: .sessionID)
        unified = try c.decodeIfPresent(String.self, forKey: .unified) ?? ""
        truncated = try c.decodeIfPresent(Bool.self, forKey: .truncated) ?? false
        capturedAt = try c.decodeIfPresent(String.self, forKey: .capturedAt) ?? ""
        note = try c.decodeIfPresent(String.self, forKey: .note)
        files = try c.decodeIfPresent([DiffFile].self, forKey: .files)
        filesTruncated = try c.decodeIfPresent(Bool.self, forKey: .filesTruncated) ?? false
    }
}

// MARK: - Client -> server

/// How the phone proves it may talk to this daemon.
public enum HelloCredential: Sendable, Hashable {
    /// A device token from a previous pairing, or the static `codeconnect token`.
    case token(String)
    /// Single-use, 5-minute code straight off the QR. The daemon answers with a
    /// device token, which is what gets stored.
    case pairingCode(String)
    /// No credential: the daemon lets this device in by its Tailscale identity
    /// — the same user as the computer, untagged — and answers with a device
    /// token, which is what gets stored. Anything else it refuses.
    case tailnet
}

/// Everything the phone can say to a daemon.
///
/// `session` on these cases is a **session reference**, which
/// `protocol/src/ws.rs` defines as either a `session_uid` (exact) or a tmux name
/// like `cc-1` (legacy, and resolved by the daemon to the newest run under that
/// name). The app sends the uid whenever the daemon mints them, because a name
/// can resolve to a *different run* than the one the screen is showing — and for
/// `sendText` that would send to the wrong agent.
/// How a stopped send's card was done with (`ClientMessage.settleNotSent`): its words went out again, or it was deleted.
public enum NotSentSettled: String, Sendable {
    case sent, deleted
}

public enum ClientMessage: Sendable {
    case hello(credential: HelloCredential, clientID: String?, clientName: String?, deviceName: String? = nil)
    case sessions
    case subscribe(session: String, afterSeq: UInt64)
    case unsubscribe(session: String)
    /// One earlier page of a run's log (minor 23, `history_pages`): the newest
    /// `limit` events below `beforeSeq`, as ordinary `event` frames, then one
    /// `history_end` carrying `requestID`. Moves no subscription.
    /// `skipCut` (minor 77): when true, skip events excised by committed rewind cuts.
    case history(
        session: String, beforeSeq: UInt64, limit: UInt32, requestID: String, skipCut: Bool = false)
    /// Remove one **ended** run's record from the Mac. Minor 7.
    ///
    /// By uid, never by tmux name: a name is handed to the next run, so a stale
    /// `cc-1` could name a session this phone never saw. The daemon refuses
    /// anything still live, in SQL, whatever this end believed.
    case deleteSession(sessionUID: String)
    /// One real APNs notification to this device — the doorbell, proven.
    case testPush(requestID: String)
    /// `session` scopes the answer to one run. Optional on the wire so a
    /// pre-uid daemon still accepts it; when present the daemon refuses to apply
    /// the answer to a different run that happens to be showing a card with the
    /// same `request_id`.
    case answer(
        requestID: String, payloadHash: String, decision: AnswerDecision, session: String?)
    /// `attachments`: uploads (`putFile`) the message carries, in order (minor 50); none is the minor-49 frame.
    case sendText(
        session: String, text: String, submit: Bool, requestID: String?, payloadHash: String?,
        attachments: [String] = [])
    /// `fromBase`: against the merge-base with the run's base (minor 72), asked only of a daemon whose `RunGit` carried
    /// `fromBase`.
    case getDiff(session: String, fromBase: Bool = false)
    /// A run's repository for its Changes panel (minor 58, `changes`), answered with `runGit`.
    case getRunGit(session: String)
    /// A run's conflicts with its base (minor 66, `conflicts`), answered with `conflicts`.
    case getConflicts(session: String)
    /// One file's hunks in the comparison a `conflicts` answer named (minor 66), answered with `conflict`.
    case getConflict(session: String, path: String, headOID: String, baseOID: String)
    case getCommandCatalog(session: String)
    /// "Push me here." Sent whenever Apple issues a token, not only at
    /// handshake: permission can be granted mid-session and the token is
    /// reissued on reinstall and on restore-from-backup.
    ///
    /// `relayCredential` is the App Attest-issued bearer, present only for a
    /// relay daemon and only once enrollment has minted it for this exact
    /// `(token, environment)`. Absent for a direct-key daemon, which the relay
    /// path never touches — a `nil` here is the wire's `relay_credential` key
    /// being omitted entirely, so an old daemon that never learned the key is
    /// unaffected.
    case registerPush(token: String, environment: String, relayCredential: String?)
    /// **Stop a Codex session's running turn.** Minor 15 to decode, minor 17 to
    /// honour. All four fields are required — none is defaulted at the Mac.
    ///
    /// `session` is the `session_uid`, always: `payloadHash` is computed over
    /// *the string this field carries* (`state.rs` recomputes with the client's
    /// own spelling), so alternating spellings under one request id is a
    /// self-inflicted `stale payload_hash`.
    case interrupt(session: String, requestID: String, turnID: String, payloadHash: String)
    /// **A stopped send's card is done with** (minor 75, sent only when `Capabilities.settlesNotSent`): `requestID` is the
    /// one its `send_not_sent {stopped}` notice carries, `session` the run's `session_uid`. Answered by the
    /// `send_not_sent_settled` event the daemon files once per card (`StoppedCards`), or `bad_request`.
    case settleNotSent(session: String, requestID: String, how: NotSentSettled)
    /// Commit every change in a run's folder (minor 59, `git_actions` naming `commit`), by `session_uid`, answered with
    /// `gitActionResult` carrying `requestID`. The same id again replays the first answer.
    case commit(requestID: String, sessionUID: String, message: String)
    /// A pull request from the run's branch (`create_pr`, minor 61).
    case createPullRequest(requestID: String, sessionUID: String)
    /// The run's open pull request `number` merged by `method`, only while its head is `headOID`: the pull request and
    /// commit the panel showed (`merge`, minor 64).
    case mergePullRequest(requestID: String, sessionUID: String, number: UInt64, method: MergeMethod, headOID: String)
    /// Ask the home of a session that runs in a sandbox for its GitHub (minor 99): the pull request, its checks and
    /// `gh`'s state with no `action`, answered `runGit`; with one, Create PR, Push or Merge, answered `gitActionResult`
    /// carrying `requestID`. `epoch` is the session's place's ([`SessionPlace.epoch`]); the sandbox's address, headers
    /// and secret are home's to use for this request only.
    case sandboxGithub(sessionUID: String, epoch: UInt64, address: URL, headers: [String: String], secret: String,
                       requestID: String?, action: SandboxGithubAction?)
    /// The run ended, its worktree removed and its local `branch` deleted, only while `branch` is checked out there at
    /// `headOID` (`archive`, minor 67).
    case archiveRun(requestID: String, sessionUID: String, branch: String, headOID: String)
    /// **Say something to a Codex session.** Minor 18, and the one message an
    /// older daemon cannot decode at all — see `Capabilities.codexCompose`.
    case compose(
        session: String, requestID: String, text: String, payloadHash: String, attachments: [String] = [])
    /// **One chunk of a file for a session's agent** (minor 50, `Capabilities.takesUploads`), answered
    /// `put_file_result`. The first chunk names the file and its size; each next one starts at the bytes the last answer
    /// says were received. `data` is base64 of at most `Attachment.chunkBytes`.
    case putFile(session: String?, uploadID: String, name: String, size: Int, offset: Int, data: String)
    /// **Open, or attach to, a run's shell** (minor 56, `Capabilities.servesRunTerminal`), answered `terminal_opened` and
    /// its output, or `terminal_closed`. `resumeAfter` is the output offset this end already shows; `takeover` takes the
    /// shell from another viewer, as the person's own open or keystroke does and a reconnect's resume does not.
    case terminalOpen(
        attachmentID: String, session: String, cols: Int, rows: Int, outputCredit: Int, resumeAfter: UInt64?,
        takeover: Bool)
    /// Bytes typed or pasted into an open terminal, base64 of at most the chunk the daemon named, within input credit.
    case terminalInput(attachmentID: String, data: String)
    case terminalResize(attachmentID: String, cols: Int, rows: Int)
    /// `bytes` more of the output were fed, and as many more may come.
    case terminalCredit(attachmentID: String, bytes: Int)
    /// The view stopped showing the shell (folded, closed, another run chosen); the shell runs on.
    case terminalDetach(attachmentID: String)
    /// **Set a hosted Claude run's model and/or effort** (minor 39). `effort` rides this message, so
    /// a change to effort alone sends `model: nil, effort: X`. At least one of the two is present —
    /// the daemon refuses a change naming neither.
    case setModel(session: String, requestID: String, model: String?, effort: String?)
    /// **Set a hosted Claude run's permission mode** (minor 39), to one its menu lists.
    case setMode(session: String, requestID: String, mode: String, confirmed: Bool)
    /// The folders sessions have run in on this computer. Minor 28, sent only
    /// when `Capabilities.startsSessions`.
    case listProjects
    /// Start an agent in one of those folders. `requestID` is fresh per tap and
    /// resent unchanged after a reconnect: the daemon answers a repeat with the
    /// first outcome and starts nothing new. `path` is a listed path, byte for byte.
    /// `worktree` (minor 29) starts in one of its repository's worktrees, existing
    /// or new; `.folder` sends none, and the folder is never switched. `model`
    /// (minor 33) is the `value` of a model the computer listed for the agent;
    /// nil names none, and the agent starts on its own default. `trust` is the
    /// person's answer to "trust this folder?", kept for the folder; nil gives
    /// none, and a folder with none kept is answered `needsTrust`.
    /// `attachments`: this connection's uploads sent with no session (minor 50), for the first message.
    /// `effort` (minor 86) is one of the `efforts` the computer listed for the model; nil names none, and the agent
    /// starts at its own default. A computer below minor 86 ignores it.
    /// `permissionMode` (minor 88) is one of the modes the agent offers, which it starts in; nil names none, and the
    /// agent starts in its own default. `modeConfirmed` is the person's confirmation of a mode the agent's menu marks
    /// `confirm`, which the computer refuses without. A computer below minor 88 ignores both.
    case startSession(
        requestID: String, path: String, agent: String, prompt: String?, worktree: StartPlace = .folder,
        model: String? = nil, trust: FolderTrust? = nil, attachments: [String] = [], effort: String? = nil,
        permissionMode: String? = nil, modeConfirmed: Bool = false)
    /// Every folder's answer to "trust this folder?", answered `folderTrust`.
    case listFolderTrust(requestID: String)
    /// Change one folder's answer (`path` as the computer gave it), answered
    /// `folderTrust`.
    case setFolderTrust(requestID: String, path: String, trust: FolderTrust)
    /// Forget one folder's answer, so the next start there asks again; answered
    /// `folderTrust`.
    case forgetFolderTrust(requestID: String, path: String)
    /// Each agent's accounts on the computer and the one its starts use, answered `accounts` or `accounts_refused`.
    /// Minor 48, sent only when `Capabilities.keepsAccounts`.
    case listAccounts(requestID: String)
    /// Adds an account for `agent` named `label` (1 to 64 characters); it is not made the one its starts use.
    /// Answered `accounts` or `accounts_refused`.
    case addAccount(requestID: String, agent: String, label: String, inApp: Bool = false, method: String? = nil)
    case updateAccountSettings(requestID: String, agent: String, accountID: String?, enabled: Bool?, position: Int?, spread: Bool?)
    case continueAccount(requestID: String, sessionUID: String, accountID: String?)
    /// Makes `accountID` the account `agent`'s next starts use; its running sessions move to it with their next message,
    /// unless `newSessionsOnly` (minor 91). Answered `accounts` or `accounts_refused`.
    case activateAccount(requestID: String, agent: String, accountID: String, newSessionsOnly: Bool = false)
    /// Signs `accountID` in with its agent's own login in a browser on the computer. Answered at once with `accounts`,
    /// that account `signing_in`; its end (finished, replaced, or after ten minutes) comes in a pushed `accounts`.
    case signInAccount(requestID: String, accountID: String, inApp: Bool = false, method: String? = nil)
    case submitAccountLoginCode(requestID: String, code: String)
    case cancelAccountLogin(requestID: String)
    /// Minor 96, a sandbox's daemon only: signs `agent` in with its own flow. Every device is told where it stands
    /// as `sandbox_sign_in`. `again` asks for a new sign-in of an agent already signed in.
    case sandboxSignIn(agent: String, again: Bool)
    case sandboxSignInCode(SandboxSignInCode)
    case cancelSandboxSignIn
    /// Removes `accountID` after its agent's own sign-out. Answered `accounts`, or `accounts_refused`
    /// (`accounts_in_use` while a session runs on it, `accounts_unavailable` when it could not be signed out).
    case removeAccount(requestID: String, accountID: String)
    /// One folder's repository: its checkouts and free branches. Minor 29,
    /// sent only when `Capabilities.startsInWorktrees`.
    case getProjectGit(path: String)
    /// One folder's subfolders; nil asks for the home folder. Minor 30, sent
    /// only when `Capabilities.browsesFolders`.
    case listFolder(requestID: String, path: String?, showHidden: Bool)
    /// Make one folder, as `mkdir` does. Minor 30.
    case createFolder(requestID: String, parent: String, name: String)
    /// One sample of the computer's CPU, memory and disk. Minor 31, sent only
    /// when `Capabilities.reportsMachineStats`.
    case getMachineStats
    /// The account this computer's `gh` is signed in as on github.com, read from GitHub now (minor 90,
    /// `github_account`); answered `githubAccount`.
    case getGitHubAccount(requestID: String)
    /// Rewind `session` back to before `promptSeq` and send `editedPrompt` as the next turn (minor 77, `rewind`),
    /// fenced by `expectedEpoch`. Idempotent per `(session, requestID)`.
    case rewind(session: String, requestID: String, promptSeq: UInt64, editedPrompt: String, expectedEpoch: UInt64, restoreFiles: RewindFiles? = nil)
    case previewRewind(session: String, requestID: String, promptSeq: UInt64, expectedEpoch: UInt64)
    /// The brief `session`'s conversation would carry to `agent`'s `model` (minor 89, `provider_handoff`), answered
    /// `handoffResult`; nothing is started or sent.
    case previewHandoff(session: String, requestID: String, agent: String, model: String)
    /// Start `agent`'s `model` in `session`'s folder with exactly `brief` as its first message, the text the preview
    /// named by `token` returned (minor 89); answered `handoffResult`.
    case confirmHandoff(session: String, requestID: String, agent: String, model: String, token: String, brief: String)
    /// Give up on the confirmation `token` names while it waits for its conversation's reply to end (minor 89),
    /// answered `handoffResult`: `refused` "Cancelled. This conversation is unchanged." when nothing was started, and
    /// "Too late to cancel: the new session has started." when it was.
    case cancelHandoff(requestID: String, token: String)
    /// Claim a move of a session at its home before any sandbox is made (minor 94), answered `moveState`: `session` to
    /// move it, or `start` for one that begins in a sandbox; `place` is the provider's name.
    case claimMove(moveID: String, direction: MoveDirection, session: String?, start: SandboxStart?, place: String)
    case sandboxReach(String, String, String, String, SandboxReach, model: String? = nil, effort: String? = nil)
    case workspaceControl(String, String, String)
    case fetchMove(String, Int)
    case stageMove(String, String, Int, Int, String, String)
    /// Move the checkout alone. The folder's computer answers with a MoveState.
    case workspaceMove(moveID: String, sessionUID: String, direction: MoveDirection, cwd: String, workspaceCWD: String, reach: SandboxReach)
    /// Hand home the sandbox of a claimed move: its address, the provider's headers that reach it and its secret, which
    /// home keeps in memory for the move (minor 94). Home answers `moveState` at each stage.
    case runMove(moveID: String, address: URL, headers: [String: String], secret: String, timer: SandboxTimer? = nil,
                 interrupt: Bool = false)
    /// End a session whose work in its sandbox cannot come home (minor 97), answered `moveState` `home`: home's record
    /// names home again and what only the sandbox held is lost. `moveID` is this request's own.
    case loseMove(moveID: String, session: String)
    /// Where a move stands (minor 94), answered `moveState`.
    case getMove(moveID: String)
    /// Give up a move before the session changes place (minor 94), answered `moveState`.
    case cancelMove(moveID: String)
    /// What became of one child's sandbox, from the device that answered a `sessions_start` card (minor 100): no
    /// `reason`, the sandbox is made; a `reason`, the provider's words for why it was not.
    case childSandbox(requestID: String, index: Int, reason: String?)
    /// A started session's turn finished in its sandbox (minor 100): home notes it is coming home.
    case childFinished(session: String)
    case ping
}

/// Which way a move goes (minor 94).
public enum MoveDirection: String, Codable, Sendable {
    case out, home
}

/// A session that begins in a sandbox (minor 94): its folder at home, its agent, and the first message it starts with,
/// which titles it at home from the claim on.
public struct SandboxStart: Codable, Equatable, Sendable {
    public let cwd: String
    public let agent: String
    public let prompt: String?

    public init(cwd: String, agent: String, prompt: String? = nil) {
        self.cwd = cwd
        self.agent = agent
        self.prompt = prompt
    }
}

/// A move's stage, as home or a sandbox says it (minor 94).
public enum MoveStage: String, Codable, Sendable {
    case claimed, waiting, sending, fetching, moved, home, failed, cancelled
    case staging, staged, active, frozen, released, unknown

    public init(from decoder: Decoder) throws {
        self = MoveStage(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
    }
}

/// The code Claude's page showed, carried to the sign-in's prompt and never kept: it prints as nothing in any
/// description, log or dump of a message.
public struct SandboxSignInCode: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    let value: String
    public init(_ value: String) { self.value = value }
    public var customMirror: Mirror { Mirror(self, children: []) }
    public var description: String { "<redacted>" }
    public var debugDescription: String { "<redacted>" }
}

public enum SandboxSignInStep: String, Decodable, Equatable, Sendable {
    case waiting, checking, signedIn = "signed_in", failed, cancelled, expired
}

/// How a sandbox's sign-in stands (minor 96): what a device draws, whichever device it is. `link` is where the person
/// signs in in their own browser; `userCode` is Codex's one-time code, entered there; `needsCode` says Claude waits for
/// the code its page shows; `secondsLeft` was the time left on a code that expires when this was sent; `message` is
/// the agent's own words for a refusal.
public struct SandboxSignInState: Decodable, Equatable, Sendable {
    public let agent: String
    public let step: SandboxSignInStep
    public let link: URL?
    public let userCode: String?
    public let needsCode: Bool
    public let secondsLeft: Int?
    public let email: String?
    public let message: String?

    public init(agent: String, step: SandboxSignInStep, link: URL? = nil, userCode: String? = nil, needsCode: Bool = false,
                secondsLeft: Int? = nil, email: String? = nil, message: String? = nil) {
        self.agent = agent
        self.step = step
        self.link = link
        self.userCode = userCode
        self.needsCode = needsCode
        self.secondsLeft = secondsLeft
        self.email = email
        self.message = message
    }

    private enum CodingKeys: String, CodingKey {
        case agent, step, link, email, message
        case userCode = "user_code"
        case needsCode = "needs_code"
        case secondsLeft = "seconds_left"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        agent = try c.decode(String.self, forKey: .agent)
        step = try c.decode(SandboxSignInStep.self, forKey: .step)
        link = try c.decodeIfPresent(URL.self, forKey: .link)
        userCode = try c.decodeIfPresent(String.self, forKey: .userCode)
        needsCode = try c.decodeIfPresent(Bool.self, forKey: .needsCode) ?? false
        secondsLeft = try c.decodeIfPresent(Int.self, forKey: .secondsLeft)
        email = try c.decodeIfPresent(String.self, forKey: .email)
        message = try c.decodeIfPresent(String.self, forKey: .message)
    }
}

/// Where a move stands (minor 94): `root` and `cwd` with `claimed`, home's state root and the session's folder, the
/// paths a sandbox's daemon and its code take; `reason`, the words of `failed` and of a refusal.
public struct MoveState: Decodable, Equatable, Sendable {
    struct Usage: Decodable, Equatable, Sendable {
        let month: String
        let vcpu_ms: UInt64
    }

    let parts: Int?
    let digest: String?
    let data: String?
    let usage: Usage?
    public let moveID: String
    public let stage: MoveStage
    public let sessionUID: String?
    public let epoch: UInt64?
    public let reason: String?
    public let root: String?
    public let cwd: String?

    public init(moveID: String, stage: MoveStage, sessionUID: String? = nil, reason: String? = nil,
                root: String? = nil, cwd: String? = nil, epoch: UInt64? = nil, parts: Int? = nil, data: String? = nil) {
        self.parts = parts
        digest = nil
        self.data = data
        usage = nil
        self.moveID = moveID
        self.stage = stage
        self.sessionUID = sessionUID
        self.epoch = epoch
        self.reason = reason
        self.root = root
        self.cwd = cwd
    }

    private enum CodingKeys: String, CodingKey {
        case moveID = "move_id"
        case stage
        case sessionUID = "session_uid"
        case reason, root, cwd, usage, epoch, parts, digest, data
    }
}

/// One child a `sessions_start` card starts in a sandbox (minor 100): the move home claimed for it, its session and
/// worktree at home, and the provider's name and size terms the row gave.
public struct StartedChild: Decodable, Equatable, Sendable {
    public let index: Int
    public let moveID: String
    public let sessionUID: String
    public let cwd: String
    public let agent: String
    public let place: String
    public let size: JSONValue?

    public init(index: Int, moveID: String, sessionUID: String, cwd: String, agent: String, place: String,
                size: JSONValue? = nil) {
        self.index = index
        self.moveID = moveID
        self.sessionUID = sessionUID
        self.cwd = cwd
        self.agent = agent
        self.place = place
        self.size = size
    }

    private enum CodingKeys: String, CodingKey {
        case index
        case moveID = "move_id"
        case sessionUID = "session_uid"
        case cwd, agent, place, size
    }
}

extension ClientMessage: Encodable {
    private enum CodingKeys: String, CodingKey {
        case enabled, position, spread, label
        case type
        case sessionTitle = "session_title"
        case protocolVersion = "protocol_version"
        case token
        case inApp = "in_app"
        case method, code
        case pairingCode = "pairing_code"
        case clientID = "client_id"
        case clientName = "client_name"
        case deviceName = "device_name"
        case release
        case sessionID = "session_id"
        case sessionUID = "session_uid"
        case action
        case how
        case afterSeq = "after_seq"
        case beforeSeq = "before_seq"
        case limit
        case skipCut = "skip_cut"
        case environment
        case relayCredential = "relay_credential"
        case requestID = "request_id"
        case payloadHash = "payload_hash"
        case decision
        case path
        case agent
        case prompt
        case worktree
        case model
        case effort
        case mode
        case confirmed
        case permissionMode = "permission_mode"
        case modeConfirmed = "mode_confirmed"
        case showHidden = "show_hidden"
        case parent
        case name
        case text
        case submit
        case turnID = "turn_id"
        case trust
        case accountID = "account_id"
        case newSessionsOnly = "new_sessions_only"
        case again
        case attachments
        case uploadID = "upload_id"
        case size
        case offset
        case data
        case attachmentID = "attachment_id"
        case cols
        case rows
        case outputCredit = "output_credit"
        case resumeAfter = "resume_after"
        case takeover
        case bytes
        case headOID = "head_oid"
        case fromBase = "from_base"
        case baseOID = "base_oid"
        case promptSeq = "prompt_seq"
        case restoreFiles = "restore_files"
        case editedPrompt = "edited_prompt"
        case expectedEpoch = "expected_epoch"
        case brief
        case epoch
        case moveID = "move_id"
        case direction, start, place, address, headers, secret, timer, interrupt, index, reason, part, parts, digest, step
        case cwd
        case workspaceCWD = "workspace_cwd"
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .hello(let credential, let clientID, let clientName, let deviceName):
            try c.encode("hello", forKey: .type)
            try c.encode(Wire.protocolVersion, forKey: .protocolVersion)
            try c.encode(true, forKey: .sessionTitle)
            switch credential {
            case .token(let token):
                try c.encode(token, forKey: .token)
            case .pairingCode(let code):
                // `token` is omitted, not blanked. The daemon *prefers* a
                // token whenever both are present (`ws.rs`: "one carrying both
                // prefers the token"), so an empty string would be taken as the
                // credential to check and the pairing code would never be
                // looked at — pairing would fail with an authentication error
                // that had nothing to do with the code.
                try c.encode(code, forKey: .pairingCode)
            case .tailnet:
                // Neither key: a hello carrying no credential is the one the
                // daemon checks against Tailscale.
                break
            }
            try c.encodeIfPresent(clientID, forKey: .clientID)
            try c.encodeIfPresent(clientName, forKey: .clientName)
            try c.encodeIfPresent(deviceName, forKey: .deviceName)
            #if os(macOS)
                // The Mac app's release: a computer on an older one checks for its own update at once. The iPhone's
                // version runs on another track, so it sends none.
                let release = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
                try c.encodeIfPresent(release, forKey: .release)
            #endif
        case .getDiff(let session, let fromBase):
            try c.encode("get_diff", forKey: .type)
            try c.encode(session, forKey: .sessionID)
            if fromBase { try c.encode(true, forKey: .fromBase) }
        case .getRunGit(let session):
            try c.encode("get_run_git", forKey: .type)
            try c.encode(session, forKey: .sessionID)
        case .getConflicts(let session):
            try c.encode("get_conflicts", forKey: .type)
            try c.encode(session, forKey: .sessionID)
        case .getConflict(let session, let path, let headOID, let baseOID):
            try c.encode("get_conflict", forKey: .type)
            try c.encode(session, forKey: .sessionID)
            try c.encode(path, forKey: .path)
            try c.encode(headOID, forKey: .headOID)
            try c.encode(baseOID, forKey: .baseOID)
        case .getCommandCatalog(let session):
            try c.encode("get_command_catalog", forKey: .type)
            try c.encode(session, forKey: .sessionID)
        case .sessions:
            try c.encode("sessions", forKey: .type)
        case .subscribe(let session, let afterSeq):
            try c.encode("subscribe", forKey: .type)
            try c.encode(session, forKey: .sessionID)
            try c.encode(afterSeq, forKey: .afterSeq)
        case .unsubscribe(let session):
            try c.encode("unsubscribe", forKey: .type)
            try c.encode(session, forKey: .sessionID)
        case .history(let session, let beforeSeq, let limit, let requestID, let skipCut):
            try c.encode("history", forKey: .type)
            try c.encode(session, forKey: .sessionID)
            try c.encode(beforeSeq, forKey: .beforeSeq)
            try c.encode(limit, forKey: .limit)
            try c.encode(requestID, forKey: .requestID)
            // Omitted when false so a legacy frame stays identical to minor 23.
            if skipCut { try c.encode(true, forKey: .skipCut) }
        case .deleteSession(let sessionUID):
            try c.encode("delete_session", forKey: .type)
            try c.encode(sessionUID, forKey: .sessionUID)
        case .testPush(let requestID):
            try c.encode("test_push", forKey: .type)
            try c.encode(requestID, forKey: .requestID)
        case .answer(let requestID, let payloadHash, let decision, let session):
            try c.encode("answer", forKey: .type)
            try c.encode(requestID, forKey: .requestID)
            try c.encode(payloadHash, forKey: .payloadHash)
            try c.encode(decision, forKey: .decision)
            // Omitted rather than sent as null when there is nothing to scope
            // to: `ws.rs` reads `Option<String>`, and a null would decode as
            // "no scope" anyway while making the frame wrong to read.
            try c.encodeIfPresent(session, forKey: .sessionID)
        case .sendText(let session, let text, let submit, let requestID, let payloadHash, let attachments):
            try c.encode("send_text", forKey: .type)
            try c.encode(session, forKey: .sessionID)
            try c.encode(text, forKey: .text)
            try c.encode(submit, forKey: .submit)
            // Omitted, never null: the daemon reads `Option<String>` and a
            // null would say "present but empty".
            try c.encodeIfPresent(requestID, forKey: .requestID)
            try c.encodeIfPresent(payloadHash, forKey: .payloadHash)
            // Omitted when empty, so a message with no files is exactly the minor-49 frame.
            if !attachments.isEmpty { try c.encode(attachments, forKey: .attachments) }
        case .registerPush(let token, let environment, let relayCredential):
            try c.encode("register_push", forKey: .type)
            try c.encode(token, forKey: .token)
            try c.encode(environment, forKey: .environment)
            // Omitted, never null, when absent: an old daemon's `deny_unknown`
            // is not in play here, but a missing key is what "direct, no
            // credential" means on the wire, and a present-but-null would read
            // as "relay, credential lost".
            try c.encodeIfPresent(relayCredential, forKey: .relayCredential)
        case .interrupt(let session, let requestID, let turnID, let payloadHash):
            try c.encode("interrupt", forKey: .type)
            // All four required at the Mac, so all four are plain `encode` —
            // an omitted key here is a frame the daemon rejects outright.
            try c.encode(session, forKey: .sessionID)
            try c.encode(requestID, forKey: .requestID)
            try c.encode(turnID, forKey: .turnID)
            try c.encode(payloadHash, forKey: .payloadHash)
        case .settleNotSent(let session, let requestID, let how):
            try c.encode("settle_not_sent", forKey: .type)
            try c.encode(session, forKey: .sessionID)
            try c.encode(requestID, forKey: .requestID)
            try c.encode(how.rawValue, forKey: .how)
        case .commit(let requestID, let sessionUID, let message):
            try c.encode("git_action", forKey: .type)
            try c.encode(requestID, forKey: .requestID)
            try c.encode(sessionUID, forKey: .sessionUID)
            try c.encode(["kind": "commit", "message": message], forKey: .action)
        case .createPullRequest(let requestID, let sessionUID):
            try c.encode("git_action", forKey: .type)
            try c.encode(requestID, forKey: .requestID)
            try c.encode(sessionUID, forKey: .sessionUID)
            try c.encode(["kind": "create_pr"], forKey: .action)
        case .mergePullRequest(let requestID, let sessionUID, let number, let method, let headOID):
            try c.encode("git_action", forKey: .type)
            try c.encode(requestID, forKey: .requestID)
            try c.encode(sessionUID, forKey: .sessionUID)
            try c.encode(MergeAction(method: method, headOID: headOID, number: number), forKey: .action)
        case .sandboxGithub(let sessionUID, let epoch, let address, let headers, let secret, let requestID, let action):
            try c.encode("sandbox_github", forKey: .type)
            try c.encode(sessionUID, forKey: .sessionUID)
            try c.encode(epoch, forKey: .epoch)
            try c.encode(address.absoluteString, forKey: .address)
            try c.encode(headers, forKey: .headers)
            try c.encode(secret, forKey: .secret)
            try c.encodeIfPresent(requestID, forKey: .requestID)
            try c.encodeIfPresent(action, forKey: .action)
        case .archiveRun(let requestID, let sessionUID, let branch, let headOID):
            try c.encode("git_action", forKey: .type)
            try c.encode(requestID, forKey: .requestID)
            try c.encode(sessionUID, forKey: .sessionUID)
            try c.encode(ArchiveAction(branch: branch, headOID: headOID), forKey: .action)
        case .compose(let session, let requestID, let text, let payloadHash, let attachments):
            try c.encode("compose", forKey: .type)
            try c.encode(session, forKey: .sessionID)
            try c.encode(requestID, forKey: .requestID)
            try c.encode(text, forKey: .text)
            try c.encode(payloadHash, forKey: .payloadHash)
            if !attachments.isEmpty { try c.encode(attachments, forKey: .attachments) }
        case .putFile(let session, let uploadID, let name, let size, let offset, let data):
            try c.encode("put_file", forKey: .type)
            try c.encodeIfPresent(session, forKey: .sessionID)
            try c.encode(uploadID, forKey: .uploadID)
            try c.encode(name, forKey: .name)
            try c.encode(size, forKey: .size)
            try c.encode(offset, forKey: .offset)
            try c.encode(data, forKey: .data)
        case .terminalOpen(let attachmentID, let session, let cols, let rows, let outputCredit, let resumeAfter, let takeover):
            try c.encode("terminal_open", forKey: .type)
            try c.encode(attachmentID, forKey: .attachmentID)
            try c.encode(session, forKey: .sessionID)
            try c.encode(cols, forKey: .cols)
            try c.encode(rows, forKey: .rows)
            try c.encode(outputCredit, forKey: .outputCredit)
            try c.encodeIfPresent(resumeAfter, forKey: .resumeAfter)
            try c.encode(takeover, forKey: .takeover)
        case .terminalInput(let attachmentID, let data):
            try c.encode("terminal_input", forKey: .type)
            try c.encode(attachmentID, forKey: .attachmentID)
            try c.encode(data, forKey: .data)
        case .terminalResize(let attachmentID, let cols, let rows):
            try c.encode("terminal_resize", forKey: .type)
            try c.encode(attachmentID, forKey: .attachmentID)
            try c.encode(cols, forKey: .cols)
            try c.encode(rows, forKey: .rows)
        case .terminalCredit(let attachmentID, let bytes):
            try c.encode("terminal_credit", forKey: .type)
            try c.encode(attachmentID, forKey: .attachmentID)
            try c.encode(bytes, forKey: .bytes)
        case .terminalDetach(let attachmentID):
            try c.encode("terminal_detach", forKey: .type)
            try c.encode(attachmentID, forKey: .attachmentID)
        case .setModel(let session, let requestID, let model, let effort):
            try c.encode("set_model", forKey: .type)
            try c.encode(session, forKey: .sessionID)
            try c.encode(requestID, forKey: .requestID)
            // Omitted, never null: the daemon reads `Option<String>` with
            // `skip_serializing_if`, and a change naming neither is refused by name.
            try c.encodeIfPresent(model, forKey: .model)
            try c.encodeIfPresent(effort, forKey: .effort)
        case .setMode(let session, let requestID, let mode, let confirmed):
            try c.encode("set_mode", forKey: .type)
            try c.encode(session, forKey: .sessionID)
            try c.encode(requestID, forKey: .requestID)
            try c.encode(mode, forKey: .mode)
            // The person's confirmation of a mode the menu marks `confirm`; a bare request omits it,
            // which the daemon refuses for a mode that needs it.
            if confirmed { try c.encode(true, forKey: .confirmed) }
        case .listProjects:
            try c.encode("list_projects", forKey: .type)
        case .startSession(
            let requestID, let path, let agent, let prompt, let worktree, let model, let trust, let attachments, let effort,
            let permissionMode, let modeConfirmed):
            try c.encode("start_session", forKey: .type)
            try c.encode(requestID, forKey: .requestID)
            try c.encode(path, forKey: .path)
            try c.encode(agent, forKey: .agent)
            try c.encodeIfPresent(prompt, forKey: .prompt)
            let request: [String: String]? =
                switch worktree {
                case .folder: nil
                case .existing(let checkout): ["kind": "existing", "path": checkout.path]
                case .branch(let branch): ["kind": "branch", "branch": branch]
                case .new(let name): ["kind": "new", "name": name]
                }
            try c.encodeIfPresent(request, forKey: .worktree)
            try c.encodeIfPresent(model, forKey: .model)
            if !attachments.isEmpty { try c.encode(attachments, forKey: .attachments) }
            try c.encodeIfPresent(trust, forKey: .trust)
            try c.encodeIfPresent(effort, forKey: .effort)
            try c.encodeIfPresent(permissionMode, forKey: .permissionMode)
            if modeConfirmed { try c.encode(true, forKey: .modeConfirmed) }
        case .listFolderTrust(let requestID):
            try c.encode("list_folder_trust", forKey: .type)
            try c.encode(requestID, forKey: .requestID)
        case .setFolderTrust(let requestID, let path, let trust):
            try c.encode("set_folder_trust", forKey: .type)
            try c.encode(requestID, forKey: .requestID)
            try c.encode(path, forKey: .path)
            try c.encode(trust, forKey: .trust)
        case .forgetFolderTrust(let requestID, let path):
            try c.encode("forget_folder_trust", forKey: .type)
            try c.encode(requestID, forKey: .requestID)
            try c.encode(path, forKey: .path)
        case .listAccounts(let requestID):
            try c.encode("list_accounts", forKey: .type)
            try c.encode(requestID, forKey: .requestID)
        case .updateAccountSettings(let requestID, let agent, let accountID, let enabled, let position, let spread):
            try c.encode("update_account_settings", forKey: .type)
            try c.encode(requestID, forKey: .requestID)
            try c.encode(agent, forKey: .agent)
            try c.encode(accountID, forKey: .accountID)
            try c.encodeIfPresent(enabled, forKey: .enabled)
            try c.encodeIfPresent(position, forKey: .position)
            try c.encodeIfPresent(spread, forKey: .spread)
        case .continueAccount(let requestID, let sessionUID, let accountID):
            try c.encode("continue_account", forKey: .type)
            try c.encode(requestID, forKey: .requestID)
            try c.encode(sessionUID, forKey: .sessionUID)
            try c.encode(accountID, forKey: .accountID)
        case .addAccount(let requestID, let agent, let label, let inApp, let method):
            if inApp { try c.encode(true, forKey: .inApp) }
            try c.encodeIfPresent(method, forKey: .method)
            try c.encode(label, forKey: .label)
            try c.encode("add_account", forKey: .type)
            try c.encode(requestID, forKey: .requestID)
            try c.encode(agent, forKey: .agent)
        case .activateAccount(let requestID, let agent, let accountID, let newSessionsOnly):
            try c.encode("activate_account", forKey: .type)
            try c.encode(requestID, forKey: .requestID)
            try c.encode(agent, forKey: .agent)
            try c.encode(accountID, forKey: .accountID)
            if newSessionsOnly { try c.encode(true, forKey: .newSessionsOnly) }
        case .signInAccount(let requestID, let accountID, let inApp, let method):
            if inApp { try c.encode(true, forKey: .inApp) }
            try c.encodeIfPresent(method, forKey: .method)
            try c.encode("sign_in_account", forKey: .type)
            try c.encode(requestID, forKey: .requestID)
            try c.encode(accountID, forKey: .accountID)
        case .submitAccountLoginCode(let requestID, let code):
            try c.encode("submit_account_login_code", forKey: .type)
            try c.encode(requestID, forKey: .requestID)
            try c.encode(code, forKey: .code)
        case .cancelAccountLogin(let requestID):
            try c.encode("cancel_account_login", forKey: .type)
            try c.encode(requestID, forKey: .requestID)
        case .sandboxSignIn(let agent, let again):
            try c.encode("sandbox_sign_in", forKey: .type)
            try c.encode(agent, forKey: .agent)
            if again { try c.encode(true, forKey: .again) }
        case .sandboxSignInCode(let code):
            try c.encode("sandbox_sign_in_code", forKey: .type)
            try c.encode(code.value, forKey: .code)
        case .cancelSandboxSignIn:
            try c.encode("cancel_sandbox_sign_in", forKey: .type)
        case .removeAccount(let requestID, let accountID):
            try c.encode("remove_account", forKey: .type)
            try c.encode(requestID, forKey: .requestID)
            try c.encode(accountID, forKey: .accountID)
        case .getProjectGit(let path):
            try c.encode("get_project_git", forKey: .type)
            try c.encode(path, forKey: .path)
        case .listFolder(let requestID, let path, let showHidden):
            try c.encode("list_folder", forKey: .type)
            try c.encode(requestID, forKey: .requestID)
            try c.encodeIfPresent(path, forKey: .path)
            // Absent means false, as the daemon reads it.
            if showHidden { try c.encode(true, forKey: .showHidden) }
        case .createFolder(let requestID, let parent, let name):
            try c.encode("create_folder", forKey: .type)
            try c.encode(requestID, forKey: .requestID)
            try c.encode(parent, forKey: .parent)
            try c.encode(name, forKey: .name)
        case .getMachineStats:
            try c.encode("get_machine_stats", forKey: .type)
        case .getGitHubAccount(let requestID):
            try c.encode("get_github_account", forKey: .type)
            try c.encode(requestID, forKey: .requestID)
        case .previewRewind(let session, let requestID, let promptSeq, let expectedEpoch):
            try c.encode("preview_rewind", forKey: .type)
            try c.encode(session, forKey: .sessionID)
            try c.encode(requestID, forKey: .requestID)
            try c.encode(promptSeq, forKey: .promptSeq)
            try c.encode(expectedEpoch, forKey: .expectedEpoch)
        case .rewind(let session, let requestID, let promptSeq, let editedPrompt, let expectedEpoch, let restoreFiles):
            try c.encodeIfPresent(restoreFiles, forKey: .restoreFiles)
            try c.encode("rewind", forKey: .type)
            try c.encode(session, forKey: .sessionID)
            try c.encode(requestID, forKey: .requestID)
            try c.encode(promptSeq, forKey: .promptSeq)
            try c.encode(expectedEpoch, forKey: .expectedEpoch)
            try c.encode(editedPrompt, forKey: .editedPrompt)
        case .previewHandoff(let session, let requestID, let agent, let model):
            try c.encode("preview_handoff", forKey: .type)
            try c.encode(session, forKey: .sessionID)
            try c.encode(requestID, forKey: .requestID)
            try c.encode(agent, forKey: .agent)
            try c.encode(model, forKey: .model)
        case .confirmHandoff(let session, let requestID, let agent, let model, let token, let brief):
            try c.encode("confirm_handoff", forKey: .type)
            try c.encode(session, forKey: .sessionID)
            try c.encode(requestID, forKey: .requestID)
            try c.encode(agent, forKey: .agent)
            try c.encode(model, forKey: .model)
            try c.encode(token, forKey: .token)
            try c.encode(brief, forKey: .brief)
        case .cancelHandoff(let requestID, let token):
            try c.encode("cancel_handoff", forKey: .type)
            try c.encode(requestID, forKey: .requestID)
            try c.encode(token, forKey: .token)
        case .sandboxReach(let id, let uid, let agent, let place, let reach, let model, let effort):
            try c.encode("sandbox_reach", forKey: .type)
            try c.encodeIfPresent(model, forKey: .model)
            try c.encodeIfPresent(effort, forKey: .effort)
            try c.encode(id, forKey: .moveID)
            try c.encode(uid, forKey: .sessionUID)
            try c.encode(agent, forKey: .agent)
            try c.encode(place, forKey: .place)
            try c.encode(reach.address.absoluteString, forKey: .address)
            try c.encode(reach.headers, forKey: .headers)
            try c.encode(reach.secret, forKey: .secret)
        case .workspaceControl(let id, let uid, let step):
            try c.encode("workspace_control", forKey: .type)
            try c.encode(id, forKey: .moveID)
            try c.encode(uid, forKey: .sessionUID)
            try c.encode(step, forKey: .step)
        case .fetchMove(let id, let part):
            try c.encode("fetch_move", forKey: .type)
            try c.encode(id, forKey: .moveID)
            try c.encode(part, forKey: .part)
        case .stageMove(let id, let uid, let part, let parts, let digest, let data):
            try c.encode("stage_move", forKey: .type)
            try c.encode(id, forKey: .moveID)
            try c.encode(uid, forKey: .sessionUID)
            try c.encode(part, forKey: .part)
            try c.encode(parts, forKey: .parts)
            try c.encode(digest, forKey: .digest)
            try c.encode(data, forKey: .data)
        case .workspaceMove(let id, let uid, let direction, let cwd, let workspace, let reach):
            try c.encode("workspace_move", forKey: .type)
            try c.encode(id, forKey: .moveID)
            try c.encode(uid, forKey: .sessionUID)
            try c.encode(direction, forKey: .direction)
            try c.encode(cwd, forKey: .cwd)
            try c.encode(workspace, forKey: .workspaceCWD)
            try c.encode(reach.address.absoluteString, forKey: .address)
            try c.encode(reach.headers, forKey: .headers)
            try c.encode(reach.secret, forKey: .secret)
        case .claimMove(let moveID, let direction, let session, let start, let place):
            try c.encode("claim_move", forKey: .type)
            try c.encode(moveID, forKey: .moveID)
            try c.encode(direction, forKey: .direction)
            try c.encodeIfPresent(session, forKey: .sessionID)
            try c.encodeIfPresent(start, forKey: .start)
            try c.encode(place, forKey: .place)
        case .loseMove(let moveID, let session):
            try c.encode("lose_move", forKey: .type)
            try c.encode(moveID, forKey: .moveID)
            try c.encode(session, forKey: .sessionID)
        case .runMove(let moveID, let address, let headers, let secret, let timer, let interrupt):
            try c.encodeIfPresent(timer, forKey: .timer)
            if interrupt { try c.encode(true, forKey: .interrupt) }
            try c.encode("run_move", forKey: .type)
            try c.encode(moveID, forKey: .moveID)
            try c.encode(address.absoluteString, forKey: .address)
            try c.encode(headers, forKey: .headers)
            try c.encode(secret, forKey: .secret)
        case .childSandbox(let requestID, let index, let reason):
            try c.encode("child_sandbox", forKey: .type)
            try c.encode(requestID, forKey: .requestID)
            try c.encode(index, forKey: .index)
            try c.encodeIfPresent(reason, forKey: .reason)
        case .childFinished(let session):
            try c.encode("child_finished", forKey: .type)
            try c.encode(session, forKey: .sessionID)
        case .getMove(let moveID):
            try c.encode("get_move", forKey: .type)
            try c.encode(moveID, forKey: .moveID)
        case .cancelMove(let moveID):
            try c.encode("cancel_move", forKey: .type)
            try c.encode(moveID, forKey: .moveID)
        case .ping:
            try c.encode("ping", forKey: .type)
        }
    }
}

// MARK: - Server -> client

/// Everything `hello_ack` carries. A struct rather than eight associated values:
/// the ack has already grown by four fields once and will grow again.
public struct HelloAck: Sendable, Hashable {
    public var protocolVersion: UInt32
    /// Additive feature level. `1` advertises `turn_complete`, `get_diff`,
    /// pairing codes and daemon-side risk classification. Additions that break
    /// nothing leave `protocolVersion` alone, so this is the field that actually
    /// distinguishes a newer daemon from an older one.
    public var protocolMinor: UInt32
    public var serverTime: String
    public var capabilities: Capabilities
    /// Present exactly once: in the ack for a `pairing_code` hello. The durable
    /// credential; the code that bought it is spent.
    public var deviceToken: String?
    public var deviceID: String?
    /// What `codeconnect devices` lists this phone as, and what `codeconnect revoke` takes. May
    /// differ from the requested name when that one was taken.
    public var deviceName: String?
    /// The daemon's current authoritative APNs environment for this device's
    /// registered token, absent when no token is registered. Minor 14. The relay
    /// binding is the single authority for a token's environment (§4); a relay
    /// send against the wrong advisory environment is corrected downstream and
    /// the daemon CAS-persists the truth, then reports it here. The app compares
    /// this to its cached tuple on every handshake and **persists a difference
    /// rather than resending its stale value** — the daemon→app correction path.
    public var pushEnvironment: String?
    /// What the owner calls the computer the daemon runs on (a Mac's computer
    /// name). Minor 25; absent from an older daemon, or when it could not be read.
    public var machineName: String?
    /// `"macos"` or `"linux"`. Minor 25; absent when the daemon does not say.
    public var machineOS: String?
    /// Which daemon this is, the same whatever address reached it. Minor 26;
    /// absent from an older daemon, which is told apart by address instead.
    public var machineID: String?
    /// The computer's home folder, the one `list_folder` opens on. Minor 68; absent from an older daemon, and then
    /// a folder is shown whole.
    public var machineHome: String?

    public init(
        protocolVersion: UInt32, protocolMinor: UInt32, serverTime: String, capabilities: Capabilities,
        deviceToken: String? = nil, deviceID: String? = nil, deviceName: String? = nil,
        pushEnvironment: String? = nil, machineName: String? = nil, machineOS: String? = nil,
        machineID: String? = nil, machineHome: String? = nil
    ) {
        self.protocolVersion = protocolVersion
        self.protocolMinor = protocolMinor
        self.serverTime = serverTime
        self.capabilities = capabilities
        self.deviceToken = deviceToken
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.pushEnvironment = pushEnvironment
        self.machineName = machineName
        self.machineOS = machineOS
        self.machineID = machineID
        self.machineHome = machineHome
    }
}

/// What became of a `delete_session`.
///
/// Typed rather than a bare ack: "there was nothing there", "it is still
/// running, so no" and "I tried and could not" are different answers, and only
/// the first two mean the phone may forget the run.
///
/// **`Decodable`, not `Codable`.** This only ever arrives; nothing in the app
/// sends one. An encoder here would also be a trap rather than dead weight: it
/// cannot round-trip, because `.unknown(status: "deleted")` would encode as
/// `{"status":"deleted"}` and decode back as `.deleted` — collapsing the exact
/// distinction the `unknown` case exists to hold.
public enum DeleteSessionResult: Decodable, Sendable, Hashable {
    case deleted(events: UInt64)
    /// The daemon refused because the run is alive, or because it is still
    /// holding live state for it. Its rule, not ours.
    case stillRunning
    /// Refused, and the daemon cannot say the run is alive either — it never
    /// established what happened to it. Not folded into `stillRunning`, because
    /// that one asserts the agent is there and this one asserts nothing.
    case notExited(lifecycle: String)
    /// Already gone. Two phones swiping the same row is a race, not an error.
    case notFound
    /// The daemon tried and could not.
    case failed(message: String)
    /// A status this build has never heard of, from a daemon ahead of it.
    ///
    /// **Its own case, and deliberately not folded into `notFound`.** Every other
    /// unknown on this wire is decoded to something inert; this one used to decode
    /// to the single most destructive answer in the enum, so a future daemon
    /// inventing any new status would have wiped the row and its cache locally
    /// while never having said the session was gone. Only the literal `not_found`
    /// may mean that.
    case unknown(status: String)

    private enum CodingKeys: String, CodingKey { case status, events, message, lifecycle }

    /// True only for the two answers that mean the Mac does not have this run.
    /// The one place the destructive reading is decided, so it cannot drift.
    public var meansItIsGone: Bool {
        switch self {
        case .deleted, .notFound: true
        case .stillRunning, .notExited, .failed, .unknown: false
        }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let status = try c.decode(String.self, forKey: .status)
        switch status {
        case "deleted":
            self = .deleted(events: try c.decodeIfPresent(UInt64.self, forKey: .events) ?? 0)
        case "still_running": self = .stillRunning
        case "not_exited":
            self = .notExited(
                lifecycle: try c.decodeIfPresent(String.self, forKey: .lifecycle) ?? "unknown")
        case "not_found": self = .notFound
        case "failed":
            self = .failed(
                message: try c.decodeIfPresent(String.self, forKey: .message)
                    ?? "\(HostDevice.current.computer("The computer")) could not remove that session.")
        default: self = .unknown(status: status)
        }
    }
}

/// What became of a `test_push`. Decode-only, like every reply; `accepted`
/// claims exactly what Apple's 200 proves — accepted for delivery, with the
/// banner as the device's own final word. An unknown status stays inert.
public enum TestPushResult: Decodable, Sendable, Hashable {
    case accepted(apnsID: String?)
    case pushUnconfigured
    case notPairedDevice
    case noRegisteredToken
    /// The relay refused the daemon's bearer for this token — expired, revoked,
    /// below the generation floor, or bound to a different token. The token
    /// itself is intact; the phone must re-enroll to mint a fresh credential.
    /// Distinct from `noRegisteredToken`, which means the Mac holds no token at
    /// all. Minor 14.
    case credentialInvalid
    case rateLimited(retryAfterSecs: UInt32)
    case failed(reason: String)
    case unknown(status: String)

    private enum CodingKeys: String, CodingKey {
        case status
        case apnsID = "apns_id"
        case retryAfterSecs = "retry_after_secs"
        case reason
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let status = try c.decode(String.self, forKey: .status)
        switch status {
        case "accepted":
            self = .accepted(apnsID: try c.decodeIfPresent(String.self, forKey: .apnsID))
        case "push_unconfigured": self = .pushUnconfigured
        case "not_paired_device": self = .notPairedDevice
        case "no_registered_token": self = .noRegisteredToken
        case "credential_invalid": self = .credentialInvalid
        case "rate_limited":
            self = .rateLimited(
                retryAfterSecs: try c.decodeIfPresent(UInt32.self, forKey: .retryAfterSecs) ?? 30)
        case "failed":
            self = .failed(
                reason: try c.decodeIfPresent(String.self, forKey: .reason)
                    ?? "\(HostDevice.current.computer("The computer")) could not send the test.")
        default: self = .unknown(status: status)
        }
    }
}

/// A Claude run's own slash commands, as the run reported them.
public enum CommandCatalogResult: Sendable, Hashable {
    /// The run's own inventory — names without the leading slash, exactly as
    /// it reported them. `probedAt` is when the run reported that list; a
    /// cache hit keeps the original stamp because the age of a fact is part
    /// of the fact.
    case available(commands: [String], claudeVersion: String?, probedAt: String)
    /// A complete answer, not an error: the phone falls back to its
    /// conservative static policy, never to guessing.
    case unavailable(reason: String)
}

extension CommandCatalogResult: Codable {
    private enum CodingKeys: String, CodingKey {
        case status, commands, reason
        case claudeVersion = "claude_version"
        case probedAt = "probed_at"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .status) {
        case "available":
            self = .available(
                commands: try c.decode([String].self, forKey: .commands),
                claudeVersion: try c.decodeIfPresent(String.self, forKey: .claudeVersion),
                probedAt: try c.decode(String.self, forKey: .probedAt))
        case "unavailable":
            self = .unavailable(reason: try c.decode(String.self, forKey: .reason))
        case let other:
            self = .unavailable(reason: "unrecognised catalog status: \(other)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .available(let commands, let claudeVersion, let probedAt):
            try c.encode("available", forKey: .status)
            try c.encode(commands, forKey: .commands)
            try c.encodeIfPresent(claudeVersion, forKey: .claudeVersion)
            try c.encode(probedAt, forKey: .probedAt)
        case .unavailable(let reason):
            try c.encode("unavailable", forKey: .status)
            try c.encode(reason, forKey: .reason)
        }
    }
}

public enum ServerMessage: Sendable {
    case helloAck(HelloAck)
    case sessions([SessionSummary])
    /// The run `sessionUID`'s title an AI wrote from its first message (minor 78), in place of that message's first
    /// line; the next list says it too.
    case sessionTitle(sessionUID: String, title: String)
    case event(Event)
    /// The end of one `history` page, after its events (minor 23). `sessionID`
    /// and `requestID` are echoed as the phone sent them. `firstSeq` is the
    /// lowest seq the page sent, or `beforeSeq` when it sent none; `error` says
    /// why a page is incomplete, and such a page may have sent some events first.
    case historyEnd(
        sessionID: String, requestID: String, beforeSeq: UInt64, firstSeq: UInt64, error: String?)
    case answerResult(requestID: String, result: AnswerResult)
    case sendTextResult(sessionID: String, result: SendTextResult)
    case commandCatalog(sessionID: String, result: CommandCatalogResult)
    case deleteSessionResult(sessionUID: String, result: DeleteSessionResult)
    case testPushResult(requestID: String, result: TestPushResult)
    case diff(SessionDiff)
    /// The answer to `getRunGit`.
    case runGit(RunGitReply)
    /// The answer to `getConflicts`.
    case conflicts(ConflictsReply)
    /// The answer to `getConflict`.
    case conflict(ConflictReply)
    /// The answer to one `interrupt`. `sessionID` and `requestID` are echoed
    /// back as the phone sent them, so correlation is exact-string on the id
    /// this end minted.
    case interruptResult(sessionID: String, requestID: String, result: InterruptResult)
    /// The answer to a `commit` (`git_action`), by its request.
    case gitActionResult(requestID: String, sessionUID: String, result: GitActionResult)
    /// The answer to one `compose`, same correlation.
    case composeResult(sessionID: String, requestID: String, result: ComposeResult)
    /// The answer to one `put_file` chunk, by its upload.
    case putFileResult(uploadID: String, result: PutFileResult)
    /// A `terminal_open` took the run's shell: `inputCredit` is what may be sent before credit comes back, `folder` the
    /// shell's folder, `replayEnd` the offset up to which output is replayed (a view sends no answer of its own to it).
    case terminalOpened(attachmentID: String, inputCredit: Int, maxChunkBytes: Int, folder: String, replayEnd: UInt64)
    /// The shell's output, decoded; `reset` clears the screen first; `offset` is where this chunk ends.
    case terminalOutput(attachmentID: String, data: Data, reset: Bool, offset: UInt64)
    /// `bytes` of this end's input were written to the shell.
    case terminalCredit(attachmentID: String, bytes: Int)
    /// The attachment is over: `exited`, `run_ended`, `stopping`, `superseded`, `not_live`, `not_ready`,
    /// `unavailable`, `slow_consumer`, `not_authorised` or `protocol_error`.
    case terminalClosed(attachmentID: String, reason: String)
    case settingResult(sessionID: String, requestID: String, result: SettingResult)
    /// The answer to `list_projects`: most recent first, and which agents the
    /// computer has.
    case projects(projects: [StartProject], agents: [StartAgentStatus])
    case startSessionResult(requestID: String, outcome: StartOutcome)
    /// The answer to `list_folder_trust`, `set_folder_trust` and
    /// `forget_folder_trust`: every answer the computer keeps, newest first, once
    /// the request's change is made.
    case folderTrust(requestID: String, folders: [FolderAnswer])
    /// Every account and the one each agent's starts use: the answer to an accounts request once its change is made,
    /// naming it; or, with no `requestID`, pushed whenever the list changes on the computer. The latest is kept.
    case accounts(requestID: String?, book: AccountBook)
    /// A refused `list_accounts`, `add_account` or `activate_account`, naming the request: nothing changed. `code` is
    /// `bad_request` or `accounts_unavailable`; `message` says why, in the computer's words.
    case accountLoginStarted(requestID: String, link: URL, needsCode: Bool, hint: String, userCode: String?)
    case accountsRefused(requestID: String, code: String, message: String)
    /// The answer to `get_project_git`: nil when the folder is not a repository.
    case projectGit(path: String, git: StartGit?)
    /// The answer to `list_folder`.
    case folderListing(requestID: String, listing: StartFolderListing)
    /// The answer to `create_folder`: nil once made, else the computer's own
    /// words.
    case createFolderResult(requestID: String, refusal: String?)
    /// The answer to `get_machine_stats`.
    case machineStats(MachineStats)
    /// The answer to `get_github_account` (minor 90).
    case githubAccount(requestID: String, account: GitHubAccount)
    /// The daemon's list of the owner's other computers, after `hello_ack` and
    /// whenever it changes.
    case peers(PeerDirectory)
    /// The answer to `rewind` (minor 77).
    case rewindResult(sessionID: String, requestID: String, result: RewindResult)
    /// The answer to `preview_handoff`, `confirm_handoff` and `cancel_handoff` (minor 89).
    case handoffResult(sessionID: String, requestID: String, result: HandoffResult)
    /// Where a move stands (minor 94), the answer to every move message and told at each stage of a running one.
    case moveState(MoveState)
    /// The sandboxes the device that answered a `sessions_start` card is to make (minor 100), one per row that names a
    /// place, each child's move claimed at home already.
    case startedChildren(requestID: String, children: [StartedChild])
    /// Where a sandbox's sign-in stands (minor 96), pushed to every device as it changes.
    case sandboxSignIn(SandboxSignInState)
    case error(code: String, message: String)
    case pong
    /// A message type this build does not know. Kept rather than thrown away so
    /// the connection survives a daemon that is ahead of the app.
    case unknown(type: String)
}

extension ServerMessage: Decodable {
    private enum CodingKeys: String, CodingKey {
        case type
        case protocolVersion = "protocol_version"
        case link, hint
        case userCode = "user_code"
        case needsCode = "needs_code"
        case factsRetryAfterMS = "facts_retry_after_ms"
        case signedInAccountID = "signed_in_account_id"
        case serverTime = "server_time"
        case capabilities
        case protocolMinor = "protocol_minor"
        case deviceToken = "device_token"
        case deviceID = "device_id"
        case sessionUID = "session_uid"
        case deviceName = "device_name"
        case pushEnvironment = "push_environment"
        case machineName = "machine_name"
        case machineOS = "machine_os"
        case machineID = "machine_id"
        case machineHome = "machine_home"
        case sessions
        case title
        case event
        case requestID = "request_id"
        case sessionID = "session_id"
        case result
        case code
        case message
        case beforeSeq = "before_seq"
        case firstSeq = "first_seq"
        case error
        case projects
        case agents
        case path
        case git
        case folders
        case truncated
        case accounts
        case active
        case uploadID = "upload_id"
        case settings
        case attachmentID = "attachment_id"
        case inputCredit = "input_credit"
        case maxChunkBytes = "max_chunk_bytes"
        case folder
        case replayEnd = "replay_end"
        case data
        case reset
        case offset
        case bytes
        case reason
        case note
        case conflicts
        case hunks
        case moveID = "move_id"
        case hunksComplete = "hunks_complete"
        case gh, login
        case children
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .type) {
        case "hello_ack":
            self = .helloAck(
                HelloAck(
                    protocolVersion: try c.decode(UInt32.self, forKey: .protocolVersion),
                    protocolMinor: try c.decodeIfPresent(UInt32.self, forKey: .protocolMinor) ?? 0,
                    serverTime: try c.decodeIfPresent(String.self, forKey: .serverTime) ?? "",
                    capabilities: try c.decodeIfPresent(Capabilities.self, forKey: .capabilities)
                        ?? Capabilities(),
                    deviceToken: try c.decodeIfPresent(String.self, forKey: .deviceToken),
                    deviceID: try c.decodeIfPresent(String.self, forKey: .deviceID),
                    deviceName: try c.decodeIfPresent(String.self, forKey: .deviceName),
                    pushEnvironment: try c.decodeIfPresent(String.self, forKey: .pushEnvironment),
                    machineName: try c.decodeIfPresent(String.self, forKey: .machineName),
                    machineOS: try c.decodeIfPresent(String.self, forKey: .machineOS),
                    machineID: try c.decodeIfPresent(String.self, forKey: .machineID),
                    machineHome: try c.decodeIfPresent(String.self, forKey: .machineHome)))
        case "diff":
            self = .diff(try SessionDiff(from: decoder))
        case "run_git":
            self = .runGit(
                RunGitReply(
                    sessionID: try c.decode(String.self, forKey: .sessionID),
                    git: try c.decodeIfPresent(RunGit.self, forKey: .git),
                    note: try c.decodeIfPresent(String.self, forKey: .note)))
        case "conflicts":
            self = .conflicts(
                ConflictsReply(
                    sessionID: try c.decode(String.self, forKey: .sessionID),
                    conflicts: try c.decodeIfPresent(RunConflicts.self, forKey: .conflicts),
                    note: try c.decodeIfPresent(String.self, forKey: .note)))
        case "conflict":
            self = .conflict(
                ConflictReply(
                    sessionID: try c.decode(String.self, forKey: .sessionID),
                    path: try c.decode(String.self, forKey: .path),
                    hunks: try c.decodeIfPresent([ConflictHunk].self, forKey: .hunks),
                    hunksComplete: try c.decodeIfPresent(Bool.self, forKey: .hunksComplete) ?? false,
                    note: try c.decodeIfPresent(String.self, forKey: .note)))
        case "sessions":
            self = .sessions(try c.decode([SessionSummary].self, forKey: .sessions))
        case "session_title":
            self = .sessionTitle(
                sessionUID: try c.decode(String.self, forKey: .sessionUID),
                title: try c.decode(String.self, forKey: .title))
        case "event":
            self = .event(try c.decode(Event.self, forKey: .event))
        case "history_end":
            self = .historyEnd(
                sessionID: try c.decode(String.self, forKey: .sessionID),
                requestID: try c.decode(String.self, forKey: .requestID),
                beforeSeq: try c.decode(UInt64.self, forKey: .beforeSeq),
                firstSeq: try c.decode(UInt64.self, forKey: .firstSeq),
                error: try c.decodeIfPresent(String.self, forKey: .error))
        case "answer_result":
            self = .answerResult(
                requestID: try c.decode(String.self, forKey: .requestID),
                result: try c.decode(AnswerResult.self, forKey: .result))
        case "send_text_result":
            self = .sendTextResult(
                sessionID: try c.decode(String.self, forKey: .sessionID),
                result: try c.decode(SendTextResult.self, forKey: .result))
        case "test_push_result":
            self = .testPushResult(
                requestID: try c.decode(String.self, forKey: .requestID),
                result: try c.decode(TestPushResult.self, forKey: .result))
        case "delete_session_result":
            self = .deleteSessionResult(
                sessionUID: try c.decode(String.self, forKey: .sessionUID),
                result: try c.decode(DeleteSessionResult.self, forKey: .result))
        case "command_catalog":
            self = .commandCatalog(
                sessionID: try c.decode(String.self, forKey: .sessionID),
                result: try c.decode(CommandCatalogResult.self, forKey: .result))
        case "error":
            self = .error(
                code: try c.decode(String.self, forKey: .code),
                message: try c.decode(String.self, forKey: .message))
        case "interrupt_result":
            self = .interruptResult(
                sessionID: try c.decode(String.self, forKey: .sessionID),
                requestID: try c.decode(String.self, forKey: .requestID),
                result: try c.decode(InterruptResult.self, forKey: .result))
        case "terminal_opened":
            self = .terminalOpened(
                attachmentID: try c.decode(String.self, forKey: .attachmentID),
                inputCredit: try c.decode(Int.self, forKey: .inputCredit),
                maxChunkBytes: try c.decode(Int.self, forKey: .maxChunkBytes),
                folder: try c.decode(String.self, forKey: .folder),
                replayEnd: try c.decode(UInt64.self, forKey: .replayEnd))
        case "terminal_output":
            guard let data = Data(base64Encoded: try c.decode(String.self, forKey: .data)) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .data, in: c, debugDescription: "terminal output is not base64")
            }
            self = .terminalOutput(
                attachmentID: try c.decode(String.self, forKey: .attachmentID),
                data: data,
                reset: try c.decodeIfPresent(Bool.self, forKey: .reset) ?? false,
                offset: try c.decode(UInt64.self, forKey: .offset))
        case "terminal_credit":
            self = .terminalCredit(
                attachmentID: try c.decode(String.self, forKey: .attachmentID),
                bytes: try c.decode(Int.self, forKey: .bytes))
        case "terminal_closed":
            self = .terminalClosed(
                attachmentID: try c.decode(String.self, forKey: .attachmentID),
                reason: try c.decode(String.self, forKey: .reason))
        case "put_file_result":
            self = .putFileResult(
                uploadID: try c.decode(String.self, forKey: .uploadID),
                result: try c.decode(PutFileResult.self, forKey: .result))
        case "git_action_result":
            self = .gitActionResult(
                requestID: try c.decode(String.self, forKey: .requestID),
                sessionUID: try c.decode(String.self, forKey: .sessionUID),
                result: try c.decode(GitActionResult.self, forKey: .result))
        case "compose_result":
            self = .composeResult(
                sessionID: try c.decode(String.self, forKey: .sessionID),
                requestID: try c.decode(String.self, forKey: .requestID),
                result: try c.decode(ComposeResult.self, forKey: .result))
        case "setting_result":
            self = .settingResult(
                sessionID: try c.decode(String.self, forKey: .sessionID),
                requestID: try c.decode(String.self, forKey: .requestID),
                result: try c.decode(SettingResult.self, forKey: .result))
        case "projects":
            self = .projects(
                projects: try c.decode([StartProject].self, forKey: .projects),
                // An agent this build has never heard of cannot be offered.
                agents: try c.decode([StartAgentStatus.Wire].self, forKey: .agents)
                    .compactMap(\.status))
        case "start_session_result":
            self = .startSessionResult(
                requestID: try c.decode(String.self, forKey: .requestID),
                outcome: try c.decode(StartOutcome.self, forKey: .result))
        case "folder_trust":
            self = .folderTrust(
                requestID: try c.decode(String.self, forKey: .requestID),
                folders: try c.decode([FolderAnswer].self, forKey: .folders))
        case "account_login_started":
            self = .accountLoginStarted(requestID: try c.decode(String.self, forKey: .requestID),
                link: try c.decode(URL.self, forKey: .link), needsCode: try c.decode(Bool.self, forKey: .needsCode),
                hint: try c.decode(String.self, forKey: .hint), userCode: try c.decodeIfPresent(String.self, forKey: .userCode))
        case "accounts":
            self = .accounts(
                requestID: try c.decodeIfPresent(String.self, forKey: .requestID),
                book: AccountBook(
                    accounts: try c.decode([AgentAccount].self, forKey: .accounts),
                    active: try c.decode([ActiveAccount].self, forKey: .active),
                    settings: try c.decodeIfPresent([AgentAccountSettings].self, forKey: .settings) ?? [],
                    signedInAccountID: try c.decodeIfPresent(String.self, forKey: .signedInAccountID),
                    factsRetryAfterMS: try c.decodeIfPresent(Int.self, forKey: .factsRetryAfterMS)))
        case "accounts_refused":
            self = .accountsRefused(
                requestID: try c.decode(String.self, forKey: .requestID),
                code: try c.decode(String.self, forKey: .code),
                message: try c.decode(String.self, forKey: .message))
        case "project_git":
            self = .projectGit(
                path: try c.decode(String.self, forKey: .path),
                git: try c.decodeIfPresent(StartGit.self, forKey: .git))
        case "folder_listing":
            self = .folderListing(
                requestID: try c.decode(String.self, forKey: .requestID),
                listing: StartFolderListing(
                    path: try c.decode(String.self, forKey: .path),
                    folders: try c.decodeIfPresent([String].self, forKey: .folders) ?? [],
                    truncated: try c.decodeIfPresent(Bool.self, forKey: .truncated) ?? false,
                    error: try c.decodeIfPresent(String.self, forKey: .error)))
        case "create_folder_result":
            let result = try c.decode(StartCreateFolderResult.self, forKey: .result)
            self = .createFolderResult(
                requestID: try c.decode(String.self, forKey: .requestID),
                refusal: result.status == "created" ? nil : result.detail ?? result.status)
        case "machine_stats":
            self = .machineStats(try MachineStats(from: decoder))
        case "github_account":
            self = .githubAccount(
                requestID: try c.decode(String.self, forKey: .requestID),
                account: GitHubAccount(
                    gh: try c.decode(RunGit.GhState.self, forKey: .gh),
                    login: try c.decodeIfPresent(String.self, forKey: .login)))
        case "peers":
            self = .peers(try PeerDirectory(from: decoder))
        case "rewind_result":
            self = .rewindResult(
                sessionID: try c.decode(String.self, forKey: .sessionID),
                requestID: try c.decode(String.self, forKey: .requestID),
                result: try c.decode(RewindResult.self, forKey: .result))
        case "move_part":
            self = .moveState(MoveState(moveID: try c.decode(String.self, forKey: .moveID), stage: .frozen,
                                        data: try c.decode(String.self, forKey: .data)))
        case "move_state":
            self = .moveState(try MoveState(from: decoder))
        case "started_children":
            self = .startedChildren(
                requestID: try c.decode(String.self, forKey: .requestID),
                children: try c.decode([StartedChild].self, forKey: .children))
        case "sandbox_sign_in":
            self = .sandboxSignIn(try SandboxSignInState(from: decoder))
        case "handoff_result":
            self = .handoffResult(
                sessionID: try c.decode(String.self, forKey: .sessionID),
                requestID: try c.decode(String.self, forKey: .requestID),
                result: try c.decode(HandoffResult.self, forKey: .result))
        case "pong":
            self = .pong
        case let other:
            self = .unknown(type: other)
        }
    }
}

// MARK: - Timestamps

public enum ISO8601 {
    /// The daemon emits RFC3339 UTC with millisecond precision, but a strategy
    /// that assumes fractional seconds fails on a whole-second timestamp, so
    /// both are tried. `ISO8601FormatStyle` is a value type — unlike
    /// `ISO8601DateFormatter` it can be shared across tasks safely.
    private static let withFraction = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let plain = Date.ISO8601FormatStyle()

    public static func parse(_ string: String) -> Date? {
        (try? withFraction.parse(string)) ?? (try? plain.parse(string))
    }
}
