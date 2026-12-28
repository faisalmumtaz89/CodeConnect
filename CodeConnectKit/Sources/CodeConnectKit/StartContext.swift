import Foundation

// The rules a New session follows: what a start knows about its computer,
// which computers can start one, a recent folder's line and its search, the
// branch step, a checkout's name and notes, a new worktree's base, the chosen
// place in a word or two, and what a failed start says.

/// What a start needs to know about the computer it runs on.
@MainActor
public struct StartContext {
    public init(model: AppModel) { self.model = model }

    let model: AppModel

    public var starter: SessionStarter { model.starter }
    public var machineName: String { model.machineName ?? "this computer" }
    /// The system the computer's daemon names ("macos", "linux"), by the same rule as its name; nil before it says.
    public var machineOS: String? { model.daemonProfile.machineOS ?? model.machine?.os }
    /// A folder as this computer's shell prints it: under the home it named (minor 68) from "~"; else whole.
    public func shown(_ path: String) -> String {
        model.connection.helloAck?.machineHome.map { StartProject.shown(path, home: $0) } ?? path
    }
    public var projects: [StartProject] { (starter.projects ?? []).filter(\.exists) }

    public var id: String { model.machineID ?? "" }

    /// Ask again each time: the list is the computer's, and it changes.
    public func load() { model.listProjects() }

    /// The Mac's start carries the first message and its files; the iPhone's has none, and the session opens waiting
    /// for it in the reply box. A start always names the mode its screen shows: the one chosen, else the agent's starting
    /// mode (`startingMode`), so no agent runs in a mode that is not named.
    public func start(
        _ project: StartProject, place: StartPlace = .folder, agent: StartAgent, model choice: String? = nil,
        effort: String? = nil, mode: MenuMode? = nil, prompt: String = "", trust: FolderTrust? = nil,
        files: [Attachment] = []
    ) -> String {
        model.startSession(
            project, place: place, agent: agent, model: choice, effort: effort,
            mode: mode ?? startingMode(for: agent).flatMap { $0.confirm ? nil : $0 }, prompt: prompt, trust: trust,
            files: files)
    }

    /// The answer owns the uploads once the new start has taken them.
    public func answer(_ asked: SessionStart, trust: FolderTrust) -> String {
        let requestID = start(
            asked.project, place: asked.place, agent: asked.agent, model: asked.model, effort: asked.effort,
            mode: asked.mode, prompt: asked.prompt ?? "", trust: trust, files: asked.files)
        starter.setFiles([], of: asked.requestID)
        return requestID
    }

    /// This computer lists a start's efforts and starts at the one a start names (minor 86); a computer below that
    /// would ignore the choice, so a start offers none.
    public var takesStartEffort: Bool { model.connection.profile.protocolMinor >= Wire.startEffortMinor }

    /// This computer starts an agent in the permission mode a start names (minor 88); a computer below that ignores
    /// it, so a start offers none.
    public var takesStartMode: Bool { model.connection.profile.protocolMinor >= Wire.startModeMinor }

    /// The permission modes a start of `agent` may name, in its own words: those the computer lists for it, and none
    /// below minor 88, which would ignore the choice.
    public func modes(_ agent: StartAgent) -> [MenuMode] {
        guard takesStartMode else { return [] }
        return starter.agents.first { $0.agent == agent }?.modes ?? []
    }

    /// The mode a start of `agent` runs in while none is chosen: the first of the agent's list, as `RunSettings.standingMode`
    /// reads the first mode of a run's list as its asking default. Each start-mode the computer pins for an agent is the
    /// head of its list. A start sends it unless it is one that asks first, which is never sent unconfirmed.
    public func startingMode(for agent: StartAgent) -> MenuMode? { modes(agent).first }

    /// This computer puts a running Claude Code or Codex run's effort back to its default when it is set to `default`
    /// (minor 87); a computer below that refuses it.
    public var resetsRunEffort: Bool { model.connection.profile.protocolMinor >= Wire.defaultEffortMinor }

    /// This computer takes files with a start's first message (`uploads`).
    public var takesUploads: Bool { model.connection.capabilities?.takesUploads == true }

    /// A start this computer was sent and its sender stopped retrying, sent again under its own id.
    public func resume(_ requestID: String) { model.resumeStart(requestID) }

    /// The folder's repository, once the computer has said: `.some(nil)` for
    /// a folder that is not one.
    public func git(_ path: String) -> StartGit?? { starter.git[path] }
    public func askGit(_ path: String) { model.projectGit(path) }
    /// Whether this computer can say what a folder's repository holds (minor
    /// 29). A redial, which has no capabilities yet, is not a no: the read is
    /// asked again after the handshake, as `AppModel.projectGit` does.
    public var asksGit: Bool { model.connection.capabilities?.startsInWorktrees != false }

    /// Whether the branch step comes next for a folder: the computer can say,
    /// and has not yet said the folder is outside a repository.
    public func branchAhead(_ project: StartProject) -> Bool {
        guard asksGit else { return false }
        return git(project.path).map { $0 != nil } ?? true
    }

    /// A folder's listing, once the computer has answered.
    public func listing(_ request: StartFolderRequest) -> StartFolderListing? { starter.listings[request] }
    public func listFolder(_ request: StartFolderRequest) { model.listFolder(request) }
    public func createFolder(named name: String, in parent: String) -> String {
        model.createFolder(named: name, in: parent)
    }

    /// What came of a `create_folder`: nil until answered, `.some(nil)` once
    /// made, else the computer's words.
    public func created(_ requestID: String?) -> String?? { requestID.flatMap { starter.creates[$0] } }

    /// Whether this computer can browse and make folders (minor 30).
    public var browses: Bool { model.connection.capabilities?.browsesFolders == true }

    /// A browsed folder as a project: a recent one when it is one.
    public func project(at path: String) -> StartProject {
        projects.first { $0.path == path }
            ?? StartProject(
                path: path, name: path == "/" ? "/" : String(path.split(separator: "/").last ?? ""),
                lastUsed: Date(), lastAgent: nil, gitBranch: nil, exists: true)
    }

    /// The folder a browsed one is in; the root's is the root.
    nonisolated public static func parentFolder(_ path: String) -> String {
        "/" + path.split(separator: "/").dropLast().joined(separator: "/")
    }

    /// A folder inside a browsed one.
    nonisolated public static func childFolder(_ path: String, _ name: String) -> String {
        (path == "/" ? "" : path) + "/" + name
    }

    /// The folders a live session of this computer's is running in.
    public var runningFolders: Set<String> { model.liveFolders }

    /// When this computer last ran anything the phone can start again.
    public var lastUsed: Date? { projects.first?.lastUsed }

    /// Why an agent cannot be started on this computer, or nil when it can: the computer's own sentence
    /// (ccd's `detail`, for either agent), else plain words naming the computer.
    public func missingReason(_ agent: StartAgent) -> String? {
        guard !starter.availableAgents.contains(agent) else { return nil }
        return said(agent) ?? "\(agent.displayName) can’t start on \(machineName)."
    }

    /// The computer's own sentence for why an agent would be refused or is signed out (`detail`): the
    /// owner's words, naming the computer, safe to show as sent. ccd composes it for either agent now —
    /// Codex's is a plain sentence (a floor, an unread version, a sign-in), no longer its raw check output.
    private func said(_ agent: StartAgent) -> String? {
        starter.agents.first { $0.agent == agent }?.detail
    }

    // MARK: Models

    /// The model button while the computer hasn't answered, and when no agent can start.
    public static let checkingTitle = "Checking"
    public static let noAgentTitle = "No agent can start here"

    /// While the computer hasn't said what its agents offer.
    public var checkingModels: String { "Checking Claude Code and Codex on \(machineName)" }
    /// When neither agent can start here.
    public var noAgent: String { "Neither Claude Code nor Codex can start on \(machineName)." }

    /// An agent the form names under its folder, in the computer's own sentence.
    public struct AgentNotice: Hashable, Sendable {
        public let agent: StartAgent
        public let sentence: String
    }

    /// What the start form says about agents that can't start here (screen 31; one rule for every agent).
    public var agentNotices: [AgentNotice] {
        Self.notices(
            startAgents.map { ($0, models($0)) },
            withAccount: Set(startAgents.filter { model.accountBook?.accounts(for: $0).isEmpty == false }))
    }

    /// Each agent installed but signed out, while another can start; every agent, when none can. One that can't start
    /// for another reason is mentioned while another can only when the person has an account for it here
    /// (`withAccount`): one agent is enough. Nothing while the computer hasn't answered.
    nonisolated static func notices(
        _ states: [(StartAgent, StartModels)], withAccount: Set<StartAgent>
    ) -> [AgentNotice] {
        guard !states.contains(where: { $0.1 == .checking }) else { return [] }
        let none = !states.contains { if case .choices = $0.1 { true } else { false } }
        return states.compactMap { agent, state in
            switch state {
            case .signedOut(let sentence): AgentNotice(agent: agent, sentence: sentence)
            case .missing(let sentence) where none || withAccount.contains(agent): AgentNotice(agent: agent, sentence: sentence)
            case .missing, .checking, .choices: nil
            }
        }
    }

    /// What the model menu holds for an agent here. The agent's own models, in
    /// its order and words, with Default first: Claude Code's own `default`
    /// entry, or, for an agent that lists none (Codex), a Default that names no
    /// model. A signed-out agent offers nothing but why. With no models listed,
    /// because the agent couldn't be asked, Default alone. For a start in a
    /// sandbox (`inSandbox`), whose agent picks its own default by its own
    /// settings and account, Default names no model of this computer's: no
    /// description and no efforts, as Codex's Default.
    public func models(_ agent: StartAgent, inSandbox: Bool = false) -> StartModels {
        guard starter.projects != nil else { return .checking }
        if let reason = missingReason(agent) { return .missing(reason) }
        let status = starter.agents.first { $0.agent == agent }
        if status?.signedIn == false {
            return .signedOut(said(agent) ?? "\(agent.displayName) on \(machineName) isn’t signed in.")
        }
        let offered = (status?.models ?? []).map {
            let choice = StartModelChoice(
                agent: agent, model: $0.value, label: MenuModel.shownLabel(value: $0.value, label: $0.label),
                detail: $0.detail, efforts: $0.efforts, defaultEffort: $0.defaultEffort)
            return inSandbox && choice.isDefault
                ? StartModelChoice(agent: agent, model: choice.model, label: choice.label, detail: nil) : choice
        }
        if offered.contains(where: \.isDefault) { return .choices(offered) }
        return .choices([StartModelChoice(agent: agent, model: nil, label: "Default", detail: nil)] + offered)
    }

    /// The agents a start here offers, in the menu's order: Claude Code and Codex always, each saying why when it
    /// cannot start; ACP providers wherever this computer lists them (minor 75 lists installed/configured ACP providers,
    /// while older computers list Antigravity alone or none).
    public var startAgents: [StartAgent] {
        StartAgent.allCases.filter { agent in
            agent == .claude || agent == .codex || starter.agents.contains { $0.agent == agent }
        }
    }

    /// Every entry that can be chosen here, agent by agent.
    public var modelChoices: [StartModelChoice] { modelChoices(inSandbox: false) }

    /// Every agent's models here, in the menu's order, for a start in a sandbox when `inSandbox` (`models`).
    public func modelChoices(inSandbox: Bool) -> [StartModelChoice] {
        startAgents.flatMap { agent -> [StartModelChoice] in
            switch models(agent, inSandbox: inSandbox) {
            case .choices(let choices): return choices
            case .checking, .missing, .signedOut: return []
            }
        }
    }

    /// The entry a start opens on: the Default of the agent last used in the
    /// folder, else of the first agent that can start.
    public func defaultChoice(for folder: StartProject?, inSandbox: Bool = false) -> StartModelChoice? {
        let defaults = modelChoices(inSandbox: inSandbox).filter(\.isDefault)
        return defaults.first { $0.agent == folder?.lastAgent } ?? defaults.first
    }

    /// The model button's words: `Claude Code · Default`, `Codex · GPT-6-Astra`.
    public func title(_ choice: StartModelChoice) -> String {
        return "\(choice.agent.displayName) · \(choice.isDefault ? "Default" : choice.name)"
    }

    /// What Start does: `Starts Claude Code with its default model.`, or with
    /// the chosen model's name.
    public static func starts(_ choice: StartModelChoice) -> String {
        "Starts \(choice.agent.displayName) with \(choice.isDefault ? "its default model" : choice.name)."
    }
}

/// What the model menu holds for one agent on a computer.
/// When a computer's setup needs the person (the owner's rule, 2026-11-25): its background service is missing, or none
/// of its agents is ready, every one missing; one agent ready is enough, and one still being checked is not missing.
public enum SetupAttention {
    public static func needed(serviceMissing: Bool, agentsMissing: [Bool]) -> Bool {
        serviceMissing || (!agentsMissing.isEmpty && agentsMissing.allSatisfy { $0 })
    }

    /// Whether a missing agent's row is drawn as something the computer lacks: only while its setup needs the person.
    /// Beside a ready agent, a missing one is one more on offer, drawn grey, as an optional Tailscale is.
    public static func agentLacking(missing: Bool, serviceMissing: Bool, agentsMissing: [Bool]) -> Bool {
        missing && needed(serviceMissing: serviceMissing, agentsMissing: agentsMissing)
    }
}

public enum StartModels: Hashable, Sendable {
    /// The computer hasn't answered yet.
    case checking
    /// It can't start there: `missingReason`'s words.
    case missing(String)
    /// It isn't signed in: the sentence that says so, and nothing to choose.
    case signedOut(String)
    case choices([StartModelChoice])
}

/// One entry of the model menu: an agent and the model a start names.
public struct StartModelChoice: Hashable, Sendable {
    public let agent: StartAgent
    /// The listed `value` sent as `start_session.model`; nil names none.
    public let model: String?
    /// The agent's own name for the model, as sent.
    public let label: String
    /// The agent's own description of the model, as sent; none for a Default that names no model.
    public let detail: String?
    /// What a model menu's row says beside the label, on the Mac and the iPhone alike: `detail`, or for a Default that
    /// names no model, that the agent chooses it.
    public var rowDetail: String? { detail ?? (isDefault ? "\(agent.displayName)’s own choice" : nil) }
    /// The efforts a start may name for it, in the agent's own order; none for a model the agent lists none for.
    public var efforts: [String] = []
    /// The effort it starts at when a start names none, as the agent names it; nil when it names none.
    public var defaultEffort: String?

    /// The agent's default: no model named, or Claude Code's own `default`,
    /// which the computer passes on as no model either.
    public var isDefault: Bool { model == nil || model == "default" }

    /// `effort` while this model lists it, else nil: an effort chosen for another model is none for this one.
    public func listed(_ effort: String?) -> String? { effort.flatMap { efforts.contains($0) ? $0 : nil } }

    /// The Default of this model's effort control, naming the level it starts at when the agent names one.
    public var defaultEffortLabel: String { EffortScale.defaultLabel(level: defaultEffort, listed: efforts) }

    /// The model's name where a line names it (the button, the note, a start's summary), by
    /// `RunSettings.modelName`; the menu's row shows `label` and `rowDetail`.
    public var name: String { RunSettings.modelName(label: label, detail: detail) }
}

extension Machines {
    /// Every paired computer that can start a session.
    public var startContexts: [StartContext] {
        models.filter { $0.connection.capabilities?.startsSessions == true }
            .map { StartContext(model: $0) }
    }

    /// The most recent start this phone sent that has no answer and has not been
    /// retry-stopped, across every paired computer. New reopens it instead of a
    /// fresh flow, so a start whose computer went quiet is not silently started
    /// again elsewhere. Found by its request, not by whether its computer can
    /// start right now — so it survives the computer leaving `startContexts`.
    public var outstandingStart: SessionStart? {
        models.flatMap { $0.starter.unanswered }.filter { !$0.retryStopped }
            .max { $0.sentAt < $1.sentAt }
    }

    /// A computer refused for running a different version of CodeConnect: what
    /// keeps it from starting agents, cured only by updating, then trying again.
    public var startRefusedComputer: AppModel? {
        models.first { $0.linkHealth.cause == .refused(.differentVersion) }
    }

    /// Why no computer can start an agent right now: none paired, none
    /// connected, or a computer's CodeConnect too old to start one from here.
    public var noStartReason: String {
        guard showsFleet else {
            return "An agent runs on one of your computers, in a project there. Add a computer first, then start one here."
        }
        if let refused = startRefusedComputer {
            return "\(refused.machineName ?? "A computer") isn’t connected. \(refused.linkHealth.detail)"
        }
        guard let old = models.first(where: { $0.connection.phase.isConnected }) else {
            return "None of your computers is connected right now. You can start an agent once one is."
        }
        return "\(old.machineName ?? "That computer")’s CodeConnect is too old to start agents from here. Update it, then try again."
    }
}

/// `4m ago · Claude Code`: when a folder was last used, and by which agent.
public func startProjectLastUsed(_ project: StartProject, now: Date = Date()) -> String {
    ([Format.ago(since: project.lastUsed, now: now)] + [project.lastAgent?.displayName].compactMap { $0 })
        .joined(separator: " · ")
}

/// The projects whose name or folder holds the query, in any case; all of
/// them for an empty one.
public func startFilter(_ projects: [StartProject], _ query: String) -> [StartProject] {
    let needle = query.trimmingCharacters(in: .whitespaces).lowercased()
    guard !needle.isEmpty else { return projects }
    return projects.filter {
        $0.name.lowercased().contains(needle) || $0.path.lowercased().contains(needle)
    }
}

extension StartWorktree {
    /// A checkout by its branch.
    public var title: String { branch ?? "Detached HEAD" }

    /// What a start in this checkout would share or meet.
    public func notes(running: Set<String>) -> String? {
        let notes =
            (missing ? ["Its folder is gone"] : [])
            + (running.contains(path) ? ["A session is active here"] : [])
            + (dirty ? ["Uncommitted changes"] : [])
        return notes.isEmpty ? nil : notes.joined(separator: " · ")
    }
}

extension StartPlace {
    /// Where a new worktree's branch starts: Claude Code's own default base,
    /// or for Codex the commit the folder's checkout is on.
    public static func newWorktreeBase(for agent: StartAgent, from here: StartWorktree?) -> String {
        agent == .claude
            ? "Claude Code’s own default base"
            : "the current commit of \(here?.branch ?? "this folder")"
    }
}

/// The chosen place in a word or two: the branch, and where it runs.
public func startPlaceSummary(_ place: StartPlace, agent: StartAgent, project: StartProject?, git: StartGit?)
    -> String
{
    switch place {
    case .folder: return git?.checkout(at: project?.path ?? "").map(\.title) ?? "This folder"
    case .existing(let checkout): return "\(checkout.title) · worktree"
    case .branch(let branch): return "\(branch) · new worktree"
    case .new(let name):
        // As the computer will make it: the next free name where the one asked is the repository's.
        let made = git.map { StartPlace.free(name, for: agent, in: $0) } ?? name
        return "\(StartPlace.newBranch(made, for: agent)) · new worktree"
    }
}

extension StartFailure {
    /// What a failed start says: its title, the sentence under it where there
    /// is one, and the action back to choosing.
    public func words(for start: SessionStart) -> (title: String, message: String?, action: String) {
        let agent = start.agent.displayName
        switch self {
        case .folderMissing:
            return (
                "That folder isn’t there any more",
                "It was moved, renamed or deleted on \(start.machineName). Nothing was started.",
                "Start again")
        case .agentMissing:
            return (
                "\(agent) isn’t installed",
                "\(start.machineName) has no \(agent). Install it there, then start again from here.",
                "Start again")
        case .launchFailed:
            // One plain headline and no sentence; the computer's own words go
            // under Details.
            return ("\(agent) didn’t start on \(start.machineName).", nil, "Start again")
        }
    }
}
