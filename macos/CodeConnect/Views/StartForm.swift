import CodeConnectKit
import SwiftUI

/// Start an agent on one of the computers that can start one: a recent folder there, or any folder (on this Mac from
/// the standard folder panel, elsewhere from `FolderBrowser`), where in its repository (`BranchRow`), the first
/// message, and in its box the model, whose menu holds Claude Code's and Codex's: choosing a model chooses the agent.
/// What each choice offers and says is Kit's (`StartContext`), as on the iPhone; the Mac shows it as one form, in the
/// window's main area while no run is open (`StartPane`). The computer defaults to the one used last, the model to the
/// Default of the agent last used in the folder, else of the first one there. Once sent, the form gives way to the
/// start's progress, and the run opens when it is in the list. The sent start is followed by its request on its own
/// computer, so it stays while that computer is away; until it is answered or its retries are stopped, the form opens
/// on it again.
struct StartForm: View {
    @Environment(Machines.self) private var machines
    @Environment(Setup.self) private var setup
    /// The run is in the list, by its id: the window opens it.
    let started: (String) -> Void
    /// Add a computer, from the computer menu.
    let addComputer: () -> Void
    /// Settings › Integrations, from the computer menu's Sandboxes.
    let openSandboxSettings: () -> Void
    /// Why no computer can start one now, said in the form while its computer's link is down.
    let whyNone: String

    /// The window's start: what is chosen on each computer, the first message, and the start sent. The form keeps
    /// none of it, so it is the same start whenever and however the form is drawn again.
    @Bindable var draft: StartDraft
    /// The place chosen takes files: the panel takes drops for the box while it does.
    @Binding var takesFiles: Bool
    @Environment(\.filesDragged) private var filesDragged
    /// The computer button's panel is open.
    @State private var computerMenuOpen = false
    @State private var menuOpen = false
    @State private var modeMenuOpen = false
    /// A mode the list marks `confirm`, chosen and waiting on its confirmation.
    @State private var confirmingMode: MenuMode?
    @State private var branchMenuOpen = false
    /// The Folder box browses the computer's folders in place of its recent ones.
    @State private var browsing = false
    @Environment(\.sheetRoom) private var room
    /// The providers the person added, which the computer menu's Sandboxes list.
    @State private var providers = SandboxProviders.app()
    @State private var asksPlace = false
    /// The folder button's panel is open.
    @State private var folderOpen = false
    /// Where the box and the row over it stand in `StartForm.space`: their panels stay between its sides, and the drop
    /// plate stands above it.
    @Binding var box: CGRect
    /// The folder chip in `StartForm.space`: its panel starts at its leading edge when it fits, and under it.
    @State private var folderChip: CGRect = .zero
    /// How tall the folder panel stands, and its list in it, as drawn.
    @State private var folderPanelHeight: CGFloat = 0
    @State private var listShown: CGFloat = 0
    /// The first message has the keyboard: as the form appears, and when New Agent asks for it.
    @FocusState private var messageFocused: Bool
    /// An ask is up (New Folder's name): Start's keys are its, not Start's.
    @Environment(ConfirmationQueue.self) private var asks
    /// The folder list's rows, measured: the list is as tall as they are, up to its most (`listMost`).
    @State private var listHeight: CGFloat = 0

    private var contexts: [StartContext] { machines.startContexts }

    /// The Sandboxes the chosen computer, as home, offers for the folder and agent held.
    private var sandboxes: StartSandboxes {
        guard let context else { return .none }
        // The saved computer's agents are offered once a sandbox is chosen.
        let offersOthers = !inSandbox && context.hasNoSandboxAgent && machines.computer(providers.agentPlace) != nil
        return context.sandboxes(folder: folder, agent: offersOthers ? nil : pick?.agent, providers: providers)
    }

    /// The sandbox chosen, while it is still offered: a provider removed meanwhile is not a destination.
    private var destination: SandboxProvider? { sandboxes.row(draft.sandbox)?.provider }

    /// Whether the destination is a sandbox, before choosing an agent.
    private var inSandbox: Bool {
        context?.sandboxes(folder: folder, agent: nil, providers: providers).row(draft.sandbox) != nil
    }

    /// Why the place chosen takes no files with the first message, or nil when it takes them: a sandbox takes none yet,
    /// nor a computer that doesn't take uploads. While it says why, the box draws no paperclip and takes no paste or
    /// drop, and files already in its tray say it under them and hold Start back.
    private func noFiles(_ context: StartContext) -> String? {
        if destination != nil { return StartSandboxWords.noFiles }
        return context.takesUploads ? nil : "\(context.machineName) can’t take files."
    }

    /// The chosen computer, else the one used last.
    private var context: StartContext? {
        contexts.first { $0.id == draft.computerID }
            ?? contexts.max { ($0.lastUsed ?? .distantPast) < ($1.lastUsed ?? .distantPast) }
    }

    private var agentComputer: StartContext? { inSandbox ? machines.computer(providers.agentPlace) : nil }

    private var computer: AppModel? {
        context.flatMap { context in machines.models.first { $0.starter === context.starter } }
    }

    /// The chosen computer's choices, from the draft.
    private var choices: StartDraft.Choices { context.map { draft.choices(on: $0.id) } ?? StartDraft.Choices() }
    private var folderPath: String? { choices.folderPath }
    /// The place chosen; nil is the default (`startPlace`).
    private var place: StartPlace? { choices.place }
    private var newName: String? { choices.newName }

    /// One of the chosen computer's choices, as a binding the form's controls write to the draft through.
    private func choice<Value>(_ path: WritableKeyPath<StartDraft.Choices, Value>) -> Binding<Value> {
        Binding(
            get: { choices[keyPath: path] },
            set: { value in if let context { draft.edit(on: context.id) { $0[keyPath: path] = value } } })
    }

    /// The sent start, found by its request on whichever computer it was sent to, not through the computers that can
    /// start right now, which its own leaves while its link is down.
    private var sentStart: (start: SessionStart, owner: AppModel)? {
        guard let id = draft.sent?.requestID,
            let owner = machines.models.first(where: { $0.starter.starts[id] != nil }),
            let start = owner.starter.starts[id]
        else { return nil }
        return (start, owner)
    }

    /// What the form asks now, once it can ask anything.
    private var ask: StartDraft.Ask? {
        guard let context, let folder, let pick else { return nil }
        return StartDraft.Ask(
            computerID: context.id, folderPath: folder.path, place: chosenPlace, agent: pick.agent, model: pick.model,
            effort: effort, mode: mode, message: draft.message, files: draft.files.map(\.id))
    }

    /// The draft's page: the sent start found on its computer, or let go when that computer is gone.
    private var phase: StartDraft.Phase {
        draft.phase(outcome: sentStart?.start.outcome, asking: ask, computerKnown: sentStart != nil)
    }

    /// Start can be pressed: the form is composing, nothing blocks it, no ask is up and none of its panels is open.
    private var startable: Bool {
        phase == .composing && blocked == nil && !asks.isAsking
            && !folderOpen && !computerMenuOpen && !menuOpen && !modeMenuOpen && !branchMenuOpen
    }

    /// The selected folder: a recent one when it is one, else the one chosen or browsed to.
    private var folder: StartProject? {
        guard let folderPath, let context else { return nil }
        return context.project(at: folderPath)
    }

    private func isThisMac(_ context: StartContext) -> Bool {
        setup.localMachineID != nil && machines.model(for: context.id)?.connection.helloAck?.machineID == setup.localMachineID
    }

    /// The chosen model while the computer still offers it, else Kit's Default for the folder, as the place chosen
    /// offers them.
    private var pick: StartModelChoice? {
        guard let context = agentComputer ?? context else { return nil }
        let offered = context.modelChoices(inSandbox: inSandbox && agentComputer == nil)
        if let chosen = choices.model,
            let held = offered.first(where: { $0.agent == chosen.agent && $0.model == chosen.model })
        {
            return held
        }
        return context.defaultChoice(for: folder, inSandbox: inSandbox && agentComputer == nil)
    }

    /// The effort chosen, while the model held lists it and this computer starts at one (`takesStartEffort`).
    private var effort: String? { (agentComputer ?? context)?.takesStartEffort == true ? pick?.listed(choices.effort) : nil }

    /// The modes the agent held offers a start on this computer: none from a computer that would ignore the choice, and
    /// for an agent that has not said.
    private var modes: [MenuMode] { pick.flatMap { context?.modes($0.agent) } ?? [] }

    /// The mode chosen for the agent held, while it still lists it.
    private var mode: MenuMode? {
        pick.flatMap { choices.mode?.for($0.agent) }.flatMap { modes.contains($0) ? $0 : nil }
    }

    /// A mode chosen, or confirmed, is the agent held's.
    private func choose(mode: MenuMode) {
        guard let pick else { return }
        choice(\.mode).wrappedValue = ChosenMode(mode, for: pick.agent)
    }

    /// Why Start can't be pressed yet, or nil when it can.
    private var blocked: String? {
        guard let context else { return "Choose a computer." }
        let source = agentComputer ?? context
        if source.startAgents.contains(where: { source.models($0) == .checking }) { return source.checkingModels }
        guard let pick else { return source.noAgent }
        if let provider = destination {
            if let reason = sandboxes.row(provider)?.unavailable { return reason }
            if SandboxRecords.key(for: provider) == nil { return StartAskWords.keyMissing(provider) }
        } else if let reason = accountProblem(pick.agent, on: computer) {
            return reason
        }
        guard let folder else { return "Choose a folder." }
        // Where in the repository it goes is known once the computer has read it (screen 34's default needs it).
        if context.branchAhead(folder), context.git(folder.path) == nil { return StartWords.readingBranches(folder.name) }
        // Files alone are a first message.
        if draft.message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, draft.files.isEmpty {
            return StartWords.writeTheFirstMessage
        }
        if let reason = draft.filesBlockedReason { return reason }
        if !draft.files.isEmpty, let reason = noFiles(context) { return reason }
        if destination == nil, let name = newName?.trimmingCharacters(in: .whitespaces) {
            // The rule is drawn in the branch menu, where the name is typed; this says it in Start's tooltip.
            return StartPlace.newBranchProposal(name, for: pick.agent, in: context.git(folder.path) ?? nil).problem
        }
        return nil
    }

    private func accountProblem(_ agent: StartAgent, on computer: AppModel?) -> String? {
        guard let book = computer?.accountBook else { return "Checking accounts." }
        let rows = book.accounts(for: agent)
        guard !rows.isEmpty else { return "Add Account" }
        if book.canStart(on: agent) { return nil }
        return rows.allSatisfy { $0.signedOut || $0.reconnectRequired } ? "Sign in again" : "Choose an account in Settings."
    }

    /// The window has less room than the tallest form needs (under a notice): after the folder list, the heading goes,
    /// the first message starts at one line and the rows stand closer.
    private var short: Bool { room < 600 }

    /// The place the person chose: a new worktree by the name typed, else the one chosen; nil is the default.
    private var chosenPlace: StartPlace? {
        newName.map { .new($0.trimmingCharacters(in: .whitespaces)) } ?? place
    }

    /// The place Start sends: the one chosen, else in a repository a new worktree, "session" or the next free
    /// "session-2", … (screen 34's default), else the folder as it is. Resolved only here, as the start is sent: the ask holds the
    /// choice, so a withdrawn start asked again is the same ask whatever the repository lists by then.
    private var startPlace: StartPlace {
        if let chosenPlace { return chosenPlace }
        guard let context, let folder, let pick, let git = context.git(folder.path) ?? nil else { return .folder }
        return .new(StartPlace.free("session", for: pick.agent, in: git))
    }

    var body: some View {
        Group {
            // The draft's page: the form while composing or while its folder question is asked (the card above the
            // box), else the sent start's page in the form's column, as tall as its content.
            if let flow = draft.sandboxStart {
                SandboxStartPage(flow: flow, close: draft.endSandboxStart, started: { uid in started(uid) })
                    .frame(maxWidth: Self.column)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let sentStart, phase != .composing, !asksTrust {
                sent(sentStart.start, on: sentStart.owner)
                    .frame(maxWidth: Self.column)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                form
            }
        }
        .task(id: contexts.map(\.id)) { contexts.forEach { $0.load() } }
        .task(id: context?.id) {
            await computer?.loadAccounts()
        }
        // Only while composing: a sent start takes no more files.
        .onChange(of: context.map { noFiles($0) == nil } == true && phase == .composing, initial: true) { takesFiles = $1 }
        // Another folder, or the same path on another computer, has its repository read, as the iPhone's folder step
        // does. Where in it the start goes is the draft's: only the person's own pick of a folder resets it.
        .task(id: [context?.id ?? "", folderPath ?? ""]) {
            branchMenuOpen = false
            guard let context, let folder, context.asksGit else { return }
            context.askGit(folder.path)
            #if DEBUG
                var place = place
                var newName = newName
                RenderWindow.branch(in: context.git(folder.path) ?? nil, place: &place, newName: &newName)
                draft.edit(on: context.id) {
                    $0.place = place
                    $0.newName = newName
                }
                // Opened once the render has sized its window: a resize closes an open panel.
                guard RenderWindow.opensBranchMenu else { return }
                try? await Task.sleep(for: .seconds(1))
                branchMenuOpen = true
            #endif
        }
        #if DEBUG
            .task {
                // Opened once the render has sized its window: a resize closes an open panel.
                guard RenderWindow.opensComputerPicker else { return }
                try? await Task.sleep(for: .seconds(1))
                computerMenuOpen = true
            }
            .task {
                // `-CC_START_AGENT <agent>`: the form's model is that agent's first, once the computer lists it; with
                // `-CC_START_MODEL <value>`, the one of that value.
                guard let agent = UserDefaults.standard.string(forKey: "CC_START_AGENT").flatMap(StartAgent.init) else { return }
                let value = UserDefaults.standard.string(forKey: "CC_START_MODEL")
                for _ in 0..<40 {
                    if let context,
                        let first = context.modelChoices.first(where: { $0.agent == agent && (value == nil || $0.model == value) })
                    {
                        draft.edit(on: context.id) { $0.model = first }
                        return
                    }
                    try? await Task.sleep(for: .milliseconds(250))
                }
            }
            .task {
                // Opened once the render has sized its window: a resize closes an open panel.
                guard RenderWindow.opensModelMenu else { return }
                try? await Task.sleep(for: .seconds(1))
                menuOpen = true
            }
            .task {
                // `-CC_MODE_MENU YES` opens the mode menu, `-CC_CONFIRM mode` asks the first mode that asks first, once
                // the computer lists the modes and the render has sized its window.
                guard RenderWindow.opensModeMenu || RenderWindow.confirm == "mode" else { return }
                for _ in 0..<40 where modes.isEmpty { try? await Task.sleep(for: .milliseconds(250)) }
                try? await Task.sleep(for: .seconds(1))
                if RenderWindow.opensModeMenu { modeMenuOpen = true } else { confirmingMode = modes.first(where: \.confirm) }
            }
            .task {
                browsing = RenderWindow.browsed != nil
                if let words = RenderWindow.startMessage { draft.message = words }
                if browsing || RenderWindow.opensFolderPanel {
                    // Opened once the render has sized its window: a resize closes an open panel.
                    try? await Task.sleep(for: .seconds(2))
                    folderOpen = true
                }
                if let path = RenderWindow.chosenFolder {
                    for _ in 0..<150 {
                        if let context, context.projects.contains(where: { $0.path == path }) {
                            if folderPath != path { draft.chooseFolder(path, on: context.id) }
                            break
                        }
                        try? await Task.sleep(for: .milliseconds(200))
                    }
                }
                if !RenderWindow.attachedFiles.isEmpty {
                    for _ in 0..<100 where context?.takesUploads != true { try? await Task.sleep(for: .milliseconds(100)) }
                    FileIntake.add(RenderWindow.attachedFiles, draft.attach)
                }
                guard RenderWindow.startSends else { return }
                for _ in 0..<150 where blocked != nil { try? await Task.sleep(for: .milliseconds(200)) }
                start()
            }
        #endif
        // Another computer browses from its own home.
        .onChange(of: context?.id) { browsing = false }
        // The computer picker is drawn only while there is more than one computer: when one goes away, it is closed,
        // not left open unseen with Start waiting on it.
        .onChange(of: contexts.count) { _, count in if count < 2 { computerMenuOpen = false } }
        // New Agent: the first message takes the keyboard, a turn after the form draws, and no panel stays open. Taken
        // once, whether the form was there before the request or comes with it.
        .onAppear { takeKeyboard(formShown: false) }
        .onChange(of: draft.wantsKeyboard) { takeKeyboard(formShown: true) }
        // Kit's words for the agent held; the cancel answer and Esc choose nothing, and the mode stays as it was.
        .confirmation($confirmingMode, returnsKeyboard: { giveKeyboard($messageFocused) }) { mode in
            Confirmation(
                ModeConfirmation.words(for: pick.map { AgentKind($0.agent) } ?? .claude, mode: mode.value, from: self.mode),
                cancelID: "start.mode.cancel",
                confirmID: "start.mode.confirm"
            ) {
                choose(mode: mode)
            }
        }
    }

    /// The sent start's computer asked the folder question: the card above the box asks it.
    private var asksTrust: Bool {
        if case .trust = phase { return true }
        return false
    }

    /// A sent start's progress, and Kit's words when it couldn't start.
    private func sent(_ start: SessionStart, on owner: AppModel) -> some View {
        StartProgress(
            start: start,
            shown: { owner.shown(for: $0) != nil },
            again: { backToForm(from: start) },
            stopRetrying: {
                owner.starter.stopRetrying(start.requestID)
                draft.withdraw()
            },
            close: { backToForm(from: start) },
            started: { started($0) })
    }

    /// The computer, the folder and where in the repository in a row over the box; in the box the first message, the model
    /// and Start. What is still missing shows where it is chosen (a folder not chosen is the row's lit chip, the message
    /// its placeholder), and why Start can't be pressed is Start's tooltip.
    private var form: some View {
        VStack(alignment: .leading, spacing: Theme.size(10)) {
            // The folder question, above the box it asks about (screen 35), 30 pt over its rim: the start's own, whatever
            // the box shows meanwhile, and the folder its computer asked about (a link's target, as it keeps the answer).
            if let sentStart, case .trust(let path) = phase {
                TrustCard(
                    folder: URL(fileURLWithPath: path).lastPathComponent, computer: sentStart.start.machineName,
                    keys: !asks.isAsking,
                    start: { answer(sentStart.start, $0, in: StartContext(model: sentStart.owner)) },
                    cancel: { backToForm(from: sentStart.start) }
                )
                .padding(.bottom, Theme.size(24))
                .zIndex(1)
            }
            if asksPlace, let destination, let context, let agent = pick?.agent {
                AgentPlaceCard(agent: agent.displayName, computers: machines.answers(providers.agentPlace, on: context, for: agent),
                               provider: destination.displayName, cancel: { asksPlace = false }, start: { asksPlace = false; start(at: $0) })
                    .padding(.bottom, Theme.size(24))
                    .zIndex(1)
            }
            if let context {
                // Why an agent of the computer's can't start on it; home answers for the account of a start in a sandbox.
                if destination == nil {
                    if let computer, let book = computer.accountBook {
                        let empty = context.startAgents.filter { context.missingReason($0) == nil && book.accounts(for: $0).isEmpty }
                        AgentNotice(context: context, withoutAccount: empty)
                    } else {
                        AgentNotice(context: context, withoutAccount: [])
                    }
                }
                composer(context)
                    // What the question asks about stays as it was asked while it is open.
                    .disabled(asksTrust || asksPlace)
                    // Its menus open over what is above and below it: the last modifier, so they draw over the rest.
                    .zIndex(folderOpen || computerMenuOpen || branchMenuOpen || menuOpen ? 1 : 0)
                if let sentence = pick?.agent.runsWithoutAskingSentence { NoAskNotice(sentence: sentence) }
            } else {
                // Its computer's link is down: why, where the box stands. What was typed and chosen stays in the
                // form, and the box comes back with the computer.
                Text(whyNone)
                    .font(Theme.ui(13.5))
                    .foregroundStyle(Theme.text2)
                    .lineSpacing(Theme.size(3))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: Self.column, alignment: .leading)
    }

    /// New Agent's request for the keyboard, taken once: the panels close and the first message has it a turn later.
    /// Not as the form merely appears: a run closed from the list keeps the list's keys.
    /// `formShown`: the form was on screen before the request; else this press draws it, and its first appearance asks
    /// the computers (`.task(id: contexts…)`).
    private func takeKeyboard(formShown: Bool) {
        guard draft.takeKeyboardRequest() else { return }
        // A form already open asks each computer again what it offers (`StartDraft.asksAgain`): a Claude Code signed
        // out or removed while it stayed open is no longer offered.
        if draft.asksAgain(formShown: formShown) { contexts.forEach { $0.load() } }
        folderOpen = false
        computerMenuOpen = false
        menuOpen = false
        branchMenuOpen = false
        DispatchQueue.main.async { giveKeyboard($messageFocused) }
    }

    /// The form's own coordinates, top-left origin, in which a menu inside it finds the room it has.
    nonisolated static let space = "start.form"

    /// The column the form stands in, as wide as a run's reply box reads.
    static var column: CGFloat { Theme.size(720) }

    /// Start: the withdrawn start again under its own id when the form asks exactly what it asked, else a new start
    /// (`StartDraft.send`), so one ask never runs twice.
    private func start() { start(at: nil) }

    private func start(at answer: AgentPlace?) {
        guard !asksPlace, startable, let context, let folder, let pick, let ask else { return }
        if let provider = destination {
            if let flow = try? machines.sandboxStart(
                provider, on: context, folder: folder, agent: pick.agent, message: ask.message, model: pick.model,
                effort: ask.effort, place: answer ?? providers.agentPlace)
            {
                draft.begin(flow)
            } else { asksPlace = true }
            return
        }
        switch draft.send(for: ask, outcome: sentStart?.start.outcome, computerKnown: sentStart != nil) {
        case .resume(let requestID):
            context.resume(requestID)
            draft.didResume()
        case .new:
            let requestID = context.start(
                folder, place: startPlace, agent: pick.agent, model: pick.model, effort: ask.effort, mode: ask.mode,
                prompt: ask.message, files: draft.files)
            draft.didSend(requestID, asking: ask)
        }
    }

    /// Back to the form from a start's page, with its first message put back when the form has none.
    private func backToForm(from start: SessionStart) { draft.compose(restoring: start.prompt) }

    /// The folder question's answer: the start that asked, sent again with it. Only the question on screen is
    /// answered, and only once.
    private func answer(_ asked: SessionStart, _ trust: FolderTrust, in context: StartContext) {
        guard accountProblem(asked.agent, on: sentStart?.owner) == nil else { backToForm(from: asked); return }
        guard let ask = draft.sent?.ask, draft.sent?.requestID == asked.requestID else { return }
        draft.didSend(context.answer(asked, trust: trust), asking: ask)
    }

    // MARK: Computer

    /// The computer it starts on, green while it answers, as every computer the form offers does: a picker, which also
    /// adds a computer.
    private func computerChip(_ context: StartContext) -> some View {
        ComputerButton(
            computers: contexts.map(StartComputer.init), chosen: StartComputer(context), open: $computerMenuOpen, room: room, sandboxes: sandboxes,
            destination: destination,
            add: addComputer, openSandboxSettings: openSandboxSettings,
            choose: {
                draft.computerID = $0
                draft.sandbox = nil
            },
            chooseSandbox: { draft.sandbox = $0 }
        )
        .help("\(context.machineName) · \(Self.summary(context, now: .now))")
        .onChange(of: computerMenuOpen) { _, open in if open { providers.reload() } }
    }

    /// `12 recent folders · last used 4m ago`, as the iPhone says it.
    private static func summary(_ context: StartContext, now: Date) -> String {
        StartWords.recentFolders(context.projects.count, lastUsed: context.lastUsed, now: now)
    }

    // MARK: Folder

    /// The folder it starts in, a picker: its panel holds the recent folders and their search, or the computer's
    /// folders while browsing them.
    private func folderButton(_ context: StartContext) -> some View {
        Button {
            folderOpen.toggle()
        } label: {
            HStack(spacing: Theme.size(5)) {
                StartGlyph.folder
                // A name past 240 pt fades, so the computer and the branch keep room for theirs.
                Text(folder?.name ?? Self.chooseFolder).font(InputBoxChip.font).foregroundStyle(Theme.text).fadingLine()
                    .frame(maxWidth: Theme.size(240), alignment: .leading)
                StartGlyph.chevron
            }
            // While none is chosen, the folder is the piece still missing: the row's one bordered chip.
            .foregroundStyle(Theme.text2)
            .inputBoxChip(open: folderOpen, bordered: folder == nil)
        }
        .buttonStyle(.hover(radius: InputBoxMetrics.start.chipRadius, fades: false, id: "start.folder"))
        .help(folder?.path ?? Self.chooseFolder)
        .accessibilityIdentifier("start.folder")
        .accessibilityValue(folderOpen ? "open" : "closed")
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.space)) } action: { folderChip = $0 }
        // Below the chip, as every menu of the row over the box opens.
        .overlay(alignment: .topLeading) {
            if folderOpen {
                let placed = PanelPlace.place(widest: Theme.size(browsing ? 440 : 360), leading: folderChip.minX, box: box)
                folderPanel(context, width: placed.width).openPanel()
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { folderPanelHeight = $0 }
                    .offset(x: placed.x - folderChip.minX, y: InputBoxMetrics.start.chipHeight + Theme.panelGap)
            }
        }
        .closesPanel($folderOpen)
        .onChange(of: folderOpen) { _, open in if !open { browsing = false } }
    }

    /// The most the folder list stands: 260 pt, or less where the pane's foot comes sooner, so the whole panel, its foot
    /// row included, stays inside the pane below the chip; at least one folder's row. Before the panel is measured, 260.
    private var listMost: CGFloat {
        guard folderPanelHeight > 0 else { return Theme.size(260) }
        let others = folderPanelHeight - listShown
        let below = room - folderChip.maxY - Theme.panelGap - PanelPlace.margin - others
        return min(Theme.size(260), max(below, Theme.size(44)))
    }

    /// Up to 360 pt wide, 440 while browsing, inside the box (`PanelPlace.place`).
    private func folderPanel(_ context: StartContext, width: CGFloat) -> some View {
        folderRows(context)
            .frame(width: width - 2 * MenuMetrics.inset)
            .menuCard()
    }

    @ViewBuilder private func folderRows(_ context: StartContext) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if browsing {
                FolderBrowser(
                    context: context,
                    use: {
                        choose($0)
                        browsing = false
                    },
                    recent: { browsing = false },
                    listHeight: min(Theme.size(170), listMost), listShown: $listShown
                )
                .id(context.id)
            } else if context.starter.projects == nil {
                HStack(spacing: Theme.size(8)) {
                    ProgressView().controlSize(.small)
                    Text("Reading \(context.machineName)’s recent folders").font(Theme.ui(12)).foregroundStyle(Theme.text2)
                }
            } else if context.projects.isEmpty {
                Text("No recent folders on \(context.machineName) yet.").font(Theme.ui(12)).foregroundStyle(Theme.text2)
                if let picked = picked(context) { folderRow(picked, index: 0) }
            } else {
                MenuHeader(text: "Recent on \(context.machineName)")
                    .padding(.bottom, -MenuMetrics.rowGap)
                let picked = picked(context)
                ScrollViewReader { list in
                    // The row the keys light comes into sight (`PanelScroll`).
                    PanelScroll {
                        // Not lazy: every folder is in the accessibility tree, scrolled to or not.
                        VStack(spacing: 0) {
                            if let picked { folderRow(picked, index: 0) }
                            ForEach(Array(context.projects.enumerated()), id: \.element.path) { offset, project in
                                folderRow(project, index: offset + (picked == nil ? 0 : 1))
                            }
                        }
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { listHeight = $0 }
                    }
                    // The chosen folder is always in view: scrolled to, the least that shows it, when the panel opens
                    // or the choice or the list changes, so a click on a row in view moves nothing. Rows go by their
                    // index in the menu (`panelRow`).
                    .task(id: [folderPath ?? "", "\(context.projects.count)"]) {
                        guard picked == nil, let row = context.projects.firstIndex(where: { $0.path == folderPath })
                        else { return }
                        list.scrollTo(row)
                    }
                }
                // As tall as its rows, up to 260 pt or the room the pane has under the chip, then it scrolls. An exact
                // height: a panel is drawn over its button, which offers it only the button's own height, so a range
                // would collapse the list to its least.
                .frame(height: min(max(listHeight, 1), listMost))
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { listShown = $0 }
            }
            // A folder from elsewhere, whatever the list holds: this Mac's from the standard folder panel, another
            // computer's by browsing it.
            if !browsing && (isThisMac(context) || context.browses) {
                MenuDivider().padding(.vertical, Theme.size(5))
                chooseRow(context)
            }
        }
    }

    /// A folder on one line, as screen 32 draws it: its mark, in line with Choose Folder, its name, and its path after
    /// it in grey, faded at the start to keep the parent folder visible. Row `index` of the menu's
    /// light: ↓ ↑ move it, Return chooses.
    private func folderRow(_ project: StartProject, index: Int) -> some View {
        let choose = { self.choose(project.path) }
        return Button(action: choose) {
            MenuRow {
                StartGlyph.folder.foregroundStyle(Theme.text3).frame(width: Theme.size(14))
                Text(project.name).font(Theme.ui(12.5)).foregroundStyle(Theme.text).lineLimit(1).fixedSize()
                Text(project.shownPath).font(Theme.ui(12)).foregroundStyle(Theme.text3).fadingLine(start: true)
            }
        }
        .buttonStyle(.panelRow)
        .panelRow(index, id: "start.folder.\(project.path)", choose: choose)
        .focusable(false)
        .accessibilityLabel(project.name)
        .accessibilityValue(project.shownPath)
        .accessibilityIdentifier("start.folder.\(project.path)")
        .accessibilityAddTraits(folderPath == project.path ? .isSelected : [])
    }

    /// "Choose Folder": this Mac's standard folder panel, or another computer's folders browsed in the menu (a
    /// computer below minor 30 lists only its recent ones). The menu's last row.
    private func chooseRow(_ context: StartContext) -> some View {
        let index = context.projects.count + (picked(context) == nil ? 0 : 1)
        let choose = {
            if isThisMac(context) {
                chooseFolder()
            } else {
                branchMenuOpen = false
                browsing = true
            }
        }
        return Button(action: choose) {
            MenuRow { Text(Self.chooseFolder).font(Theme.ui(12.5)).foregroundStyle(Theme.text).fadingLine() }
        }
        .buttonStyle(.panelRow)
        .panelRow(index, id: "start.choose", choose: choose)
        .accessibilityIdentifier("start.choose")
    }

    private static let chooseFolder = "Choose Folder"

    private func chooseFolder() {
        #if DEBUG
            if let path = RenderWindow.pickedFolder {
                choose(path)
                return
            }
        #endif
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        choose(url.path)
    }

    /// A chosen folder is the selected one, as a recent row is; the search goes, so a recent one chosen is in view.
    private func choose(_ path: String) {
        if let context, folderPath != path { draft.chooseFolder(path, on: context.id) }
        folderOpen = false
    }

    /// The selected folder when no row below shows it: one chosen that is not a recent one, or a recent one the search
    /// hides. So the folder Start starts in is always one of the list's rows.
    private func picked(_ context: StartContext) -> StartProject? {
        guard let folder, !context.projects.contains(where: { $0.path == folder.path }) else {
            return nil
        }
        return folder
    }

    // MARK: First message and model

    /// Where it runs, in a row over the box, whose menus open down over it; and the box, which the pane holds at its middle.
    private func composer(_ context: StartContext) -> some View {
        VStack(alignment: .leading, spacing: Theme.size(11)) {
            // Dropped files' plate, not quite opaque, stands over the row.
            placeRow(context).opacity(filesDragged ? 0 : 1)
                .zIndex(folderOpen || computerMenuOpen || branchMenuOpen ? 1 : 0)
            messageBox(context).alignmentGuide(.startBox) { $0[VerticalAlignment.center] }
        }
        .environment(\.startBox, box)
    }

    /// The computer, the folder and where in the repository, their words on the first message's. Short of room, the words
    /// cut first where they say least for their length: the computer's name, then the branch, then the folder.
    private func placeRow(_ context: StartContext) -> some View {
        BarLayout(spacing: InputBoxMetrics.start.barSpacing) {
            computerChip(context).yields(0).zIndex(computerMenuOpen ? 1 : 0)
            folderButton(context).yields(2).zIndex(folderOpen ? 1 : 0)
            // A start in a sandbox sends the folder as it stands: no branch is chosen for it.
            if let folder, context.branchAhead(folder), destination == nil {
                BranchRow(
                    context: context, folder: folder, agent: pick?.agent, place: choice(\.place),
                    newName: choice(\.newName), open: $branchMenuOpen, room: room
                ) {
                    // A turn after the menu closes, as `takeKeyboard`'s, so AppKit's settling doesn't take it back.
                    DispatchQueue.main.async {
                        giveKeyboard($messageFocused)
                    }
                }
                .yields(1).zIndex(branchMenuOpen ? 1 : 0)
            }
        }
        .padding(.horizontal, InputBoxMetrics.start.barInset)
        .environment(\.inputBoxMetrics, .start)
    }

    /// The first message, and in the box's bar the model, the mode and Start (↩).
    private func messageBox(_ context: StartContext) -> some View {
        InputBox(barHeight: 44, metrics: .start) {
            // The files going with the first message stand above its words.
            VStack(alignment: .leading, spacing: Theme.size(12)) {
                if !draft.files.isEmpty {
                    FileTray(
                        files: draft.files, reason: draft.filesBlockedReason ?? noFiles(context), remove: draft.removeFile,
                        retry: { _ in })
                }
                TextField(
                    "", text: $draft.message,
                    prompt: Text("What do you want to work on?").foregroundStyle(Theme.text3), axis: .vertical
                )
                    .accessibilityLabel("First message")
                    .accessibilityIdentifier("start.message")
                    .textFieldStyle(.plain)
                    .font(Theme.ui(InputBoxMetrics.start.textSize))
                    .foregroundStyle(Theme.text)
                    .padding(.top, Theme.size(1))
                    .lineSpacing(InputBoxMetrics.start.lineSpacing)
                    .lineLimit(short ? 1...6 : 1...8)
                    .focused($messageFocused)
                    // A chat box, as the reply box is: Return starts (`start` keeps the one rule, `startable`), ⇧ or ⌥ Return
                    // adds a line. Without it Return fell to the field's own end of editing, which selected all its text.
                    .sendsOnReturn(start)
                    // The box stands at least `InputBoxMetrics.startHeight`, its bar and the field's top inset included.
                    .frame(
                        minHeight: short ? nil : InputBoxMetrics.startHeight - Theme.size(44) - InputBoxMetrics.start.fieldTop,
                        alignment: .topLeading)
            }
        } leading: {
            if noFiles(context) == nil { AttachButton(id: "start.attach", take: draft.attach) }
            ModelButton(
                context: agentComputer ?? context, pick: pick, inSandbox: inSandbox && agentComputer == nil,
                effort: effort, open: $menuOpen,
                choose: { choice(\.model).wrappedValue = $0 }, chooseEffort: { choice(\.effort).wrappedValue = $0 })
                .yields(3).zIndex(menuOpen ? 1 : 0)
            // A start in a sandbox works without asking: no mode is chosen for it.
            if !modes.isEmpty, destination == nil {
                StartModeButton(
                    modes: modes, selected: mode, open: $modeMenuOpen, choose: choose(mode:),
                    confirmMode: { confirmingMode = $0 }
                )
                .yields(4).zIndex(modeMenuOpen ? 1 : 0)
            }
        } trailing: {
            startButton
        }
        .pastesFiles(noFiles(context) == nil && messageFocused, draft.attach)
        .environment(\.filesOver, filesDragged && noFiles(context) == nil)
        #if DEBUG
            .task { AppModel.seedFixtureFiles(draft) }
        #endif
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.space)) } action: { box = $0 }
    }

    /// Start: filled once it can be pressed; Return in the first message starts too, and ⌘↩ (the owner's word, 2026-11-22,
    /// over decision 289 for this form). One rule for all three, `startable`:
    /// while an ask or a panel of the form is up, its keys are that ask's or panel's.
    private var startButton: some View {
        InputBoxSubmit(
            enabled: blocked == nil, id: "start.start", label: "Start", help: blocked ?? "Start (↩)", action: start)
            .disabled(!startable)
            .keyboardShortcut(startable ? KeyboardShortcut(.return, modifiers: .command) : nil)
    }
}

/// A sent start: its steps while the computer starts it, and Kit's words when it couldn't (the computer's own
/// words too, for a launch that failed). Started, it waits for the run to be in the list.
private struct StartProgress: View {
    let start: SessionStart
    let shown: (String) -> Bool
    let again: () -> Void
    /// No more sends of the start from this Mac, and the form comes back.
    let stopRetrying: () -> Void
    /// Back to the form from the failure page, the failed start let go.
    let close: () -> Void
    let started: (String) -> Void
    /// The computer's own words for a launch that failed are shown.
    @State private var details = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if case .failed(let reason, let detail) = start.outcome {
                failed(reason, detail)
            } else {
                starting
            }
        }
        .onChange(of: liveUID) { _, uid in if let uid { started(uid) } }
        .task {
            if let liveUID { started(liveUID) }
        }
    }

    /// The new run's id once the list has it.
    private var liveUID: String? {
        guard case .started(let uid, _) = start.outcome, shown(uid) else { return nil }
        return uid
    }

    private var starting: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: Theme.size(14)) {
                Text(StartWords.starting(start.agent.displayName)).font(Theme.ui(19, .semibold)).foregroundStyle(Theme.text)
                TimelineView(.periodic(from: start.sentAt, by: 1)) { clock in
                    let answered = start.outcome != nil
                    VStack(alignment: .leading, spacing: Theme.size(8)) {
                        step(
                            answered ? .done : .running, answered ? StartWords.started(start.machineName) : StartWords.asking(start.machineName),
                            id: "start.step.asking")
                        step(
                            answered ? .running : .waiting,
                            (start.prompt == nil ? StartWords.openingTheSession : StartWords.waitingForFirstWords(start.agent.displayName))
                                + Format.age(clock.date.timeIntervalSince(start.sentAt)),
                            id: "start.step.waiting")
                    }
                }
                if let prompt = start.prompt {
                    VStack(alignment: .leading, spacing: Theme.size(4)) {
                        Text("Your first message").font(Theme.ui(11.5, .medium)).foregroundStyle(Theme.text3)
                        Text(prompt).font(Theme.ui(12.5)).foregroundStyle(Theme.text).fixedSize(horizontal: false, vertical: true)
                    }
                }
                // While the computer hasn't answered, this Mac can stop sending the start, so one whose computer went
                // away is not left resending with no way out, nor the one the form keeps opening on. It says only
                // what it did: the computer may already have started it.
                if start.outcome == nil, !start.retryStopped {
                    VStack(alignment: .leading, spacing: Theme.size(4)) {
                        Button(StartWords.stopRetrying, action: stopRetrying)
                            .buttonStyle(.hover(bare: true, flush: .leading, id: "start.stopRetrying"))
                            .font(Theme.ui(12.5))
                            .foregroundStyle(Theme.text2)
                            .accessibilityIdentifier("start.stopRetrying")
                        Text(StartWords.noMoreSends(start.machineName))
                            .font(Theme.ui(11.5)).foregroundStyle(Theme.text3)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            // No Close while it is being sent, and no bar: the start stays on screen until it is answered or withdrawn
            // (Stop retrying), so it is never forgotten while it may still run. Equal room above and below what is
            // drawn, so the page stands at the area's middle.
            .padding(.horizontal, Theme.size(18))
            .padding(.vertical, Theme.size(18))
        }
    }

    private enum Step { case done, running, waiting }

    /// A step's mark, as the iPhone's three: done, under way, not begun. Still marks: the clock beside the last
    /// step is what moves.
    private func step(_ state: Step, _ text: String, id: String) -> some View {
        HStack(spacing: Theme.size(8)) {
            Image(systemName: state == .done ? "checkmark.circle.fill" : state == .running ? "circle.dotted" : "circle.dashed")
                .font(.system(size: Theme.size(12)))
                .foregroundStyle(state == .waiting ? Theme.text3 : Theme.text2)
                .accessibilityLabel(state == .done ? "Done" : state == .running ? "Under way" : "Not begun")
                // A checkmark symbol reads as selected; the label says what it means.
                .accessibilityRemoveTraits(.isSelected)
                .accessibilityIdentifier("\(id).state")
            Text(text).font(Theme.ui(12.5)).foregroundStyle(state == .done ? Theme.text2 : Theme.text)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(id)
    }

    private func said(_ detail: String) -> some View {
        Text(detail)
            .font(Theme.mono(11.5))
            .foregroundStyle(Theme.text)
            .textSelection(.enabled)
            .accessibilityIdentifier("start.failed.text")
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, Theme.size(10))
            .padding(.trailing, CopyButton.slot)
            .padding(.vertical, Theme.size(10))
    }

    /// Kit's words: its title, and its sentence where it has one. A launch that failed has none;
    /// the computer's own words go under Details.
    private func failed(_ reason: StartFailure, _ detail: String) -> some View {
        let words = reason.words(for: start)
        return VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: Theme.size(10)) {
                Text(words.title)
                    .font(Theme.ui(19, .semibold))
                    .foregroundStyle(Theme.text)
                    .fixedSize(horizontal: false, vertical: true)
                if let message = words.message {
                    Text(message).font(Theme.ui(13.5)).foregroundStyle(Theme.text2).fixedSize(horizontal: false, vertical: true)
                }
                if reason == .launchFailed, !detail.isEmpty {
                    Button {
                        details.toggle()
                    } label: {
                        HStack(spacing: Theme.size(6)) {
                            Image(systemName: details ? "chevron.down" : "chevron.right").font(.system(size: Theme.size(9), weight: .semibold))
                            Text("Details").font(Theme.ui(12.5))
                        }
                        .foregroundStyle(Theme.text2)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.hover(bare: true, flush: .leading, id: "start.failed.details"))
                    .accessibilityIdentifier("start.failed.details")
                    .accessibilityValue(details ? "open" : "closed")
                    if details {
                        // As tall as the words, up to a box that scrolls.
                        ViewThatFits(in: .vertical) {
                            said(detail)
                            ScrollView { said(detail) }
                        }
                        .frame(maxHeight: Theme.size(180), alignment: .top)
                        .fixedSize(horizontal: false, vertical: true)
                        .background(Theme.code, in: RoundedRectangle(cornerRadius: Theme.size(7)))
                        .overlay(RoundedRectangle(cornerRadius: Theme.size(7)).strokeBorder(Theme.hairline))
                        .overlay(alignment: .trailing) { CopyButton(text: detail, id: "start.failed.copy") }
                    }
                }
            }
            .padding(.horizontal, Theme.size(18))
            .padding(.top, Theme.size(9))  // as much room above as the bar keeps under its buttons
            Color.clear.frame(height: Theme.size(18))
            SheetBar(
                action: words.action, actionID: "start.failed.again", blocked: false, perform: again, cancel: close,
                cancelID: "start.close", cancelTitle: "Close"
            ) {
                EmptyView()
            }
        }
    }
}

/// The folder question (screen 35), asked once for a folder on a computer, before anything starts there: the card
/// above the box names the folder, says what each answer means, and offers them as radio rows, the first chosen as
/// the agents' own folder prompts do. Start (↩) sends the start again with the answer; Cancel (Esc) goes back to the
/// form with nothing started.
private struct TrustCard: View {
    let folder: String
    let computer: String
    /// Return and Esc are the card's; not while another ask is up, whose keys they are.
    let keys: Bool
    let start: (FolderTrust) -> Void
    let cancel: () -> Void
    @State private var trust = FolderTrust.trusted

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(FolderWords.question(folder)).font(Theme.ui(15, .semibold)).foregroundStyle(Theme.text)
                .fixedSize(horizontal: false, vertical: true)
            Text(FolderWords.body(computer)).font(Theme.ui(13)).foregroundStyle(Theme.text2).lineSpacing(Theme.size(5))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, Theme.size(8))
            VStack(alignment: .leading, spacing: Theme.size(2)) {
                choice(.trusted)
                choice(.notTrusted)
            }
            .padding(.top, Theme.size(14))
            HStack(spacing: Theme.size(8)) {
                Text(FolderWords.footnote).font(Theme.ui(12)).foregroundStyle(Theme.text3)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: Theme.size(12))
                ActionButton(title: "Cancel", key: "Esc", prominent: false, id: "start.folder.back", action: cancel)
                    .keyboardShortcut(keys ? .cancelAction : nil)
                ActionButton(title: "Start", key: "\u{21A9}", prominent: true, id: "folder.start") { start(trust) }
                    .keyboardShortcut(keys ? .defaultAction : nil)
            }
            .padding(.top, Theme.size(14))
        }
        .padding(.horizontal, Theme.size(19))
        .padding(.top, Theme.size(19))
        .padding(.bottom, Theme.size(15))
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: Theme.size(12)).fill(Theme.sheet)
                .shadow(color: Theme.palette.confirmShadowDeep, radius: Theme.size(32), y: Theme.size(24))
        }
        .overlay(RoundedRectangle(cornerRadius: Theme.size(12)).strokeBorder(Theme.menuBorder))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("folder.question")
    }

    /// An answer as a radio row: its dot, its words and what they mean, on one line.
    private func choice(_ answer: FolderTrust) -> some View {
        let trusts = answer == .trusted
        let chosen = trust == answer
        return Button {
            trust = answer
        } label: {
            HStack(spacing: Theme.size(10)) {
                ZStack {
                    Circle().strokeBorder(chosen ? Theme.text : Theme.text3, lineWidth: Theme.size(1.5))
                    if chosen { Circle().fill(Theme.text).padding(Theme.size(3.5)) }
                }
                .frame(width: Theme.size(13), height: Theme.size(13))
                .accessibilityHidden(true)
                Text(trusts ? FolderWords.trust : FolderWords.distrust).font(Theme.ui(12.5))
                    .foregroundStyle(Theme.text)
                Text(trusts ? FolderWords.trustDetail : FolderWords.distrustDetail).font(Theme.ui(12))
                    .foregroundStyle(Theme.text3).fadingLine()
            }
            .padding(.horizontal, Theme.size(8))
            .padding(.vertical, Theme.size(7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.hover(radius: Theme.size(7), choosable: !chosen, id: "folder.\(trusts ? "trust" : "distrust")"))
        .accessibilityIdentifier("folder.\(trusts ? "trust" : "distrust")")
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }
}

/// Where a sandbox session's agent runs, asked over the start form as the folder question is.
private struct AgentPlaceCard: View {
    let agent: String
    let computers: [(place: AgentPlace, problem: String?)]
    let provider: String
    let cancel: () -> Void
    let start: (AgentPlace) -> Void
    @State private var place = AgentPlace.sandbox

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(AgentPlaceWords.question(agent)).font(Theme.ui(15, .semibold)).foregroundStyle(Theme.text)
            Text(AgentPlaceWords.body(provider)).font(Theme.ui(13)).foregroundStyle(Theme.text2).lineSpacing(Theme.size(5))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, Theme.size(8))
            VStack(alignment: .leading, spacing: Theme.size(2)) {
                choice(.sandbox)
                ForEach(computers, id: \.place.id) { choice($0.place, problem: $0.problem) }
            }
            .padding(.top, Theme.size(14))
            HStack(spacing: Theme.size(8)) {
                Text(AgentPlaceWords.footnote).font(Theme.ui(12)).foregroundStyle(Theme.text3)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: Theme.size(12))
                ActionButton(title: "Cancel", key: "Esc", prominent: false, id: "agent.place.back", action: cancel)
                    .keyboardShortcut(.cancelAction)
                ActionButton(title: "Start", key: "\u{21A9}", prominent: true, id: "agent.place.start") { start(place) }
                    .disabled(place != .sandbox && !computers.contains { $0.place == place && $0.problem == nil })
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.top, Theme.size(14))
        }
        .padding(.horizontal, Theme.size(19))
        .padding(.top, Theme.size(19))
        .padding(.bottom, Theme.size(15))
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: Theme.size(12)).fill(Theme.sheet)
                .shadow(color: Theme.palette.confirmShadowDeep, radius: Theme.size(32), y: Theme.size(24))
        }
        .overlay(RoundedRectangle(cornerRadius: Theme.size(12)).strokeBorder(Theme.menuBorder))
    }

    private func choice(_ answer: AgentPlace, problem: String? = nil) -> some View {
        let chosen = place == answer
        return Button { place = answer } label: {
            HStack(spacing: Theme.size(10)) {
                ZStack {
                    Circle().strokeBorder(chosen ? Theme.text : Theme.text3, lineWidth: Theme.size(1.5))
                    if chosen { Circle().fill(Theme.text).padding(Theme.size(3.5)) }
                }
                .frame(width: Theme.size(13), height: Theme.size(13))
                Text(AgentPlaceWords.title(answer))
                    .font(Theme.ui(12.5)).foregroundStyle(Theme.text)
                Text(problem ?? AgentPlaceWords.detail(answer, agent: agent)).font(Theme.ui(12))
                    .foregroundStyle(Theme.text3).fadingLine()
            }
            .padding(.horizontal, Theme.size(8))
            .padding(.vertical, Theme.size(7))
            .contentShape(Rectangle())
        }
        .disabled(problem != nil)
        .buttonStyle(.hover(radius: Theme.size(7), choosable: !chosen, id: "agent.place.\(answer.id)"))
        .accessibilityIdentifier("agent.place.\(answer.id)")
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }
}

/// A computer the menu lists: its id, name and system.
struct StartComputer: Identifiable {
    let id: String
    let name: String
    let os: String?

    @MainActor init(_ context: StartContext) { (id, name, os) = (context.id, context.machineName, context.machineOS) }
    init(id: String, name: String, os: String?) { (self.id, self.name, self.os) = (id, name, os) }
}

/// The computer a start goes to: a button and its panel, the model button's kind, so one form has one kind of menu.
/// The chosen computer carries the check; the lit row, by the pointer or the keys, is filled (`panelRow`).
struct ComputerButton: View {
    let computers: [StartComputer]
    let chosen: StartComputer
    @Binding var open: Bool
    /// How tall the pane is; its panel ends inside it.
    let room: CGFloat
    /// The Sandboxes the chosen computer, as home, offers; and the one chosen, which the chip names.
    let sandboxes: StartSandboxes
    let destination: SandboxProvider?
    /// Add a computer, the panel's row under the computers.
    let add: () -> Void
    let openSandboxSettings: () -> Void
    let choose: (String) -> Void
    let chooseSandbox: (SandboxProvider) -> Void

    @Environment(\.startBox) private var startBox
    /// The chip in `StartForm.space`: its panel starts at its leading edge when it fits, and stands below it.
    @State private var chip: CGRect = .zero
    /// How tall the panel's rows are, uncut.
    @State private var rowsHeight: CGFloat = 0
    private var placed: (x: CGFloat, width: CGFloat) { PanelPlace.place(widest: Theme.size(460), leading: chip.minX, box: startBox) }

    var body: some View {
        Button {
            open.toggle()
        } label: {
            HStack(spacing: Theme.size(5)) {
                if let destination {
                    ComputerMark(os: "sandbox", size: 12)
                    Text(destination.listName).font(InputBoxChip.font).foregroundStyle(Theme.text).fadingLine()
                } else {
                    chosen.os == "linux" ? StartGlyph.server : StartGlyph.monitor
                    Text(chosen.name).font(InputBoxChip.font).foregroundStyle(Theme.text).fadingLine()
                }
                StartGlyph.chevron
            }
            .foregroundStyle(Theme.text2)
            .inputBoxChip(open: open)
        }
        .buttonStyle(.hover(radius: InputBoxMetrics.start.chipRadius, fades: false, id: "start.computer"))
        .help(destination.map { "\($0.listName) · \(chosen.name)" } ?? chosen.name)
        .accessibilityIdentifier("start.computer")
        .accessibilityValue(open ? "open" : "closed")
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(StartForm.space)) } action: { chip = $0 }
        // Below the chip, as every menu of the row over the box opens.
        .overlay(alignment: .topLeading) {
            if open { panel.openPanel().offset(x: placed.x - chip.minX, y: InputBoxMetrics.start.chipHeight + Theme.panelGap) }
        }
        .closesPanel($open)
    }

    /// The computers, the Sandboxes under them, and Sandbox Settings. A computer chosen is the start's home and clears the
    /// sandbox; a sandbox chosen keeps the computer as home, and both carry the check. As tall as its rows, or the room
    /// the pane has under the chip, then it scrolls.
    private var panel: some View {
        PanelScroll {
            rows.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { rowsHeight = $0 }
        }
        .frame(
            width: placed.width - 2 * MenuMetrics.inset,
            height: min(max(rowsHeight, 1), room - chip.maxY - Theme.panelGap - PanelPlace.margin - 2 * MenuMetrics.inset)
        )
        .menuCard()
    }

    private var rows: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(computers.enumerated()), id: \.element.id) { index, computer in
                let pick = {
                    choose(computer.id)
                    open = false
                }
                Button(action: pick) {
                    MenuRow(chosen: computer.id == chosen.id) {
                        ComputerMark(os: computer.os).foregroundStyle(Theme.text2)
                        Text(computer.name).font(Theme.ui(12.5)).foregroundStyle(Theme.text).fadingLine()
                    }
                }
                .buttonStyle(.panelRow)
                .panelRow(index, id: "start.computer.\(computer.id)", choose: pick)
                .accessibilityIdentifier("start.computer.\(computer.id)")
                .accessibilityAddTraits(computer.id == chosen.id ? .isSelected : [])
            }
            let adding = {
                open = false
                add()
            }
            Button(action: adding) {
                // In the check slot's row, its mark in the places' 11 pt column and its words on their names, as the list's
                // own Add Computer stands.
                MenuRow(chosen: false) {
                    // As the list's own Add Computer draws it.
                    Image(systemName: "plus").font(.system(size: Theme.size(11))).foregroundStyle(Theme.text2)
                        .frame(width: Theme.size(11)).accessibilityHidden(true)
                    Text(AddKind.computer.title).font(Theme.ui(12.5)).foregroundStyle(Theme.text).fadingLine()
                }
            }
            .buttonStyle(.panelRow)
            .panelRow(computers.count, id: "start.addComputer", choose: adding)
            .accessibilityIdentifier("start.addComputer")
            MenuDivider().padding(.vertical, Theme.size(5))
            Text(StartSandboxWords.group).font(Theme.ui(11, .medium)).foregroundStyle(Theme.text3)
                .padding(.horizontal, Theme.size(10)).padding(.vertical, Theme.size(3))
            if sandboxes.rows.isEmpty {
                settingsRow(StartSandboxWords.setUp, index: computers.count + 1, id: "start.sandboxes.setUp")
            } else {
                ForEach(Array(sandboxes.rows.enumerated()), id: \.element.id) { offset, row in
                    sandboxRow(row, index: computers.count + 1 + offset)
                }
                Text(sandboxes.line).font(Theme.ui(11.5)).foregroundStyle(Theme.text3).lineSpacing(Theme.size(5))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, Theme.size(10)).padding(.vertical, Theme.size(6))
                    .accessibilityIdentifier("start.sandboxes.line")
                MenuDivider().padding(.vertical, Theme.size(5))
                settingsRow(StartSandboxWords.settings, index: computers.count + 1 + sandboxes.rows.count, id: "start.sandboxes.settings")
            }
        }
    }

    private func sandboxRow(_ row: StartSandboxes.Row, index: Int) -> some View {
        let pick = {
            chooseSandbox(row.provider)
            open = false
        }
        let id = "start.sandbox.\(row.provider.rawValue)"
        return Button(action: pick) {
            MenuRow(chosen: row.provider == destination) {
                ComputerMark(os: "sandbox").foregroundStyle(Theme.text2)
                Text(row.name).font(Theme.ui(12.5)).foregroundStyle(Theme.text).fadingLine()
            } second: {
                // Under the name, past the mark.
                Text(row.unavailable ?? row.size).padding(.leading, Theme.size(19))
            } trailing: {
                if row.isDefault { Text(SandboxWords.defaultTag).font(Theme.ui(11.5)).foregroundStyle(Theme.text3) }
            }
        }
        .buttonStyle(.panelRow)
        .disabled(row.unavailable != nil)
        .panelRow(index, id: id, choosable: row.unavailable == nil, choose: pick)
        .accessibilityIdentifier(id)
        .accessibilityAddTraits(row.provider == destination ? .isSelected : [])
    }

    private func settingsRow(_ title: String, index: Int, id: String) -> some View {
        let opening = {
            open = false
            openSandboxSettings()
        }
        return Button(action: opening) {
            MenuRow(chosen: false) {
                // The mark of the Settings page it opens, Integrations, as Settings' own list draws it.
                SettingsSection.integrations.icon.resizable().scaledToFit().frame(width: Theme.size(11), height: Theme.size(11))
                    .foregroundStyle(Theme.text2).accessibilityHidden(true)
                Text(title).font(Theme.ui(12.5)).foregroundStyle(Theme.text).fadingLine()
            }
        }
        .buttonStyle(.panelRow)
        .panelRow(index, id: id, choose: opening)
        .accessibilityIdentifier(id)
    }
}
