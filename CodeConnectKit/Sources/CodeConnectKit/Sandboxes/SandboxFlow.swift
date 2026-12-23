import Foundation
import Observation

/// The link to a new sandbox's daemon that carries its agent's sign-in (minor 96).
@MainActor
public protocol SandboxSignInLink: AnyObject {
    /// Where the sign-in stands, as the sandbox last said it.
    var state: SandboxSignInState? { get }
    /// Connects to the sandbox; throws when it does not answer.
    func open(_ record: SandboxRecord) async throws
    /// `again`: a new sign-in of an agent that is signed in already (its sign-in was refused).
    func begin(agent: String, again: Bool) async throws
    func submit(code: String) async throws
    func cancel() async
    func close()
}

/// The agent's sign-in in a sandbox as the person approves it (C5), on any device: where it stands, the code they bring
/// back, Try Again and Cancel. The flow of the device starting or moving the session is one; another device's link to
/// the sandbox of a session being started is the other (`SandboxStartSignIn`).
@MainActor
public protocol SandboxSignInApproval {
    var agent: StartAgent { get }
    var signIn: SandboxSignInState? { get }
    func submit(code: String)
    func tryAgain()
    func cancel()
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

    public func begin(agent: String, again: Bool) async throws { try await connection.startSandboxSignIn(agent: agent, again: again) }
    public func submit(code: String) async throws { try await connection.submitSandboxSignInCode(code) }
    public func cancel() async { try? await connection.cancelSandboxSignIn() }
    public func close() { connection.stop() }
}

/// **A session going into a sandbox, or coming home from one, as the person watches it** (C5, C9, C11, C14): begun
/// there from Start, moved there, or started there by an agent; the sandbox is made, its agent is signed in by the
/// person, home sends the folder, and the session opens. Its agent signs in again there when its sign-in was refused.
/// The steps are the engine's own, in its order (`SandboxMove.out`): a Cancel before home sends gives it up and deletes
/// the half-made sandbox. Coming home is one step the person waits for, then the sandbox is gone.
@MainActor @Observable
public final class SandboxFlow: SandboxSignInApproval {
    /// What the flow does: a new session begun in a sandbox, an existing one moved out, one an agent started, one
    /// brought home, an agent signed in again.
    public enum Kind: Equatable, Sendable { case start, moveOut, child, moveHome, signInAgain }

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
        /// How long the step took, once it is done: "1.6s", "41s", "2m 3s".
        public let took: String?
    }

    /// What the flow does at its engine.
    public enum Job: Sendable {
        case start(SandboxStart)
        case computer(SandboxStart, folderID: String, agentID: String, model: String?, effort: String?,
                      remove: @Sendable (String) async -> Bool)
        /// The session `uid`, which its home holds, moved out.
        case moveOut(session: String)
        /// A child the card `requestID` started; `say` speaks to the computer that holds the card.
        case child(StartedChild, requestID: String, say: @Sendable (ClientMessage) async throws -> Void)
        /// The session `record` names, brought home.
        case moveHome(SandboxRecord)
        /// The agent of the session `record` names, signed in again in its sandbox, which is woken for it.
        case signInAgain(SandboxRecord)
    }

    /// What the live flow does: the provider's client, home's side of the move, what to do, the sign-in link, and
    /// opening the session once it is in the sandbox (for a move home, letting its link go).
    public struct Doing: Sendable {
        let client: @Sendable () async throws -> any SandboxClient
        let home: SandboxMove.Home
        let records: SandboxMove.Records
        let job: Job
        let link: @MainActor @Sendable (any SandboxClient) -> any SandboxSignInLink
        let open: @MainActor @Sendable (SandboxRecord, any SandboxClient) async throws -> Void

        public init(
            client: @escaping @Sendable () async throws -> any SandboxClient, home: @escaping SandboxMove.Home,
            records: SandboxMove.Records = .synced, job: Job,
            link: @escaping @MainActor @Sendable (any SandboxClient) -> any SandboxSignInLink,
            open: @escaping @MainActor @Sendable (SandboxRecord, any SandboxClient) async throws -> Void
        ) {
            self.client = client
            self.home = home
            self.records = records
            self.job = job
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
    /// When the person asked, as the first row says it.
    public let asked: Date
    /// The size the sandbox is made in.
    public let size: SandboxSize
    public private(set) var step: Step
    public private(set) var outcome: Outcome = .running
    /// The sign-in as the sandbox last said it.
    public private(set) var signIn: SandboxSignInState?
    /// The account approved, once it is.
    public private(set) var email: String?
    /// The session a start's home claimed for it, or a sign-in's sandbox was recorded for.
    private var claimed: String?
    /// How long each step took, once it is done.
    private var took: [Step: TimeInterval] = [:]

    @ObservationIgnored private let doing: Doing
    @ObservationIgnored private var link: (any SandboxSignInLink)?
    @ObservationIgnored private var client: (any SandboxClient)?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var stepBegan = Date()

    public var kind: Kind {
        switch doing.job {
        case .start, .computer: .start
        case .moveOut: .moveOut
        case .child: .child
        case .moveHome: .moveHome
        case .signInAgain: .signInAgain
        }
    }

    /// The session the flow is about, once it is known: the one moved, started or brought home; a start knows it once
    /// its home claims it.
    public var session: String? {
        switch doing.job {
        case .start, .computer: if case .opened(let uid) = outcome { uid } else { claimed }
        case .moveOut(let uid): uid
        case .child(let child, _, _): child.sessionUID
        case .moveHome(let record), .signInAgain(let record): record.sessionID
        }
    }

    public init(
        provider: SandboxProvider, agent: StartAgent, folder: String, home: String, message: String, doing: Doing,
        asked: Date = Date()
    ) {
        self.provider = provider
        self.agent = agent
        self.folder = folder
        self.home = home
        self.message = message
        self.doing = doing
        self.asked = asked
        if case .child(let child, _, _) = doing.job {
            size = (try? SandboxSize(provider: provider, terms: child.size)) ?? SandboxSize()
        } else {
            size = SandboxSize()
        }
        step = switch doing.job {
        case .moveHome: .sending
        case .signInAgain: .signingIn
        default: .making
        }
    }

    /// Makes the sandbox and goes on from step to step by itself; once only.
    public func begin() {
        guard task == nil else { return }
        task = Task { [self] in
            do {
                switch doing.job {
                case .moveHome(let record): try await bringHome(record)
                case .signInAgain(let record): try await signInAgain(record)
                default: try await go()
                }
            } catch is CancellationError {
                outcome = .cancelled
            } catch {
                outcome = signIn?.step == .cancelled ? .cancelled : .failed(error.localizedDescription)
            }
        }
    }

    static func sessionID(at date: Date = .now) -> String {
        let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")
        let ms = Int(date.timeIntervalSince1970 * 1000)
        return String((0..<10).reversed().map { alphabet[(ms >> ($0 * 5)) & 31] } + (0..<16).map { _ in alphabet.randomElement()! })
    }

    private func go() async throws {
        let client: any SandboxClient
        do {
            client = try await doing.client()
        } catch {
            // A row of the card is answered with the provider's words, so the agent's call is not left waiting.
            if case .child(let child, let requestID, let say) = doing.job {
                try? await say(.childSandbox(requestID: requestID, index: child.index, reason: error.localizedDescription))
            }
            throw error
        }
        self.client = client
        let ask = doing.home
        let move = SandboxMove(provider: provider, client: client, records: doing.records) { message in
            let state = try await ask(message)
            if case .claimMove = message, state.stage == .claimed { await self.claim(state.sessionUID) }
            return state
        }
        let made: @Sendable () async -> Void = { await self.advance(.configuring) }
        let signIn: @Sendable (ActiveSandbox, SandboxRecord) async throws -> Void = { _, record in try await self.signIn(record) }
        let record: SandboxRecord
        switch doing.job {
        case .computer(let start, let folderID, let agentID, let model, let effort, let remove):
            guard move.budget.seconds(cpus: size.cpus) > 0 else { throw SandboxMove.Failure.refused("The monthly cap has been reached.") }
            let uid = Self.sessionID(), secret = SandboxMove.secret(), id = SandboxMove.newID()
            let path = "/work/" + (start.cwd as NSString).lastPathComponent
            let box = try await client.make(name: SandboxRecord.name(uid, agentOnComputer: true), sessionID: uid, secret: secret, size: size)
            var workspace = SandboxRecord(provider: provider, id: box.id, project: client.project, size: size, sessionID: uid,
                                          home: home, secret: secret, root: "/cc")
            workspace.folderComputerID = folderID
            workspace.agentComputerID = agentID
            workspace.workspaceCWD = path
            record = workspace
            var answer: MoveStage?
            do {
                try doing.records.save(record)
                advance(.configuring)
                _ = try await client.command(SandboxMove.paths(root: "/cc", folder: path), in: box)
                try await client.startCCD(in: box, sessionID: uid, secret: secret, root: record.root)
                try Task.checkCancellation()
                advance(.sending)
                let reach = SandboxReach(address: box.address, headers: box.headers, secret: secret)
                let sent = try await ask(.workspaceMove(moveID: id, sessionUID: uid, direction: .out, cwd: start.cwd,
                                                       workspaceCWD: path, reach: reach))
                guard sent.stage == .moved else { throw SandboxMove.Failure.refused(sent.reason ?? FleetWords.refusedPlainly) }
                advance(.opening)
                claimed = uid
                let reply = try await ask(.sandboxReach(id, uid, start.agent, provider.displayName, reach, model: model, effort: effort))
                answer = reply.stage
                guard reply.stage == .moved else { throw SandboxMove.Failure.refused(reply.reason ?? FleetWords.refusedPlainly) }
                try await doing.open(record, client)
                opened(uid)
            } catch {
                await Task {
                    if claimed != nil, answer != .failed {
                        guard answer == .moved else { return }
                        if case SandboxMove.Failure.stoppedShort = error { return }
                        guard await remove(uid) else { return }
                    }
                    _ = try? await ask(.workspaceControl(id, uid, "forget"))
                    await move.delete(record)
                }.value
                throw error
            }
            return
        case .start(let start):
            record = try await move.out(
                session: nil, start: start, place: provider.displayName, size: size, homeName: home, made: made, signIn: signIn)
        case .moveOut(let session):
            record = try await move.out(
                session: session, place: provider.displayName, size: size, homeName: home, made: made, signIn: signIn)
        case .child(let child, let requestID, let say):
            // The child's agent starts as the sandbox opens: its brief is the first message.
            record = try await SandboxChildren(move: move, say: say).begin(
                child, requestID: requestID, homeName: home, signIn: { _, record in try await self.signIn(record) },
                start: { record in
                    await self.advance(.opening)
                    try await self.doing.open(record, client)
                })
            opened(record.sessionID)
            return
        case .moveHome, .signInAgain: return
        }
        advance(.opening)
        try await doing.open(record, client)
        opened(record.sessionID)
    }

    /// Brings the session home; `doing.open` then lets the sandbox's link go.
    private func bringHome(_ record: SandboxRecord) async throws {
        let client = try await doing.client()
        self.client = client
        let move = SandboxMove(provider: provider, client: client, records: doing.records, home: doing.home)
        do {
            try await move.home(record)
        } catch SandboxMove.Failure.stoppedShort(let moveID, let reason) {
            // The move holds at home with the sandbox kept: given up, so the session stays where it was.
            try? await move.cancel(moveID: moveID, direction: .home, record: record)
            throw SandboxMove.Failure.refused(reason)
        }
        advance(.opening)
        try await doing.open(record, client)
        opened(record.sessionID)
    }

    /// The sandbox is woken, and its agent signs in again there; the session carries on by itself after.
    private func signInAgain(_ record: SandboxRecord) async throws {
        let client = try await doing.client()
        self.client = client
        _ = try await client.wake(record.id)
        try await signIn(record)
        try await doing.open(record, client)
        opened(record.sessionID)
    }

    private func claim(_ session: String?) {
        claimed = session
    }

    private func opened(_ session: String) {
        took[step] = Date().timeIntervalSince(stepBegan)
        outcome = .opened(session: session)
    }

    private func advance(_ next: Step) {
        guard next > step else { return }
        took[step] = Date().timeIntervalSince(stepBegan)
        stepBegan = Date()
        step = next
    }

    private func signIn(_ record: SandboxRecord) async throws {
        claimed = record.sessionID
        advance(.signingIn)
        let link = doing.link(client!)
        self.link = link
        defer {
            link.close()
            self.link = nil
        }
        do {
            try await link.open(record)
            try await link.begin(agent: agent.rawValue, again: kind == .signInAgain)
            while true {
                try Task.checkCancellation()
                if let state = link.state {
                    signIn = state
                    if state.step == .signedIn {
                        email = state.email
                        if kind != .signInAgain { advance(.sending) }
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
        Task { try? await link?.begin(agent: agent.rawValue, again: kind == .signInAgain) }
    }

    /// Stops the flow; the half-made sandbox is deleted by the engine.
    public func cancel() { task?.cancel() }

    /// Whether Cancel still gives it up: until home has the code, and never for a session on its way home.
    public var canCancel: Bool { outcome == .running && step < .sending && kind != .moveHome }

    /// Whether a start's page is still to be shown to someone not on it: while it runs, and to say why it failed. A
    /// start that opened is in the list like any session, and a cancelled one left nothing.
    public var holdsStartPage: Bool {
        switch outcome {
        case .running, .failed: true
        case .opened, .cancelled: false
        }
    }

    // MARK: What the page says

    /// The signed-in step waits on the person while the sign-in is open, failed or run out.
    public var needsYou: Bool {
        guard outcome == .running, step == .signingIn, let state = signIn else { return false }
        return state.step == .waiting || state.step == .failed || state.step == .expired
    }

    public var headline: String { SandboxStartWords.headline(step, agent: agent, folder: folder) }

    public var lines: [Line] {
        let opened = if case .opened = outcome { true } else { false }
        if kind == .moveHome {
            return [
                Line(id: .sending, mark: opened ? .done : .running,
                     text: opened ? SandboxMoveWords.broughtBack(agent) : SandboxMoveWords.bringing(agent), took: nil),
                Line(id: .opening, mark: opened ? .done : .waiting,
                     text: opened ? SandboxMoveWords.signedOut(agent) : SandboxMoveWords.signsOut(agent), took: nil),
            ]
        }
        if kind == .signInAgain {
            return [Line(id: .signingIn, mark: needsYou ? .needsYou : .running, text: SandboxStartWords.doing(.signingIn, agent: agent, folder: folder), took: nil)]
        }
        var steps = Step.allCases
        if case .computer = doing.job { steps.removeAll { $0 == .signingIn } }
        return steps.map { step in
            let mark: Line.Mark = opened || step < self.step ? .done : step == self.step ? (step == .signingIn && needsYou ? .needsYou : .running) : .waiting
            let text = switch mark {
            case .done:
                SandboxStartWords.done(
                    step, provider: provider, agent: agent, folder: folder, home: home, email: email, size: size, kind: kind)
            case .running, .needsYou, .waiting: SandboxStartWords.doing(step, agent: agent, folder: folder, kind: kind)
            }
            return Line(id: step, mark: mark, text: text, took: mark == .done ? took[step].map(SandboxMoveWords.duration) : nil)
        }
    }
}

/// The words of Start in a sandbox, in the words both apps say it in.
public enum SandboxStartWords {
    /// The step under way, as the page's heading says it and its line while it runs.
    public static func doing(_ step: SandboxFlow.Step, agent: StartAgent, folder: String, kind: SandboxFlow.Kind = .start) -> String {
        switch step {
        case .making: "Making the sandbox"
        case .configuring: "Configuring \(agent.displayName)"
        case .signingIn: "Signing in to \(agent.shortName)"
        case .sending: kind == .start ? "Sending \(folder)" : "Sending the code and \(agent.shortName)’s conversation"
        case .opening: "Opening the session"
        }
    }

    public static func headline(_ step: SandboxFlow.Step, agent: StartAgent, folder: String) -> String {
        doing(step, agent: agent, folder: folder)
    }

    /// A step done.
    public static func done(
        _ step: SandboxFlow.Step, provider: SandboxProvider, agent: StartAgent, folder: String, home: String, email: String?,
        size: SandboxSize = SandboxSize(), kind: SandboxFlow.Kind = .start
    ) -> String {
        switch step {
        case .making: "\(provider.displayName) made a sandbox · \(SandboxSessionWords.figures(size))"
        case .configuring: "Configured \(agent.displayName)"
        case .signingIn: email.map { "Signed in as \($0)" } ?? "Signed in to \(agent.shortName)"
        case .sending: kind == .start ? "\(home) sent \(folder)" : "Sent the code and \(agent.shortName)’s conversation"
        case .opening: "Opened the session"
        }
    }

    /// Claude's page: the link, then the code it shows pasted into CodeConnect.
    public static let claudeLink = "claude.ai"
    public static let claudeBefore = "Open "
    public static let claudeAfter = " to sign in, then paste the code it shows here."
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
    public static func codexOpen(_ host: String, code: String) -> String { "Open \(host) and enter \(code)." }

    public static func timeLeft(_ seconds: Int) -> String {
        let minutes = max(1, (seconds + 59) / 60)
        return "\(minutes) minute\(minutes == 1 ? "" : "s") left"
    }
}

#if DEBUG
    extension SandboxFlow {
        /// A flow standing at `step` with the sign-in as given, for the renders; it makes nothing and `begin` does nothing
        /// more than any started flow does.
        public static func fixture(
            provider: SandboxProvider = .e2b, agent: StartAgent = .claude, folder: String = "local-ai", home: String = "lumen5090",
            step: Step, signIn: SandboxSignInState? = nil, email: String? = nil, outcome: Outcome = .running, job: Job? = nil,
            asked: Date = Date(), took: [Step: TimeInterval] = [:], session: String? = nil
        ) -> SandboxFlow {
            let flow = SandboxFlow(
                provider: provider, agent: agent, folder: folder, home: home, message: "",
                doing: .init(
                    client: { throw SandboxError.timeout }, home: { _ in MoveState(moveID: "", stage: .unknown) },
                    job: job ?? .start(SandboxStart(cwd: "/", agent: agent.rawValue)),
                    link: { _ in fatalError("a fixture opens no link") }, open: { _, _ in }),
                asked: asked)
            flow.step = step
            flow.signIn = signIn
            flow.email = email
            flow.outcome = outcome
            flow.took = took
            flow.claimed = session
            flow.task = Task {}
            return flow
        }
    }
#endif
