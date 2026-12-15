import Foundation
import Observation

/// The link to a new sandbox's daemon that carries its agent's sign-in (minor 96).
@MainActor
public protocol SandboxSignInLink: AnyObject {
    /// Where the sign-in stands, as the sandbox last said it.
    var state: SandboxSignInState? { get }
    /// Connects to the sandbox; throws when it does not answer.
    func open(_ record: SandboxRecord) async throws
    func begin(agent: String) async throws
    func submit(code: String) async throws
    func cancel() async
    func close()
}

/// The sign-in link over a daemon connection to the sandbox.
@MainActor
public final class SandboxDaemonLink: SandboxSignInLink {
    private let connection = DaemonConnection()
    private let client: any SandboxClient

    public init(client: any SandboxClient) { self.client = client }

    public var state: SandboxSignInState? { connection.sandboxSignIn }

    public func open(_ record: SandboxRecord) async throws {
        connection.startSandbox(record, client: client, wake: false)
        for _ in 0..<600 {
            if connection.phase.isConnected { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw SandboxError.timeout
    }

    public func begin(agent: String) async throws { try await connection.startSandboxSignIn(agent: agent) }
    public func submit(code: String) async throws { try await connection.submitSandboxSignInCode(code) }
    public func cancel() async { try? await connection.cancelSandboxSignIn() }
    public func close() { connection.stop() }
}

/// **A session begun in a sandbox from Start** (C5): the sandbox is made, its agent is signed in by the person, home
/// sends the folder, and the session opens. The steps are the engine's own, in its order (`SandboxMove.out`): a
/// Cancel at any of them gives the start up and deletes the half-made sandbox.
@MainActor @Observable
public final class SandboxStartFlow {
    public enum Step: Int, Comparable, CaseIterable, Sendable {
        case making, configuring, signingIn, sending, opening
        public static func < (a: Step, b: Step) -> Bool { a.rawValue < b.rawValue }
    }

    public enum Outcome: Equatable, Sendable {
        case running
        case opened(session: String)
        case failed(String)
        /// The person cancelled; nothing is left.
        case cancelled
    }

    public struct Line: Identifiable, Equatable, Sendable {
        public enum Mark: Sendable { case done, running, waiting, needsYou }
        public let id: Step
        public let mark: Mark
        public let text: String
    }

    /// What the live start does: the provider's client, home's side of the move, the folder to send, the sign-in link,
    /// and opening the session once it is in the sandbox.
    public struct Doing: Sendable {
        let client: @Sendable () async throws -> any SandboxClient
        let home: SandboxMove.Home
        let records: SandboxMove.Records
        let start: SandboxStart
        let link: @MainActor @Sendable (any SandboxClient) -> any SandboxSignInLink
        let open: @MainActor @Sendable (SandboxRecord, any SandboxClient) async throws -> Void

        public init(
            client: @escaping @Sendable () async throws -> any SandboxClient, home: @escaping SandboxMove.Home,
            records: SandboxMove.Records = .synced, start: SandboxStart,
            link: @escaping @MainActor @Sendable (any SandboxClient) -> any SandboxSignInLink,
            open: @escaping @MainActor @Sendable (SandboxRecord, any SandboxClient) async throws -> Void
        ) {
            self.client = client
            self.home = home
            self.records = records
            self.start = start
            self.link = link
            self.open = open
        }
    }

    public let provider: SandboxProvider
    public let agent: StartAgent
    /// The folder's name and the home computer's, as the steps say them.
    public let folder: String
    public let home: String
    /// The first message, which goes once the session is open.
    public let message: String
    public private(set) var step: Step = .making
    public private(set) var outcome: Outcome = .running
    /// The sign-in as the sandbox last said it.
    public private(set) var signIn: SandboxSignInState?
    /// The account approved, once it is.
    public private(set) var email: String?

    @ObservationIgnored private let doing: Doing
    @ObservationIgnored private var link: (any SandboxSignInLink)?
    @ObservationIgnored private var client: (any SandboxClient)?
    @ObservationIgnored private var task: Task<Void, Never>?

    public init(provider: SandboxProvider, agent: StartAgent, folder: String, home: String, message: String, doing: Doing) {
        self.provider = provider
        self.agent = agent
        self.folder = folder
        self.home = home
        self.message = message
        self.doing = doing
    }

    /// Makes the sandbox and goes on from step to step by itself; once only.
    public func begin() {
        guard task == nil else { return }
        task = Task { [self] in
            do {
                let client = try await doing.client()
                self.client = client
                let move = SandboxMove(provider: provider, client: client, records: doing.records, home: doing.home)
                let record = try await move.out(
                    session: nil, start: doing.start, place: provider.displayName, size: SandboxSize(), homeName: home,
                    made: { await self.advance(.configuring) },
                    signIn: { _, record in try await self.signIn(record) })
                advance(.opening)
                try await doing.open(record, client)
                outcome = .opened(session: record.sessionID)
            } catch is CancellationError {
                outcome = .cancelled
            } catch {
                outcome = signIn?.step == .cancelled ? .cancelled : .failed(error.localizedDescription)
            }
        }
    }

    private func advance(_ next: Step) { if next > step { step = next } }

    private func signIn(_ record: SandboxRecord) async throws {
        advance(.signingIn)
        let link = doing.link(client!)
        self.link = link
        defer {
            link.close()
            self.link = nil
        }
        do {
            try await link.open(record)
            try await link.begin(agent: agent.rawValue)
            while true {
                try Task.checkCancellation()
                if let state = link.state {
                    signIn = state
                    if state.step == .signedIn {
                        email = state.email
                        advance(.sending)
                        return
                    }
                    if state.step == .cancelled { throw CancellationError() }
                }
                try await Task.sleep(for: .milliseconds(200))
            }
        } catch {
            await link.cancel()
            throw error
        }
    }

    /// The code Claude's page showed, carried to the sandbox's prompt and not kept.
    public func submit(code: String) {
        Task { try? await link?.submit(code: code) }
    }

    /// After a sign-in that failed or ran out: a new link and code.
    public func tryAgain() {
        Task { try? await link?.begin(agent: agent.rawValue) }
    }

    /// Stops the start; the half-made sandbox is deleted by the engine.
    public func cancel() { task?.cancel() }

    // MARK: What the page says

    /// The signed-in step waits on the person while the sign-in is open, failed or run out.
    private var needsYou: Bool {
        guard let state = signIn else { return false }
        return state.step == .waiting || state.step == .failed || state.step == .expired
    }

    public var headline: String { SandboxStartWords.headline(step, agent: agent, folder: folder) }

    public var lines: [Line] {
        let opened = if case .opened = outcome { true } else { false }
        return Step.allCases.map { step in
            let mark: Line.Mark = opened || step < self.step ? .done : step == self.step ? (step == .signingIn && needsYou ? .needsYou : .running) : .waiting
            let text = switch mark {
            case .done: SandboxStartWords.done(step, provider: provider, agent: agent, folder: folder, home: home, email: email)
            case .running, .needsYou: SandboxStartWords.doing(step, agent: agent, folder: folder)
            case .waiting: SandboxStartWords.doing(step, agent: agent, folder: folder)
            }
            return Line(id: step, mark: mark, text: text)
        }
    }
}

/// The words of Start in a sandbox, in the words both apps say it in.
public enum SandboxStartWords {
    /// The step under way, as the page's heading says it and its line while it runs.
    public static func doing(_ step: SandboxStartFlow.Step, agent: StartAgent, folder: String) -> String {
        switch step {
        case .making: "Making the sandbox"
        case .configuring: "Configuring \(agent.displayName)"
        case .signingIn: "Signing in to \(agent.shortName)"
        case .sending: "Sending \(folder)"
        case .opening: "Opening the session"
        }
    }

    public static func headline(_ step: SandboxStartFlow.Step, agent: StartAgent, folder: String) -> String {
        doing(step, agent: agent, folder: folder)
    }

    /// A step done.
    public static func done(
        _ step: SandboxStartFlow.Step, provider: SandboxProvider, agent: StartAgent, folder: String, home: String, email: String?
    ) -> String {
        switch step {
        case .making: "\(provider.displayName) made a sandbox · \(StartSandboxWords.size)"
        case .configuring: "Configured \(agent.displayName)"
        case .signingIn: email.map { "Signed in as \($0)" } ?? "Signed in to \(agent.shortName)"
        case .sending: "\(home) sent \(folder)"
        case .opening: "Opened the session"
        }
    }

    /// Claude's page: the link, then the code it shows pasted into CodeConnect.
    public static let claudeLink = "claude.ai"
    public static let claudeBefore = "Open "
    public static let claudeAfter = " to sign in, then paste the code it shows here"
    public static let signIn = "Sign In"
    public static let cancel = "Cancel"
    public static let tryAgain = "Try Again"
    public static let close = "Close"
    public static func failedTitle(_ provider: SandboxProvider) -> String { "Couldn’t start in \(provider.displayName)" }
    public static let codePlaceholder = "Paste the code"
    public static let startAgain = "Start again"
    public static func failedTitle(_ agent: StartAgent, in provider: SandboxProvider) -> String {
        "\(agent.displayName) didn’t start in \(provider.displayName)."
    }
    public static let codexDeviceNote = "Device code sign-in must be on in ChatGPT’s security settings"
    public static let codexSettingsURL = "https://chatgpt.com/#settings/Security"

    /// Codex: the page and the code to enter there, then the time left.
    public static func codexOpen(_ host: String, code: String) -> String { "Open \(host) and enter \(code)" }

    public static func timeLeft(_ seconds: Int) -> String {
        let minutes = max(1, (seconds + 59) / 60)
        return "\(minutes) minute\(minutes == 1 ? "" : "s") left"
    }
}

#if DEBUG
    extension SandboxStartFlow {
        /// A start standing at `step` with the sign-in as given, for the renders; it makes nothing and `begin` does nothing
        /// more than any started flow does.
        public static func fixture(
            provider: SandboxProvider = .e2b, agent: StartAgent = .claude, folder: String = "local-ai", home: String = "lumen5090",
            step: Step, signIn: SandboxSignInState? = nil, email: String? = nil, outcome: Outcome = .running
        ) -> SandboxStartFlow {
            let flow = SandboxStartFlow(
                provider: provider, agent: agent, folder: folder, home: home, message: "",
                doing: .init(
                    client: { throw SandboxError.timeout }, home: { _ in MoveState(moveID: "", stage: .unknown) },
                    start: SandboxStart(cwd: "/", agent: agent.rawValue), link: { _ in fatalError("a fixture opens no link") },
                    open: { _, _ in }))
            flow.step = step
            flow.signIn = signIn
            flow.email = email
            flow.outcome = outcome
            flow.task = Task {}
            return flow
        }
    }
#endif
