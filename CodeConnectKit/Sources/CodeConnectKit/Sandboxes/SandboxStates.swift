import Foundation

/// What a session in a sandbox waits on, read from the link this device holds to its sandbox (C10, C13, C14): paused or
/// being woken, stopped at the provider's monthly cap, or its agent's sign-in run out. The session's row, header, band
/// over its reply box and the box's own words all read it.
public struct SandboxStanding: Equatable, Sendable {
    public let provider: SandboxProvider
    public let agent: StartAgent
    /// The session's home computer, by name.
    public let home: String
    public let paused: Bool
    public let waking: Bool
    /// When the sandbox was paused for being quiet, by this device or, as its record says, another.
    public let quietAt: Date?
    /// The provider's monthly cap is reached, so the sandbox stays paused.
    public let capped: Bool
    /// Why the agent, refused its sign-in, has no new one; nil once it has, or while its home is asked for it.
    public let signIn: SignIn?

    public enum SignIn: Equatable, Sendable {
        /// The home that gives it is off.
        case homeOff
        /// This Claude account is to be allowed in sandboxes again.
        case allow(account: String)
        /// Home gave none, for this reason.
        case refused(String)
    }

    /// "Paused" or "Waking": what a row and a header say of the sandbox after its name, past the place line's own ·; nil
    /// while it runs.
    public var state: String? { waking ? "Waking" : paused ? "Paused" : nil }

    /// "E2B · Paused" or "E2B · Waking": the place with its state in words, as a card says why it waits; nil while it runs.
    public var place: String? { state.map { SandboxStateWords.place(provider, $0) } }

    /// What the terminal's bar says in place of "Offline": "Paused", "Waking", "Paused at the cap"; nil while it runs.
    public var terminalState: String? {
        paused ? (waking ? "Waking" : capped ? SandboxStateWords.pausedAtCap : "Paused") : nil
    }

    /// What the terminal's card says in place of "<computer> is offline": "E2B · Paused at the cap".
    public var terminal: String? { terminalState.map { SandboxStateWords.place(provider, $0) } }

    /// The reply box's words, or nil when its own stand.
    public var prompt: String? {
        if capped { return SandboxStateWords.capPrompt }
        if let signIn { return SandboxStateWords.signInPrompt(signIn, agent: agent, home: home) }
        return paused ? SandboxStateWords.replyToWake(agent, provider) : nil
    }

    /// A reply cannot go: the cap holds it, or the agent cannot answer until it has a new sign-in.
    public var blocksReply: Bool { capped || signIn != nil }

    /// The cap wins over a sign-in: nothing wakes at the cap.
    public var band: Band? { capped ? .cap : signIn.map { .signIn($0) } }

    public enum Band: Equatable, Sendable { case cap, signIn(SignIn) }

    public func title(_ band: Band) -> String {
        switch band {
        case .cap: SandboxStateWords.capTitle(provider)
        case .signIn(let why): SandboxStateWords.signInTitle(why, agent: agent)
        }
    }

    /// Under the title: what the cap stopped, or what gives the agent a new sign-in.
    public func line(_ band: Band) -> String {
        switch band {
        case .cap: SandboxStateWords.capLine(provider)
        case .signIn(let why): SandboxStateWords.signInLine(why, agent: agent, home: home)
        }
    }

    /// Resume is offered: the sandbox is paused, unless its agent's sign-in ran out, whose fix its band says.
    public var offersResume: Bool { paused && (capped || signIn == nil) }

    /// What the band says of a pause: "Paused after 5 quiet minutes · 5:02 PM", or "E2B · Paused"; "E2B · Waking" while
    /// it wakes, as the header says.
    public var pauseLine: String {
        guard !waking, let quietAt else { return place ?? SandboxStateWords.place(provider, "Paused") }
        return SandboxStateWords.pausedQuiet(at: quietAt)
    }

    public var resumeTitle: String { waking ? SandboxStateWords.resuming : SandboxStateWords.resume }

    /// What Resume costs; nil at the cap, whose band says why it cannot be pressed.
    public var resumeCost: String? { capped ? nil : SandboxStateWords.resumeCost(provider) }

    /// Resume's help: what it costs, or why it cannot be pressed.
    public var resumeHelp: String { resumeCost ?? SandboxStateWords.capTitle(provider) }
}

/// A move's way, as a header draws it (C9): where the session leaves and where it goes, each by its name and the kind its
/// mark is drawn for, a sandbox or its computer's OS, as a row draws each place's mark.
public struct SandboxRoute: Equatable, Sendable {
    public let from: String
    public let fromOS: String?
    public let to: String
    public let toOS: String?

    /// The way between the computer `home`, of `os`, and `sandbox`: out to the sandbox, or `homeward`.
    init(home: String, os: String?, sandbox: String, homeward: Bool) {
        (from, fromOS, to, toOS) = homeward ? (sandbox, "sandbox", home, os) : (home, os, sandbox, "sandbox")
    }

    /// "lumen5090 → E2B".
    public var words: String { SandboxMoveWords.route(from: from, to: to) }
}

/// The words of a session's standing, in the words both apps say them in.
public enum SandboxStateWords {
    public static func place(_ provider: SandboxProvider, _ state: String) -> String { "\(provider.displayName) · \(state)" }
    public static func pausedQuiet(at date: Date) -> String { "Paused after 5 quiet minutes · \(SandboxMoveWords.time(date))" }
    public static func replyToWake(_ agent: StartAgent, _ provider: SandboxProvider) -> String {
        "Reply to wake \(agent.shortName) on \(provider.displayName)"
    }

    // Resuming a paused sandbox.
    public static let resume = "Resume"
    public static let resuming = "Resuming"
    public static func resumeCost(_ provider: SandboxProvider) -> String {
        "Resuming uses billable \(provider.displayName) time again."
    }
    /// The Changes panel's words while the sandbox is paused.
    public static let resumeForChanges = "Resume the sandbox to see its changes."
    /// The terminal's.
    public static let resumeForShell = "Resume the sandbox to open the shell."

    // The cap (C13).
    public static let pausedAtCap = "Paused at the cap"
    public static let capPrompt = "Raise the cap or move the session to carry on"
    public static let raiseCap = "Raise Cap"
    public static let raiseCapOnMac = "Raise the cap on a Mac"
    public static func capTitle(_ provider: SandboxProvider) -> String { "\(provider.displayName) monthly cap reached" }
    public static func capLine(_ provider: SandboxProvider) -> String { "Every \(provider.displayName) session is paused." }
    /// "500 of 500 vCPU-hours · resets Jan 1".
    public static func capUse(_ budget: SandboxBudget, resets: Date) -> String {
        "\(figure(min(budget.used, budget.cap))) of \(figure(budget.cap)) vCPU-hours · resets \(date(resets))"
    }

    /// When the provider's month ends: the first of the next month, as the usage readings count months (UTC).
    public static func monthEnd(after now: Date = .now) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let start = calendar.dateInterval(of: .month, for: now)!
        return start.end
    }

    /// "Jan 1": the reset date, as the list's time slot and the cap line say it.
    public static func date(_ date: Date) -> String {
        var style = Date.FormatStyle(timeZone: TimeZone(identifier: "UTC")!).month(.abbreviated).day()
        style.locale = Locale(identifier: "en_US")
        return date.formatted(style)
    }

    private static func figure(_ hours: Double) -> String {
        hours.rounded() == hours ? String(Int(hours)) : String(format: "%.1f", hours)
    }

    // The sign-in (C14).
    // Claude Code's approval for sandboxes: the account menu's row, its window and the band's button.
    public static let allow = "Allow in Sandboxes"
    public static let allowTitle = "Allow Claude in sandboxes"
    public static func allowLine(_ computer: String) -> String { "Approve with this account. It lasts a year on \(computer)." }
    public static let allowFailed = "Couldn’t allow Claude in sandboxes"
    public static let allowAgain = "Allow Again"
    public static func signInTitle(_ signIn: SandboxStanding.SignIn, agent: StartAgent) -> String {
        if case .refused = signIn { return signInRanOut(agent) }
        return agent == .claude ? "Claude Code needs your approval again" : signInRanOut(agent)
    }
    private static func signInRanOut(_ agent: StartAgent) -> String { "\(agent.displayName)’s sign-in ran out" }
    /// What to do about it, for the agent of a session whose home is `home`.
    public static func signInLine(_ signIn: SandboxStanding.SignIn, agent: StartAgent, home: String) -> String {
        switch signIn {
        case .homeOff where agent == .claude: "Turn on \(home), then allow Claude for another year."
        case .homeOff: "Turn on \(home), then send your message again."
        case .allow: "Allow it for another year, then send your message again."
        case .refused(let why): why
        }
    }
    public static func signInPrompt(_ signIn: SandboxStanding.SignIn, agent: StartAgent, home: String) -> String {
        switch signIn {
        case .homeOff: "Turn on \(home) to carry on"
        case .allow: "Allow Claude again to carry on"
        case .refused: signInRanOut(agent)
        }
    }
    public static func olderHome(_ home: String) -> String { "Update CodeConnect on \(home), then send your message again." }

    // The timeline's notices, filed by the sandbox's daemon.
    public static func capNotice(_ provider: String) -> String { "Paused at your \(provider) cap" }
    public static func signInNotice(_ agent: String) -> String { "\(agent)’s sandbox sign-in was refused" }
    public static func kept(_ provider: String, at date: Date) -> String {
        "\(provider) · \(SandboxMoveWords.time(date)). Your code and conversation are kept."
    }

}

extension Machines {
    /// The standing of the session `key`, from its sandbox's link; nil for a session this device holds no link for, which
    /// runs and says nothing of its sandbox.
    @MainActor
    public func standing(session key: String) -> SandboxStanding? {
        #if DEBUG
            if let fixture = fixtureStanding(session: key) { return fixture }
        #endif
        guard let held = sandboxes.first(where: { $0.sandboxSession == key }),
            let summary = models.lazy.compactMap({ $0.summary(for: key) }).first,
            let provider = summary.sandboxProvider.flatMap(SandboxProvider.init(place:)),
            let agent = StartAgent(rawValue: summary.agent.rawValue)
        else { return nil }
        let link = held.connection
        let home = models.first { $0.lists(key) }
        let signIn: SandboxStanding.SignIn? = link.sandboxSignIn?.step != .expired ? nil
            : home?.linkOffline != false ? .homeOff : renewals[key]?.refused
        let standing = SandboxStanding(
            provider: provider, agent: agent, home: home?.machineName ?? "your computer",
            paused: link.sandboxPaused || link.sandboxWaking, waking: link.sandboxWaking, quietAt: link.sandboxQuietAt,
            capped: link.sandboxAtCap, signIn: signIn)
        return standing.paused || standing.signIn != nil ? standing : nil
    }

    /// The header's place while `row` moves (C9): "lumen5090 → E2B" on its way out, "E2B → lumen5090" on its way home.
    /// This device's own move says it while it runs; else the session's listing does, as for its reply box's wait
    /// (`listedMove`), so every device says the same and the header says the route while the box waits on the move and a
    /// listing names its sandbox. A start is the move out ccd lists it as. Nil while it is not moving.
    @MainActor
    public func route(_ row: FleetRow) -> SandboxRoute? {
        if let flow = flows[row.id], flow.outcome == .running {
            return SandboxRoute(
                home: flow.home, os: model(for: row.machineID)?.machineOS, sandbox: flow.provider.displayName,
                homeward: flow.kind == .moveHome)
        }
        return listedMove(row.id)?.route
    }

    /// What `row` shows of where it is and what it waits on, while it is a session in a sandbox this app holds a link to:
    /// a sign-in that ran out needs the person, a cap stops it.
    func withStanding(_ row: FleetRow) -> FleetRow {
        guard row.summary.sandboxProvider != nil, let standing = standing(session: row.id) else { return row }
        var row = row
        if let band = standing.band { row.status = band == .cap ? .failed : .blocked }
        return row
    }

    /// The flow the session `key` shows, on its row and its page: this device's move of it, else its start of it while
    /// that runs.
    public func flow(session key: String) -> SandboxFlow? {
        flows[key] ?? starts.first { $0.session == key && $0.outcome == .running }
    }

    /// Whether the sandbox of the session `key` waits on the person or the cap: a step of this device's flow, or the band
    /// over its reply box. Its conversation then says neither that it is working nor that nothing is recorded.
    public func sandboxAsks(session key: String) -> Bool {
        flow(session: key)?.needsYou == true || standing(session: key)?.band != nil
    }

    /// Wakes the sandbox of the session `key`, as a reply does, with nothing sent.
    @MainActor
    public func resume(session key: String) {
        if let box = workspaceModel(forSession: key), let agent = box.workspaceOwner {
            Task { _ = await agent.wakeSandbox(for: key) }
        } else {
            sandboxes.first { $0.sandboxSession == key }?.connection.retrySandbox()
        }
    }

    /// Why a reply to `key` cannot go: its move or its start is under way, or its sandbox is at its cap or its agent's
    /// sign-in ran out.
    func sandboxWait(for key: String) -> String? {
        if let flow = flows[key], flow.outcome == .running { return SandboxMoveWords.replyWait(flow) }
        if let wait = moveWait(key) { return wait }
        guard let standing = standing(session: key), standing.blocksReply else { return nil }
        return standing.prompt
    }

    /// The reply box's words for the session `key`, while a start or a move holds it, or its sandbox has something to say
    /// of it.
    func sandboxPrompt(session key: String) -> String? {
        moveWait(key) ?? standing(session: key)?.prompt
    }

    /// A session a start or a move holds waits, on any device, for it to be where it is going (`listedMove`), as the
    /// device starting or moving it says.
    private func moveWait(_ key: String) -> String? {
        listedMove(key).map {
            $0.starting
                ? SandboxMoveWords.replyWait(startingIn: $0.goingTo) : SandboxMoveWords.replyWait(movingTo: $0.goingTo)
        }
    }

    /// Where a start or a move takes the session `key`, and its route: the daemon a reply would go to lists it moving, or
    /// as a copy another place writes now, and takes no change to it. It goes home on a move home and as a copy home
    /// writes, else to the sandbox. The sandbox is the one home's listing names, from the claim until home has the
    /// session back, as the sandbox's own listing no longer does once it has handed the session home; once home has
    /// flipped it home and holds the move until the sandbox lets it go, no listing names the sandbox, and there is no
    /// route. A move out an older daemon names no sandbox for yet is none. It is `starting` while home lists the session
    /// `starting` on its way out, as it lists a start and no move.
    private func listedMove(_ key: String) -> (goingTo: String, starting: Bool, route: SandboxRoute?)? {
        guard let owner = model(forSession: key), let place = owner.summary(for: key)?.place, place.moving != nil || !place.here,
            let home = owner.sandboxSession == nil ? owner : models.first(where: { $0.lists(key) }),
            let listed = home.summary(for: key)
        else { return nil }
        let folder = listed.returningWorkspace ? workspaceModel(forSession: key)?.githubHome?.name : nil
        let name = folder ?? home.machineName ?? "your computer"
        let homeward = place.moving == .home || place.moving == nil && place.at == "home"
        let sandbox = listed.place?.goingTo ?? listed.sandboxProvider
        guard let goingTo = homeward ? name : sandbox else { return nil }
        let starting = listed.lifecycle == .starting && listed.place?.moving == .out
        return (goingTo, starting, sandbox.map { SandboxRoute(home: name, os: home.machineOS, sandbox: $0, homeward: homeward) })
    }

    /// "Working" at the foot of the conversation of `key` in `model` while it works (`WorkingLine`): not while its
    /// sandbox waits on the person or the cap (`sandboxAsks`), which its row says instead.
    @MainActor
    public func workingLine(session key: String, in model: AppModel) -> WorkingLine? {
        guard !sandboxAsks(session: key), let summary = model.shownSummary(for: key) else { return nil }
        return WorkingLine.of(
            summary: summary, shown: model.shown(for: key), stopping: model.codexStop(for: key) == .inFlight,
            connected: model.connection.phase.isConnected)
    }

    // MARK: The sign-in

    /// The Claude account `id` and the computer that keeps it.
    public func account(_ id: String) -> (computer: AppModel, account: AgentAccount)? {
        for model in models {
            if let account = model.accountBook?.accounts.first(where: { $0.id == id }) { return (model, account) }
        }
        return nil
    }

    /// Where a sandbox's sign-in stands or a computer's accounts changed: the starts and moves that waited for an account
    /// now allowed in sandboxes go on, and the sandboxes that need one get a new sign-in.
    @MainActor
    func signInsChanged() {
        for flow in Array(flows.values) + starts {
            if let waited = flow.allowing, account(waited)?.account.sandboxes == true { flow.allowed() }
        }
        renewSignIns()
    }

    /// Each sandbox whose agent's sign-in is due or was refused gets a new one from its session's home, asked by any device
    /// that reaches both: once for each change of a link, of where the sign-in stands or of the home's accounts.
    @MainActor
    func renewSignIns() {
        for held in sandboxes {
            guard let uid = held.sandboxSession else { continue }
            guard let state = held.connection.sandboxSignIn, state.step != .signedIn || state.due else {
                renewals[uid] = nil
                continue
            }
            guard let home = models.first(where: { $0.lists(uid) }), home.connection.phase.isConnected,
                let reach = held.connection.sandboxReach
            else { continue }
            let asked = SignInRenewal.Asked(
                state: state, sandbox: held.connection.generation, home: home.connection.generation,
                accounts: home.accountBook.map { SignInRenewal.accounts($0, of: state.agent) })
            guard renewals[uid]?.asked != asked else { continue }
            renewals[uid] = SignInRenewal(asked: asked)
            Task {
                let refused = await home.newSignIn(for: uid, at: reach)
                if renewals[uid]?.asked == asked { renewals[uid]?.refused = refused }
            }
        }
    }
}

/// What a session's home was asked for its sandbox's sign-in under, and why it gave none, once it has said so.
struct SignInRenewal {
    struct Asked: Equatable {
        let state: SandboxSignInState
        let sandbox: Int
        let home: Int
        let accounts: [String]?
    }

    let asked: Asked
    var refused: SandboxStanding.SignIn?

    /// What of `agent`'s accounts decides what home can give: which is active, and each one's sign-in and allowance.
    static func accounts(_ book: AccountBook, of agent: String) -> [String] {
        let agent = StartAgent(rawValue: agent) ?? .claude
        return [book.activeID(for: agent) ?? ""] + book.accounts(for: agent).map { "\($0.id) \($0.needsSignIn) \($0.sandboxes)" }
    }
}

extension AppModel {
    /// Has this computer give the sandbox at `reach` its session's sign-in: why it did not, or nil.
    @MainActor
    func newSignIn(for uid: String, at reach: SandboxReach) async -> SandboxStanding.SignIn? {
        guard connection.profile.protocolMinor >= Wire.sandboxStartMinor else {
            return .refused(SandboxStateWords.olderHome(machineName ?? "your computer"))
        }
        do {
            let said = try await connection.move(.signInSandbox(moveID: SandboxMove.newID(), sessionUID: uid, reach: reach))
            if said.stage == .active { return nil }
            return said.allowAccount.map { .allow(account: $0) } ?? .refused(said.reason ?? FleetWords.refusedPlainly)
        } catch {
            return .refused(error.localizedDescription)
        }
    }
}

#if DEBUG
    extension Machines {
        /// `-CC_SANDBOX_STANDING paused|waking|cap|allow|home-off` with `-CC_SANDBOX_STANDING_SESSION <key>`: that session
        /// standing so, whatever links this device holds, for a render; `allow`, Claude's account to be allowed again, and
        /// `home-off`, Codex's sign-in run out with its computer off.
        func fixtureStanding(session key: String) -> SandboxStanding? {
            let defaults = UserDefaults.standard
            guard let state = defaults.string(forKey: "CC_SANDBOX_STANDING"), defaults.string(forKey: "CC_SANDBOX_STANDING_SESSION") == key
            else { return nil }
            let quiet = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 15, hour: 17, minute: 2))
            let signIn: SandboxStanding.SignIn? = state == "allow" ? .allow(account: "acct") : state == "home-off" ? .homeOff : nil
            return SandboxStanding(
                provider: .e2b, agent: state == "home-off" ? .codex : .claude, home: "lumen5090", paused: signIn == nil,
                waking: state == "waking", quietAt: state == "paused" ? quiet : nil, capped: state == "cap", signIn: signIn)
        }
    }
#endif
