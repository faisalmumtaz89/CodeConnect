import Foundation
import Network
import os
import Observation

public enum ConnectionError: LocalizedError, Sendable {
    case notConnected
    case timedOut
    case unauthorized
    /// A pairing code the daemon would not accept.
    ///
    /// Separate from `unauthorized` only for its noun. The daemon deliberately
    /// collapses "unknown", "expired" and "already used" into one opaque refusal —
    /// telling an unauthenticated caller which applies would be a free oracle — so
    /// this cannot say *why*, and must not pretend to. What it can do is name the
    /// thing the reader is holding, which is a code, not a token.
    case rejectedPairingCode
    /// A hello with no credential that the daemon would not let in: this device
    /// is not on its owner's Tailscale user, or that computer is tagged, or it
    /// has blocked this device. Only its code adds it.
    case notAdmitted
    /// The daemon speaks a protocol this app does not. Terminal: retrying cannot
    /// change it, and the fix is at the Mac.
    case incompatible(String)
    /// This device's token names a pairing the computer has blocked. The token is
    /// kept, so this is NOT terminal for a saved-token dial: the app waits and
    /// reconnects the moment the computer allows it again, with no new code.
    case revoked
    case invalidEndpoint
    case server(code: String, message: String)
    case transport(String)
    /// DNS could not resolve the daemon's name — classified at the throw site
    /// because both transport wrappers otherwise reduce a `URLError` to its
    /// sentence, and the sentence cannot be matched honestly.
    case hostUnresolvable
    /// **The frame left and no reply ever arrived.**
    ///
    /// Its own case because the alternative is a lie: every other failure here
    /// means the request did not happen, and this one means nobody knows. A
    /// caller that collapses the two tells the reader "nothing was sent" about
    /// a mutation that may well have landed — which for `compose` is the one
    /// thing that cannot be taken back.
    ///
    /// Raised for a request timeout and for a socket that died with requests in
    /// flight. The second is deliberately conservative: a waiter is registered
    /// *before* its send, so when the socket dies the app genuinely cannot tell
    /// whether the bytes left — and "may have been sent" is the only honest
    /// reading of that.
    case sentButUnanswered

    public var errorDescription: String? {
        switch self {
        case .notConnected: return "Not connected to \(HostDevice.current.pairingComputer("your computer"))"
        case .timedOut: return "\(HostDevice.current.pairingComputer("Your computer")) didn’t answer in time"
        case .unauthorized: return "\(HostDevice.current.pairingComputer("Your computer")) didn’t accept this code."
        case .rejectedPairingCode:
            return
                "\(HostDevice.current.pairingComputer("The computer")) rejected this pairing code. It may have expired, already been used, or been mistyped. \(HostDevice.current.codeAgain)"
        case .notAdmitted: return HostDevice.current.addWithCode
        case .incompatible(let detail): return detail
        case .revoked:
            return
                "\(HostDevice.current.pairingComputer("This computer")) has blocked this device. It reconnects when the computer allows it again."
        case .invalidEndpoint: return "That address could not be turned into a URL"
        case .server(let code, let message): return "\(message) (\(code))"
        case .transport(let message): return message
        case .hostUnresolvable: return "\(HostDevice.current.pairingComputer("Your computer"))’s address can’t be found"
        case .sentButUnanswered:
            return "This left the \(HostDevice.current.noun) and \(HostDevice.current.computer("the computer")) never answered."
        }
    }
}

/// Which refusal ended the dialling for good, because each has its own cure: a credential, a pairing code or an
/// admission refused is cured by pairing again with a code; a different version only by updating CodeConnect.
public enum ConnectionRefusal: Sendable, Equatable {
    /// The computer did not accept this device's credential.
    case credential
    /// The computer did not accept the pairing code.
    case pairingCode
    /// The computer would not let this device in without a code.
    case notAdmitted
    /// The computer speaks a different protocol major: one side runs another version of CodeConnect.
    case differentVersion

    init?(_ error: ConnectionError) {
        switch error {
        case .unauthorized: self = .credential
        case .rejectedPairingCode: self = .pairingCode
        case .notAdmitted: self = .notAdmitted
        case .incompatible: self = .differentVersion
        default: return nil
        }
    }
}

/// One WebSocket to one `ccd`, kept alive across drops.
///
/// The state machine is deliberately visible: every screen renders link health
/// from `phase` and `lastContactAt` rather than inferring liveness from the
/// existence of a socket, which is the mistake this exists to prevent.
@MainActor
@Observable
public final class DaemonConnection {
    public enum Phase: Equatable, Sendable {
        case idle
        case connecting
        case connected(since: Date)
        /// Backing off after a drop. Recoverable without the user doing anything.
        case waiting(until: Date, reason: String)
        /// Needs the user: a rejected token will be rejected again forever.
        case failed(reason: String)

        public var isConnected: Bool {
            if case .connected = self { return true }
            return false
        }
    }

    // MARK: Observable state

    public private(set) var phase: Phase = .idle {
        didSet {
            // Maintained here rather than at any caller, so every present and
            // future writer of `phase` keeps it true by construction. The
            // earliest entry into `.connecting` is kept: re-entering while
            // already dialling is the same attempt, not a fresh grace.
            // A refusal belongs to the failed phase that it ended in; no other phase has one.
            if case .failed = phase {} else { refusal = nil }
            switch phase {
            case .connecting: connectingSince = connectingSince ?? Date()
            default: connectingSince = nil
            }
        }
    }
    /// When the current dial attempt began, or nil when not dialling. The
    /// banners' grace clock: a banner that flashes during the seconds an
    /// ordinary connect is allowed to take is noise, and this is the fact that
    /// says those seconds are still running.
    public private(set) var connectingSince: Date?
    public private(set) var capabilities: Capabilities?
    /// The `hello_ack` this connection got, or nil before the handshake.
    public private(set) var helloAck: HelloAck?
    /// Everything the app needs to know about which daemon build this is.
    public var profile: DaemonProfile {
        guard let helloAck else { return .unknown }
        return DaemonProfile(
            protocolVersion: helloAck.protocolVersion,
            protocolMinor: helloAck.protocolMinor,
            capabilities: helloAck.capabilities,
            deviceName: helloAck.deviceName,
            machineName: helloAck.machineName,
            machineOS: helloAck.machineOS)
    }
    /// When a frame last arrived from the daemon. The only honest basis for a
    /// freshness claim — a socket that is open but silent is not fresh.
    ///
    /// **Written at most once a second**, by `noteContact`. This is observable
    /// state on an `@Observable` class that every mounted Fleet row reads, and
    /// a replay puts hundreds of frames on this connection in a burst — so
    /// writing it per frame invalidated the whole fleet for each one. Nothing
    /// is lost: every surface renders it as an age in whole seconds, and a stamp
    /// that is under a second old is one that would print the same string.
    public private(set) var lastContactAt: Date?
    public private(set) var serverTime: String?
    public private(set) var reconnectCount = 0
    public private(set) var lastErrorMessage: String?
    /// When `lastErrorMessage` was set. A request that times out *after* the
    /// daemon complained about something can quote the complaint instead of
    /// guessing — without ever routing an uncorrelated frame to a waiter.
    public private(set) var lastErrorAt: Date?
    /// The last complaint that **the daemon** put on the wire, kept apart from
    /// `lastErrorMessage`.
    ///
    /// The two are not the same thing and treating them as one is how the diff
    /// sheet came to print `Connecting to the daemon…` under the words *the
    /// daemon's own reason follows, verbatim*. `lastErrorMessage` also carries
    /// the app's own account of a frame it could not read, which is true, and
    /// is not a quotation. Only an `error` frame lands here, so only this may
    /// be shown as something the Mac said.
    private(set) var lastDaemonErrorMessage: String?
    private(set) var lastDaemonErrorAt: Date?
    /// **A message from the Mac this build could not read** — a frame type it
    /// has never heard of, or one whose bytes would not decode.
    ///
    /// Kept apart from `lastErrorMessage` because it is neither a link failure
    /// nor the daemon complaining: the connection is healthy and the Mac is
    /// working. It is the app that is behind, and the only honest thing to say
    /// is so, with the type named — swallowing it (`case .unknown: break`) is
    /// what made "the phone silently ignores half of what a newer Mac says" a
    /// state nobody could observe from the outside.
    public private(set) var unreadableFrame: String?
    private(set) var unreadableFrameAt: Date?
    /// Increments on every successful handshake. Work started for one
    /// connection must not be applied after a later one has replaced it.
    public private(set) var generation = 0

    /// Delivered on the main actor, in arrival order.
    public var onMessage: ((ServerMessage) -> Void)?
    /// Fired after every successful `hello_ack`, which is where subscriptions
    /// must be re-established.
    public var onConnected: (() -> Void)?
    /// Fired when a `hello_ack` carries a device token — the durable credential
    /// a pairing code is exchanged for. Exactly once per successful pairing.
    public var onDeviceToken: ((String) -> Void)?
    /// Fired when a `hello_ack` arrives over TLS on a pairing that was not yet
    /// stored as TLS, so the pairing can remember it.
    public var onTransportSettled: (() -> Void)?
    /// Fired when a connection that was up goes down, so what was read over it
    /// stops being shown as current.
    public var onDisconnected: (() -> Void)?

    /// Whether the *current* attempt is `wss://`. Reported, never assumed: the
    /// pairing can still be probing TLS before it is required.
    public private(set) var usingTLS = false

    /// Why the last dial of this `start` failed, typed — the stable fact the
    /// banner renders while retries cycle underneath it. Set by `supervise`,
    /// cleared on `start`, `stop` and a successful `hello_ack`, and it names
    /// its host so a stale classification can never dress a replacement
    /// endpoint.
    ///
    /// **It carries no message.** The banner says each case in the app's own
    /// words; the system's text for a failure ("Socket is not connected", "The
    /// request timed out.") stays in `lastErrorMessage`, for Link health's Last
    /// error row.
    public enum DialFailure: Equatable, Sendable {
        /// DNS cannot resolve the daemon's name. On a `*.ts.net` pairing this
        /// almost always means Tailscale is off on this phone — but it is
        /// recovery guidance, not an observed fact, and the copy built from it
        /// must not claim more than DNS reported.
        case hostUnresolvable(host: String)
        /// A link that was up dropped after hearing nothing for
        /// `silenceDeadline`: the computer went quiet, whichever side ended it.
        case quiet
        /// Any other failure: the computer could not be reached.
        case unreachable
        /// The computer has blocked this device — it answered "revoked" at the handshake.
        /// The app keeps its pairing and reconnects the moment it is allowed again.
        case blocked
        /// The computer speaks a different protocol major. Each computer updates itself (and the Mac app does too),
        /// so the app keeps asking until the two speak the same one again.
        case differentVersion
    }
    public private(set) var dialFailure: DialFailure?

    /// Which refusal the failed phase ended in, or nil: in any other phase, and for a failure no refusal caused (an
    /// address that is not one, a pairing that never reached the computer).
    public private(set) var refusal: ConnectionRefusal?
    /// Whether this `start` has already completed at least one failed dial —
    /// what separates the launch dial (whose quiet grace is earned) from a
    /// redial (whose blank-out was the flicker).
    public private(set) var isRedial = false

    // MARK: Private

    private var endpoint: DaemonEndpoint?

    /// One decoder and one encoder for the life of the connection.
    ///
    /// Both are stateless configuration objects and this class is `@MainActor`,
    /// so there is exactly one caller of each. Building a fresh pair per frame
    /// was allocation on the hottest path this app has: a replay is hundreds of
    /// frames in a burst through the decoder.
    private let decoder = JSONDecoder()
    private let encoder = JSONEncoder()

    public init() {}

    /// Record that a frame arrived, at the resolution anything renders it.
    ///
    /// The write is skipped while the stored stamp is under a second old. It is
    /// not a sampling *of* the fact — every frame really does refresh the link —
    /// it is a sampling of the write, because the write is what invalidates
    /// every observer of this object.
    private func noteContact() {
        let now = Date()
        if let lastContactAt, now.timeIntervalSince(lastContactAt) < Self.contactStampInterval {
            return
        }
        lastContactAt = now
    }

    private static let contactStampInterval: TimeInterval = 1

    /// Whether this connection still holds a credential that can only be spent
    /// once. False from the moment a pairing exchange has upgraded it to the
    /// durable token, which is the invariant `PairingUpgradeTests` pins.
    var holdsPairingCode: Bool { endpoint?.isPairingCode ?? false }
    /// True while this dial serves a pairing exchange someone is watching —
    /// set at `start` from the credential (a pairing code always is) or the
    /// caller (a token typed at the pairing screen), and cleared by the
    /// `hello_ack`, which is the exchange's verdict. Bounds the retry run so
    /// the pairing screen gets an answer instead of an endless ring, without
    /// outliving the exchange: once the daemon has answered, this is a paired
    /// link and its reconnects get the durable token's endless patience.
    private var dialIsForPairing = false
    /// True while the ladder is trying the scheme the pairing does *not* prefer.
    private var schemeAlternate = false
    private var supervisor: Task<Void, Never>?
    private var socket: URLSessionWebSocketTask?
    private var wakeTask: Task<Void, Never>?
    private var session: URLSession?

    /// A pending reply, tagged so a timeout can only ever cancel *its own*
    /// request. Without the ticket, answering the same `request_id` twice — the
    /// duplicate-answer path the ledger exists for — would let the first
    /// request's expired timer cancel the second.
    ///
    /// `continuation` becomes nil when the request is abandoned (timed out or
    /// failed to send) while its reply may still be in flight. The entry stays
    /// in the queue as a tombstone so the late reply is *consumed and dropped*
    /// rather than handed to the next request for the same key. Replies carry no
    /// ticket on the wire (`send_text_result` is keyed only by session), so
    /// position is the only correlation available and it
    /// has to be kept exact.
    private struct Waiter<T> {
        let ticket: UInt64
        /// For session-scoped mutations (such as rewind), the exact `session_id` the
        /// request was sent for. Preserved on tombstones so late or spoofed cross-session
        /// replies never consume a tombstone or settle a retried waiter.
        let expectedSession: String?
        var continuation: CheckedContinuation<T, Error>?
    }

    private var answerWaiters: [String: [Waiter<AnswerResult>]] = [:]
    private var sendTextWaiters: [String: [Waiter<SendTextResult>]] = [:]
    private var catalogWaiters: [String: [Waiter<CommandCatalogResult>]] = [:]
    private var deleteWaiters: [String: [Waiter<DeleteSessionResult>]] = [:]
    private var testPushWaiters: [String: [Waiter<TestPushResult>]] = [:]
    private var folderTrustWaiters: [String: [Waiter<[FolderAnswer]>]] = [:]
    private var githubAccountWaiters: [String: [Waiter<GitHubAccount>]] = [:]
    private var logins: [String: AsyncThrowingStream<AccountLoginEvent, Error>.Continuation] = [:]
    private var accountsWaiters: [String: [Waiter<AccountBook>]] = [:]
    private var diffWaiters: [String: [Waiter<SessionDiff>]] = [:]
    private var runGitWaiters: [String: [Waiter<RunGitReply>]] = [:]
    private var conflictsWaiters: [String: [Waiter<ConflictsReply>]] = [:]
    private var conflictWaiters: [String: [Waiter<ConflictReply>]] = [:]
    private var gitActionWaiters: [String: [Waiter<GitActionResult>]] = [:]
    /// Keyed by the phone's own `request_id`, not by session: the reply echoes
    /// it back, and a phone may hold a stop and a message in flight on one run.
    private var interruptWaiters: [String: [Waiter<InterruptResult>]] = [:]
    private var composeWaiters: [String: [Waiter<ComposeResult>]] = [:]
    private var putFileWaiters: [String: [Waiter<PutFileResult>]] = [:]
    private var settingWaiters: [String: [Waiter<SettingResult>]] = [:]
    private var rewindWaiters: [String: [Waiter<RewindResult>]] = [:]
    private var handoffWaiters: [String: [Waiter<HandoffResult>]] = [:]
    private var moveWaiters: [String: [Waiter<MoveState>]] = [:]
    /// The moves whose `run_move` is waited on: their answer is the stage the move ends at, not the stages on the way.
    private var movesRunning: Set<String> = []
    /// Which session each in-flight mutation was sent for, so the echoed
    /// `session_id` on its result can be checked rather than trusted.
    private var mutationSessions: [String: String] = [:]
    private var nextTicket: UInt64 = 0

    /// Comfortably inside the 30s URLSession idle window, so an idle link still
    /// produces traffic — and a fresh `lastContactAt` — every few seconds.
    private static let pingInterval: Duration = .seconds(10)
    private static let requestTimeout: Duration = .seconds(20)
    /// A rewind can stop and relaunch an agent's host before it answers.
    private static let rewindTimeout: Duration = .seconds(90)
    /// A summary is made and answered within this, and a message whose sandbox first installs the agent's version.
    static var handoffTimeout: Duration = .seconds(100)
    /// How long a commit is waited for: the computer gives staging and the commit 120 s each, for the repository's
    /// hooks, then names and counts it.
    static let commitTimeout: Duration = .seconds(300)
    /// A read of a run's repository waits its turn behind a commit on a computer that commits, so it is waited for as
    /// long.
    var repositoryReadTimeout: Duration { capabilities?.commitsChanges == true ? Self.commitTimeout : Self.requestTimeout }
    /// How long a handshaken link may go without a single frame before it is
    /// declared dead and dialled again: the 20s request wait plus one ping.
    ///
    /// A live daemon answers every ping with a pong, but it handles a link's
    /// requests one at a time, so a slow answer holds the pong back. Its own
    /// budgets keep ordinary answers inside the app's 20s wait; one slower
    /// than that has already failed here, so dropping its link loses nothing
    /// more. A network that vanished leaves a socket that accepts writes and
    /// delivers nothing, which only this silence reveals.
    nonisolated static let silenceDeadline: TimeInterval = 30
    /// Comfortably longer than the daemon's own 10s handshake window.
    private static let handshakeTimeout: Duration = .seconds(15)
    nonisolated private static let maxBackoff: Double = 30

    @ObservationIgnored var workspaceStatus: () -> FleetStatus? = { nil }
    func workspaceBusy() -> Bool { workspaceStatus() == .running }
    /// The way to the sandbox a message's turn works in, whose agent runs on a computer. Asked before each message, it
    /// tells the sandbox a turn starts, as `send` does where the agent runs there.
    func workspaceReach() async throws -> SandboxReach {
        try await wakeSandboxIfPaused()
        guard let sandbox, let box = sandbox.box, !sandboxAtCap, phase.isConnected else { throw ConnectionError.notConnected }
        if let socket { try? await sandbox.refresh(socket, starting: false, startsTurn: true, renew: false) }
        return SandboxReach(address: box.address, headers: box.headers, secret: sandbox.record.secret)
    }

    private var sandbox: SandboxLink?
    public private(set) var sandboxPaused = false
    /// The paused sandbox is being woken, by a reply or Try Again, and has not answered yet.
    public private(set) var sandboxWaking = false
    /// The provider's monthly cap is reached: the sandbox is paused and not woken until it is raised.
    public private(set) var sandboxAtCap = false
    /// When the sandbox was paused for being quiet (not at the cap), by this device or, as its record says, another;
    /// nil otherwise and once it is woken.
    public private(set) var sandboxQuietAt: Date?
    public private(set) var sandboxHours = 0.0
    /// Where the sandbox's sign-in stands (minor 96): the latest `sandbox_sign_in` frame, every device told alike. Held
    /// in memory only, never cached or kept, and dropped with the connection.
    public private(set) var sandboxSignIn: SandboxSignInState?
    /// The sandboxes this device is to make for the `sessions_start` cards it answered (minor 100), by the card's
    /// request id: the latest `started_children` frame of each. Held in memory only, and dropped with the connection.
    public private(set) var startedChildren: [String: [StartedChild]] = [:]

    /// A fresh start, or Try Again on a paused session, may wake it. A redial cannot. `attachOnly` says when this device
    /// only attaches to the sandbox's daemon (`SandboxLink.attachOnly`).
    public func startSandbox(_ record: SandboxRecord, client: any SandboxClient,
                             wake: Bool, budget: (() -> SandboxBudget)? = nil, attachOnly: @escaping () -> Bool = { false },
                             keepQuietAt: ((Date?) -> Void)? = nil) {
        stop()
        endpoint = nil
        dialIsForPairing = false
        usingTLS = true
        let link = SandboxLink(
            client: client, record: record, budget: budget ?? { .current(for: record.provider) }, attachOnly: attachOnly,
            keepQuietAt: keepQuietAt)
        sandbox = link
        superviseSandbox(link, wake: wake)
    }

    /// A reply to a paused sandbox wakes it and goes once it is back (minor 97): it is held here, not dropped and not
    /// sent to a connection that is not there, and it leaves once, after the sandbox has answered its hello.
    func wakeSandboxIfPaused() async throws {
        guard sandbox != nil, !phase.isConnected else { return }
        let deadline = ContinuousClock.now + Self.wakeWait
        var woken = false
        while !phase.isConnected {
            // Paused when it is sent, or found paused by the dial under way: woken once; paused again after that, it waits.
            if sandboxPaused {
                guard !woken else { throw ConnectionError.notConnected }
                woken = true
                retrySandbox()
            }
            guard ContinuousClock.now < deadline else { throw ConnectionError.notConnected }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    /// How long a reply waits for the sandbox it woke to answer.
    private static let wakeWait: Duration = .seconds(180)

    /// `provider`'s cap changed: a link paused at the cap is paused only, once its budget has room again, so a reply wakes
    /// it. Nothing is woken here.
    func capChanged(_ provider: SandboxProvider) {
        guard let sandbox, sandbox.record.provider == provider, sandboxPaused, sandboxAtCap,
            sandbox.budget().seconds(cpus: sandbox.record.size.cpus) > 0
        else { return }
        sandboxAtCap = false
    }

    public func retrySandbox() {
        guard let sandbox, sandboxPaused else { return }
        superviseSandbox(sandbox, wake: true)
    }

    private func superviseSandbox(_ link: SandboxLink, wake: Bool) {
        sandboxPaused = false
        sandboxWaking = wake
        sandboxAtCap = false
        if wake { sandboxQuietAt = nil }
        supervisor = Task { [weak self] in
            guard let self else { return }
            var shouldWake = wake
            while !Task.isCancelled {
                phase = .connecting
                do {
                    let url = try await link.open(wake: shouldWake)
                    sandboxWaking = false
                    try Task.checkCancellation()
                    guard let url else {
                        sandboxAtCap = link.atCap
                        sandboxQuietAt = link.atCap ? nil : link.quietAt
                        sandboxPaused = true
                        phase = .idle
                        return
                    }
                    shouldWake = false
                    try await runConnection(url: url, credential: .token(link.token))
                } catch {
                    guard !Task.isCancelled else { return }
                    sandboxWaking = false
                    capabilities = nil
                    helloAck = nil
                    if link.pausing {
                        link.pausing = false
                        sandboxPaused = true
                        phase = .idle
                        return
                    }
                    ledger.failure()
                    let delay = ledger.delay()
                    phase = .waiting(until: Date().addingTimeInterval(delay), reason: error.localizedDescription)
                    await sleepInterruptibly(seconds: delay)
                }
            }
        }
    }

    // MARK: - Lifecycle

    public func start(endpoint: DaemonEndpoint, forPairing: Bool = false) {
        // A repeated start on the current endpoint is a no-op — except when it
        // comes from the pairing screen while the dial is struggling. A pairing
        // may defer to a link that is proven, never to one mid-retry: absorbed
        // there, the patient saved-profile dial keeps running and the pairing
        // screen never gets its verdict. Re-pairing is what people do when the
        // link is already broken, so that collision is the common case.
        if self.endpoint == endpoint, supervisor != nil, !isFailed,
            !forPairing || phase.isConnected
        {
            return
        }
        stop()
        self.endpoint = endpoint
        // A pairing-code dial is a pairing dial no matter who started it: the
        // code is single-use and five-minute-lived, so the bounded verdict below
        // is intrinsic to the credential. A token dial is a pairing dial only
        // when the caller says so — the same token that deserves a bounded
        // answer while someone watches the pairing screen deserves endless
        // patience once it is saved and the Mac is merely asleep.
        if case .pairingCode = endpoint.credential {
            dialIsForPairing = true
        } else {
            dialIsForPairing = forPairing
        }
        schemeAlternate = false
        lastErrorMessage = nil
        lastErrorAt = nil
        dialFailure = nil
        isRedial = false
        ledger.reset()
        supervisor = Task { [weak self] in await self?.supervise() }
        startPathMonitor()
    }

    public func stop() {
        sandbox = nil
        sandboxPaused = false
        sandboxWaking = false
        sandboxAtCap = false
        sandboxQuietAt = nil
        sandboxHours = 0
        supervisor?.cancel()
        supervisor = nil
        wakeTask?.cancel()
        wakeTask = nil
        pathMonitor?.cancel()
        pathMonitor = nil
        dialFailure = nil
        isRedial = false
        ledger.reset()
        closeCurrentSocket()
        failAllWaiters(with: ConnectionError.sentButUnanswered)
        phase = .idle
        capabilities = nil
        helloAck = nil
    }

    /// Called when the app returns to the foreground: waiting out a backoff
    /// while the user is looking at the screen is the wrong trade.
    public func retryNow() {
        // A paused sandbox is woken; one that is not paused is dialled again by its own supervisor.
        if sandbox != nil { return retrySandbox() }
        guard endpoint != nil else { return }
        if isFailed {
            lastErrorMessage = nil
            // A restarted dial keeps its context: a failed pairing dial that the
            // user retries is still a pairing dial, and must stay bounded.
            if let endpoint { start(endpoint: endpoint, forPairing: dialIsForPairing) }
            return
        }
        wakeTask?.cancel()
    }

    private var isFailed: Bool {
        if case .failed = phase { return true }
        return false
    }

    // MARK: - Supervision

    private func supervise() async {
        // Set by a refused token: the next dial alone goes with no credential,
        // and the endpoint keeps its token for every dial after that one.
        var withoutCredential = false
        while !Task.isCancelled {
            guard let endpoint else {
                phase = .failed(reason: ConnectionError.invalidEndpoint.localizedDescription)
                return
            }
            let tls = Self.resolveTLS(for: endpoint, alternate: schemeAlternate)
            guard let url = endpoint.url(useTLS: tls) else {
                phase = .failed(reason: ConnectionError.invalidEndpoint.localizedDescription)
                return
            }
            usingTLS = tls
            let credential = withoutCredential ? HelloCredential.tailnet : endpoint.credential
            withoutCredential = false

            phase = .connecting
            do {
                // Never returns: every end of a dial, a close included, throws.
                try await runConnection(url: url, credential: credential)
            } catch let error as ConnectionError {
                // A dial that had completed its handshake before dying ends
                // the failure run: what follows is a fresh outage, not
                // attempt N+1 of the old one.
                if helloAck != nil { ledger.reset() }
                // Terminal refusals: the same attempt will be refused forever, so
                // backing off would only hide the answer behind a spinner.
                switch error {
                case .unauthorized where !dialIsForPairing:
                    // **A saved token the computer no longer takes** — revoked,
                    // or no longer known — is asked once more with no
                    // credential. The computer may let this device in by its
                    // Tailscale identity and hand it a new token, which
                    // replaces the dead one; if not, that is the refusal, and
                    // the device keeps its token: a computer that allows it
                    // again takes it back as it was at the next try.
                    withoutCredential = true
                    continue
                case .revoked:
                    // Only a saved-token dial reaches `.revoked` (a pairing dial is routed to
                    // `.unauthorized` at the handshake). Keep the token and keep dialling, so
                    // the instant it is allowed again the next dial is admitted — no new code
                    // (the "allow again" promise). A server answer, not a transport failure:
                    // advance the backoff without switching the scheme it answered on.
                    dialFailure = .blocked
                    ledger.serverRefused()
                case .incompatible where !dialIsForPairing:
                    // **A paired computer on another version** is moving to the same one as this device, by itself:
                    // keep asking, backing off as for any refusal, until it answers again.
                    dialFailure = .differentVersion
                    ledger.serverRefused()
                case .unauthorized, .rejectedPairingCode, .notAdmitted, .incompatible:
                    refusal = ConnectionRefusal(error)
                    phase = .failed(reason: error.localizedDescription)
                    return
                case .hostUnresolvable:
                    dialFailure = .hostUnresolvable(host: endpoint.host)
                    ledger.dnsFailure()
                default:
                    dialFailure = Self.dropped(
                        wasUp: helloAck != nil, lastContactAt: lastContactAt, now: Date())
                    ledger.failure()
                }
                lastErrorMessage = error.localizedDescription
            } catch is CancellationError {
                return
            } catch {
                if helloAck != nil { ledger.reset() }
                dialFailure = Self.dropped(
                    wasUp: helloAck != nil, lastContactAt: lastContactAt, now: Date())
                ledger.failure()
                lastErrorMessage = error.localizedDescription
            }
            isRedial = true

            // **A pairing dial is not worth retrying forever.**
            //
            // A *saved* device token is durable: the Mac may be asleep, the
            // tunnel may be down, and backing off until either changes is
            // exactly right. A pairing dial is different — someone is at the
            // pairing screen waiting for a verdict, and `pairingError` reads
            // only `.failed`. Endless `.waiting` therefore showed a progress
            // ring forever: for a code, one that had already expired after five
            // minutes; for a typed token, one that will never reach a daemon
            // that isn't at that address. No error, ever.
            //
            // Until TLS is required, both schemes are tried: the alternation
            // is how a TLS mismatch corrects itself and giving up before it has
            // swapped once would turn a recoverable setup into a dead end.
            if dialIsForPairing, ledger.attempts >= Self.pairingAttemptLimit {
                phase = .failed(
                    reason: Self.pairingUnreachable(host: endpoint.host))
                return
            }

            if Task.isCancelled { return }
            capabilities = nil
            helloAck = nil
            reconnectCount += 1

            // Until TLS is required, two consecutive scheme-eligible failures
            // on one scheme try the other.
            //
            // A daemon that turns TLS on stops speaking `ws://` on that port
            // altogether — nothing arrives to *tell* the app to switch, because
            // the handshake never completes. Guessing from URLSession error
            // codes is guesswork; alternating is not, and it self-corrects in
            // both directions for the price of at most one extra attempt.
            //
            // DNS failures are counted separately: no TCP ever happened, so the
            // scheme is not implicated — alternating on them would both narrate
            // a switch that cannot help and let a stack of stale DNS attempts
            // flip the scheme on the first real failure after DNS recovers.
            if ledger.takeAlternation(), self.endpoint?.useTLS == false {
                schemeAlternate.toggle()
            }

            let delay = ledger.delay()
            phase = .waiting(
                until: Date().addingTimeInterval(delay),
                reason: lastErrorMessage ?? "Reconnecting")
            await sleepInterruptibly(seconds: delay)
        }
    }

    /// How many failed attempts end a pairing exchange.
    ///
    /// Four: enough for a pairing still probing TLS to try both schemes
    /// when the failures are scheme-eligible (DNS failures never advance the
    /// alternation — no TCP happened, so the scheme is not implicated), and
    /// short enough to finish well inside the code's five-minute life so the
    /// reader is told while the code they are holding is still the one that
    /// failed.
    static let pairingAttemptLimit = 4

    /// What a pairing that never reached the computer says: where it looked, and
    /// the two fixes, the commonest first (Tailscale off on this device).
    static func pairingUnreachable(host: String) -> String {
        "Couldn’t reach \(HostDevice.current.pairingComputer("your computer")) at \(host). Turn on Tailscale on this \(HostDevice.current.name), make sure CodeConnect is running on \(HostDevice.current.pairingComputer("your computer")), then try again."
    }

    /// Which scheme this attempt should use.
    ///
    /// A `tailscale cert` certificate carries a DNS SAN, so TLS against a
    /// literal address can never validate no matter how willing both ends are.
    /// Spending attempts on it would only produce a confusing certificate
    /// error, so an IP literal without a TLS requirement stays on `ws://` (the tailnet still
    /// carries the encryption) and Settings explains how to get the encrypted
    /// one.
    static func resolveTLS(for endpoint: DaemonEndpoint, alternate: Bool) -> Bool {
        endpoint.useTLS || (alternate && !endpoint.hostIsIPLiteral)
    }

    /// The retry counters, owned together because their invariant is shared:
    /// **every one of them is about the current unbroken run of failures**,
    /// and a successful handshake ends that run. Kept as raw properties they
    /// drifted — a scheme-eligible failure survived a successful `hello_ack`,
    /// so a later unrelated disconnect became "failure two" and switched away
    /// from a scheme that demonstrably worked; a fresh `start` inherited the
    /// previous outage's DNS streak and began at the 20–30s cadence.
    struct RetryLedger: Equatable {
        /// Failed dials since the last handshake (or start).
        private(set) var attempts = 0
        /// Consecutive unresolvable-host failures, driving the DNS cadence.
        private(set) var dnsStreak = 0
        /// Consecutive failures a scheme switch could plausibly fix. DNS
        /// failures never count: no TCP happened, the scheme is not
        /// implicated, and stale DNS attempts must not flip the scheme on
        /// the first real failure after DNS recovers.
        private(set) var schemeEligibleFailures = 0

        /// A dial failed with DNS unable to resolve the host.
        mutating func dnsFailure() {
            attempts += 1
            dnsStreak += 1
        }

        /// A dial failed for any scheme-eligible reason.
        mutating func failure() {
            attempts += 1
            dnsStreak = 0
            schemeEligibleFailures += 1
        }

        /// A dial got a server-level refusal — a "revoked" answer, not a transport failure.
        /// Advance the backoff on the ordinary cadence, but take no scheme alternation and
        /// clear stale scheme-failure evidence: the computer answered, so the transport works
        /// and the scheme it worked on must not be switched away from.
        mutating func serverRefused() {
            attempts += 1
            dnsStreak = 0
            schemeEligibleFailures = 0
        }

        /// The connection completed a handshake, or a new `start` began:
        /// whatever run of failures was accumulating is over.
        mutating func reset() {
            self = RetryLedger()
        }

        /// Whether the ladder should switch scheme now — true on every second
        /// eligible failure, consuming the pair.
        mutating func takeAlternation() -> Bool {
            guard schemeEligibleFailures > 0, schemeEligibleFailures.isMultiple(of: 2) else {
                return false
            }
            schemeEligibleFailures = 0
            return true
        }

        /// The next backoff, from whichever cadence the failure run is in.
        func delay(unit: Double = Double.random(in: 0...1)) -> Double {
            dnsStreak > 0
                ? DaemonConnection.dnsBackoff(streak: dnsStreak, unit: unit)
                : DaemonConnection.backoff(attempt: attempts, unit: unit)
        }
    }

    private var ledger = RetryLedger()

    /// Exponential with full jitter, so a daemon restart does not meet a
    /// thundering herd of retries from every client at the same instant.
    nonisolated static func backoff(attempt: Int, unit: Double = Double.random(in: 0...1)) -> Double {
        guard attempt > 0 else { return 0.5 }
        let ceiling = min(maxBackoff, 0.5 * pow(2, Double(attempt - 1)))
        return ceiling / 2 + unit * (ceiling / 2)
    }

    /// The cadence for a host that does not resolve. DNS answers instantly and
    /// costs nothing, but every attempt cycles the connection's state — so two
    /// fast tries absorb a transient blip, then the pace drops to one the
    /// screen can be calm over. Recovery does not wait on it: the path monitor
    /// and foregrounding both wake the backoff early.
    nonisolated static func dnsBackoff(streak: Int, unit: Double = Double.random(in: 0...1)) -> Double {
        switch streak {
        case ..<3: return backoff(attempt: streak, unit: unit)
        case 3: return 10 + unit * 5
        default: return 20 + unit * 10
        }
    }

    /// Whether this error, anywhere down its underlying chain, is DNS failing
    /// to resolve the host — `.cannotFindHost` or `.dnsLookupFailed`.
    static func isUnresolvableHost(_ error: Error) -> Bool {
        var current: NSError? = error as NSError
        while let e = current {
            if e.domain == NSURLErrorDomain,
                e.code == NSURLErrorCannotFindHost || e.code == NSURLErrorDNSLookupFailed
            {
                return true
            }
            current = e.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }

    /// Wakes a recoverable backoff the moment the network path changes —
    /// Tailscale coming up is an interface appearing, and waiting out a 30s
    /// timer after the user just fixed the network is the wrong trade.
    ///
    /// Deliberately narrower than `retryNow()`: only `.waiting` is woken. A
    /// `.failed` phase is a terminal refusal (rejected token, incompatible
    /// protocol) that a path change cannot cure, and `retryNow` restarting it
    /// is a *user* gesture.
    private var pathMonitor: NWPathMonitor?

    #if DEBUG
        /// Test seam: place the connection in a phase directly, so the path
        /// monitor's guard can be tested without arranging a real dial.
        func simulatePhaseForTesting(_ value: Phase) { phase = value }
    #endif

    /// The narrow wake: only a recoverable backoff. Factored out of the
    /// monitor closure so the guard is testable — `.failed` is a terminal
    /// refusal a path change cannot cure, and waking it would retry a
    /// rejected token forever.
    func pathDidChange() {
        guard case .waiting = phase else { return }
        wakeTask?.cancel()
    }

    private func startPathMonitor() {
        pathMonitor?.cancel()
        let monitor = NWPathMonitor()
        // The monitor always reports once on start; that delivery describes
        // the present, not a change, and must not wake anything. The lock is
        // how a Sendable closure is allowed to remember it happened — the
        // handler runs on the monitor's own queue.
        let sawInitial = OSAllocatedUnfairLock(initialState: false)
        monitor.pathUpdateHandler = { [weak self] _ in
            let isChange = sawInitial.withLock { seen -> Bool in
                defer { seen = true }
                return seen
            }
            guard isChange else { return }
            Task { @MainActor [weak self] in self?.pathDidChange() }
        }
        monitor.start(queue: DispatchQueue(label: "codeconnect.pathmonitor"))
        pathMonitor = monitor
    }

    private func sleepInterruptibly(seconds: Double) async {
        let task = Task<Void, Never> { try? await Task.sleep(for: .seconds(seconds)) }
        wakeTask = task
        await task.value
        wakeTask = nil
    }

    /// Never returns: every end of the link throws, a clean close and this
    /// task's own cancellation included.
    private func runConnection(url: URL, credential: HelloCredential) async throws {
        let configuration = URLSessionConfiguration.ephemeral
        // Bounds how long a dead tailnet host takes to report itself dead; the
        // 10s app-level ping keeps a live link well inside it.
        configuration.timeoutIntervalForRequest = 30
        // Failing fast beats a spinner that waits for connectivity in silence:
        // the UI can only be honest about a link it is told about.
        configuration.waitsForConnectivity = false
        let session = URLSession(configuration: configuration)
        self.session = session

        var request = URLRequest(url: url)
        request.allHTTPHeaderFields = sandbox?.box?.headers
        let socket = session.webSocketTask(with: request)
        socket.maximumMessageSize = 4 * Wire.maxClientMessageBytes
        self.socket = socket
        socket.resume()

        // Closes *these* objects, not whatever is current. A cancelled
        // connection unwinds asynchronously, so its cleanup can land after a
        // replacement has already been installed; without the identity check it
        // would nil out the new socket and fail the new connection's waiters.
        defer { close(socket: socket, session: session) }

        try await send(
            .hello(
                credential: credential,
                clientID: Self.installationID,
                clientName: Self.clientName,
                deviceName: Self.deviceName))

        let pinger = Task { [weak self] in await self?.pingLoop(socket) }
        defer { pinger.cancel() }

        // The daemon closes a client that never says hello (ws_server.rs
        // HANDSHAKE_TIMEOUT); nothing symmetric protects us from a daemon that
        // accepts the socket and then goes silent. Without this the app sits in
        // `.connecting` forever and even foregrounding cannot shift it, because
        // the backoff sleep it would interrupt never started.
        let handshake = Task { [weak self] in
            try? await Task.sleep(for: Self.handshakeTimeout)
            guard let self, !Task.isCancelled, self.socket === socket, !self.phase.isConnected
            else { return }
            self.lastErrorMessage = "\(HostDevice.current.pairingComputer("Your computer")) connected but didn’t answer"
            // Cancelling the socket makes the receive below throw, which drops
            // into the normal backoff path.
            socket.cancel(with: .goingAway, reason: nil)
        }
        defer { handshake.cancel() }

        while !Task.isCancelled {
            let message: URLSessionWebSocketTask.Message
            do {
                message = try await socket.receive()
            } catch {
                if Task.isCancelled { throw CancellationError() }
                if Self.isUnresolvableHost(error) { throw ConnectionError.hostUnresolvable }
                throw ConnectionError.transport((error as NSError).localizedDescription)
            }

            // Straight to the bytes the decoder wants. Every frame the daemon
            // sends is text, so the transcode below is the one this
            // path always paid and the `.data` arm is for a frame it does not
            // send. It is kept because the API can hand one over and dropping
            // it would lose the connection over a shape, not because it saves
            // anything today.
            let payload: Data
            switch message {
            case .string(let value):
                payload = Data(value.utf8)
            case .data(let value):
                payload = value
            @unknown default:
                continue
            }

            noteContact()
            if let sandbox, let time = try? decoder.decode(SandboxTime.self, from: payload),
               time.type == "sandbox_time" {
                sandboxHours = Double(time.vcpu_ms) / 3_600_000
                do { try SandboxBudget.record(month: time.month, vcpuMS: time.vcpu_ms, for: sandbox.record) }
                catch { lastErrorMessage = error.localizedDescription }
                if time.capped || time.quiet && !workspaceBusy() {
                    sandboxQuietAt = try await sandbox.pause(capped: time.capped)
                    sandboxAtCap = time.capped
                    throw CancellationError()
                }
                continue
            }
            guard let decoded = try? decoder.decode(ServerMessage.self, from: payload)
            else {
                // An undecodable frame is a bug worth seeing, never a reason to
                // drop a working connection — and **the type has to be named**.
                // "Ignored an unreadable frame" told the reader nothing they
                // could act on and told the next engineer nothing at all; the
                // type is the whole diagnosis, and it is the one field that can
                // be read off a frame that failed to decode as a whole.
                let type =
                    (try? decoder.decode(FrameType.self, from: payload))?.type ?? "unrecognised"
                unreadableFrame =
                    "This \(HostDevice.current.noun) could not read a “\(Self.boundedType(type))” message from \(HostDevice.current.computer("the computer", named: helloAck?.machineName))."
                unreadableFrameAt = Date()
                lastErrorMessage = unreadableFrame
                continue
            }

            if case .helloAck(let ack) = decoded,
                let refusal = Self.incompatibility(of: ack)
            {
                // The daemon's own `protocol_mismatch` frame handles daemons
                // new enough to send one; this is the client's half, for a
                // legacy daemon that predates the frame and answers a
                // mismatched `hello_ack` as if nothing were wrong. Without
                // it the app marked itself connected and merely *recorded*
                // the mismatch — a terminal state presented as a working one.
                throw ConnectionError.incompatible(refusal)
            }
            if case .error(let code, _) = decoded {
                switch code {
                case "unauthorized":
                    // The same wire code covers a rejected device token and a
                    // rejected pairing code; only this side knows which was sent.
                    switch credential {
                    case .pairingCode: throw ConnectionError.rejectedPairingCode
                    case .tailnet: throw ConnectionError.notAdmitted
                    case .token: throw ConnectionError.unauthorized
                    }
                case "protocol_mismatch":
                    // A refusal, said once in plain words, the app's own: the frame does not say which side is older.
                    // A pairing dial ends on it; a paired computer's is asked again while both move to the same
                    // version (`supervise`).
                    throw ConnectionError.incompatible(Self.differentVersion(named: nil))
                case "revoked" where helloAck == nil:
                    // The handshake refused a token whose pairing the computer has blocked.
                    // A SAVED token is not terminal: the dial loop waits and reconnects when
                    // it is allowed again. A TYPED token (a pairing dial) cannot wait on a
                    // running pairing screen, so it takes the plain refused-token path — the
                    // same words and finality as "unauthorized", not a promise of a
                    // reconnect it will never make. A live mid-session "revoked" (helloAck
                    // set) falls through to the ordinary reconnect — it re-dials and meets
                    // this answer at the handshake.
                    throw dialIsForPairing ? ConnectionError.unauthorized : ConnectionError.revoked
                default:
                    break
                }
            }
            if let sandbox, case .helloAck(let ack) = decoded {
                guard ack.protocolMinor >= 95 else {
                    throw ConnectionError.incompatible(Self.differentVersion(named: nil))
                }
                try await sandbox.refresh(socket, starting: true, work: workspaceStatus())
            }
            handle(decoded)
        }
        throw CancellationError()
    }

    private func close(socket: URLSessionWebSocketTask?, session: URLSession?) {
        socket?.cancel(with: .goingAway, reason: nil)
        session?.invalidateAndCancel()

        // Only disturb shared state if what we just closed is still the current
        // connection.
        guard socket == nil || self.socket === socket else { return }
        self.socket = nil
        self.session = nil
        let wasConnected = phase.isConnected
        if wasConnected { phase = .connecting }
        failAllWaiters(with: ConnectionError.sentButUnanswered)
        if wasConnected { onDisconnected?() }
    }

    private func closeCurrentSocket() {
        close(socket: socket, session: session)
    }

    /// The link's heartbeat, and its test of being alive: a ping every
    /// `pingInterval`, and a link that has sent nothing for `silenceDeadline`
    /// is cancelled, which the receive loop turns into the ordinary redial.
    /// Checked only on the socket this loop belongs to, once it is handshaken:
    /// the hello watchdog guards the time before that.
    private func pingLoop(_ socket: URLSessionWebSocketTask) async {
        var ticks = 0
        while !Task.isCancelled {
            try? await Task.sleep(for: Self.pingInterval)
            if Task.isCancelled { return }
            if self.socket === socket, phase.isConnected,
                Self.silenceExpired(since: lastContactAt, now: Date())
            {
                socket.cancel(with: .goingAway, reason: nil)
                return
            }
            ticks += 1
            // A quiet check halfway through the minute leaves time for the provider to finish pausing.
            if ticks % 3 == 0, let sandbox, self.socket === socket, phase.isConnected {
                let renew = ticks % 6 == 0
                Task {
                    do { try await sandbox.refresh(socket, starting: false, work: workspaceStatus(), renew: renew) }
                    catch { socket.cancel(with: .goingAway, reason: nil) }
                }
            }
            // Not awaited: a write held up by a vanished network must not
            // hold up the check above.
            Task { [weak self] in try? await self?.send(.ping) }
        }
    }

    /// Whether a link last heard from at `lastContact` has been silent past
    /// `silenceDeadline` by `now`.
    static func silenceExpired(since lastContact: Date?, now: Date) -> Bool {
        guard let lastContact else { return false }
        return now.timeIntervalSince(lastContact) >= silenceDeadline
    }

    /// Why a dial ended, read from what was heard rather than from who ended
    /// it. A link that was up and had heard nothing for `silenceDeadline` went
    /// quiet — the silence cut above is the usual end, and it reaches here as
    /// whatever error the system gave the cut, such as "Socket is not
    /// connected". Anything else is a computer this app could not reach.
    static func dropped(wasUp: Bool, lastContactAt: Date?, now: Date) -> DialFailure {
        wasUp && silenceExpired(since: lastContactAt, now: now) ? .quiet : .unreachable
    }

    // MARK: - Sending

    public func send(_ message: ClientMessage) async throws {
        #if DEBUG
            if let sendStub { return try sendStub(message) }
        #endif
        guard let socket else { throw ConnectionError.notConnected }
        if let sandbox {
            switch message {
            case .compose, .sendText, .answer, .startSession:
                try await sandbox.refresh(socket, starting: false, startsTurn: true)
            default: break
            }
        }
        let data = try encoder.encode(message)
        guard data.count <= Wire.maxClientMessageBytes else {
            throw ConnectionError.transport(
                "Message too large for \(HostDevice.current.computer("your computer")) to accept")
        }
        do {
            try await socket.send(.string(String(decoding: data, as: UTF8.self)))
        } catch {
            if Self.isUnresolvableHost(error) { throw ConnectionError.hostUnresolvable }
            throw ConnectionError.transport((error as NSError).localizedDescription)
        }
    }

    /// Fire-and-forget for messages whose failure the caller cannot act on.
    public func sendIgnoringFailure(_ message: ClientMessage) {
        Task { [weak self] in try? await self?.send(message) }
    }

    /// Write `message` to the socket now, in call order, and say whether it
    /// went: for a request the daemon answers in order, whose reply is matched
    /// by its position among the requests written.
    ///
    /// **A write that fails drops the link.** The reply it would have earned
    /// never comes, so every position counted after it is wrong; the redial is
    /// a new link, where counting starts again.
    public func sendInOrder(_ message: ClientMessage) -> Bool {
        #if DEBUG
            if let sendStub { return (try? sendStub(message)) != nil }
        #endif
        guard let socket, let data = try? encoder.encode(message) else { return false }
        socket.send(.string(String(decoding: data, as: UTF8.self))) { [weak self] error in
            guard error != nil else { return }
            Task { @MainActor in
                guard let self, self.socket === socket else { return }
                self.redial()
            }
        }
        return true
    }

    /// Drop the link and dial again: a new generation, on which everything is
    /// asked for afresh.
    public func redial() {
        #if DEBUG
            redialsForTesting += 1
        #endif
        socket?.cancel(with: .goingAway, reason: nil)
    }

    #if DEBUG
        /// How many times `redial` was asked for. A test link has no socket to
        /// drop, so this is how a test sees the decision.
        private(set) var redialsForTesting = 0
    #endif

    // MARK: - Request/response

    /// Idempotent by `(session, requestID)` on the daemon side, so a retry after
    /// a timeout is always safe and returns the original outcome.
    ///
    /// `session` scopes the answer to the run the card came from. Correlation
    /// stays on `requestID` alone, because that is all `answer_result` carries —
    /// which also means two runs holding one request id cannot have concurrent
    /// answers in flight, and the one-per-key rule below is what enforces it.
    public func answer(
        requestID: String, payloadHash: String, decision: AnswerDecision, session: String?
    ) async throws -> AnswerResult {
        #if DEBUG
            if fixtureAnswers {
                // `-CC_FIXTURE_ANSWER_HELD YES` holds the answer until the test's
                // `answer` signal (`FixtureSignal`), so a UI test can see the card
                // while one is on its way.
                if UserDefaults.standard.bool(forKey: "CC_FIXTURE_ANSWER_HELD") {
                    await FixtureSignal.wait("answer")
                }
                return .applied(
                    outcome: AnswerOutcome(
                        requestID: requestID, sessionID: session ?? "fixture", decision: decision,
                        resolvedBy: .phone, appliedVia: .hookReturn,
                        resolvedAt: Date().formatted(
                            Date.ISO8601FormatStyle(includingFractionalSeconds: true)),
                        detail: "fixture"))
            }
        #endif
        return try await request(
            key: requestID,
            store: \.answerWaiters,
            send: .answer(
                requestID: requestID, payloadHash: payloadHash, decision: decision,
                session: session))
    }

    /// The reply to each of these echoes back the reference *as sent*
    /// (`ccd/src/ws_server.rs` moves `session_id` straight into the result), so
    /// correlating on the string this app chose is exact whether it is a uid or
    /// a name.
    public func sendText(
        session: String, text: String, submit: Bool,
        requestID: String? = nil, payloadHash: String? = nil, attachments: [String] = []
    ) async throws -> SendTextResult {
        try await wakeSandboxIfPaused()
        #if DEBUG
            sendTextIdentities.append((requestID: requestID, payloadHash: payloadHash))
            sentAttachments.append(attachments)
            if let sendTextStub { return try await sendTextStub(session, text) }
        #endif
        return try await request(
            key: session,
            store: \.sendTextWaiters,
            send: .sendText(
                session: session, text: text, submit: submit,
                requestID: requestID, payloadHash: payloadHash, attachments: attachments))
    }

    /// **One chunk of a file for a session's agent** (minor 50), answered by its upload's id. No frame leaves unless the
    /// daemon advertised `uploads`: an older one answers `put_file` with `bad_request`.
    public func putFile(
        session: String?, uploadID: String, name: String, size: Int, offset: Int, chunk: Data
    ) async throws -> PutFileResult {
        guard capabilities?.takesUploads == true else {
            throw ConnectionError.incompatible(
                "\(HostDevice.current.computer("This computer", named: helloAck?.machineName)) has an older CodeConnect that cannot take files. Update CodeConnect on it, then try again."
            )
        }
        let message = ClientMessage.putFile(
            session: session, uploadID: uploadID, name: name, size: size, offset: offset,
            data: chunk.base64EncodedString())
        #if DEBUG
            if let putFileStub { return try await putFileStub(message) }
        #endif
        return try await request(key: uploadID, store: \.putFileWaiters, send: message)
    }

    /// Which slash commands the session's Claude Code actually has, from the
    /// daemon's probe of the installed binary.
    func commandCatalog(session: String) async throws -> CommandCatalogResult {
        #if DEBUG
            if let catalogStub { return try await catalogStub(session) }
        #endif
        return try await request(
            key: session,
            store: \.catalogWaiters,
            send: .getCommandCatalog(session: session))
    }

    /// Ask the Mac to forget one ended run. Keyed by uid, which is also the
    /// waiter key, so two rows swiped at once cannot collect each other's answer.
    public func deleteSession(sessionUID: String) async throws -> DeleteSessionResult {
        #if DEBUG
            deleteRequests.append(sessionUID)
            if let deleteStub { return try await deleteStub(sessionUID) }
        #endif
        return try await request(
            key: sessionUID,
            store: \.deleteWaiters,
            send: .deleteSession(sessionUID: sessionUID))
    }

    /// One real push to this device, with the daemon's typed answer.
    public func testPush() async throws -> TestPushResult {
        let requestID = "tp-" + UUID().uuidString
        #if DEBUG
            if let testPushStub { return try await testPushStub(requestID) }
        #endif
        return try await request(
            key: requestID,
            store: \.testPushWaiters,
            send: .testPush(requestID: requestID))
    }

    /// Every folder's answer to "trust this folder?" the computer keeps, newest
    /// first.
    public func listFolderTrust() async throws -> [FolderAnswer] {
        let requestID = "ft-" + UUID().uuidString
        return try await request(
            key: requestID,
            store: \.folderTrustWaiters,
            send: .listFolderTrust(requestID: requestID))
    }

    /// Changes one folder's answer (`path` as the computer gave it); every answer
    /// kept, once it is changed.
    public func setFolderTrust(path: String, trust: FolderTrust) async throws -> [FolderAnswer] {
        let requestID = "ft-" + UUID().uuidString
        return try await request(
            key: requestID,
            store: \.folderTrustWaiters,
            send: .setFolderTrust(requestID: requestID, path: path, trust: trust))
    }

    /// Forgets one folder's answer, so the next start there asks again; every
    /// answer still kept.
    public func forgetFolderTrust(path: String) async throws -> [FolderAnswer] {
        let requestID = "ft-" + UUID().uuidString
        return try await request(
            key: requestID,
            store: \.folderTrustWaiters,
            send: .forgetFolderTrust(requestID: requestID, path: path))
    }

    /// The account this computer's `gh` is signed in as on github.com, which it reads from GitHub now (minor 90).
    public func githubAccount() async throws -> GitHubAccount {
        guard capabilities?.readsGitHubAccount == true else {
            throw ConnectionError.incompatible(
                "\(HostDevice.current.computer("This computer", named: helloAck?.machineName)) cannot read its GitHub account here. Update CodeConnect on it, then try again."
            )
        }
        let requestID = "gh-" + UUID().uuidString
        return try await request(
            key: requestID,
            store: \.githubAccountWaiters,
            send: .getGitHubAccount(requestID: requestID))
    }

    /// Each agent's accounts on the computer and the one its starts use (minor 48).
    public func listAccounts() async throws -> AccountBook {
        try await accountsRequest { .listAccounts(requestID: $0) }
    }

    /// Adds an account for `agent` named `label`; every account, once added. Not made the one its starts use.
    public func addAccount(agent: StartAgent, label: String) async throws -> AccountBook {
        try await accountLogin { .addAccount(requestID: $0, agent: agent.rawValue, label: label) }
    }

    /// Makes `accountID` the account `agent`'s next starts use; every account, once made. Its running sessions move to
    /// it with their next message, unless `newSessionsOnly`, which a computer below minor 91 would not keep to, so it is
    /// not asked.
    public func activateAccount(agent: StartAgent, accountID: String, newSessionsOnly: Bool = false) async throws -> AccountBook {
        guard !newSessionsOnly || profile.protocolMinor >= Wire.newSessionsOnlyMinor else {
            throw ConnectionError.transport("Update CodeConnect on this computer to use an account for new sessions only.")
        }
        return try await accountsRequest {
            .activateAccount(requestID: $0, agent: agent.rawValue, accountID: accountID, newSessionsOnly: newSessionsOnly)
        }
    }

    /// Removes `accountID` after its agent's own sign-out; every account, once removed.
    public func removeAccount(accountID: String) async throws -> AccountBook {
        try await accountsRequest { .removeAccount(requestID: $0, accountID: accountID) }
    }

    /// Starts `accountID`'s sign-in with its agent's own login in a browser on the computer; every account, that one
    /// signing in. Its end comes in a pushed listing.
    public func signInAccount(accountID: String) async throws -> AccountBook {
        try await accountLogin { .signInAccount(requestID: $0, accountID: accountID) }
    }

    func updateAccountSettings(agent: StartAgent, id: String?, enabled: Bool?, position: Int?, spread: Bool?) async throws -> AccountBook {
        guard profile.protocolMinor >= Wire.accountSettingsMinor else { throw ConnectionError.transport("Update CodeConnect on this computer to spread usage.") }
        return try await accountsRequest {
            .updateAccountSettings(requestID: $0, agent: agent.rawValue, accountID: id, enabled: enabled, position: position, spread: spread)
        }
    }

    func continueAccount(sessionUID: String, accountID: String?) async throws -> AccountBook {
        guard profile.protocolMinor >= Wire.accountSettingsMinor else { throw ConnectionError.transport("Update CodeConnect on this computer to continue on another account.") }
        return try await accountsRequest { .continueAccount(requestID: $0, sessionUID: sessionUID, accountID: accountID) }
    }

    public func startAccountLogin(agent: StartAgent, label: String, method: String? = nil) -> AccountLogin {
        beginAccountLogin { .addAccount(requestID: $0, agent: agent.rawValue, label: label, inApp: true, method: method) }
    }

    public func reconnectAccountLogin(accountID: String, method: String? = nil) -> AccountLogin {
        beginAccountLogin { .signInAccount(requestID: $0, accountID: accountID, inApp: true, method: method) }
    }

    private func beginAccountLogin(_ message: (String) -> ClientMessage) -> AccountLogin {
        let id = "ac-" + UUID().uuidString
        let (events, continuation) = AsyncThrowingStream<AccountLoginEvent, Error>.makeStream()
        let login = AccountLogin(requestID: id, events: events)
        guard profile.protocolMinor >= Wire.accountLoginMinor else {
            continuation.finish(throwing: ConnectionError.transport("Update CodeConnect to add accounts."))
            return login
        }
        logins[id] = continuation
        if !sendInOrder(message(id)) {
            logins.removeValue(forKey: id)?.finish(throwing: ConnectionError.notConnected)
        }
        return login
    }

    public func submitAccountLoginCode(_ code: String, requestID: String) async throws {
        guard logins[requestID] != nil, !code.isEmpty, code.utf8.count <= 8192,
              !code.contains(where: { $0.isNewline }) else {
            throw ConnectionError.transport("Sign-in cannot accept this code.")
        }
        try await send(.submitAccountLoginCode(requestID: requestID, code: code))
    }

    /// Starts `agent`'s sign-in on this sandbox, or Try Again, or Sign In Again with `again`. Its answer is
    /// `sandboxSignIn`, which every device of the sandbox sees.
    public func startSandboxSignIn(agent: String, again: Bool = false) async throws {
        try await send(.sandboxSignIn(agent: agent, again: again))
    }

    /// Carries the code Claude's page showed to the sign-in's prompt; it is not kept.
    public func submitSandboxSignInCode(_ code: String) async throws {
        guard !code.isEmpty, code.utf8.count <= 8192, !code.contains(where: { $0.isNewline }) else {
            throw ConnectionError.transport("Sign-in cannot accept this code.")
        }
        try await send(.sandboxSignInCode(SandboxSignInCode(code)))
    }

    public func cancelSandboxSignIn() async throws {
        try await send(.cancelSandboxSignIn)
    }

    public func cancelAccountLogin(requestID: String) async throws {
        guard logins[requestID] != nil else { return }
        try await send(.cancelAccountLogin(requestID: requestID))
    }

    private func accountLogin(_ message: (String) -> ClientMessage) async throws -> AccountBook {
        guard profile.protocolMinor >= Wire.accountSettingsMinor else {
            throw ConnectionError.transport("Update CodeConnect on this computer to sign in to an account.")
        }
        return try await accountsRequest(timeout: .seconds(720), message)
    }

    /// One accounts request at a time: a change is never sent while another is still unanswered.
    private func accountsRequest(timeout: Duration = requestTimeout, _ message: (String) -> ClientMessage) async throws -> AccountBook {
        if accountsWaiters.values.contains(where: { $0.contains { $0.continuation != nil } }) {
            throw ConnectionError.transport("A request for this is already in flight")
        }
        let requestID = "ac-" + UUID().uuidString
        return try await request(key: requestID, store: \.accountsWaiters, send: message(requestID), timeout: timeout)
    }

    /// On-demand `git diff` for one run. Correlated by the reference like the
    /// other single-keyed replies, so the same one-in-flight-per-key rule holds.
    public func diff(session: String, fromBase: Bool = false) async throws -> SessionDiff {
        if let pending = diffWaiters[session]?.first, pending.continuation == nil {
            throw ConnectionError.transport("The previous diff request is still unanswered.")
        }
        return try await request(
            key: session,
            store: \.diffWaiters,
            send: .getDiff(session: session, fromBase: fromBase),
            timeout: repositoryReadTimeout)
    }

    /// Commit every change in the run `sessionUID`'s folder with `message`. `requestID` is the commit's identity: a retry
    /// of the same commit reuses it and the computer replays its answer, committing nothing twice.
    public func commit(sessionUID: String, message: String, requestID: String) async throws -> GitActionResult {
        guard capabilities?.commitsChanges == true else {
            throw ConnectionError.incompatible(
                "\(HostDevice.current.computer("This computer", named: helloAck?.machineName)) can’t commit a session’s changes on this connection."
            )
        }
        return try await request(
            key: requestID,
            store: \.gitActionWaiters,
            send: .commit(requestID: requestID, sessionUID: sessionUID, message: message),
            timeout: Self.commitTimeout)
    }

    /// Open a pull request from the run `sessionUID`'s branch: pushed first when its push remote lacks it, then opened with
    /// gh into the repository `RunGit.ghRepo` names; an open one already there is the answer. `requestID` is its
    /// identity: a retry reuses it and the computer replays its answer, never opening two.
    public func createPullRequest(sessionUID: String, requestID: String) async throws -> GitActionResult {
        guard capabilities?.opensPullRequests == true else {
            throw ConnectionError.incompatible(
                "\(HostDevice.current.computer("This computer", named: helloAck?.machineName)) can’t open a pull request on this connection."
            )
        }
        return try await request(
            key: requestID,
            store: \.gitActionWaiters,
            send: .createPullRequest(requestID: requestID, sessionUID: sessionUID),
            timeout: Self.commitTimeout)
    }

    /// Merge the run `sessionUID`'s open pull request `number` by `method`, only while its head is `headOID`: the pull
    /// request and commit the panel showed, when GitHub accepts the merge. On a branch whose merge queue is required
    /// that is when it is queued, and a later push to the queued pull request can change what lands. `requestID` is its identity: a retry reuses it and the computer replays its
    /// answer, never merging twice.
    public func mergePullRequest(
        sessionUID: String, number: UInt64, method: MergeMethod, headOID: String, requestID: String
    ) async throws -> GitActionResult {
        guard capabilities?.mergesPullRequests == true else {
            throw ConnectionError.incompatible(
                "\(HostDevice.current.computer("This computer", named: helloAck?.machineName)) can’t merge a pull request on this connection."
            )
        }
        return try await request(
            key: requestID,
            store: \.gitActionWaiters,
            send: .mergePullRequest(
                requestID: requestID, sessionUID: sessionUID, number: number, method: method, headOID: headOID),
            timeout: Self.commitTimeout)
    }

    /// The GitHub side of the session `session`, which runs in a sandbox, as this computer, its home, reads it (minor 99):
    /// its repository with the pull request, its checks and `gh`'s state. `reach` is the sandbox's address, headers and
    /// secret, which home uses for this request only.
    public func sandboxRunGit(session: String, epoch: UInt64, reach: SandboxReach) async throws -> RunGitReply {
        if let pending = runGitWaiters[session]?.first, pending.continuation == nil {
            throw ConnectionError.transport("The previous repository request is still unanswered.")
        }
        return try await request(
            key: session,
            store: \.runGitWaiters,
            send: .sandboxGithub(
                sessionUID: session, epoch: epoch, address: reach.address, headers: reach.headers, secret: reach.secret,
                requestID: nil, action: nil),
            timeout: repositoryReadTimeout)
    }

    /// Create PR, Push or Merge for the session `session`, which runs in a sandbox, done by this computer, its home
    /// (minor 99). `requestID` is its identity: a retry reuses it and home replays its answer.
    public func sandboxGitAction(
        session: String, epoch: UInt64, reach: SandboxReach, action: SandboxGithubAction, requestID: String
    ) async throws -> GitActionResult {
        try await request(
            key: requestID,
            store: \.gitActionWaiters,
            send: .sandboxGithub(
                sessionUID: session, epoch: epoch, address: reach.address, headers: reach.headers, secret: reach.secret,
                requestID: requestID, action: action),
            timeout: Self.commitTimeout)
    }

    /// Archive the run `sessionUID`: end it, remove its worktree and delete its local `branch`, only while `branch` is
    /// checked out there at `headOID`, the branch and commit the panel showed. `requestID` is its identity: a retry
    /// reuses it and the computer replays its answer.
    public func archiveRun(sessionUID: String, branch: String, headOID: String, requestID: String) async throws
        -> GitActionResult
    {
        guard capabilities?.archivesRuns == true else {
            throw ConnectionError.incompatible(
                "\(HostDevice.current.computer("This computer", named: helloAck?.machineName)) can’t archive a session on this connection."
            )
        }
        #if DEBUG
            if let archiveStub { return try await archiveStub(sessionUID) }
        #endif
        return try await request(
            key: requestID,
            store: \.gitActionWaiters,
            send: .archiveRun(requestID: requestID, sessionUID: sessionUID, branch: branch, headOID: headOID),
            timeout: Self.commitTimeout)
    }

    /// A run's repository for its Changes panel (`get_run_git`), correlated by the reference as `diff` is.
    public func runGit(session: String) async throws -> RunGitReply {
        if let pending = runGitWaiters[session]?.first, pending.continuation == nil {
            throw ConnectionError.transport("The previous repository request is still unanswered.")
        }
        guard capabilities?.readsRunGit == true else {
            throw ConnectionError.incompatible(
                "\(HostDevice.current.computer("This computer", named: helloAck?.machineName)) can't show a session's branch on this connection."
            )
        }
        #if DEBUG
            if let runGitStub { return try await runGitStub(session) }
        #endif
        return try await request(
            key: session,
            store: \.runGitWaiters,
            send: .getRunGit(session: session),
            timeout: repositoryReadTimeout)
    }

    /// A run's conflicts with its base (`get_conflicts`), correlated by the reference as `runGit` is. The computer
    /// fetches the base first, at most once per 30 s.
    public func conflicts(session: String) async throws -> ConflictsReply {
        guard capabilities?.readsConflicts == true else {
            throw ConnectionError.incompatible(
                "\(HostDevice.current.computer("This computer", named: helloAck?.machineName)) can't show a session's conflicts on this connection."
            )
        }
        return try await request(
            key: session,
            store: \.conflictsWaiters,
            send: .getConflicts(session: session),
            timeout: Self.requestTimeout + .seconds(45))
    }

    /// One file's hunks (`get_conflict`) in the comparison `conflicts` answered, correlated by the reference and path.
    public func conflict(session: String, path: String, headOID: String, baseOID: String) async throws -> ConflictReply {
        guard capabilities?.readsConflicts == true else {
            throw ConnectionError.incompatible(
                "\(HostDevice.current.computer("This computer", named: helloAck?.machineName)) can't show a session's conflicts on this connection."
            )
        }
        return try await request(
            key: Self.conflictKey(session: session, path: path),
            store: \.conflictWaiters,
            send: .getConflict(session: session, path: path, headOID: headOID, baseOID: baseOID),
            timeout: Self.requestTimeout + .seconds(20))
    }

    private static func conflictKey(session: String, path: String) -> String { session + "\u{0}" + path }

    // MARK: - Codex mutations

    /// Why a Codex mutation was not sent, in the phone's own words.
    ///
    /// **A typed refusal, not a thrown transport error**, because the two are
    /// different facts and the UI shows them differently: a transport error
    /// means the frame may have gone, and every one of these means it certainly
    /// did not.
    public enum CodexRefusal: Error, Equatable {
        /// This daemon never advertised the capability. **This is the gate.**
        case notAdvertised(String)
        /// This session is not a Codex session, so the message would be refused
        /// by name at the Mac.
        case notACodexSession(agent: String)
        /// The phone holds nothing to name — no running turn (stop), or an
        /// empty/oversize draft (compose).
        case nothingToSend(String)
    }

    /// **Stop a Codex session's running turn.**
    ///
    /// The capability check is here, in front of `send`, rather than on the
    /// button: a control that is merely hidden is one a deep link, a future
    /// layout or a test can still reach, and the whole point of the gate is that
    /// *no frame leaves* without the daemon having said it understands one.
    ///
    /// `session` must be the `session_uid`: `payloadHash` is computed over the
    /// exact string this argument becomes on the wire.
    public func interrupt(
        session: String, requestID: String, turnID: String, payloadHash: String,
        requires agent: AgentKind
    ) async throws -> InterruptResult {
        // Any run on the agent host (Claude Code or any ACP provider) is stopped through `claude_interrupt`;
        // Codex runs stop through `codex_interrupt`; unsupported agents never transmit an interrupt frame.
        let (advertised, flag): (Bool?, String)
        switch agent {
        case .claude, .acp:
            (advertised, flag) = (capabilities?.claudeInterrupt, "claude_interrupt")
        case .codex:
            (advertised, flag) = (capabilities?.codexInterrupt, "codex_interrupt")
        case .unsupported(let raw):
            throw CodexRefusal.notACodexSession(agent: raw)
        }
        guard advertised == true else {
            throw CodexRefusal.notAdvertised(flag)
        }
        guard !turnID.isEmpty else {
            throw CodexRefusal.nothingToSend("This app is not holding a running turn to stop.")
        }
        mutationSessions[requestID] = session
        defer { mutationSessions.removeValue(forKey: requestID) }
        return try await request(
            key: requestID,
            store: \.interruptWaiters,
            send: .interrupt(
                session: session, requestID: requestID, turnID: turnID, payloadHash: payloadHash))
    }

    /// **Set a hosted Claude run's model and/or effort** (minor 39). `effort` rides this frame, so a
    /// change to effort alone passes `model: nil`. The gate is structural rather than a hello
    /// capability: a run carries `menus` only from a daemon that understands these frames, and the
    /// controls are drawn only where `menus` is — so no frame leaves for a daemon that could not
    /// answer it. The daemon checks the value against the run's own menus and refuses what it does
    /// not offer, with a sentence, so an app-side value list is neither needed nor kept.
    public func setModel(session: String, requestID: String, model: String?, effort: String?)
        async throws -> SettingResult
    {
        #if DEBUG
            if let modelStub { return modelStub() }
        #endif
        mutationSessions[requestID] = session
        defer { mutationSessions.removeValue(forKey: requestID) }
        return try await request(
            key: requestID,
            store: \.settingWaiters,
            send: .setModel(session: session, requestID: requestID, model: model, effort: effort))
    }

    /// **Set a hosted Claude run's permission mode** (minor 39), to one its menu lists. Gated and
    /// checked as `setModel`.
    public func setMode(session: String, requestID: String, mode: String, confirmed: Bool = false)
        async throws -> SettingResult
    {
        #if DEBUG
            if let modeStub { return modeStub(session, mode) }
        #endif
        mutationSessions[requestID] = session
        defer { mutationSessions.removeValue(forKey: requestID) }
        return try await request(
            key: requestID,
            store: \.settingWaiters,
            send: .setMode(session: session, requestID: requestID, mode: mode, confirmed: confirmed))
    }

    /// **Say something to a Codex session.**
    ///
    /// The strictest gate in the app, and the reason is not politeness: a
    /// minor-17 daemon answers `Error{code:"bad_request"}` to a `compose`, not a
    /// `ComposeResult`. A phone that sent one would register a waiter for a
    /// typed reply that is never coming and sit there until the 20-second
    /// timeout — once per tap, on a control that looks like it works.
    ///
    /// `mayInstall`: the computer may first install the agent's version in the session's sandbox.
    public func compose(
        session: String, requestID: String, text: String, payloadHash: String, attachments: [String] = [],
        mayInstall: Bool = false
    ) async throws -> ComposeResult {
        try await wakeSandboxIfPaused()
        guard capabilities?.codexCompose == true else {
            throw CodexRefusal.notAdvertised("codex_compose")
        }
        let draft = ComposeDraft(text: text, files: attachments.count)
        if let reason = draft.blockedReason { throw CodexRefusal.nothingToSend(reason) }
        #if DEBUG
            sentAttachments.append(attachments)
        #endif
        mutationSessions[requestID] = session
        defer { mutationSessions.removeValue(forKey: requestID) }
        return try await request(
            key: requestID,
            store: \.composeWaiters,
            send: .compose(
                session: session, requestID: requestID, text: text, payloadHash: payloadHash,
                attachments: attachments),
            timeout: mayInstall ? Self.handoffTimeout : Self.requestTimeout)
    }

    // MARK: - Rewind (minor 77)

    private var canConfirmRewindFiles: Bool {
        capabilities?.supportsRewindFiles == true && (helloAck?.protocolMinor ?? 0) >= Wire.confirmedRewindFilesMinor
    }

    public func previewRewind(session: String, promptSeq: UInt64, epoch: UInt64) async throws -> RewindFiles? {
        guard canConfirmRewindFiles else { return nil }
        let id = UUID().uuidString
        let result = try await request(key: id, store: \.rewindWaiters,
            send: .previewRewind(session: session, requestID: id, promptSeq: promptSeq, expectedEpoch: epoch),
            timeout: Self.rewindTimeout, expectedSession: session)
        switch result {
        case .preview(let files): return files.paths.isEmpty ? nil : files
        case .failed(let reason), .refused(let reason): throw ConnectionError.transport(reason)
        default: throw ConnectionError.transport(RewindWords.noAnswer)
        }
    }

    /// Rewind `session` back to before `promptSeq` and send `editedPrompt` as the next turn (minor 77), fenced by
    /// `expectedEpoch`. Idempotent per `(session, requestID)`. No frame leaves unless the daemon advertised `rewind`.
    public func rewind(
        session: String, requestID: String, promptSeq: UInt64, editedPrompt: String, expectedEpoch: UInt64, restoreFiles: RewindFiles? = nil
    ) async throws -> RewindResult {
        guard capabilities?.supportsRewind == true, restoreFiles == nil || canConfirmRewindFiles else {
            throw ConnectionError.incompatible(
                "\(HostDevice.current.computer("This computer", named: helloAck?.machineName)) has an older CodeConnect that cannot rewind sessions. Update CodeConnect on it, then try again."
            )
        }
        if editedPrompt.utf8.count > Wire.maxComposeBytes {
            throw ConnectionError.transport(
                "Message too long (\(editedPrompt.utf8.count) bytes; limit \(Wire.maxComposeBytes))."
            )
        }
        return try await request(
            key: requestID,
            store: \.rewindWaiters,
            send: .rewind(
                session: session, requestID: requestID, promptSeq: promptSeq, editedPrompt: editedPrompt,
                expectedEpoch: expectedEpoch, restoreFiles: restoreFiles),
            timeout: Self.rewindTimeout,
            expectedSession: session)
    }

    // MARK: - Continuing a conversation with another agent (minor 89)

    /// The brief that `session`'s conversation would carry to `agent`'s `model`: nothing is started or sent.
    public func previewHandoff(session: String, agent: AgentKind, model: String) async throws -> HandoffResult {
        try requireHandoff()
        let id = UUID().uuidString
        return try await request(
            key: id, store: \.handoffWaiters,
            send: .previewHandoff(session: session, requestID: id, agent: agent.rawValue, model: model),
            timeout: Self.handoffTimeout, expectedSession: session)
    }

    /// Continue `session`'s conversation with `agent`'s `model`: starts it in the same folder with exactly `brief`, the
    /// text the preview named by `token` returned, as its first message. The answer comes when the reply it waits for has
    /// ended and the new session has taken the summary, which may be minutes; only the connection's loss ends the wait
    /// without it.
    public func confirmHandoff(
        session: String, agent: AgentKind, model: String, token: String, brief: String
    ) async throws -> HandoffResult {
        try requireHandoff()
        let id = UUID().uuidString
        return try await request(
            key: id, store: \.handoffWaiters,
            send: .confirmHandoff(
                session: session, requestID: id, agent: agent.rawValue, model: model, token: token, brief: brief),
            timeout: nil, expectedSession: session)
    }

    /// Say a move message to this computer, the session's home (minor 94), and wait for the move's state that answers
    /// it: for `runMove`, the stage the move ends at (`moved`, `home`, `failed`), or `claimed` with the words of a move
    /// stopped short; for the others, the state at once.
    public func move(_ message: ClientMessage) async throws -> MoveState {
        let id: String
        var running = false
        var timeout = Self.requestTimeout
        switch message {
        case .claimMove(let moveID, _, _, _, _), .getMove(let moveID), .cancelMove(let moveID),
             .loseMove(let moveID, _): id = moveID
        case .runMove(let moveID, _, _, _, _, _): (id, running) = (moveID, true)
        case .workspaceControl(let moveID, _, _), .fetchMove(let moveID, _), .stageMove(let moveID, _, _, _, _, _),
             .sandboxReach(let moveID, _, _, _, _, _, _), .workspaceMove(let moveID, _, _, _, _, _):
            guard profile.protocolMinor >= Wire.workspaceMinor else {
                throw ConnectionError.incompatible(Self.differentVersion(named: nil))
            }
            id = moveID
            if case .sandboxReach = message { timeout = Self.handoffTimeout }
            if case .workspaceMove = message { running = true }
            if case .workspaceControl(_, _, "freeze") = message { running = true }
        default: throw ConnectionError.transport("Not a move")
        }
        if running { movesRunning.insert(id) }
        defer { movesRunning.remove(id) }
        return try await request(key: id, store: \.moveWaiters, send: message, timeout: running ? nil : timeout)
    }

    /// Say what became of one child's sandbox to the computer that holds the `sessions_start` card `requestID` (minor
    /// 100): no `reason`, the sandbox is made; a `reason`, the provider's words for why it was not.
    public func childSandbox(requestID: String, index: Int, reason: String?) async throws {
        try await send(.childSandbox(requestID: requestID, index: index, reason: reason))
    }

    /// Say that the started `session`'s turn finished in its sandbox, so its home notes it is coming home (minor 100).
    public func childFinished(session: String) async throws {
        try await send(.childFinished(session: session))
    }

    /// Gives up on the confirmation `token` names while it waits for its conversation's reply to end; the computer says at
    /// once whether it could.
    public func cancelHandoff(token: String) async throws -> HandoffResult {
        try requireHandoff()
        let id = UUID().uuidString
        return try await request(key: id, store: \.handoffWaiters, send: .cancelHandoff(requestID: id, token: token))
    }

    private func requireHandoff() throws {
        guard capabilities?.supportsProviderHandoff == true else {
            throw ConnectionError.incompatible(
                "\(HostDevice.current.computer("This computer", named: helloAck?.machineName)) cannot continue a conversation with another agent here. Update CodeConnect on it and use a private connection, then try again."
            )
        }
    }

    private typealias WaiterTable<T> = ReferenceWritableKeyPath<
        DaemonConnection, [String: [Waiter<T>]]
    >

    /// FIFO correlation. `answer_result` carries a `request_id` and
    /// `send_text_result` carries only a `session_id`, so in both
    /// cases replies for one key arrive in the order the requests were sent. With no `timeout` the request waits for
    /// its answer for as long as the connection stays up.
    private func request<T: Sendable>(
        key: String,
        store: WaiterTable<T>,
        send message: ClientMessage,
        timeout: Duration? = requestTimeout,
        expectedSession: String? = nil
    ) async throws -> T {
        guard phase.isConnected else { throw ConnectionError.notConnected }
        // One live request per key, enforced here rather than trusted to every
        // call site. Replies are correlated by position, so two concurrent
        // requests for one key could otherwise have their results swapped — and
        // a card that reports "Denied" for an answer the daemon applied as
        // "Allow" is the worst lie this app could tell.
        // Sequential re-answers are unaffected, which is what the idempotent
        // duplicate-answer path depends on.
        if self[keyPath: store][key]?.contains(where: { $0.continuation != nil }) == true {
            throw ConnectionError.transport("A request for this is already in flight")
        }
        nextTicket += 1
        let ticket = nextTicket

        return try await withCheckedThrowingContinuation { continuation in
            self[keyPath: store][key, default: []].append(
                Waiter(ticket: ticket, expectedSession: expectedSession, continuation: continuation))
            Task { [weak self] in
                guard let self else { return }
                do {
                    try await self.send(message)
                } catch {
                    // Never sent, so no reply is coming: drop it entirely.
                    self.abandon(
                        store: store, key: key, ticket: ticket, with: error, keepTombstone: false)
                    return
                }
                guard let timeout else { return }
                try? await Task.sleep(for: timeout)
                // Sent but unanswered: a late reply must not be misread as the
                // next request's — and the *caller* must not report this as
                // "nothing was sent", because the frame did leave.
                self.abandon(
                    store: store, key: key, ticket: ticket,
                    with: ConnectionError.sentButUnanswered, keepTombstone: true)
            }
        }
    }

    /// Deliver to the oldest outstanding waiter for this key. A tombstone at the
    /// head means this reply belongs to an abandoned request; it is consumed and
    /// discarded so everything behind it stays correctly aligned.
    private func deliver<T: Sendable>(store: WaiterTable<T>, key: String, value: T) {
        guard var queue = self[keyPath: store][key], !queue.isEmpty else { return }
        let waiter = queue.removeFirst()
        self[keyPath: store][key] = queue.isEmpty ? nil : queue
        waiter.continuation?.resume(returning: value)
    }

    /// Fail-closed delivery for session-bound mutations (rewind family).
    /// Validates both the envelope `session_id` and any payload `session_uid` against the
    /// head waiter's `expectedSession` (retained on tombstones too), rejecting mismatched
    /// frames without consuming tombstones or settling a retried waiter.
    private func deliverChecked<T: Sendable>(
        store: WaiterTable<T>,
        key: String,
        sessionID: String,
        payloadSessionUID: String? = nil,
        kind: String,
        value: T
    ) {
        guard var queue = self[keyPath: store][key], !queue.isEmpty else { return }
        guard let expected = queue[0].expectedSession else { return }
        let payloadMatches = payloadSessionUID.map { $0 == expected } ?? true
        guard expected == sessionID, payloadMatches else {
            unreadableFrame =
                "\(HostDevice.current.computer("The computer", named: helloAck?.machineName)) answered this \(HostDevice.current.name)’s \(kind) for one session with another session’s "
                + "result. It was ignored."
            unreadableFrameAt = Date()
            return
        }
        let waiter = queue.removeFirst()
        self[keyPath: store][key] = queue.isEmpty ? nil : queue
        waiter.continuation?.resume(returning: value)
    }

    /// Give up on one specific in-flight request; a no-op once it has been
    /// answered.
    private func abandon<T: Sendable>(
        store: WaiterTable<T>, key: String, ticket: UInt64, with error: Error, keepTombstone: Bool
    ) {
        guard var queue = self[keyPath: store][key],
            let index = queue.firstIndex(where: { $0.ticket == ticket }),
            let continuation = queue[index].continuation
        else { return }
        if keepTombstone {
            queue[index].continuation = nil
        } else {
            queue.remove(at: index)
        }
        self[keyPath: store][key] = queue.isEmpty ? nil : queue
        continuation.resume(throwing: error)
    }

    /// The socket is gone, so no reply is coming for anything — tombstones
    /// included. Clearing them here is what stops them accumulating forever.
    ///
    /// Callers are told `sentButUnanswered` rather than the transport's own
    /// error: a waiter exists from before its send until after its reply, so a
    /// socket that dies mid-flight leaves the app genuinely unable to say
    /// whether the bytes left. See `ConnectionError.sentButUnanswered`.
    private func failAllWaiters(with error: Error) {
        sandboxSignIn = nil
        startedChildren = [:]
        let answers = answerWaiters
        answerWaiters = [:]
        for queue in answers.values { for w in queue { w.continuation?.resume(throwing: error) } }

        let texts = sendTextWaiters
        sendTextWaiters = [:]
        for queue in texts.values { for w in queue { w.continuation?.resume(throwing: error) } }

        let catalogs = catalogWaiters
        catalogWaiters = [:]
        for queue in catalogs.values { for w in queue { w.continuation?.resume(throwing: error) } }

        let diffs = diffWaiters
        diffWaiters = [:]
        for queue in diffs.values { for w in queue { w.continuation?.resume(throwing: error) } }

        let runGits = runGitWaiters
        runGitWaiters = [:]
        for queue in runGits.values { for w in queue { w.continuation?.resume(throwing: error) } }
        let conflictLists = conflictsWaiters
        conflictsWaiters = [:]
        for queue in conflictLists.values { for w in queue { w.continuation?.resume(throwing: error) } }
        let conflictFiles = conflictWaiters
        conflictWaiters = [:]
        for queue in conflictFiles.values { for w in queue { w.continuation?.resume(throwing: error) } }

        let gitActions = gitActionWaiters
        gitActionWaiters = [:]
        for queue in gitActions.values { for w in queue { w.continuation?.resume(throwing: error) } }

        // Every waiter store belongs in here. One left out does not just leak: it
        // becomes a tombstone after its timeout, and the *next* good answer for
        // that key is handed to the dead waiter and dropped, so the request that
        // is actually in flight fails too. Once per reconnect, forever.
        let deletes = deleteWaiters
        deleteWaiters = [:]
        for queue in deletes.values { for w in queue { w.continuation?.resume(throwing: error) } }

        let tests = testPushWaiters
        testPushWaiters = [:]
        for queue in tests.values { for w in queue { w.continuation?.resume(throwing: error) } }

        let folderAnswers = folderTrustWaiters
        folderTrustWaiters = [:]
        for queue in folderAnswers.values { for w in queue { w.continuation?.resume(throwing: error) } }

        let githubAccounts = githubAccountWaiters
        githubAccountWaiters = [:]
        for queue in githubAccounts.values { for w in queue { w.continuation?.resume(throwing: error) } }

        for login in logins.values { login.finish(throwing: error) }
        logins.removeAll()
        let accounts = accountsWaiters
        accountsWaiters = [:]
        for queue in accounts.values { for w in queue { w.continuation?.resume(throwing: error) } }

        let interrupts = interruptWaiters
        interruptWaiters = [:]
        for queue in interrupts.values { for w in queue { w.continuation?.resume(throwing: error) } }

        let composes = composeWaiters
        composeWaiters = [:]
        for queue in composes.values { for w in queue { w.continuation?.resume(throwing: error) } }

        let puts = putFileWaiters
        putFileWaiters = [:]
        for queue in puts.values { for w in queue { w.continuation?.resume(throwing: error) } }

        let settings = settingWaiters
        settingWaiters = [:]
        for queue in settings.values { for w in queue { w.continuation?.resume(throwing: error) } }


        let rewinds = rewindWaiters
        rewindWaiters = [:]
        for queue in rewinds.values { for w in queue { w.continuation?.resume(throwing: error) } }

        let handoffs = handoffWaiters
        handoffWaiters = [:]
        for queue in handoffs.values { for w in queue { w.continuation?.resume(throwing: error) } }

        let moves = moveWaiters
        moveWaiters = [:]
        for queue in moves.values { for w in queue { w.continuation?.resume(throwing: error) } }

    }

    /// Why this `hello_ack` cannot be accepted, or `nil` when it can. Pure,
    /// so the rule is pinned by tests: the *major* version is the breaking
    /// axis and must match exactly; the minor is never refused, and what a
    /// surface offers comes from the ack's capabilities.
    static func incompatibility(of ack: HelloAck) -> String? {
        guard ack.protocolVersion != Wire.protocolVersion else { return nil }
        return differentVersion(named: ack.machineName)
    }

    /// A different version's sentence. Every computer updates itself, and so does the Mac app, so a Mac never calls
    /// either side older; the iPhone updates from the App Store, so it says what to do if its own is the older one.
    nonisolated public static func differentVersion(named name: String?) -> String {
        let computer = HostDevice.current.computer("That computer", named: name)
        #if os(macOS)
            return "\(computer) and this Mac are moving to the same version of CodeConnect. "
                + "They reconnect on their own."
        #else
            return "\(computer) runs a different version of CodeConnect. It updates on its own; if this "
                + "\(HostDevice.current.name)’s is older, update it from the App Store."
        #endif
    }

    // MARK: - Inbound

    private func handle(_ message: ServerMessage) {
        switch message {
        case .helloAck(let ack):
            let caps = ack.capabilities
            helloAck = ack
            capabilities = caps
            serverTime = ack.serverTime
            generation &+= 1
            phase = .connected(since: Date())
            // Only here: a socket that opened is not yet a daemon that
            // answered. The handshake is the first proof the link works —
            // and the end of whatever failure run was accumulating.
            dialFailure = nil
            isRedial = false
            ledger.reset()
            // The ack is also the pairing's verdict, so this dial stops being a
            // pairing dial. Left set, the retry cap below would outlive the
            // exchange it exists for and give a *paired* link four attempts to
            // survive a sleeping Mac before declaring it dead.
            dialIsForPairing = false
            // A mismatched major never reaches this handler — the receive
            // loop refuses it as incompatible before dispatch — so arriving
            // here clears any standing complaint.
            lastErrorMessage = nil
            lastErrorAt = nil
            // This scheme worked, so it is no longer "the alternate" — it is the
            // answer. A successful TLS handshake makes TLS mandatory on every
            // later dial of this pairing, including after relaunch.
            schemeAlternate = false
            if usingTLS, endpoint?.useTLS == false {
                endpoint?.useTLS = true
                onTransportSettled?()
            }
            // **A pairing code is dead the instant the daemon answers with a
            // token, so this connection stops holding one.**
            //
            // Banking it in the Keychain through `onDeviceToken` was never enough:
            // `endpoint` is what `retryNow()` and the supervise loop re-dial, and
            // it still carried the spent code. Backgrounding the app right after
            // pairing and returning was sufficient to replay it, and the daemon
            // answers `unauthorized`, which is terminal, so a phone that had
            // paired perfectly landed in a permanent failure. Measured: paired at
            // 10:31:45, "pairing code already used" at 10:32:28.
            //
            // Upgrading here rather than at the call site is what makes it
            // structural: this is the one moment the code is provably spent, and
            // afterwards no dial path can reach one, because none exists.
            // `useTLS` above is mutated from the same ack for the same reason.
            if let sandbox, let token = ack.deviceToken, !token.isEmpty {
                sandbox.token = token
            } else if let deviceToken = ack.deviceToken, !deviceToken.isEmpty {
                endpoint?.credential = .token(deviceToken)
                onDeviceToken?(deviceToken)
            }
            onConnected?()
            // The daemon has a certificate but this connection is in the clear.
            // Almost always means it just turned TLS on; a reconnect gets the
            // encrypted transport now rather than at the next cold start. The
            // ladder above puts things right if `wss://` turns out not to work.
            if caps.tls, !usingTLS, endpoint?.hostIsIPLiteral == false {
                lastErrorMessage =
                    "\(HostDevice.current.computer("Your computer")) can encrypt this connection; reconnecting with encryption."
                lastErrorAt = Date()
                schemeAlternate = true
                socket?.cancel(with: .goingAway, reason: nil)
            }
        case .answerResult(let requestID, let result):
            deliver(store: \.answerWaiters, key: requestID, value: result)
        case .sendTextResult(let sessionID, let result):
            deliver(store: \.sendTextWaiters, key: sessionID, value: result)
        case .commandCatalog(let sessionID, let result):
            deliver(store: \.catalogWaiters, key: sessionID, value: result)
        case .deleteSessionResult(let sessionUID, let result):
            deliver(store: \.deleteWaiters, key: sessionUID, value: result)
        case .testPushResult(let requestID, let result):
            deliver(store: \.testPushWaiters, key: requestID, value: result)
        case .folderTrust(let requestID, let folders):
            deliver(store: \.folderTrustWaiters, key: requestID, value: folders)
        case .githubAccount(let requestID, let account):
            deliver(store: \.githubAccountWaiters, key: requestID, value: account)
        case .sandboxSignIn(let state):
            sandboxSignIn = state
        case .startedChildren(let requestID, let children):
            startedChildren[requestID] = children
        case .accountLoginStarted(let id, let link, let needsCode, let hint, let userCode):
            logins[id]?.yield(.started(link: link, needsCode: needsCode, hint: hint, userCode: userCode))
        case .accounts(let requestID, let book):
            if let id = requestID, let login = logins.removeValue(forKey: id) {
                if let accountID = book.signedInAccountID,
                   let row = book.accounts.first(where: { $0.id == accountID }),
                   row.signedIn == true, row.providerID?.isEmpty == false {
                    login.yield(.finished(accountID: accountID, book: book))
                    login.finish()
                } else {
                    login.finish(throwing: ConnectionError.transport("The computer could not verify the account."))
                }
            }
            // A pushed listing names no request: the model keeps it (AppModel's own handling).
            if let requestID { deliver(store: \.accountsWaiters, key: requestID, value: book) }
        case .accountsRefused(let requestID, let code, let message):
            logins.removeValue(forKey: requestID)?.finish(throwing: AccountsRefusal(code: code, message: message))
            guard let waiter = accountsWaiters[requestID]?.first(where: { $0.continuation != nil }) else { break }
            abandon(
                store: \.accountsWaiters, key: requestID, ticket: waiter.ticket, with: AccountsRefusal(message: message),
                keepTombstone: false)
        case .diff(let diff):
            deliver(store: \.diffWaiters, key: diff.sessionID, value: diff)
        case .runGit(let reply):
            deliver(store: \.runGitWaiters, key: reply.sessionID, value: reply)
        case .conflicts(let reply):
            deliver(store: \.conflictsWaiters, key: reply.sessionID, value: reply)
        case .conflict(let reply):
            deliver(store: \.conflictWaiters, key: Self.conflictKey(session: reply.sessionID, path: reply.path), value: reply)
        case .gitActionResult(let requestID, _, let result):
            deliver(store: \.gitActionWaiters, key: requestID, value: result)
        // **The echoed session is checked, not ignored.** Correlation is by
        // request id, which is this phone's own UUID, so a collision is
        // negligible — but a daemon bug that answered one session's request with
        // another's would settle the wrong control with the right-looking id,
        // and that is a lie the app would have no way to notice. It costs a
        // string compare to refuse instead.
        case .interruptResult(let sessionID, let requestID, let result):
            guard acceptMutationResult(sessionID: sessionID, requestID: requestID, kind: "interrupt")
            else { break }
            deliver(store: \.interruptWaiters, key: requestID, value: result)
        case .composeResult(let sessionID, let requestID, let result):
            guard acceptMutationResult(sessionID: sessionID, requestID: requestID, kind: "compose")
            else { break }
            deliver(store: \.composeWaiters, key: requestID, value: result)
        case .putFileResult(let uploadID, let result):
            deliver(store: \.putFileWaiters, key: uploadID, value: result)
        case .settingResult(let sessionID, let requestID, let result):
            guard acceptMutationResult(sessionID: sessionID, requestID: requestID, kind: "setting")
            else { break }
            deliver(store: \.settingWaiters, key: requestID, value: result)
        case .rewindResult(let sessionID, let requestID, let result):
            let payloadUID: String? =
                if case .applied(_, let appliedUID, _, _, _, _) = result { appliedUID } else { nil }
            deliverChecked(
                store: \.rewindWaiters, key: requestID, sessionID: sessionID,
                payloadSessionUID: payloadUID, kind: "rewind", value: result)
        case .handoffResult(let sessionID, let requestID, let result):
            // A cancel names no session, and its answer names the old session's, or none when the computer holds no
            // such summary: only a request that expects no session takes either.
            if handoffWaiters[requestID]?.first?.expectedSession == nil {
                deliver(store: \.handoffWaiters, key: requestID, value: result)
            } else {
                deliverChecked(
                    store: \.handoffWaiters, key: requestID, sessionID: sessionID, kind: "handoff", value: result)
            }
        case .moveState(let state):
            let onTheWay = [.claimed, .waiting, .sending, .fetching].contains(state.stage) && state.reason == nil
            if !(movesRunning.contains(state.moveID) && onTheWay) {
                deliver(store: \.moveWaiters, key: state.moveID, value: state)
            }
        case .error(let code, let message):
            lastErrorMessage = "\(message) (\(code))"
            lastErrorAt = Date()
            // The one place a string arrives having been written by the daemon.
            lastDaemonErrorMessage = lastErrorMessage
            lastDaemonErrorAt = lastErrorAt
        case .unknown(let type):
            // **Never swallowed.** A frame type this build cannot read is the
            // difference between a five-minute fix and a day whenever the Mac
            // adds message types, and the reader deserves to know the Mac is
            // telling them something this app cannot hear.
            unreadableFrame =
                "This \(HostDevice.current.noun) cannot read a “\(Self.boundedType(type))” message from \(HostDevice.current.computer("the computer", named: helloAck?.machineName))."
            unreadableFrameAt = Date()
        case .pong, .sessions, .sessionTitle, .event, .historyEnd, .projects, .startSessionResult, .projectGit,
            .folderListing, .createFolderResult, .machineStats, .peers, .terminalOpened, .terminalOutput,
            .terminalCredit, .terminalClosed:
            break
        }
        onMessage?(message)
    }

    /// Whether a mutation result may settle the request it names.
    ///
    /// The phone records which session each request was sent for; a reply whose
    /// echoed `session_id` is a different one is dropped and reported rather
    /// than delivered. The waiter then times out honestly instead of being
    /// resumed with another session's outcome.
    private func acceptMutationResult(sessionID: String, requestID: String, kind: String) -> Bool {
        guard let expected = mutationSessions[requestID] else { return true }
        guard expected == sessionID else {
            unreadableFrame =
                "\(HostDevice.current.computer("The computer", named: helloAck?.machineName)) answered this \(HostDevice.current.name)’s \(kind) for one session with another session’s "
                + "result. It was ignored."
            unreadableFrameAt = Date()
            return false
        }
        mutationSessions.removeValue(forKey: requestID)
        return true
    }

    /// The best account of a failure available after `since`, whoever wrote it.
    /// Used to explain a request that timed out rather than inventing a reason
    /// for it — but never as a quotation. See `daemonErrorReported(since:)`.
    public func errorReported(since: Date) -> String? {
        guard let lastErrorAt, lastErrorAt >= since else { return nil }
        return lastErrorMessage
    }

    /// What the **daemon** said after `since`, verbatim, or nil if it said
    /// nothing. The only string in this class that may be quoted to the reader
    /// as the Mac's own words.
    public func daemonErrorReported(since: Date) -> String? {
        guard let lastDaemonErrorAt, lastDaemonErrorAt >= since else { return nil }
        return lastDaemonErrorMessage
    }

    /// Feed a decoded frame through the real inbound path, as though it had
    /// arrived on the socket.
    ///
    /// **Ships**, because the sample fleet is replayed through it: what a reader
    /// without a Mac sees is then what the wire produces, rather than a second,
    /// simpler mock that nobody tests and everybody trusts.
    ///
    /// It deliberately does **not** stamp contact, and it puts `phase` back
    /// where it found it: a `hello_ack` is how a real socket becomes an
    /// established link, so `handle` promotes the phase on one — correctly, for
    /// a frame that arrived. Replayed, that promotion is the app telling itself
    /// it is connected to a Mac it never dialled, and link health is derived
    /// from exactly these two values. The ack is still ingested for everything
    /// else it carries, because what a daemon can do is what decides which
    /// surfaces are real.
    public func ingest(_ message: ServerMessage) {
        let phaseBeforeIngest = phase
        handle(message)
        phase = phaseBeforeIngest
    }

    #if DEBUG
        /// Test seam: resolve answers locally instead of over the socket.
        ///
        /// Exists for exactly one reason: the Deck's *advance* behaviour — the
        /// stack moving on, the count ticking down, the fleet-clear state — can
        /// only be exercised when answers resolve, and arranging three agents
        /// blocked at three risk classes on a live Mac on demand is not
        /// something a test can rely on. The real answer path, with a real
        /// daemon and a real ledger, is covered by `ApprovalFlowUITests`; this
        /// seam never runs in a release build and never runs without the
        /// `-CC_FIXTURE` launch argument.
        public var fixtureAnswers = false

        /// Test seam: feed a frame through the real inbound path *and* let it
        /// read as a link being spoken to — the contact stamp, and whatever
        /// phase the frame implies.
        ///
        /// Debug builds only, and that is the whole difference from `ingest`: a
        /// test drives screens whose every action link health gates, and the
        /// sample fleet must never claim the link this one hands it.
        public func injectForTesting(_ message: ServerMessage, at date: Date = .now) {
            lastContactAt = date
            handle(message)
        }

        /// Test seam: report a live link without one.
        ///
        /// Needed because link health gates every action, so a fixture run with
        /// an idle connection could only ever demonstrate disabled buttons.
        public func simulateConnectedForTesting() {
            phase = .connected(since: Date())
            lastContactAt = Date()
        }

        /// Test seam: where a sandbox link stands, as a pause, a wake, the provider's cap or a refused sign-in leave it.
        public func simulateSandboxForTesting(
            paused: Bool = false, waking: Bool = false, atCap: Bool = false, quietAt: Date? = nil, signIn: SandboxSignInState? = nil
        ) {
            sandboxPaused = paused
            sandboxWaking = waking
            sandboxAtCap = atCap
            sandboxQuietAt = quietAt
            sandboxSignIn = signIn
        }

        /// Test seam: the link drops as a closed socket drops it: waiters fail, and `onDisconnected` runs.
        public func simulateDisconnectForTesting() {
            close(socket: nil, session: nil)
        }

        /// Test seam: put the link in a phase without the socket that would
        /// get it there — a drop (`.connecting`), a refusal (`.failed`).
        public func setPhaseForTesting(_ phase: Phase) {
            self.phase = phase
        }

        /// Test seam: a link the computer refused, for `refusal`, with the sentence it gave.
        public func setRefusedForTesting(_ refusal: ConnectionRefusal, reason: String) {
            phase = .failed(reason: reason)
            self.refusal = refusal
        }

        /// Test seam: answer `deleteSession` locally, and record what was asked.
        ///
        /// **Without this, the removal tests were unfalsifiable.** An `AppModel`
        /// built in a test has no socket, so `deleteSession` throws
        /// `notConnected` and `removeSession`'s `try?` turns that into the same
        /// `nil` its guards produce. Every gate test therefore passed whether or
        /// not the gate existed — measured by deleting the guards, which changed
        /// nothing. The count is what makes the difference observable: a request
        /// that was never sent is a different fact from one that was sent and
        /// refused, and only that distinction tests a gate.
        public var deleteStub: ((String) async throws -> DeleteSessionResult)?
        /// Test seam: answer `runGit` locally, so a fixture can say what a run's repository holds.
        public var runGitStub: ((String) async throws -> RunGitReply)?
        /// Test seam: answer `archiveRun` locally, so a fixture can archive a run, or refuse to.
        public var archiveStub: ((String) async throws -> GitActionResult)?
        /// Test seam: answer `setMode` locally, as `-CC_FIXTURE_SETTING` says (`Fixtures.settingResult`), given the run's
        /// session and the mode asked for.
        public var modeStub: ((String, String) -> SettingResult)?
        /// Test seam: answer `setModel` locally, as `-CC_FIXTURE_SETTING` says.
        public var modelStub: (() -> SettingResult)?
        /// Test seam: answer `testPush` locally.
        var testPushStub: ((String) async throws -> TestPushResult)?
        /// Uids passed to `deleteSession`, in order, whether stubbed or not.
        private(set) var deleteRequests: [String] = []
        /// Test seam: answer `sendText` locally, and record each request's
        /// identity — the retry-recognition tests need to see whether two
        /// attempts carried the same `request_id`, which no result can say.
        public var sendTextStub: ((String, String) async throws -> SendTextResult)?
        /// Test seam: answer `commandCatalog` locally.
        var catalogStub: ((String) async throws -> CommandCatalogResult)?
        private(set) var sendTextIdentities: [(requestID: String?, payloadHash: String?)] = []
        /// The upload ids each `sendText` and `compose` carried, in order, whether stubbed or not.
        public private(set) var sentAttachments: [[String]] = []
        /// Test seam: answer each `put_file` chunk locally, given the frame that would have been sent.
        public var putFileStub: ((ClientMessage) async throws -> PutFileResult)?

        /// Test seam: take a frame here instead of writing it to the socket. An
        /// `AppModel` built in a test has no socket, so without it every send
        /// fails; throwing here is how a *failed* write is reached. It stands in
        /// for the socket and the framing both, so a test holding it proves what
        /// the app sends, not what goes on the wire.
        public var sendStub: ((ClientMessage) throws -> Void)?

        /// Test seam: claim a set of capabilities without a handshake.
        ///
        /// `DaemonProfile` is derived from the ack, so a test that wants to
        /// exercise a capability gate has to be able to set both sides of it —
        /// otherwise "the daemon cannot delete" is indistinguishable from "there
        /// is no daemon".
        /// `deviceID` defaults to a real-looking id because that is what a
        /// paired connection has; pass `nil` to model a static-token session,
        /// which has no device row and whose push registration the daemon
        /// refuses outright. `machineName` is the computer's own name, as a
        /// daemon of minor 25 or later reports it.
        func simulateCapabilitiesForTesting(
            _ capabilities: Capabilities, minor: UInt32, deviceID: String? = "dev-test", machineName: String? = nil
        ) {
            helloAck = HelloAck(
                protocolVersion: Wire.protocolVersion, protocolMinor: minor,
                serverTime: "", capabilities: capabilities, deviceToken: nil,
                deviceID: deviceID, deviceName: nil, machineName: machineName)
            self.capabilities = capabilities
        }
    #endif


    // MARK: - Identity

    /// Stable per-install id so the daemon's logs can tell two phones apart.
    /// One device is one identity wherever it shows up on the Mac.
    private static var installationID: String { DeviceIdentity.installationID }

    /// The name this app says hello with. The daemon records the Mac app's,
    /// "CodeConnect Mac", as where its answers came from (`AnsweredOn` in ccd's
    /// protocol), so it is not renamed lightly.
    static let clientName = "CodeConnect \(HostDevice.current.name)"

    /// What this device calls itself in the computer's list of paired devices (minor 44): a Mac's computer name,
    /// the one its own daemon reports for it; on an iPhone, "iPhone", all an app may read of the phone's name.
    static var deviceName: String {
        #if os(macOS)
            Host.current().localizedName ?? HostDevice.current.name
        #else
            HostDevice.current.name
        #endif
    }
}

/// Just the discriminator, for a frame whose *body* would not decode.
///
/// `ServerMessage`'s own decode fails as a whole on one bad field, which leaves
/// the reader with "something arrived and it was wrong". This reads the one key
/// every frame on this wire carries, so the report can name what was dropped.
private struct FrameType: Decodable {
    let type: String
}

extension DaemonConnection {
    /// A frame type is a wire word, not prose, and it is shown in a banner the
    /// fleet draws above everything. Unbounded, a pathological one would own the
    /// screen — so it is clipped, and the clip is visible.
    fileprivate static func boundedType(_ type: String) -> String {
        let limit = 64
        guard type.count > limit else { return type }
        return type.prefix(limit) + "…"
    }
}
