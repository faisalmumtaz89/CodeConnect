import CodeConnectKit
import SwiftUI

// MARK: - 2 · Steps

/// Reopening the start sheet to ask the folder question (decision 168, placement
/// 1B): the sheet lands on the trust step with the folder's path, over the Ready
/// form rebuilt from the earlier answers — so the computer, folder, agent and
/// place are all still there, and the question's Back is a plain sheet pop to
/// that form. Built from the `SessionStart` the `needsTrust` outcome stands on.
struct StartSeed {
    let context: StartContext
    let project: StartProject
    let place: StartPlace
    let agent: StartAgent
    /// The model the start named, nil for the agent's Default.
    let model: String?
    /// The effort the start named, nil for the model's own.
    let effort: String?
    /// The permission mode the start named, nil for the agent's own.
    var mode: MenuMode?
    /// The folder the question is about; nil opens the sheet on Ready, with nothing to ask (a session's settings
    /// starting another agent there).
    let trustPath: String?
}

/// New session, one question a screen: which computer, which folder (a recent
/// one, or browsed to as in a terminal), which agent and model (one sheet, with
/// the effort), and in a repository which branch; then Start, which opens the
/// session waiting for its first message in the reply box. A tap on an answer
/// moves on; back returns one screen, and in the browser one folder.
struct StartStepsSheet: View {
    /// The paired computers that can start a session now: the first step's
    /// list, live. With none, the step says why.
    let contexts: [StartContext]
    let onStarted: (String) -> Void
    /// A start in a sandbox is made: its page takes the place of this sheet.
    let onSandboxStarted: (SandboxFlow) -> Void
    let onClose: () -> Void

    /// One screen of the flow. The browser is a screen per folder visited, so
    /// back retraces the way in; nil is the home folder, which the computer
    /// names.
    enum Screen: Hashable {
        case computer, folder, browse(String?), agent, account, branch, newWorktree, destination, start, trust, agentPlace
    }

    @State private var trail: [Screen] = [.computer]
    @State private var query = ""
    @State private var project: StartProject?
    @State private var agent: StartAgent?
    private struct SignInTarget: Identifiable {
        let agent: StartAgent
        let row: AgentAccount?
        var id: String { row?.id ?? agent.rawValue }
    }

    @State private var signInTarget: SignInTarget?
    /// The Claude account being allowed in sandboxes.
    @State private var allowing: AgentAccount?
    /// The model chosen on the Agent and model step, as the start names it; nil until
    /// one is chosen, which is the agent's Default (`pick`).
    @State private var modelValue: String?
    /// The effort chosen on the Agent and model step, one of the model's `efforts`; nil starts at the model's own.
    @State private var effort: String?
    /// The permission mode chosen on the Agent and model step, one of the agent's `modes`; nil starts in the agent's own.
    @State private var chosenMode: ChosenMode?
    /// A mode the list marks `confirm`, tapped and awaiting the person's confirmation before it is chosen.
    @State private var confirmingMode: MenuMode?
    @State private var place = StartPlace.folder
    @State private var worktreeName = ""
    @State private var showsHidden = false
    @State private var namingFolder = false
    @State private var folderName = ""
    /// Why the computer did not make a folder, in its own words.
    @State private var folderRefusal: String?
    /// The `create_folder` awaiting its answer, and where it was asked.
    @State private var creating: String?
    @State private var creatingIn = ""
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(Machines.self) private var machines

    /// The computer tapped on the first step, held from then on: a link that
    /// drops later neither takes it away nor hands its choices to another.
    @State private var chosen: StartContext?
    /// Where the session runs when a sandbox was chosen: a destination apart from the computer, which stays its home.
    @State private var sandbox: SandboxProvider?
    @State private var providers = SandboxProviders.app()
    @State private var showsIntegrations = false
    /// Why a start in a sandbox did not begin, in words.
    @State private var sandboxRefusal: String?
    /// Set when the sheet opens on the folder question: the folder it is about.
    @State private var trustPath: String?

    init(
        contexts: [StartContext], seed: StartSeed? = nil, onStarted: @escaping (String) -> Void,
        onSandboxStarted: @escaping (SandboxFlow) -> Void = { _ in }, onClose: @escaping () -> Void
    ) {
        self.contexts = contexts
        self.onStarted = onStarted
        self.onSandboxStarted = onSandboxStarted
        self.onClose = onClose
        guard let seed else { return }
        // Reopened to ask the folder question: rebuild the Ready form from the
        // earlier answers (computer, folder, agent, place) with a
        // trail that still lets every "Change" step back to its own screen, then
        // land on the trust step over it, so the question's Back is a sheet pop
        // to that form. The branch screen is in the trail only for a repository,
        // the one place Ready offers a Branch row to revisit.
        _chosen = State(initialValue: seed.context)
        _project = State(initialValue: seed.project)
        _agent = State(initialValue: seed.agent)
        _modelValue = State(initialValue: seed.model)
        _effort = State(initialValue: seed.effort)
        _chosenMode = State(initialValue: seed.mode.map { ChosenMode($0, for: seed.agent) })
        _place = State(initialValue: seed.place)
        _trustPath = State(initialValue: seed.trustPath)
        let isRepo = seed.context.git(seed.project.path).map { $0 != nil } ?? seed.context.branchAhead(seed.project)
        let steps: [Screen] = [.computer, .folder, .agent] + (isRepo ? [.branch] : []) + [.start]
            + (seed.trustPath == nil ? [] : [.trust])
        _trail = State(initialValue: steps)
    }

    /// The chosen computer. Every step after the first is drawn only once one
    /// is chosen (`content`), so it is always there when read.
    private var context: StartContext {
        guard let chosen else { preconditionFailure("a step after the computer, before one was chosen") }
        return chosen
    }
    private var agentComputer: StartContext? { sandbox == nil ? nil : machines.computer(providers.agentPlace) }
    private var modelSource: StartContext { agentComputer ?? context }
    private var computer: AppModel? { (agentComputer ?? chosen).flatMap { context in machines.models.first { $0.starter === context.starter } } }

    private func canStart(_ agent: StartAgent) -> Bool {
        sandbox != nil || computer?.accountBook?.canStart(on: agent) == true
    }

    /// The Sandboxes the home computer offers for the folder and agent chosen.
    private var offer: StartSandboxes { context.sandboxes(folder: project, agent: agent, providers: providers) }

    /// Why a start in the sandbox chosen cannot begin, or nil.
    private var sandboxProblem: String? { offer.row(sandbox)?.unavailable }

    private var screen: Screen { trail.last ?? .computer }

    /// The chosen folder's repository; nil outside one, or until the computer
    /// has said.
    private var git: StartGit? {
        guard let project, let answer = context.git(project.path) else { return nil }
        return answer
    }

    /// Whether the branch step comes next: the computer can say, and has not
    /// yet said the folder is outside a repository.
    private var branchAhead: Bool { project.map(context.branchAhead) ?? false }

    var body: some View {
        Group {
            if trail.count > 1 {
                CCSheetChrome(title, subtitle: subtitle, onClose: onClose) {
                    Button {
                        withAnimation(CC.motion.medium) { _ = trail.popLast() }
                    } label: {
                        CCIcon("arrow-left", size: 16, weight: .semibold)
                            .foregroundStyle(CC.text.primary)
                            .ccSheetButtonSizing()
                            .ccSheetButton()
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Back")
                    .accessibilityIdentifier("start-back")
                } content: {
                    content.id(screen)
                }
            } else {
                CCSheetChrome(title, subtitle: subtitle, onClose: onClose) { content.id(screen) }
            }
        }
        .sheet(item: $signInTarget) { target in
            if let computer {
                AddAccountSheet(model: computer, agent: target.agent, reconnecting: target.row) { _ in
                    if screen == .agent { go(.account) }
                }
            }
        }
        .sheet(item: $allowing) { account in
            if let computer { AddAccountSheet(model: computer, allowingInSandboxes: account) }
        }
        .sheet(isPresented: $showsIntegrations, onDismiss: { providers.reload() }) {
            NavigationStack {
                IntegrationsView().toolbar {
                    ToolbarItem(placement: .topBarTrailing) { Button("Done") { showsIntegrations = false } }
                }
            }
            .ccConfirmationHost()
        }
        .onAppear {
            providers.reload()
            for context in contexts { context.load() }
        }
        .task(id: (agentComputer ?? chosen)?.id) { await computer?.loadAccounts() }
    }

    private var title: String {
        switch screen {
        case .computer: return contexts.isEmpty ? FleetWords.startAnAgent : "Which computer?"
        case .folder: return "Which folder?"
        case .browse(let path):
            let shown = chosen?.listing(StartFolderRequest(path: path, showHidden: showsHidden))?.path ?? path
            guard let shown else { return "Home" }
            return shown == "/" ? "/" : String(shown.split(separator: "/").last ?? "")
        case .agent: return "Agent and model"
        case .account: return "Account for new sessions"
        case .branch: return StartWords.whichBranch
        case .newWorktree: return StartWords.newWorktree
        case .destination: return StartSandboxWords.place
        case .start: return "Ready to start"
        case .trust, .agentPlace: return FleetWords.startAnAgent
        }
    }

    /// What is chosen so far, where it helps to see it: the computer while
    /// choosing a folder, the folder while choosing what runs in it.
    private var subtitle: String? {
        switch screen {
        case .computer, .start: return nil
        case .folder, .browse, .trust, .agentPlace: return chosen?.machineName
        case .account: return agent?.displayName
        case .agent, .branch, .newWorktree, .destination: return project?.name
        }
    }

    @ViewBuilder
    private var content: some View {
        switch screen {
        case .computer: computerStep
        case _ where chosen == nil: EmptyView()
        case .folder: folderStep
        case .browse(let path): browseStep(path)
        case .agent: agentStep
        case .account:
            if let computer, let agent {
                StartAccounts(
                    model: computer, agent: agent, signIn: { signInTarget = SignInTarget(agent: agent, row: $0) },
                    allowInSandboxes: { allowing = $0 }
                ) {
                    if trail.contains(.start) { revisit(.start) } else { go(sandbox == nil && branchAhead ? .branch : .start) }
                }
            }
        case .branch: branchStep
        case .newWorktree: newWorktreeStep
        case .destination:
            StartDestinationList(
                home: context.machineName, homeOS: context.machineOS, offer: offer, chosen: sandbox,
                choose: {
                    sandbox = $0
                    if let agent, trail.contains(.start), pick(agent) != nil { revisit(.start) }
                    else { go(.agent) }
                }, openSettings: { showsIntegrations = true })
        case .start: startStep
        case .trust: trustStep
        case .agentPlace:
            if let project, let agent, let sandbox {
                ScrollView {
                    AgentPlaceCard(agent: agent.displayName, computers: machines.answers(providers.agentPlace, on: context, for: agent),
                                   provider: sandbox.displayName) { start(project, agent, at: $0) }
                        .frame(maxWidth: .infinity, alignment: .leading).padding(CC.space.md)
                }
            }
        }
    }

    private func go(_ next: Screen) {
        withAnimation(CC.motion.medium) { trail.append(next) }
    }

    /// Back to an earlier screen, as if back were tapped until it showed.
    private func revisit(_ earlier: Screen) {
        guard let index = trail.lastIndex(of: earlier) else { return }
        withAnimation(CC.motion.medium) { trail.removeSubrange((index + 1)...) }
    }

    // MARK: Computer

    @ViewBuilder
    private var computerStep: some View {
        if contexts.isEmpty {
            unavailableStep
        } else {
            computerList
        }
    }

    /// Why no computer can start an agent now, in the Kit's words, and for a
    /// computer on a different version, Try again.
    private var unavailableStep: some View {
        ScrollView {
            Text(machines.noStartReason)
                .ccType(CC.type.body)
                .foregroundStyle(CC.text.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(CC.space.md)
                .accessibilityIdentifier("start-unavailable")
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let refused = machines.startRefusedComputer {
                CCActionBar {
                    CCButton("Try again", variant: .secondary, fullWidth: true) {
                        refused.connection.retryNow()
                    }
                    .accessibilityIdentifier("start-try-again")
                }
            }
        }
    }

    private var computerList: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(contexts, id: \.id) { candidate in
                    Button {
                        chosen = candidate
                        candidate.load()
                        go(.folder)
                    } label: {
                        StartStepRow(title: candidate.machineName, detail: computerSummary(candidate))
                    }
                    .buttonStyle(StartRowStyle())
                    .accessibilityIdentifier("start-computer-\(candidate.machineName)")
                    CCHairline().padding(.leading, CC.space.md)
                }
            }
        }
    }

    private func computerSummary(_ candidate: StartContext) -> String {
        StartWords.recentFolders(candidate.projects.count, lastUsed: candidate.lastUsed, now: Date())
    }

    // MARK: Folder

    private var folderStep: some View {
        VStack(spacing: 0) {
            StartSearchField(text: $query, placeholder: "Search recent folders")
                .padding(.horizontal, CC.space.md)
                .padding(.vertical, CC.space.sm)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(startFilter(context.projects, query)) { candidate in
                        Button {
                            choose(candidate)
                        } label: {
                            StartProjectRow(project: candidate)
                        }
                        .buttonStyle(StartRowStyle())
                        .accessibilityIdentifier("start-project-\(candidate.name)")
                        CCHairline().padding(.leading, CC.space.md)
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .accessibilityIdentifier("start-list")
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            // A computer below minor 30 starts only in the folders it lists.
            if context.browses {
                CCActionBar {
                    CCButton(StartWords.browseFolders, variant: .secondary, fullWidth: true) {
                        go(.browse(nil))
                    }
                    .accessibilityIdentifier("start-browse")
                }
            }
        }
    }

    private func choose(_ folder: StartProject) {
        project = folder
        place = .folder
        context.askGit(folder.path)
        // The saved computer's agents are offered once a sandbox is chosen.
        if context.hasNoSandboxAgent, machines.computer(providers.agentPlace) != nil, !offer.rows.isEmpty {
            go(.destination)
        } else {
            go(.agent)
        }
    }

    // MARK: Browse

    private func browseStep(_ asked: String?) -> some View {
        let request = StartFolderRequest(path: asked, showHidden: showsHidden)
        let listing = context.listing(request)
        return VStack(alignment: .leading, spacing: 0) {
            Text(verbatim: listing?.path ?? " ")
                .ccType(CC.type.monoSmall)
                .foregroundStyle(CC.text.secondary)
                .ccFade(.start)
                .padding(.horizontal, CC.space.md)
                .padding(.top, CC.space.sm)
            Toggle(isOn: $showsHidden) {
                Text(StartWords.showHiddenFolders)
                    .ccType(CC.type.footnote)
                    .foregroundStyle(CC.text.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
                .tint(CC.color.accent)
                .padding(.horizontal, CC.space.md)
                .frame(minHeight: CC.size.hitTarget)
                .accessibilityIdentifier("start-hidden")
            CCHairline()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if let listing {
                        if listing.error == nil {
                            Button {
                                folderName = ""
                                namingFolder = true
                            } label: {
                                StartStepRow(title: StartWords.newFolderAction)
                            }
                            .buttonStyle(StartRowStyle())
                            .accessibilityIdentifier("start-new-folder")
                            CCHairline().padding(.leading, CC.space.md)
                        }
                        if listing.path != "/" {
                            let parent = StartContext.parentFolder(listing.path)
                            Button {
                                go(.browse(parent))
                            } label: {
                                StartStepRow(title: "..", mono: true)
                            }
                            .buttonStyle(StartRowStyle())
                            .accessibilityIdentifier("start-up")
                            CCHairline().padding(.leading, CC.space.md)
                        }
                        ForEach(listing.folders.sorted { $0.localizedStandardCompare($1) == .orderedAscending }, id: \.self) {
                            name in
                            Button {
                                go(.browse(StartContext.childFolder(listing.path, name)))
                            } label: {
                                StartStepRow(title: name, mono: true)
                            }
                            .buttonStyle(StartRowStyle())
                            .accessibilityIdentifier("start-folder-\(name)")
                            CCHairline().padding(.leading, CC.space.md)
                        }
                        if let note = listingNote(listing) {
                            Text(note)
                                .ccType(CC.type.footnote)
                                .foregroundStyle(CC.text.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(CC.space.md)
                        }
                    } else {
                        // Until the computer has answered, a ring says which folder it is reading.
                        HStack(spacing: CC.space.sm) {
                            CCProgressRing()
                            Text(StartWords.readingFolder(asked, on: context.machineName))
                                .ccType(CC.type.body)
                                .foregroundStyle(CC.text.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(CC.space.md)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("start-reading-folder")
                    }
                }
            }
            .accessibilityIdentifier("start-list")
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let listing, listing.error == nil {
                CCActionBar {
                    CCButton(StartWords.useThisFolder, fullWidth: true) { useFolder(listing.path) }
                        .accessibilityIdentifier("start-use-folder")
                }
            }
        }
        .onAppear { context.listFolder(request) }
        // Made, it opens, as `mkdir` then `cd` would; refused, it says why.
        .onChange(of: context.created(creating)) { _, outcome in
            guard let outcome else { return }
            creating = nil
            if let refusal = outcome {
                folderRefusal = refusal
            } else {
                go(.browse(StartContext.childFolder(creatingIn, folderName)))
            }
        }
        .onChange(of: showsHidden) { _, _ in context.listFolder(StartFolderRequest(path: asked, showHidden: showsHidden)) }
        .ccConfirmation(isPresented: $namingFolder) {
            CCConfirmation(
                title: StartWords.newFolder, message: StartWords.newFolderIn(listing?.path ?? ""),
                answers: [
                    .init(title: "Cancel", kind: .cancel, id: "folder.new.cancel"),
                    .init(title: "Create", kind: .plain, id: "folder.new.create") {
                        guard let parent = listing?.path else { return }
                        creatingIn = parent
                        creating = context.createFolder(named: folderName, in: parent)
                    },
                ],
                field: .init(placeholder: StartWords.folderName, text: $folderName))
        }
        .ccConfirmation($folderRefusal) { refusal in
            CCConfirmation(
                title: StartWords.couldNotMake(folderName), message: refusal,
                answers: [.init(title: "OK", kind: .ok, id: "folder.new.ok")])
        }
    }

    /// What the list cannot show by itself: the computer's refusal, an empty
    /// folder, or more folders than it sends.
    private func listingNote(_ listing: StartFolderListing) -> String? {
        if let error = listing.error { return error }
        if listing.truncated { return StartWords.firstFolders }
        if listing.folders.isEmpty { return StartWords.noFolders(showingHidden: showsHidden) }
        return nil
    }

    /// The browsed folder as a project: a recent one when it is one.
    private func useFolder(_ path: String) { choose(context.project(at: path)) }

    // MARK: Agent and model

    /// Every model on this computer in one sheet, grouped by agent: a tap on one answers both questions and moves on.
    /// The effort row at its foot is the model in force's; a model other than that one starts at its own default.
    @ViewBuilder
    private var agentStep: some View {
        if project != nil {
            let current = modelInForce
            let context = modelSource
            let checking = context.startAgents.contains { context.models($0) == .checking }
            let addable = context.startAgents.filter(canAddAccountTo)
            AgentModelSheet(
                choices: context.modelChoices(inSandbox: sandbox != nil && agentComputer == nil), chosen: current, effort: effortSetting(for: current),
                addable: addable, addAccount: signIn,
                notices: sandbox != nil && agentComputer == nil ? [] : context.agentNotices.filter { !addable.contains($0.agent) },
                emptyWords: checking ? context.checkingModels : context.noAgent, choose: chooseModel,
                permission: permissionSetting(for: current)
            )
            .disabled(agentComputer == nil && computer?.accountBook == nil)
            .ccConfirmation($confirmingMode) { mode in
                let words = ModeConfirmation.words(
                    for: AgentKind(current?.agent ?? .claude), mode: mode.value, from: permissionSetting(for: current)?.current)
                return CCConfirmation(
                    title: words.title, message: words.message,
                    answers: [
                        .init(title: words.cancel, kind: .cancel, id: "start.mode.cancel"),
                        .init(title: words.confirm, kind: .destructive, id: "start.mode.confirm") {
                            chosenMode = ChosenMode(mode, for: current?.agent ?? .claude)
                        },
                    ])
            }
        }
    }

    /// The model chosen, else the Default of the agent last used in the folder, as the place chosen offers them.
    private var modelInForce: StartModelChoice? {
        agent.flatMap(pick) ?? modelSource.defaultChoice(for: project, inSandbox: sandbox != nil && agentComputer == nil)
    }

    /// An agent signed out here, which this computer can add an account for.
    private func canAddAccountTo(_ agent: StartAgent) -> Bool {
        guard case .signedOut = modelSource.models(agent) else { return false }
        return computer?.keepsAccounts(for: agent) == true && computer?.canAddAccount(agent: agent) == true
    }

    /// The levels of the model in force, from the weakest to the strongest; none for a model that lists none. Default,
    /// the agent's own level, sends no effort.
    private func effortSetting(for current: StartModelChoice?) -> EffortSetting {
        EffortSetting(
            levels: current?.efforts.map(EffortChoice.init) ?? [], marked: current?.listed(effort),
            defaultLabel: current?.defaultEffortLabel ?? "Default",
            chooseDefault: { effort = nil }, choose: { effort = $0.value })
    }

    /// The modes of the agent in force, as the computer lists them; none when it lists none, or for a start in a sandbox,
    /// which works without asking (as the Mac's Start offers no mode for one), and the row is not drawn. A mode asks first
    /// when the list marks it `confirm`, as a session's does.
    private func permissionSetting(for current: StartModelChoice?) -> PermissionSetting? {
        let modes = current.map { context.modes($0.agent) } ?? []
        guard sandbox == nil, let current, !modes.isEmpty else { return nil }
        return PermissionSetting(
            modes: modes, selected: mode(of: current.agent)?.value,
            choose: { chosen in
                if chosen.confirm {
                    confirmingMode = chosen
                } else {
                    chosenMode = ChosenMode(chosen, for: current.agent)
                }
            })
    }

    /// The mode chosen for `agent` while it still lists it: a mode chosen for another agent is none for this one.
    private func mode(of agent: StartAgent) -> MenuMode? {
        chosenMode?.for(agent).flatMap { chosen in context.modes(agent).contains(chosen) ? chosen : nil }
    }

    private func chooseModel(_ choice: StartModelChoice) {
        if choice != modelInForce { effort = nil }
        modelValue = choice.model
        agent = choice.agent
        if agentComputer == nil, computer?.accountBook?.accounts(for: choice.agent).isEmpty == true {
            signIn(choice.agent)
        } else if canStart(choice.agent) {
            go(sandbox == nil && branchAhead ? .branch : .start)
        } else {
            go(.account)
        }
    }

    private func signIn(_ added: StartAgent) {
        if agent != added {
            modelValue = nil
            effort = nil
        }
        agent = added
        signInTarget = SignInTarget(agent: added, row: nil)
    }

    // MARK: Branch

    /// Until the computer has read the folder's repository, a ring says so;
    /// if it says the folder is outside one, the step gives way to Ready.
    private var branchStep: some View {
        let waiting = project.map { context.git($0.path) == nil } ?? false
        return Group { branchContent }
            .onChange(of: waiting) { _, still in
                guard !still, git == nil else { return }
                trail.removeLast()
                trail.append(.start)
            }
    }

    @ViewBuilder
    private var branchContent: some View {
        if let project, context.git(project.path) == nil {
            HStack(spacing: CC.space.sm) {
                CCProgressRing()
                Text(StartWords.readingBranches(project.name))
                    .ccType(CC.type.body)
                    .foregroundStyle(CC.text.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(CC.space.md)
            .frame(maxWidth: .infinity, alignment: .leading)
        } else if let project, let git {
            let running = context.runningFolders
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if let here = git.checkout(at: project.path) {
                        section(StartWords.thisFolder)
                        placeRow(.folder, title: here.title, detail: here.notes(running: running))
                    }
                    let others = git.others(than: project.path)
                    if !others.isEmpty {
                        section(StartWords.worktrees)
                        ForEach(others, id: \.path) { checkout in
                            placeRow(
                                .existing(checkout), title: checkout.title, detail: checkout.notes(running: running),
                                disabled: checkout.missing)
                        }
                    }
                    section(StartWords.newWorktree)
                    ForEach(git.branches, id: \.self) { branch in
                        placeRow(.branch(branch), title: branch, detail: nil)
                    }
                    if git.branchesTruncated {
                        Text(StartWords.olderBranches)
                            .ccType(CC.type.footnote)
                            .foregroundStyle(CC.text.tertiary)
                            .padding(.horizontal, CC.space.md)
                            .padding(.vertical, CC.space.sm)
                    }
                    Button {
                        worktreeName = ""
                        go(.newWorktree)
                    } label: {
                        StartStepRow(title: StartWords.newBranch, detail: StartWords.newBranchDetail)
                    }
                    .buttonStyle(StartRowStyle())
                    .accessibilityIdentifier("start-new-worktree")
                }
            }
            .accessibilityIdentifier("start-list")
        }
    }

    private func placeRow(_ choice: StartPlace, title: String, detail: String?, disabled: Bool = false)
        -> some View
    {
        VStack(spacing: 0) {
            Button {
                place = choice
                go(.start)
            } label: {
                StartStepRow(title: title, mono: true, detail: detail, disabled: disabled)
            }
            .buttonStyle(StartRowStyle())
            .disabled(disabled)
            .accessibilityIdentifier("start-place-\(title)")
            CCHairline().padding(.leading, CC.space.md)
        }
    }

    private func section(_ title: String) -> some View {
        CCSectionHeader(title)
            .padding(.horizontal, CC.space.md)
            .padding(.top, CC.space.md)
    }

    // MARK: New worktree

    @ViewBuilder
    private var newWorktreeStep: some View {
        if let project, let agent, let git {
            let name = worktreeName.trimmingCharacters(in: .whitespaces)
            let proposal = StartPlace.newBranchProposal(name, for: agent, in: git)
            let valid = proposal.branch != nil
            let here = git.checkout(at: project.path)
            ScrollView {
                VStack(alignment: .leading, spacing: CC.space.md) {
                    CCField(
                        label: StartWords.worktreeName, text: $worktreeName, placeholder: StartWords.worktreeNameExample,
                        hint: StartWords.worktreeNameRule,
                        error: name.isEmpty ? nil : proposal.problem,
                        submitLabel: .continue, autocapitalization: .never, disableAutocorrection: true,
                        isMono: true, labelOnContentColumn: false,
                        onSubmit: { if valid { useNewWorktree(name) } })
                    VStack(alignment: .leading, spacing: CC.space.xs) {
                        fact(StartWords.branch, proposal.branch ?? StartWords.notNamedYet, mono: valid)
                        fact(StartWords.from, StartPlace.newWorktreeBase(for: agent, from: here))
                        if here?.dirty == true {
                            fact(StartWords.changes, StartWords.changesStay)
                        }
                    }
                    // At the accessibility sizes a pinned bar left the field no
                    // room above the keyboard: Continue follows the facts, and
                    // the keyboard's own key continues too.
                    if typeSize.isAccessibilitySize { continueButton(name, valid: valid) }
                }
                .padding(CC.space.md)
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if !typeSize.isAccessibilitySize {
                    CCActionBar { continueButton(name, valid: valid) }
                }
            }
        }
    }

    private func continueButton(_ name: String, valid: Bool) -> some View {
        CCButton(
            "Continue", fullWidth: true,
            disabledReason: valid
                ? nil
                : CCDisabledReason(name.isEmpty ? StartWords.nameTheWorktree : StartWords.nameBreaksTheRule)
        ) {
            useNewWorktree(name)
        }
        .accessibilityIdentifier("start-continue")
    }

    private func useNewWorktree(_ name: String) {
        place = .new(name)
        go(.start)
    }

    private func fact(_ label: String, _ value: String, mono: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: CC.space.xxs) {
            Text(label)
                .ccType(CC.type.footnote)
                .foregroundStyle(CC.text.tertiary)
            Text(verbatim: value)
                .ccType(mono ? CC.type.monoSmall : CC.type.body)
                .foregroundStyle(CC.text.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Start

    @ViewBuilder
    private var startStep: some View {
        if let project, let agent {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    summary("Computer", context.machineName, .computer)
                    summary(StartSandboxWords.place, offer.row(sandbox)?.name ?? context.machineName, .destination)
                    summary("Folder", project.shownPath, .folder, mono: true, oneLine: true)
                    // A start in a sandbox sends the folder as it stands and works without asking: no branch or mode is chosen for it.
                    summary("Agent and model", agentAndModel(agent), .agent,
                            mode: sandbox == nil ? mode(of: agent) ?? context.startingMode(for: agent) : nil)
                    if sandbox == nil, let book = computer?.accountBook {
                        let prefs = book.placement(for: agent)
                        let active = book.accounts(for: agent).first { $0.id == book.activeID(for: agent) }
                        summary("Account", prefs.spread ? "Spread usage" : active?.displayName
                                ?? (book.accounts(for: agent).isEmpty ? "Add Account" : "Choose account"), .account)
                    }
                    if let sentence = agent.runsWithoutAskingSentence {
                        WarningLine(text: sentence).accessibilityIdentifier("start-no-ask")
                    }
                    if let problem = sandboxProblem ?? sandboxRefusal {
                        Text(problem)
                            .ccType(CC.type.footnote)
                            .foregroundStyle(CC.color.danger)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(CC.space.md)
                            .accessibilityIdentifier("start-sandbox-problem")
                    }
                    if git != nil, sandbox == nil {
                        summary(
                            StartWords.branch, startPlaceSummary(place, agent: agent, project: project, git: git), .branch,
                            mono: true)
                    }
                }
            }
            .accessibilityIdentifier("start-list")
            .safeAreaInset(edge: .bottom, spacing: 0) {
                CCActionBar {
                    CCButton("Start", size: .lg, fullWidth: true) { start(project, agent) }
                        .disabled(!canStart(agent) || sandboxProblem != nil)
                        .accessibilityIdentifier("start-go")
                }
            }
        }
    }

    private func start(_ project: StartProject, _ agent: StartAgent, at answer: AgentPlace? = nil) {
        guard canStart(agent) else { go(.account); return }
        if let sandbox {
            if screen == .agentPlace { revisit(.start) }
            let chosen = pick(agent)
            do {
                if let flow = try machines.sandboxStart(
                    sandbox, on: context, folder: project, agent: agent, message: "", model: chosen?.model,
                    effort: chosen?.listed(effort), place: answer ?? providers.agentPlace)
                {
                    onSandboxStarted(flow)
                } else { go(.agentPlace) }
            } catch {
                sandboxRefusal = error.localizedDescription
            }
            return
        }
        let chosen = pick(agent)
        onStarted(
            context.start(
                project, place: place, agent: agent, model: chosen?.model, effort: chosen?.listed(effort),
                mode: mode(of: agent)))
    }

    // MARK: Model

    /// The agent and model a start names, as the Mac's model button words them: `Codex · GPT-6-Astra · High`.
    private func agentAndModel(_ agent: StartAgent) -> String {
        guard let pick = pick(agent) else { return agent.displayName }
        return ([modelSource.title(pick), pick.listed(effort).map { EffortChoice($0).label }]
            .compactMap { $0 }).joined(separator: " · ")
    }

    /// The models this agent offers here, in its order and words, for a start in the sandbox chosen when there is one
    /// (`StartContext.models`).
    private func models(_ agent: StartAgent) -> [StartModelChoice] {
        if case .choices(let choices) = modelSource.models(agent, inSandbox: sandbox != nil && agentComputer == nil) { return choices }
        return []
    }

    /// The model a start names: the one chosen while the agent still offers
    /// it, else the agent's Default, as the Mac's start form picks
    /// (`StartContext.defaultChoice`).
    private func pick(_ agent: StartAgent) -> StartModelChoice? {
        let offered = models(agent)
        if let modelValue, let chosen = offered.first(where: { $0.model == modelValue }) { return chosen }
        return offered.first(where: \.isDefault)
    }

    // MARK: Trust

    /// The folder question as a step of the sheet (decision 168): the approved
    /// card under the sheet's own chrome — "New session" over the computer's
    /// name, a round Back to the Ready form behind it. An answer re-sends the
    /// start carrying it, and the sheet gives way to the session as any Start
    /// does.
    @ViewBuilder
    private var trustStep: some View {
        if let project, let agent, let trustPath {
            ScrollView {
                TrustFolderCard(path: trustPath, computerName: context.machineName) { trust in
                    guard canStart(agent) else { go(.account); return }
                    onStarted(
                        context.start(
                            project, place: place, agent: agent, model: pick(agent)?.model,
                            effort: pick(agent)?.listed(effort), mode: mode(of: agent), trust: trust))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(CC.space.md)
            }
            .accessibilityIdentifier("start-list")
        }
    }

    /// One choice made, named, and a tap back to the screen that made it.
    /// `oneLine` for a path, cut from the front; every other value wraps.
    private func summary(
        _ label: String, _ value: String, _ step: Screen, mono: Bool = false, oneLine: Bool = false,
        mode: MenuMode? = nil
    ) -> some View {
        let detail = Text(verbatim: value)
        let shown = mode.map { mode in
            let label = Text(verbatim: mode.label).foregroundStyle(mode.confirm ? CC.color.danger : CC.text.primary)
            return Text("\(detail) · \(label)")
        } ?? detail
        return VStack(spacing: 0) {
            Button {
                // Back to the screen that made the choice; the Account step is
                // reached only from here, so it is a step forward.
                if step == .account || !trail.contains(step) { go(step) } else { revisit(step) }
            } label: {
                HStack(spacing: CC.space.sm) {
                    VStack(alignment: .leading, spacing: CC.space.xxs) {
                        Text(label)
                            .ccType(CC.type.footnote)
                            .foregroundStyle(CC.text.tertiary)
                        shown
                            .ccType(mono ? CC.type.monoSmall : CC.type.body)
                            .foregroundStyle(CC.text.primary)
                            .ccFade(lines: oneLine && !typeSize.isAccessibilitySize ? 1 : nil, .start)
                            .fixedSize(horizontal: false, vertical: !oneLine)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Text("Change")
                        .ccType(CC.type.footnote)
                        .foregroundStyle(CC.color.accent)
                }
                .padding(.horizontal, CC.space.md)
                .padding(.vertical, CC.space.sm)
                .frame(minHeight: CC.size.rowMin)
                .contentShape(Rectangle())
            }
            .buttonStyle(StartRowStyle())
            .accessibilityIdentifier("start-summary-\(label)")
            CCHairline().padding(.leading, CC.space.md)
        }
    }
}

/// One answer on a step's list: its name, what is worth knowing about it, and
/// a caret, since a tap moves on. Disabled, it says why and has no caret.
struct StartStepRow: View {
    let title: String
    /// An agent's row: its mark leads the name.
    var agent: AgentKind? = nil
    /// Folder and branch names, as a terminal prints them.
    var mono = false
    var detail: String?
    /// The detail is a warning, drawn after the warning mark.
    var warns = false
    var disabled = false

    var body: some View {
        HStack(alignment: .center, spacing: CC.space.sm) {
            if let agent {
                AgentIcon(agent, size: CC.size.icon)
                    .foregroundStyle(disabled ? CC.text.tertiary : CC.text.secondary)
            }
            VStack(alignment: .leading, spacing: CC.space.xxs) {
                Text(verbatim: title)
                    .ccType(mono ? CC.type.mono : CC.type.rowTitle)
                    .foregroundStyle(disabled ? CC.text.secondary : CC.text.primary)
                    .fixedSize(horizontal: false, vertical: true)
                if let detail {
                    // Disabled, the name and its reason dim together, the
                    // reason still a step under the name.
                    HStack(alignment: .firstTextBaseline, spacing: CC.space.xxs) {
                        if warns {
                            CCIcon("warning", size: 11, weight: .semibold, relativeTo: .caption2)
                                .foregroundStyle(CC.color.warning)
                        }
                        Text(detail)
                            .ccType(CC.type.footnote)
                            .foregroundStyle(disabled ? CC.text.tertiary : CC.text.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if !disabled {
                CCIcon("caret-right", size: 16).foregroundStyle(CC.text.tertiary)
            }
        }
        .padding(.horizontal, CC.space.md)
        .padding(.vertical, CC.space.sm)
        .frame(minHeight: CC.size.rowMin)
        .contentShape(Rectangle())
    }
}

/// The folder-trust question (decision 168): shown when a start comes back
/// `needsTrust` — nothing ran, and the folder has no kept answer. The question,
/// the folder's path in code style, what each answer does, the two answers, and
/// where to change it later. An answer re-sends the start carrying it.
struct TrustFolderCard: View {
    let path: String
    let computerName: String
    let onAnswer: (FolderTrust) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: CC.space.lg) {
            VStack(alignment: .leading, spacing: CC.space.sm) {
                Text(FolderWords.title)
                    .ccType(CC.type.title)
                    .foregroundStyle(CC.text.primary)
                    .fixedSize(horizontal: false, vertical: true)
                // Drawn flush, so the box's border sits on the one left edge the
                // title, the body and the answers card below it all share; free-
                // standing it would hang its border out into a gutter this card
                // does not have.
                CCMonoBlock(path, lineLimit: 2, truncation: .head, isSmall: true)
                    .ccCentredContent()
            }

            CCProse(
                FolderWords.body(computerName),
                style: CC.type.body, color: CC.text.secondary
            )
            .fixedSize(horizontal: false, vertical: true)

            CCCard(padding: 0) {
                VStack(spacing: 0) {
                    answer(
                        FolderWords.trust, FolderWords.trustDetail,
                        .trusted, id: "trust-yes")
                    CCHairline().padding(.leading, CC.space.md)
                    answer(
                        FolderWords.distrust, FolderWords.distrustDetail,
                        .notTrusted, id: "trust-no")
                }
            }

            Text(FolderWords.footnote)
                .ccType(CC.type.footnote)
                .foregroundStyle(CC.text.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// One answer: its label and, under it, what it does. A tap re-sends the
    /// start with the answer, as the flow's rows move on.
    private func answer(_ title: String, _ sublabel: String, _ trust: FolderTrust, id: String) -> some View {
        Button { onAnswer(trust) } label: {
            StartStepRow(title: title, detail: sublabel)
        }
        .buttonStyle(StartRowStyle())
        .accessibilityIdentifier(id)
    }
}

/// Where a sandbox session's agent runs, asked as the folder question is: a tap on an answer starts it.
struct AgentPlaceCard: View {
    let agent: String
    let computers: [(place: AgentPlace, problem: String?)]
    let provider: String
    let start: (AgentPlace) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: CC.space.lg) {
            Text(AgentPlaceWords.question(agent)).ccType(CC.type.title).foregroundStyle(CC.text.primary)
                .fixedSize(horizontal: false, vertical: true)
            CCProse(AgentPlaceWords.body(provider), style: CC.type.body, color: CC.text.secondary)
                .fixedSize(horizontal: false, vertical: true)
            CCCard(padding: 0) {
                VStack(spacing: 0) {
                    answer(.sandbox)
                    ForEach(computers, id: \.place.id) { item in
                        CCHairline().padding(.leading, CC.space.md)
                        answer(item.place, problem: item.problem)
                    }
                }
            }
            Text(AgentPlaceWords.footnote).ccType(CC.type.footnote).foregroundStyle(CC.text.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func answer(_ place: AgentPlace, problem: String? = nil) -> some View {
        Button { start(place) } label: {
            StartStepRow(title: AgentPlaceWords.title(place), detail: problem ?? AgentPlaceWords.detail(place, agent: agent))
        }
        .disabled(problem != nil)
        .buttonStyle(StartRowStyle())
    }
}
