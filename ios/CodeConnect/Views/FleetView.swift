import CodeConnectKit
import SwiftUI
import UserNotifications

/// Where a navigation route points: one *run*, by its key, never by its tmux
/// name. A route that held `cc-1` would follow the name to whichever run holds
/// it next. Reached from a `codeconnect://` URL or a row tap — a notification
/// names no run, so it never builds one of these.
struct SessionRoute: Hashable {
    let key: String
    /// Set when arriving from the Deck, so the card opens without a second tap.
    var openRequestID: String?
    /// Set for a session this phone just asked a computer to start: the
    /// route shows it starting until it is in the fleet.
    var startRequestID: String?
    /// Set for a session this phone is starting in a sandbox: the route shows the steps of its start (`sandboxStart`).
    var sandboxStart = false
    /// Opens with the keyboard up in the composer.
    var focusComposer = false
}

/// What the removal question says, and what confirming it does.
///
/// Removal deletes CodeConnect's own record only; the agent's transcript on the
/// Mac is untouched, so the question says so.
private struct PendingRemoval {
    let title: String
    let message: String
    /// The answer that acts, and what a driver finds it by; nil for a notice, whose one answer is OK.
    var confirm: (title: String, id: String)? = ("Remove", "remove.confirm")
    let remove: () -> Void

    @MainActor
    init(row: SessionSummary, model: AppModel, remove: @escaping () -> Void) {
        title = FleetWords.removeTitle(model.runLabel(for: row.sessionKey).project)
        message = FleetWords.removeKeeps(row.agent.displayName)
        self.remove = remove
    }

    /// Archiving one run, in the Mac's words (artboard n-11).
    init(archive ask: AskWords, run: @escaping () -> Void) {
        title = ask.title
        message = ask.message
        confirm = (ask.confirm, "archive.confirm")
        remove = run
    }

    /// Why a run stays, where Archive was asked of one that cannot go.
    init(stays reason: String) {
        title = FleetWords.archiveEndedNone
        message = reason
        confirm = nil
        remove = {}
    }
}

/// The home: what needs you, what is running, and what is done, newest first in each (`SessionList`, grouped by
/// status), under the computer menu and over the tab bar.
///
/// Two rules carry the screen:
///
///  * **Read once.** Everything the list draws is read from the model in `liveScreen()`, so drawing reads nothing and
///    a row is redrawn only when what it draws has changed (`HomeRow`).
///  * **Still behind a cover.** While a chat or the Deck covers the home it is drawn from the screen as it was
///    (`hidden`), so another session's event runs nothing behind the cover.
/// A Move the person is asked about: the session and the card's words.
private struct MoveAsk {
    let row: FleetRow
    let words: AskWords
}

struct FleetView: View {
    /// The machine the app-wide surfaces speak for — see `Machines.linkModel`.
    /// A row, a session or a card is acted on through its own machine's model.
    @Environment(AppModel.self) private var model
    @Environment(Machines.self) private var machines
    @Environment(\.dynamicTypeSize) private var typeSize
    /// The providers added, for the Default a move out goes to.
    @State private var providers = SandboxProviders.app()
    @State private var path: [SessionRoute] = []
    @State private var showSettings = false
    /// The one-open-swipe-row rules. Rows observe it; this view only calls
    /// methods on it, so a pulse closes a row without re-rendering the fleet.
    @State private var swipeCloses = CCSwipeCloseCoordinator()
    @State private var showDeck = false
    @State private var deckStartsAt: String?
    @State private var diffRoute: DiffRoute?
    /// What the list is narrowed to: one computer's sessions, or every one. Not kept across a launch, as on the Mac;
    /// only its computer's removal clears it.
    @State private var filter: FleetFilter?
    /// How many times each status group has shown 25 more (`SessionList`'s `revealed`). Not kept: a fresh launch is
    /// a fresh glance.
    @State private var revealed: [String: Int] = [:]
    /// Search, while its field replaces the header: what is typed, and whether the field has the keyboard.
    @State private var searching = false
    @State private var query = ""
    @FocusState private var searchFocused: Bool
    /// The parents whose sub-sessions are open under them (`SessionList`'s `opened`). Not kept across a launch.
    @State private var opened: Set<String> = []
    @State private var listWidth: CGFloat = 0
    /// A removal waiting on its confirmation. One question for the screen,
    /// asked the same way whichever route raised it.
    @State private var pendingRemoval: PendingRemoval?
    /// A session whose End Session waits on its confirmation, and what its computer said when ending it failed.
    @State private var ending: FleetRow?
    @State private var endNote: String?
    /// The session the Move item asks about, with the card's words, and what went wrong when it could not begin.
    @State private var moving: MoveAsk?
    @State private var moveNote: String?
    /// When this screen first appeared, so the loading state can tick an honest
    /// elapsed counter instead of a spinner with no scale.
    @State private var appearedAt = Date()
    /// The home as it was when a chat or the Deck covered it, drawn instead of
    /// the model until it is uncovered. Drawn from this the body reads no
    /// session, so after at most one pass another session's event does not run
    /// it behind the cover. It is let go before the home's first pixel is back
    /// — as a swipe-back begins, or as the Deck starts to close — so the reader
    /// never sees it.
    @State private var hidden: FleetScreen?
    /// Whether the start flow is open, and the start it sent (opened once the
    /// flow has gone).
    @State private var startOpen = false
    @State private var startedRequest: String?
    /// The start in a sandbox this phone is making, while its page is up.
    @State private var sandboxStart: SandboxFlow?
    /// Set when the start flow is reopened from the folder question's Back, so
    /// it comes back with the earlier answers in it; nil for a fresh "New".
    @State private var startSeed: StartSeed?
    /// Every paired computer that can start a session.
    private var startContexts: [StartContext] { machines.startContexts }

    var body: some View {
        #if DEBUG
            FleetRowRenders.fleetBody()
        #endif
        let screen = hidden ?? liveScreen()
        return NavigationStack(path: $path) {
            fleet(screen)
        }
        // On a pushed screen the inset places the horizontal navigation bar below the Duo status bar.
        .padding(.top, path.isEmpty ? 0 : 1)
        #if DEBUG
            .overlay(alignment: .topLeading) { FleetRowRenderProbe() }
        #endif
    }

    /// The list and everything it answers to, a stage at a time, each stage's
    /// modifiers in the order they apply. One expression, it was more than the
    /// compiler would type-check in reasonable time.
    private func fleet(_ screen: FleetScreen) -> some View {
        let navigated = navigation(fleetScroll(screen), screen)
        let presented = presentations(navigated, screen)
        return lifecycle(presented, screen)
    }

    private func fleetScroll(_ screen: FleetScreen) -> some View {
        ScrollView {
            // A `VStack`, not a lazy one: Done opens 25 rows at a time and the
            // eager stack measured no cost at the largest real fleet — 45 ended
            // runs listed, default size: 1.59–1.62s lazy against 1.61–1.63s
            // eager, drags alike — and every row it lists is in the
            // accessibility tree, as the tests that open it expect.
            VStack(alignment: .leading, spacing: 0) {
                content(screen)
            }
            // Whether the home is in the window, which is whether any of it
            // can be on screen: the navigation controller takes it out when
            // a chat has covered it and puts it back as a pop or a back
            // swipe begins. Not `onAppear`/`onDisappear`: a chat pushed as
            // the home first appears — a link followed at launch — leaves
            // those saying "appeared" until it is gone, and silent after.
            // Back in the window under the Deck — a Deck link followed from
            // a chat pops the chat beneath it — the home is still covered.
            .background(
                FleetWindowPresence { inWindow in inWindow && !showDeck ? thaw() : freeze() })
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, CC.space.xl)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { listWidth = $0 }
        // Scrolling stands an open swipe row down, the way a `List` would.
        // A simultaneous gesture, not a scroll-offset preference: measured on
        // this OS, such a preference delivers its value once at setup and never
        // again mid-drag. It recognises alongside the scroll without claiming
        // the touch — the guard tests in `SwipeToRemoveUITests` are the proof
        // that scrolling itself stays fluid — and it no-ops through the
        // coordinator's nothing-is-open guard on every ordinary interaction.
        .simultaneousGesture(
            DragGesture(minimumDistance: 12).onChanged { value in
                // The same 2:1-past-a-floor intent gate the app's other drags
                // use, so the first millimetres of a horizontal row swipe never
                // close the very row being dragged open.
                let h = abs(value.translation.height)
                let w = abs(value.translation.width)
                if h > 24, h > w * 2 {
                    swipeCloses.closeAll()
                }
            }
        )
        .background(CC.color.bg)
        .scrollIndicators(.hidden)
        .refreshable {
            machines.retryNow()
            machines.refreshFleet()
        }
    }

    @ViewBuilder private func navigation(_ list: some View, _ screen: FleetScreen) -> some View {
        list
            // Opaque `bg` *and* a hard scroll edge, welded together in the kit
            // because either one alone is a different wrong bar.
            .ccNavigationChrome()
            // The home draws its own header: the system's bar would set the menu in from the screen's edge.
            .toolbar(.hidden, for: .navigationBar)
            .safeAreaInset(edge: .top, spacing: 0) { header(screen) }
            .navigationDestination(for: SessionRoute.self) { route in
                destination(route).ccBackButton(to: RunListWords.sessions)
            }
            .safeAreaInset(edge: .bottom, spacing: 0) { footer(screen) }
            .ccHorizontalBars()
    }

    // One chat per session. A link that swaps the chat on top for
    // another session's lands at the same place in the stack, and
    // SwiftUI would otherwise keep the old chat's view — its draft,
    // its open sheets, its timeline wiring — under the new key, and
    // never show it appearing, so the link it came by stays unread.
    @ViewBuilder
    private func destination(_ route: SessionRoute) -> some View {
        if route.sandboxStart, let flow = sandboxStart {
            SandboxStartingView(
                flow: flow,
                onLive: { key in
                    sandboxStart = nil
                    path = [SessionRoute(key: key, focusComposer: true)]
                },
                onChooseAgain: {
                    sandboxStart = nil
                    path = []
                    Task {
                        try? await Task.sleep(for: .milliseconds(450))
                        openStart()
                    }
                })
        } else if let requestID = route.startRequestID {
            StartingSessionView(
                requestID: requestID,
                onLive: { path = [SessionRoute(key: $0, focusComposer: true)] },
                onChooseAgain: {
                    path = []
                    Task {
                        try? await Task.sleep(for: .milliseconds(450))
                        openStart()
                    }
                },
                onNeedsTrust: { openTrust($0, $1) }
            )
            .environment(
                machines.models.first { $0.starter.starts[requestID] != nil } ?? model)
        } else if let model = machines.screenModel(forSession: route.key) {
            SessionDetailView(
                route: route, onStartNew: startNew, onOpenSession: { path.append(SessionRoute(key: $0)) })
                .environment(model)
                .id(route.key)
        }
    }

    /// The header: the computer menu alone, on the screen's edge, which stays put while the list scrolls.
    private func header(_ screen: FleetScreen) -> some View {
        HStack(spacing: CC.space.sm) {
            if searching {
                searchField
            } else {
                FleetFilterMenu(
                    choices: screen.choices, chosen: Binding(get: { filter }, set: { narrow(to: $0) }),
                    openComputers: { showSettings = true }
                )
                .layoutPriority(1)
                Spacer(minLength: 0)
            }
        }
        .offset(y: -CC.space.xxs)
        .padding(.horizontal, CC.space.md)
        .frame(minHeight: CC.size.hitTarget)
        .background(CC.color.bg)
    }

    /// Search's field in the header's place, with the keyboard up: its clear button empties it, Cancel returns home.
    private var searchField: some View {
        Group {
            HStack(spacing: CC.space.xs) {
                CCIcon("magnifying-glass", size: 16, weight: .regular)
                    .foregroundStyle(CC.text.tertiary)
                TextField(RunListWords.search, text: $query)
                    .ccType(CC.type.headline.weight(.regular))
                    .foregroundStyle(CC.text.primary)
                    .focused($searchFocused)
                    .submitLabel(.search)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .accessibilityIdentifier("home-search-field")
                    .onAppear { searchFocused = true }
                if !query.isEmpty {
                    Button { query = "" } label: {
                        CCIcon("x-circle-fill", size: 16)
                            .foregroundStyle(CC.text.tertiary)
                            .ccHitTarget(minWidth: CC.size.hitTarget)
                    }
                    .buttonStyle(.plain)
                    .frame(height: 40)
                    .accessibilityLabel("Clear")
                }
            }
            .padding(.leading, CC.space.sm)
            .frame(minHeight: 40)
            .background(CC.color.surfaceOverlay, in: Capsule())
            Button {
                query = ""
                searching = false
            } label: {
                Text("Cancel").ccType(CC.type.headline.weight(.regular)).foregroundStyle(CC.text.primary).ccHitTarget(minWidth: 0)
            }
            .buttonStyle(.plain)
            .fixedSize()
            .accessibilityIdentifier("home-search-cancel")
        }
    }

    /// Narrow the list to one computer, or show every one again.
    private func narrow(to next: FleetFilter?) {
        guard next != filter else { return }
        filter = next
    }

    private func footer(_ screen: FleetScreen) -> some View {
        VStack(spacing: 0) {
            // The link's banner sits at the foot, over the list, not in
            // it: coming or going it changes how far the list scrolls,
            // never where a row is. At the accessibility sizes it is
            // in the list instead (`content`): pinned there, it and the
            // bar would cover most of the screen. Its own view, and
            // deliberately: it reads the link's age, and read from here
            // that read belonged to the whole home.
            if !typeSize.isAccessibilitySize { FleetBanner { showSettings = true } }
            if !searchFocused {
                HomeTabs(current: searching ? .search : .sessions, nothingToSearch: screen.isEmpty) { tab in
                    switch tab {
                    case .sessions:
                        query = ""
                        searching = false
                    case .search:
                        searching = true
                    case .newSession: openStart()
                    case .settings: showSettings = true
                    }
                }
            }
        }
    }

    private func presentations(_ list: some View, _ screen: FleetScreen) -> some View {
        list
            .sheet(isPresented: $startOpen, onDismiss: openStarted) {
                StartStepsSheet(
                    contexts: startContexts, seed: startSeed, onStarted: started, onSandboxStarted: startedInSandbox,
                    onClose: { startOpen = false })
                .ccConfirmationHost()
                .ccTallSheet()
            }
            .onChange(of: startContexts.map(\.id), initial: true) { _, _ in loadStart() }
            // Leaving the screen — a push, or any sheet — stands the open
            // swipe row down. A destructive control must not sit armed under
            // whatever the user comes back to.
            .onChange(of: overlayFingerprint) { swipeCloses.closeAll() }
            .sheet(isPresented: $showSettings) {
                PairingView().environment(machines.current).ccConfirmationHost()
            }
            .fullScreenCover(isPresented: $showDeck) {
                // A mode, not an inspection — and the presentation is
                // chosen partly because it removes the interactive-dismiss
                // gesture a `.sheet` would install under the reader's thumb.
                DeckView(startingAt: deckStartsAt)
                    .environment(model)
            }
            .sheet(item: $diffRoute) { route in
                if let model = machines.screenModel(forSession: route.key) {
                    DiffSheet(key: route.key)
                        .environment(model)
                }
            }
            .ccConfirmation($ending) { row in
                let ask = computer(of: row).endAsk(key: row.id, title: row.title)
                return CCConfirmation(
                    title: ask.title, message: ask.message,
                    answers: [
                        .init(title: ask.cancel, kind: .cancel, id: "endRun.cancel"),
                        .init(title: ask.confirm, kind: .destructive, id: "endRun.confirm") {
                            guard let owner = owner(of: row) else { return }
                            Task { endNote = await owner.endRun(row.summary) }
                        },
                    ])
            }
            // Moving a session between a computer and a sandbox asks once (C8, C11); the steps then show in the session.
            .ccConfirmation($moving) { ask in
                CCConfirmation(
                    title: ask.words.title, message: ask.words.message,
                    answers: [
                        .init(title: ask.words.cancel, kind: .cancel, id: "move.cancel"),
                        .init(title: ask.words.confirm, kind: .plain, id: "move.confirm") { startMove(ask.row) },
                    ])
            }
            .ccConfirmation($moveNote) { note in
                CCConfirmation(
                    title: SandboxMoveWords.failedTitle, message: note, answers: [.init(title: "OK", kind: .ok, id: "move.ok")])
            }
            .ccConfirmation($endNote) { note in
                CCConfirmation(
                    title: FleetWords.endFailedTitle, message: note,
                    answers: [.init(title: "OK", kind: .ok, id: "endRun.ok")])
            }
            // An alert, not a confirmation dialog: on iOS 26 a dialog pops out of
            // whatever it is attached to, and this one is attached to the screen.
            .ccConfirmation($pendingRemoval) { removal in
                CCConfirmation(
                    title: removal.title, message: removal.message,
                    answers: removal.confirm.map { confirm in
                        [
                            .init(title: "Cancel", kind: .cancel, id: "remove.cancel"),
                            .init(title: confirm.title, kind: .destructive, id: confirm.id, perform: removal.remove),
                        ]
                    } ?? [.init(title: "OK", kind: .ok, id: "archive.stays.ok")])
            }
    }

    private func lifecycle(_ list: some View, _ screen: FleetScreen) -> some View {
        list
            // Only a computer's removal clears the list's filter, as on the Mac.
            .onChange(of: machines.models.map(\.machineID)) { _, ids in
                if case .computer(let id) = filter, !ids.contains(where: { ($0 ?? "") == id }) { narrow(to: nil) }
            }
            #if DEBUG
                // `-CC_FILTER <name>`: the list narrowed to the computer of that name,
                // once the fleet has it.
                .onChange(of: screen.choices.computers.count, initial: true) { _, _ in
                    guard filter == nil, let wanted = UserDefaults.standard.string(forKey: "CC_FILTER") else { return }
                    if let choice = screen.choices.computers.first(where: { $0.name == wanted }) {
                        narrow(to: choice.filter)
                    }
                }
            #endif
            #if DEBUG
                // `-CC_MOVE_ASK out|home|stash`: the Move card of the list's first session, as a move out of a computer or home
                // from a sandbox (with a stash left in it), once the fleet has one.
                .onChange(of: machines.fleet.first?.id, initial: true) { _, key in
                    guard key != nil, moving == nil, let kind = UserDefaults.standard.string(forKey: "CC_MOVE_ASK"),
                        let row = machines.fleet.first
                    else { return }
                    let title = row.title
                    moving = MoveAsk(
                        row: row,
                        words: kind == "out"
                            ? SandboxMoveWords.moveOutAsk(
                                title: title, provider: "E2B", home: "lumen5090", agent: .claude, working: false)
                            : SandboxMoveWords.moveHomeAsk(
                                title: title, home: "lumen5090", agent: .claude, working: false,
                                ran: SandboxMoveWords.ranInAll(vcpuMS: 5_400_000, cpus: 2), stashes: kind == "stash" ? 1 : 0))
                }
            #endif
            #if DEBUG
                // `-CC_SANDBOX_START <state>`: the page of a start in a sandbox standing at that state (`SandboxFlow.render`).
                .onAppear {
                    guard let state = UserDefaults.standard.string(forKey: "CC_SANDBOX_START") else { return }
                    sandboxStart = SandboxFlow.render(state)
                    path = [SessionRoute(key: "sandbox-start", sandboxStart: true)]
                }
            #endif
            .onChange(of: machines.pendingDeepLink) { _, _ in consumeDeepLink() }
            // A name that waited out a catch-up is resolved at its release.
            .onChange(of: machines.isCatchingUp) { _, _ in consumeDeepLink() }
            .onAppear {
                appearedAt = Date()
                consumeDeepLink()
            }
            // Held from the moment a chat is pushed, as well as when the home
            // leaves the window: a chat pushed as the home first appears never
            // brings the home into the window, so it never leaves it either.
            // The sheets leave the home in the window and in sight, and live.
            .onChange(of: path.isEmpty) { _, empty in
                if !empty { freeze() }
            }
            // The Deck covers all of the home but leaves it in the window, so
            // the window says nothing: the cover itself holds the home, and
            // lets it go as it closes — unless a chat is on top, which keeps
            // the home out of the window and held.
            .onChange(of: showDeck) { _, shown in
                if shown {
                    freeze()
                } else if path.isEmpty {
                    thaw()
                }
            }
    }

    // MARK: Screen

    /// Everything the home draws from the model, read in one place —
    /// `liveScreen()` — so that drawing it reads nothing. Actions still resolve
    /// the model when they run.
    private struct FleetScreen {
        let rows: [FleetRow]
        /// The sessions by status: Needs you, Running, Done; narrowed to a computer, only its own.
        let list: SessionList
        /// Narrowed to a computer, how many sessions need the person on the others.
        let elsewhere: Int
        /// Search's results while something is typed: every session whose title holds it, in any state, one flat list
        /// newest first; nil while nothing is.
        let results: [String]?
        /// What each row the list holds draws, by session.
        let cells: [String: HomeRow.Content]
        let childCells: [String: HomeRow.Content]
        /// The rows Remove is offered on, by session: finished, and removable by their computer.
        let removable: Set<String>
        let hasLiveFleet: Bool
        /// What the header's menu offers, from the same rows.
        let choices: FleetFilterChoices

        /// The daemon has said there is no session, as opposed to not having
        /// said anything yet.
        var isEmpty: Bool { rows.isEmpty && hasLiveFleet }
    }

    /// Hold the home as it is now, unless it is already held.
    private func freeze() {
        if hidden == nil { hidden = liveScreen() }
    }

    /// Draw from the model again. Unanimated: what changed behind the chat is
    /// already true, not news arriving now.
    private func thaw() {
        guard hidden != nil else { return }
        var unanimated = Transaction()
        unanimated.disablesAnimations = true
        withTransaction(unanimated) { hidden = nil }
    }

    /// The home as the model has it now.
    private func liveScreen() -> FleetScreen {
        #if DEBUG
            FleetRowRenders.fleetRead()
        #endif
        // One sort per screen: `machines.fleet` re-sorts on every access.
        let every = machines.fleet
        let computer: String? = if case .computer(let id) = filter { id } else { nil }
        // Narrowed, the list holds that computer's sessions alone; what needs the person elsewhere is one count.
        let list = SessionList(
            computer.map { id in every.filter { ($0.machineID ?? "") == id } } ?? every, grouping: .status, revealed: revealed,
            opened: opened, homeStatus: true)
        let entries = list.groups.flatMap(\.entries)
        let words = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let found =
            searching && !words.isEmpty
            ? SessionList(every, grouping: .none, computer: computer, search: words).groups.flatMap(\.entries)
                .flatMap { ($0.greyed ? [] : [$0.row]) + $0.children }.sorted { $0.lastActive > $1.lastActive }
            : nil
        // An open parent's sub-sessions are drawn under it, each a row of its own.
        let children = entries.filter(\.open).flatMap { entry in
            entry.children.enumerated().map { index, child in
                (child.id, childCell(child, last: index == entry.children.count - 1))
            }
        }
        return FleetScreen(
            rows: every,
            list: list,
            elsewhere: computer.map { id in every.count { ($0.machineID ?? "") != id && SessionList.needsYou($0) } } ?? 0,
            results: found.map { $0.map(\.id) },
            cells: Dictionary(
                entries.map { ($0.id, cell($0, narrowed: computer != nil)) }
                    + (found ?? []).map { ($0.id, resultCell($0, narrowed: computer != nil, words: words)) },
                // A result's own cell, lit, over the list's.
                uniquingKeysWith: { _, last in last }),
            childCells: Dictionary(uniqueKeysWithValues: children),
            removable: Set(
                (entries.map(\.row) + entries.filter(\.open).flatMap(\.children) + (found ?? []))
                    .filter { $0.status == .ended && canRemove($0) }.map(\.id)),
            hasLiveFleet: machines.hasLiveFleet,
            choices: FleetFilterChoices(machines: machines, fleet: every))
    }

    /// The place a row's second line names: its computer, unless the list is narrowed to it, or the sandbox it runs in,
    /// which the narrowing to its home does not say.
    private func placeName(_ row: FleetRow, narrowed: Bool) -> String? {
        if let provider = row.summary.sandboxProvider { return provider }
        return narrowed ? nil : SessionList.everydayName(row.machineName ?? "")
    }

    /// What one row draws, read here and nowhere below: a model read inside a row would redraw it on any session's
    /// event.
    private func cell(_ entry: SessionList.Entry, narrowed: Bool) -> HomeRow.Content {
        let row = entry.row
        let mark = entry.markOf
        let ask = mark.status == .blocked ? frontCard(mark) : nil
        let line = HomeLine.line(mark, ask: ask?.card)
        return HomeRow.Content(
            row: row, mark: mark, line: line?.text, tone: line?.tone ?? .quiet,
            project: SessionList.projectName(row),
            computer: placeName(row, narrowed: narrowed),
            os: row.summary.sandboxProvider == nil ? computer(of: row).machineOS : "sandbox",
            approval: ask,
            subSessions: entry.children.isEmpty ? nil : HomeRow.SubSessions(count: entry.children.count, open: entry.open))
    }

    /// A search result: its own state, its computer unless the list is narrowed to it, its title lit where it matches.
    private func resultCell(_ row: FleetRow, narrowed: Bool, words: String) -> HomeRow.Content {
        let ask = row.status == .blocked ? frontCard(row) : nil
        let line = HomeLine.line(row, ask: ask?.card)
        return HomeRow.Content(
            row: row, mark: row, line: line?.text, tone: line?.tone ?? .quiet,
            project: SessionList.projectName(row),
            computer: placeName(row, narrowed: narrowed),
            os: row.summary.sandboxProvider == nil ? computer(of: row).machineOS : "sandbox",
            approval: ask,
            highlight: words)
    }

    /// A sub-session open under its parent: its own state, without its computer, which the parent shows.
    private func childCell(_ row: FleetRow, last: Bool) -> HomeRow.Content {
        let ask = row.status == .blocked ? frontCard(row) : nil
        let line = HomeLine.line(row, ask: ask?.card)
        return HomeRow.Content(
            row: row, mark: row, line: line?.text, tone: line?.tone ?? .quiet,
            project: SessionList.projectName(row), computer: nil, os: nil,
            approval: ask,
            lastChild: last)
    }

    /// The card a waiting session is held on: the one the Deck would show first. Nil while `blocked_on` has arrived
    /// before the card itself.
    private func frontCard(_ row: FleetRow) -> ApprovalItem? {
        guard let owner = owner(of: row) else { return nil }
        let pending = owner.shown(for: row.id)?.pendingApprovals ?? []
        return DeckOrdering.sort(pending, profile: owner.daemonProfile).first
    }

    /// Whether its computer will remove this session: the one rule the swipe and VoiceOver both ask.
    private func canRemove(_ row: FleetRow) -> Bool {
        row.summary.isRemovable && owner(of: row)?.daemonProfile.removesSessions == true
    }

    // MARK: Content

    @ViewBuilder
    private func content(_ screen: FleetScreen) -> some View {
        // At the accessibility sizes the banner scrolls away with the list, as
        // everything there wraps and moves anyway; at reading sizes it is at the
        // foot of the screen (the bottom inset).
        if typeSize.isAccessibilitySize { FleetBanner { showSettings = true } }
        // No computer can be reached: one card on top says so, and the times below are the last known ones.
        HomeOfflineCard { showSettings = true }

        if let results = screen.results {
            Text(RunListWords.found(results.count))
                .ccType(CC.type.reading.weight(.medium))
                .foregroundStyle(CC.text.tertiary)
                .padding(.horizontal, CC.space.md)
                .frame(minHeight: 30, alignment: .leading)
                .padding(.top, 6)
                .accessibilityIdentifier("home-search-found")
            ForEach(results, id: \.self) { id in
                if let cell = screen.cells[id] { rowView(cell, removable: screen.removable.contains(id)) }
            }
        } else if filter == nil, screen.isEmpty {
            if !HomeOfflineCard.shows(model) { HomeEmptyState() }
        } else if filter == nil, screen.rows.isEmpty {
            if !HomeOfflineCard.shows(model) { loadingState }
        } else {
            let groups = screen.list.groups
            // Nothing needs you: one quiet line in its place, and Running leads; narrowed to a computer with no
            // sessions, the line says so.
            if !groups.contains(where: { $0.bucket == .needsYou }) {
                let none = groups.isEmpty ? filter.map { RunListWords.noneOn($0.name(in: machines)) } : nil
                HStack(spacing: 10) {
                    if none == nil {
                        Image(systemName: "checkmark")
                            .font(.footnote)
                            .frame(width: 15)
                            .accessibilityHidden(true)
                    }
                    Text(none ?? RunListWords.nothingNeedsYou).ccType(CC.type.callout)
                }
                .foregroundStyle(CC.text.secondary)
                .padding(.horizontal, CC.space.md)
                .frame(minHeight: CC.size.hitTarget)
                .padding(.top, 2)
                .padding(.bottom, 6)
                elsewhere(screen)
            }
            ForEach(groups) { group in
                section(group, screen)
            }
        }
    }

    /// A status group: its heading and count, its rows newest first, then "N more in Done" or Show fewer.
    @ViewBuilder
    private func section(_ group: SessionList.Group, _ screen: FleetScreen) -> some View {
        HStack {
            Text(group.name)
                .ccType(CC.type.rowTitle, color: nil)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: CC.space.xs)
            Text("\(group.count)")
                .ccType(CC.type.callout)
                .foregroundStyle(CC.text.tertiary)
                .accessibilityLabel(RunListWords.runs(group.count))
        }
        .padding(.horizontal, CC.space.md)
        .frame(minHeight: 30)
        .padding(.top, group.id == screen.list.groups.first?.id ? CC.space.xxs : group.bucket == .running ? 18 : 14)
        .accessibilityElement(children: .combine)
        ForEach(group.entries) { entry in
            if let cell = screen.cells[entry.id] { rowView(cell, removable: screen.removable.contains(entry.id)) }
            if entry.open {
                ForEach(entry.children) { child in
                    if let cell = screen.childCells[child.id] {
                        rowView(cell, removable: screen.removable.contains(child.id))
                    }
                }
            }
        }
        if group.bucket == .needsYou { elsewhere(screen) }
        if group.more > 0 {
            reveal(RunListWords.moreIn(group.more, group.name)) {
                revealed[group.id, default: 0] += 1
            }
        } else if group.showsFewer {
            reveal(RunListWords.showFewer) { revealed[group.id] = nil }
        }
    }

    /// Narrowed to a computer, what needs the person on the others: one amber line with no mark, which shows every
    /// computer again.
    @ViewBuilder
    private func elsewhere(_ screen: FleetScreen) -> some View {
        if screen.elsewhere > 0 {
            Button { narrow(to: nil) } label: {
                HStack(spacing: CC.space.xs) {
                    Text(RunListWords.needYouElsewhere(screen.elsewhere))
                        .ccType(CC.type.callout)
                        .foregroundStyle(CC.color.warning)
                    Spacer(minLength: CC.space.xs)
                    CCIcon("caret-right", size: 11, weight: .bold, relativeTo: .callout)
                        .foregroundStyle(CC.text.disabled)
                }
                .padding(.horizontal, CC.space.md)
                .frame(maxWidth: .infinity, minHeight: CC.size.hitTarget, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(FleetWords.showsEveryComputer)
            .accessibilityIdentifier("fleet-elsewhere")
        }
    }

    /// "8 more in Done", or Show fewer: a quiet line in the rows' own column.
    private func reveal(_ title: String, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            HStack(spacing: 5) {
                Text(title).ccType(CC.type.reading)
                CCIcon("caret-right", size: 9, weight: .bold)
                    .rotationEffect(.degrees(title == RunListWords.showFewer ? -90 : 0))
            }
            .offset(y: title == RunListWords.showFewer ? -2 : -4)
            .foregroundStyle(CC.text.tertiary)
            .frame(maxWidth: .infinity, minHeight: CC.size.hitTarget, alignment: .leading)
            .padding(.horizontal, CC.space.md)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// One row, opening its session on a tap, with its long-press menu. Its swipe is `swipeActions`'; an approval's
    /// Allow and Deny, and the menu's actions, are also named actions for VoiceOver.
    private func rowView(_ cell: HomeRow.Content, removable: Bool) -> some View {
        let row = cell.row
        let summary = row.summary
        let owner = owner(of: row)
        let remove: () async -> String? = { await self.owner(of: row)?.removeSession(summary).refusal }
        let confirm: (@escaping () -> Void) -> Void = { removal in
            guard let owner = self.owner(of: row) else { return }
            pendingRemoval = PendingRemoval(row: summary, model: owner, remove: removal)
        }
        // No button shows a refusal here, so it is spoken.
        let removeAsking = {
            confirm {
                Task {
                    if let refusal = await remove() {
                        UIAccessibility.post(notification: .announcement, argument: refusal)
                    }
                }
            }
        }
        let swipeID = cell.approval.map { "\(cell.placementID)#\($0.id)" } ?? cell.placementID
        return HomeSwipeRow(
            rowID: swipeID, coordinator: swipeCloses,
            actions: { swipeActions(cell, removable: removable, lineCut: $0) }
        ) { swipe in
            let offline = owner.map { HomeOfflineCard.shows($0) } ?? false
            HomeRow(content: cell, fold: cell.subSessions.map { _ in { fold(row.id) } }) {
                path.append(SessionRoute(key: cell.row.id))
            }
                .contextMenu {
                    if !offline { actions(row, removable: removable, remove: removeAsking) }
                } preview: {
                    HomeRow(content: cell, action: {})
                        .environment(machines)
                        .environment(model)
                        .frame(width: max(0, listWidth - 24))
                        .frame(minHeight: 66)
                        .background(CC.color.surfaceOverlay)
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                }
                .accessibilityActions {
                    if let subSessions = cell.subSessions {
                        Button(RunListWords.subSessions(shown: subSessions.open)) { fold(row.id) }
                    }
                    let answers = cell.mark.status == .blocked ? swipe : []
                    ForEach(answers.indices, id: \.self) { index in
                        let action = answers[index]
                        Button(action.spoken) {
                            Task {
                                // No button shows a refusal here, so it is spoken.
                                if let refusal = await action.action() {
                                    UIAccessibility.post(notification: .announcement, argument: refusal)
                                }
                            }
                        }
                    }
                    if !offline { actions(row, removable: removable, remove: removeAsking) }
                }
        }
        // A new front request gets a closed swipe and its own answer buttons.
        .id(swipeID)
        .task(id: owner?.canReadArchive(for: row) == true ? row.summary.lastSeq : nil) {
            if let owner, owner.canReadArchive(for: row) { _ = await owner.readRunGit(key: row.id) }
        }
    }

    /// A session's own actions, the same from its long press and from VoiceOver: copy its branch's name and its
    /// working directory, start a new session in its project, then End Session in red, which asks first; a finished
    /// one offers Archive instead where `archivable`, else Remove where its computer will remove it.
    @ViewBuilder
    private func actions(_ row: FleetRow, removable: Bool, remove: @escaping () -> Void) -> some View {
        if let block = machines.sandboxBlock(for: row, providers: providers) {
            sandboxActions(row, block)
            Divider()
        }
        if let branch = row.summary.gitBranch {
            Button(RunListWords.copyBranchName) { CCPasteboard.copy(branch) }
        }
        Button(RunListWords.copyWorkingDirectory) {
            CCPasteboard.copy(row.summary.cwd)
        }
        Divider()
        Button(RunListWords.newSession(in: SessionList.projectName(row))) { newSession(like: row) }
        Section {
            if let target = archiveTarget(row) {
                Button("Archive", role: .destructive) { archive(row, target: target) }
            } else if owner(of: row)?.canEndRun(row.summary) == true {
                Button(RunListWords.endSession, role: .destructive) { ending = row }
            } else if removable {
                Button("Remove from CodeConnect", role: .destructive, action: remove)
            }
        }
    }

    /// A live session's sandbox block (board C7): in a sandbox, where it runs and the way home; on a computer, the way to
    /// the Default provider, dimmed with its reason.
    @ViewBuilder
    private func sandboxActions(_ row: FleetRow, _ block: SessionSandbox) -> some View {
        if let size = block.size {
            Label(size, systemImage: "cloud")
            if let ran = block.ran { Text(ran) }
        }
        Button { askMove(row) } label: { Label(block.move.title, systemImage: "arrow.right") }
            .disabled(block.move.unavailable != nil)
        if let why = block.move.unavailable { Text(why) }
    }

    /// The card of the Move item, from what this phone holds of the session and its sandbox.
    private func askMove(_ row: FleetRow) {
        Task {
            if let words = await machines.moveAsk(for: row, providers: providers) { moving = MoveAsk(row: row, words: words) }
        }
    }

    private func startMove(_ row: FleetRow) {
        do {
            try machines.move(row, providers: providers)
            path = [SessionRoute(key: row.id)]
        } catch {
            moveNote = error.localizedDescription
        }
    }

    /// The start flow with this session's computer, project folder and agent chosen.
    private func newSession(like row: FleetRow) {
        guard let agent = StartAgent(rawValue: row.summary.agent.rawValue) else { return openStart() }
        let context = StartContext(model: computer(of: row))
        startNew(
            StartSeed(
                context: context, project: context.project(at: SessionList.home(row)), place: .folder, agent: agent,
                model: nil, effort: nil, trustPath: nil))
    }

    /// Opens a parent's sub-sessions under it, or folds them again.
    private func fold(_ parent: String) {
        if opened.contains(parent) { opened.remove(parent) } else { opened.insert(parent) }
    }

    private func archiveTarget(_ row: FleetRow) -> ArchiveEnded.Going? {
        guard let owner = owner(of: row), let git = owner.runGit(for: row.id)?.git,
            ChangesWords.commitWait(git, status: row.status) == nil, owner.gitActionState(for: row.id) != .working
        else { return nil }
        return owner.archiveTarget(for: row, git: git)
    }

    private func archive(_ row: FleetRow, target: ArchiveEnded.Going) {
        askArchive(row, target: target) {
            Task {
                if let why = await owner(of: row)?.archive(
                    key: target.key, branch: target.branch, headOID: target.headOID)
                {
                    pendingRemoval = PendingRemoval(stays: why)
                }
            }
        }
    }

    private func askArchive(_ row: FleetRow, target: ArchiveEnded.Going, then archive: @escaping () -> Void) {
        guard let owner = owner(of: row) else { return }
        Task {
            guard let git = await owner.readRunGit(key: row.id) else {
                pendingRemoval = PendingRemoval(stays: FleetWords.staysUnread(row.title))
                return
            }
            guard archiveTarget(row) == target else {
                pendingRemoval = PendingRemoval(stays: ArchiveEnded([row], gits: [row.id: git]).staying.first
                    ?? ChangesWords.actionRefused(code: "head_moved", detail: nil, step: .archive))
                return
            }
            pendingRemoval = PendingRemoval(archive: await owner.archiveAsk(for: row, branch: target.branch), run: archive)
        }
    }

    /// What a row swipes to. An approval whose whole ask its second line shows: Allow, nearest the row, then Deny, each
    /// on a tap (B6); one whose line is cut opens its card instead, and a question, a failure or a start has no swipe.
    /// A finished one: Archive or Remove, as `rowView` says.
    private func swipeActions(
        _ cell: HomeRow.Content, removable: Bool, lineCut: Bool
    ) -> [CCSwipeAction] {
        let row = cell.mark
        let summary = row.summary
        guard let owner = owner(of: row), !HomeOfflineCard.shows(owner), row.status != .failed else { return [] }
        if row.status == .blocked {
            guard !cell.asksQuestion, let item = cell.approval, StartAsk.verified(item.card) == nil else { return [] }
            guard !lineCut, HomeLine.showsWholeAsk(item.card, line: cell.line),
                item.card.verification.renderMatchesDisplayText, case .allowDeny = owner.answerSurface(for: item),
                owner.answerBlockedReason(for: item, inFlight: false) == nil else {
                return [
                    CCSwipeAction(
                        title: "Open", working: "Open", spoken: "Open", fill: CC.color.borderStrong,
                        label: CC.color.accent, width: 80,
                        action: {
                            path.append(SessionRoute(key: item.sessionKey, openRequestID: item.card.requestID))
                            return nil
                        })
                ]
            }
            let answer: (AnswerDecision) async -> String? = { decision in
                switch await owner.answer(item: item, decision: decision) {
                case .staleCard(let why), .rejected(let why), .failed(let why): why
                default: nil
                }
            }
            return [
                CCSwipeAction(
                    title: "Allow", working: "Allowing", spoken: "Allow", fill: CC.color.accent,
                    label: CC.color.onAccent, width: 80, action: { await answer(.allow) }),
                CCSwipeAction(
                    title: "Deny", working: "Denying", spoken: "Deny", fill: CC.color.borderStrong,
                    label: CC.color.accent, width: 80, action: { await answer(.deny) }),
            ]
        }
        guard row.id == cell.row.id else { return [] }
        if let target = archiveTarget(row) {
            return [
                CCSwipeAction(
                    title: "Archive", working: "Archiving", spoken: "Archive", fill: CC.color.danger,
                    label: CC.color.accent, width: 96,
                    action: { await owner.archive(key: target.key, branch: target.branch, headOID: target.headOID) },
                    confirm: { archive in askArchive(row, target: target, then: archive) })
            ]
        }
        guard removable else { return [] }
        return [
            CCSwipeAction(
                title: "Remove", working: "Removing", spoken: "Remove from CodeConnect", fill: CC.color.danger,
                label: CC.color.onAccent, width: 112,
                action: { await owner.removeSession(summary).refusal },
                confirm: { removal in
                    pendingRemoval = PendingRemoval(row: summary, model: owner, remove: removal)
                })
        ]
    }

    /// One value that changes whenever the screen is taken over — a push, or
    /// any of its sheets and covers.
    private var overlayFingerprint: Int {
        var hasher = Hasher()
        hasher.combine(path)
        hasher.combine(showSettings)
        hasher.combine(diffRoute)
        hasher.combine(showDeck)
        return hasher.finalize()
    }

    /// The model of the daemon that writes this row's session now, asked each time it acts: nil when none this app
    /// holds does, and nothing is done.
    private func owner(of row: FleetRow) -> AppModel? {
        machines.model(forSession: row.id)
    }

    /// The row's computer: its session's home, where a new session in its project starts.
    private func computer(of row: FleetRow) -> AppModel {
        machines.model(for: row.machineID) ?? model
    }

    // MARK: Start

    /// New: the flow, which says why when no computer can start one.
    private func openStart() {
        // A start this phone already sent and has not heard back on reopens to
        // its own Starting screen — which carries Stop retrying — instead of a
        // fresh flow, so a start whose computer went quiet is not started again
        // elsewhere. The most recent outstanding one; the others surface on the
        // next New. Once it is answered or its retries are stopped, New opens
        // the normal flow again.
        if let outstanding = machines.outstandingStart {
            path = [SessionRoute(key: "start-\(outstanding.requestID)", startRequestID: outstanding.requestID)]
            return
        }
        startSeed = nil
        startOpen = true
    }

    /// A start came back `needsTrust`: reopen the sheet on the folder question,
    /// seeded from the start so the Ready form behind it still carries the
    /// computer, folder, agent and place, and the
    /// question's Back is a sheet pop to it. The start's computer is the one
    /// still holding its request; a link that dropped in between falls back to a
    /// fresh flow.
    private func openTrust(_ start: SessionStart, _ folderPath: String) {
        guard let context = startContexts.first(where: { $0.starter.starts[start.id] != nil }) else {
            path = []
            Task {
                try? await Task.sleep(for: .milliseconds(450))
                openStart()
            }
            return
        }
        startSeed = StartSeed(
            context: context, project: start.project, place: start.place, agent: start.agent,
            model: start.model, effort: start.effort, mode: start.mode, trustPath: folderPath)
        path = []
        Task {
            try? await Task.sleep(for: .milliseconds(450))
            startOpen = true
        }
    }

    /// A flow sent a start: close it, and open the new session as it goes.
    private func started(_ requestID: String) {
        startedRequest = requestID
        startOpen = false
    }

    /// A flow began a start in a sandbox: close it, and show the steps of the start.
    private func startedInSandbox(_ flow: SandboxFlow) {
        sandboxStart = flow
        flow.begin()
        startOpen = false
    }

    private func openStarted() {
        if sandboxStart != nil {
            path = [SessionRoute(key: "sandbox-start", sandboxStart: true)]
            return
        }
        guard let id = startedRequest else { return }
        startedRequest = nil
        path = [SessionRoute(key: "start-\(id)", startRequestID: id)]
    }

    /// Ask every computer for its projects. The computer is chosen in the
    /// flow, by a tap, and held there.
    /// A session's settings choosing another agent's model: the Start sheet, seeded with this computer, its folder,
    /// that agent and model, opened from the fleet once the settings sheet has gone, as the folder question reopens it.
    private func startNew(_ seed: StartSeed) {
        startSeed = seed
        path = []
        Task {
            try? await Task.sleep(for: .milliseconds(450))
            startOpen = true
        }
    }

    private func loadStart() {
        for context in startContexts { context.load() }
    }

    // MARK: States

    /// A shape, a sentence, and a ticking counter. No shimmer: a stalled link
    /// must not look busy.
    private var loadingState: some View {
        VStack(alignment: .leading, spacing: CC.rhythm.sections) {
            ForEach(0..<2, id: \.self) { placeholderBand in
                VStack(alignment: .leading, spacing: CC.space.xs) {
                    CCSkeleton(width: 74, height: 11, radius: CC.radius.sm, relativeTo: .caption)
                        .padding(.leading, CC.space.md)
                    CCCard(padding: 0) {
                        VStack(spacing: 0) {
                            ForEach(0..<2, id: \.self) { placeholderRow in
                                CCSkeletonRow(shape: .fleetRow)
                                if placeholderRow == 0 { CCHairline() }
                            }
                        }
                    }
                    .padding(.horizontal, CC.space.md)
                }
                .accessibilityHidden(true)
                .id(placeholderBand)
            }

            FleetWaitingNotice(since: appearedAt)
                .padding(.horizontal, CC.space.md)
        }
    }

    // MARK: Deck

    /// Dismisses everything Fleet itself can present.
    ///
    /// One place, so a new sheet added to this screen has exactly one list to
    /// join — rather than being forgotten by whichever call site happened to
    /// enumerate the others.
    private func clearPresentations() {
        showSettings = false
        diffRoute = nil
        // The Deck too. A `.fleet` route arriving while the Deck is up must
        // dismiss it — that is the whole point of the route — and the `.deck`
        // route re-opens it immediately afterwards, so clearing it here costs
        // that path nothing.
        showDeck = false
        deckStartsAt = nil
        path = []
    }

    /// A deep link aimed at the Deck opens it here; anything session-shaped is
    /// pushed onto the stack and handled by the detail view.
    private func consumeDeepLink() {
        switch machines.pendingDeepLink {
        case .fleet:
            _ = machines.consumeDeepLink()
            clearPresentations()
        case .deck(let requestID):
            _ = machines.consumeDeepLink()
            // **Everything on top goes first.** A warm app may be showing
            // settings, link health, a capability sheet, a diff, or a session —
            // and a Deck presented underneath one of those is a Deck the reader
            // cannot see. A tap has to land where it says it lands.
            clearPresentations()
            deckStartsAt = requestID
            showDeck = true
        case .session(let reference, _), .diff(let reference):
            // Leave the link in place: pushing the route makes the detail view
            // appear, and it consumes the link itself so the two cannot both
            // act on it. A reference that resolves to no known run is pushed
            // as it stands, so the detail view can say that plainly rather than
            // the tap doing nothing at all — except during a catch-up, when the
            // name waits for the list it ends on.
            guard let key = machines.resolveSessionKey(reference: reference)
                ?? (machines.isCatchingUp ? nil : reference)
            else { return }
            if path.last?.key != key {
                path = [SessionRoute(key: key)]
            }
        case .none:
            break
        }
    }
}

private struct FleetBanner: View {
    /// `Machines.linkModel`: the link banner speaks only once no machine can be
    /// reached.
    @Environment(AppModel.self) private var model
    @Environment(Machines.self) private var machines
    @Environment(\.dynamicTypeSize) private var typeSize
    let onSettings: () -> Void

    var body: some View {
        Group {
            let candidates = bannerCandidates
            if candidates.contains(where: { $0 != nil }) {
                CCBannerSlot(candidates)
                    .padding(.horizontal, CC.space.md)
                    .padding(.vertical, CC.space.sm)
                    .frame(maxWidth: .infinity)
                    .background(CC.color.bg)
                    .padding(.bottom, typeSize.isAccessibilitySize ? CC.space.xl : 0)
            }
        }
    }

    /// The dial clock is the connection's own (`DaemonConnection.connectingSince`,
    /// maintained where `phase` is written). It used to be `@State` here, which
    /// meant any re-identity of this view — navigation, a sheet — restarted the
    /// grace and could re-flash a banner mid-connect.

    /// **The link and the cache are not alternatives, so they do not compete.**
    ///
    /// The ladder is right and the composition was wrong. `offline` outranks
    /// `cached`, so on a cold launch off the disk the screen rendered `OFFLINE
    /// — Could not connect to the server… retrying in 7s.` and the cached
    /// notice never drew at all: **no cache age anywhere on the screen**, not in
    /// the banner, not in the pill, not on a row — while two wait clocks read
    /// `2m10s` and `5m40s` in `warning` and kept incrementing off data read from
    /// a file. A reader at 2am sees an amber `5m40s` and cannot tell it from a
    /// live one.
    ///
    /// The two facts are merged into one candidate before the slot sees them,
    /// rather than letting `cached` survive as a second banner: "one banner,
    /// ever" is the rule the slot exists to enforce, and a compound state is
    /// still one state. The link keeps the classification — it is the one with
    /// a `Retry` — and the cache stamp leads the message, because *how old this
    /// is* is what decides how much of the screen to believe. The clocks are
    /// untouched: the age of the card is still true, it was the age of the
    /// observation that was missing.
    private var bannerCandidates: [CCBannerItem?] {
        // Permanently, and before any other: the sample fleet is the whole context for
        // everything under it, and it is the only state here that a reader can
        // leave rather than wait out.
        if model.sampleFleetActive {
            return [.sampleFleet(onLeave: { model.stopSampleFleet() })]
        }
        // **A message this build cannot read is never swallowed.**
        //
        // It outranks the link banner because it is a *different* problem and
        // the louder one: the link is healthy, the Mac is working, and this
        // phone is the thing that is behind. Rendered as what the reader can act
        // on — update the app — with the type named, so the next engineer has
        // the whole diagnosis rather than "an unreadable frame".
        if let unreadable = machines.models.lazy.compactMap(\.connection.unreadableFrame).first {
            return [
                CCBannerItem(
                    // Above `offline` and everything under it: this is a
                    // problem with the app, not with the link, and a reader
                    // hunting a missing feature must not be shown a freshness
                    // note that says the connection is fine.
                    .rejected,
                    title: "Update CodeConnect on this iPhone",
                    message: "\(unreadable) Some of what your computer reports will be missing here.",
                    tone: .warning,
                    icon: "arrow-circle-down")
            ]
        }
        // No computer can be reached: the home's own card says so, on top (`HomeOfflineCard`).
        if HomeOfflineCard.shows(model) { return [] }
        let link = model.pairing.isPaired || model.fixturesActive ? linkBannerItem : nil
        let stamp = cachedStamp
        // The decision is a value (`FleetFreshness.bannerChoice`) so the rule is
        // testable apart from this view; what follows only renders the choice.
        switch FleetFreshness.bannerChoice(
            hasLink: link != nil, hasStamp: stamp != nil, earned: cachedBannerItem != nil)
        {
        case .compound:
            guard let link, let stamp else { return [] }
            return [
                CCBannerItem(
                    link.priority,
                    title: link.title,
                    message: FleetFreshness.message(stamp: stamp, linkDetail: link.message),
                    // The louder of the two. A neutral `Offline` over stale
                    // numbers undersells what the reader is looking at; a
                    // `danger` link stays `danger`.
                    tone: link.tone == .neutral || link.tone == .info ? .warning : link.tone,
                    icon: link.icon,
                    actionTitle: link.actionTitle,
                    action: link.action)
            ]
        case .link: return [link]
        case .cachedOnly: return [cachedBannerItem]
        case .none: return []
        }
    }

    /// The sentence that says how old the fleet on screen is, or `nil` when it
    /// came off the wire. Shared by the standalone cached banner and by the
    /// compound one, so the two cannot state the age differently.
    private var cachedStamp: String? {
        FleetFreshness.stamp(
            cachedAt: model.fleetCachedAt, hasLiveFleet: model.hasLiveFleet, now: model.now)
    }

    private var linkBannerItem: CCBannerItem? {
        // A banner that flashes on every ordinary reconnect is noise; the link
        // gets the launch grace to sort itself out before the screen says
        // anything. The shared constant, so this grace and the cached banner's
        // cannot drift apart. Redials never reach this branch: `evaluate`
        // keeps them at `.offline` with the standing failure, which is what
        // stopped every retry from blanking the banner.
        if model.linkHealth.level == .connecting {
            guard let since = model.connection.connectingSince,
                model.now.timeIntervalSince(since) >= FleetFreshness.launchGrace
            else {
                return nil
            }
        }
        return model.linkHealth.ccBannerItem(
            onRetry: { machines.retryNow() },
            onSettings: onSettings,
            onTailscale: { TailscaleAssist.open() })
    }

    private var cachedBannerItem: CCBannerItem? {
        guard let cachedAt = model.fleetCachedAt, !model.hasLiveFleet else { return nil }
        // Earned, not instant. This banner used to render in the half-second
        // between the cache painting the screen and the first live frame
        // replacing it — an amber flash on every healthy launch, filling
        // exactly the silence the link banner's grace above holds open.
        // "Nothing live has arrived this launch" is only worth saying once the
        // launch has had a fair chance to deliver.
        guard
            FleetFreshness.cachedBannerEarned(
                restoredAt: model.fleetCacheRestoredAt,
                connectingSince: model.connection.connectingSince,
                now: model.now)
        else { return nil }
        return CCBannerItem(
            .cached,
            title: "Last known state, \(Format.age(since: cachedAt, now: model.now)) old",
            message: "Nothing live has arrived this launch.",
            tone: .warning,
            icon: "clock-counter-clockwise",
            actionTitle: "Try again",
            action: { machines.retryNow() })
    }
}

/// The loading state's elapsed counter. An honest counter with a scale beats a
/// spinner, and it is the only thing in that state that moves — so it is the
/// only thing that needs the clock.
private struct FleetWaitingNotice: View {
    @Environment(AppModel.self) private var model
    @Environment(Machines.self) private var machines
    let since: Date

    var body: some View {
        CCWaitingNotice(elapsed: model.now.timeIntervalSince(since)) {
            machines.retryNow()
        }
    }
}

/// Reports whether the fleet is in the window. A zero-size view placed in the
/// fleet's content, so it joins and leaves the window with it.
private struct FleetWindowPresence: UIViewRepresentable {
    let changed: (Bool) -> Void

    func makeUIView(context: Context) -> Probe { Probe(changed: changed) }
    func updateUIView(_ probe: Probe, context: Context) { probe.changed = changed }

    final class Probe: UIView {
        var changed: (Bool) -> Void

        init(changed: @escaping (Bool) -> Void) {
            self.changed = changed
            super.init(frame: .zero)
            isUserInteractionEnabled = false
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("not from a nib") }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            changed(window != nil)
        }
    }
}

#if DEBUG

    /// **How often each fleet row has drawn other than on its own clock, and
    /// how often it has been made anew**, so a UI test can see whether one
    /// session's event redraws the others — and how often the fleet's own body
    /// has run and read the model, so it can see whether the fleet does work
    /// while a chat covers it.
    ///
    /// A row's clock redraws it on its own schedule — every second while it
    /// counts a wait — and that redraw is right. A pass whose `lastTick` is the
    /// one the row last drew with was not the clock's, and is counted. A row
    /// made anew starts with a fresh `lastTick`, so its first pass looks like
    /// the clock's: it is counted as a mount instead, when it appears. Recorded
    /// only under `-CC_ROW_RENDER_PROBE YES`, and `#if DEBUG` so it cannot
    /// exist in a shipped build.
    @MainActor
    enum FleetRowRenders {
        static let enabled = UserDefaults.standard.bool(forKey: "CC_ROW_RENDER_PROBE")
        private static var rows: [String: (renders: Int, mounts: Int, lastTick: Date?)] = [:]
        private static var fleetBodies = 0
        private static var fleetReads = 0

        static func fleetBody() {
            guard enabled else { return }
            fleetBodies += 1
        }

        /// A `FleetScreen` built: the fleet read from the model.
        static func fleetRead() {
            guard enabled else { return }
            fleetReads += 1
        }

        static func record(_ key: String, lastTick: Date) {
            guard enabled else { return }
            var seen = rows[key] ?? (0, 0, nil)
            if seen.lastTick == lastTick { seen.renders += 1 }
            seen.lastTick = lastTick
            rows[key] = seen
        }

        static func mounted(_ key: String) {
            guard enabled else { return }
            rows[key, default: (0, 0, nil)].mounts += 1
        }

        /// `fleet=12+12 late=1 fx-1=0+1 fx-2=3+1 …`: the fleet's body passes,
        /// then how often it built its screen from the model; the held-back fixture frames delivered
        /// (`AppModel.lateFramesDelivered`); then, by row, draws other than the
        /// clock's, then mounts.
        static var label: String {
            (["fleet=\(fleetBodies)+\(fleetReads)", "late=\(AppModel.lateFramesDelivered)"]
                + rows.keys.sorted().map { key in
                    "\(key)=\(rows[key]?.renders ?? 0)+\(rows[key]?.mounts ?? 0)"
                }).joined(separator: " ")
        }
    }

    /// The counts, as an invisible element `cc-row-render-probe` re-read four
    /// times a second. Its own view, so re-reading them redraws nothing else.
    struct FleetRowRenderProbe: View {
        var body: some View {
            if FleetRowRenders.enabled {
                TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                    Color.clear
                        .frame(width: 1, height: 1)
                        .accessibilityElement()
                        .accessibilityIdentifier("cc-row-render-probe")
                        .accessibilityLabel(FleetRowRenders.label)
                        .allowsHitTesting(false)
                }
            }
        }
    }

#endif

// MARK: - Link health sheet

/// The trust screen, and the only place these facts now exist — Settings
/// deliberately stopped restating them rather than keeping a second copy that
/// could drift.
///
/// Its whole job is to refuse to overclaim. Three rules run through every row:
///
///  * **A value the app cannot measure renders `—` in `textDisabled`, never
///    `0`.** `0` is a measurement. Round-trip time and the never-miss ledger
///    are not measured yet; printing zeroes for them now would
///    be the exact lie this screen exists to disprove.
///  * **Capabilities are reported, not guessed**: each row is what the computer
///    said about itself, and an unknown is not a no.
///  * **A control that cannot work says why.** The test notification is disabled
///    with the daemon's own reason on a build that advertises `push: false`.
struct LinkHealthSheet: View {
    @Environment(AppModel.self) private var model
    /// Live iOS permission state, read on appearance. `nil` until read.
    @State private var pushPermission: UNAuthorizationStatus?
    @State private var testingPush = false
    /// The last test's outcome sentence, held until the next test.
    @State private var testOutcome: String?
    @Environment(\.dismiss) private var dismiss

    /// Nothing measured yet. Deliberately not `0`, which is a measurement.
    private static let unmeasured = "-"

    var body: some View {
        CCSheetChrome("Link health", onClose: { dismiss() }) {
            ScrollView {
                VStack(alignment: .leading, spacing: CC.rhythm.sections) {
                    hero
                    stats
                    linkSection
                    capabilitySection
                    eventStreamSection
                    fleetSection
                    actions
                }
                .padding(CC.space.md)
                .padding(.bottom, CC.space.xl)
            }
            .background(CC.color.bg)
        }
    }

    /// The word, its age, and — when the link is degraded — the *consequence*
    /// rather than the cause. Causes belong in the LINK card below.
    private var hero: some View {
        HStack(alignment: .top, spacing: CC.space.sm) {
            CCStatusDot(
                color: model.linkHealth.level.ccTone.color,
                size: CCStatusDot.Size.hero.rawValue,
                isHollow: model.linkHealth.level == .offline,
                pulses: model.linkHealth.level == .connecting)
            .padding(.top, CC.space.xs)

            VStack(alignment: .leading, spacing: CC.space.xxs) {
                Text(heroWord)
                    .ccType(CC.type.title)
                    .foregroundStyle(
                        model.linkHealth.actionsEnabled
                            ? CC.text.primary : model.linkHealth.level.ccTone.color)
                Text(
                    "your computer last answered \(Format.ago(since: model.connection.lastContactAt, now: model.now))"
                )
                .ccType(CC.type.monoSmall)
                .foregroundStyle(CC.text.tertiary)
                if !model.linkHealth.actionsEnabled {
                    Text("Actions are disabled until your computer answers.")
                        .ccType(CC.type.footnote)
                        .foregroundStyle(CC.color.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }

    private var heroWord: String { model.linkHealth.word }

    /// The product's central promise, expressed as a number, at the top of the
    /// trust screen.
    ///
    /// `MISSED DECISIONS` is `—` and not `0` on purpose: this build has no
    /// never-miss ledger — nothing measures it yet — and a zero
    /// here would be a claim about something nobody counted. Sequence gaps
    /// *are* counted, so that column carries a real number and turns `danger`
    /// when it is not zero.
    private var stats: some View {
        CCStatStrip([
            CCStat(
                "Missed decisions", value: Self.unmeasured,
                spokenValue: "not measured on this build"),
            CCStat(
                "Event gaps", value: "\(gapCount)",
                tone: gapCount > 0 ? .danger : .neutral),
            CCStat("Reconnects", value: "\(model.connection.reconnectCount)"),
        ])
    }

    /// Sessions whose event log has a discontinuity the app has not seen filled.
    private var gapCount: Int { model.sessionDiagnostics.gaps }

    private var linkSection: some View {
        let clock = model.connection.serverTime.flatMap(ISO8601.parse)
        return section("Link") {
            CCFactRow(
                "State", value: model.linkHealth.word,
                tone: model.linkHealth.level.ccTone, separator: true)
            CCFactRow(
                "Computer last answered",
                value: Format.ago(since: model.connection.lastContactAt, now: model.now),
                separator: true)
            // Not measured on this build. `—`, never `0ms`.
            CCFactRow("Round trip", value: Self.unmeasured, isUnmeasured: true, separator: true)
            CCFactRow(
                "Encryption", value: transport, tone: transportTone, separator: true)
            CCFactRow(
                "Address", value: model.endpoint?.displayAddress ?? Self.unmeasured,
                isUnmeasured: model.endpoint == nil, separator: true)
            CCFactRow(
                "Link version",
                value: model.daemonProfile.isConnected
                    ? "v\(model.daemonProfile.protocolVersion).\(model.daemonProfile.protocolMinor)"
                    : Self.unmeasured,
                isUnmeasured: !model.daemonProfile.isConnected,
                separator: true)
            CCFactRow(
                "Computer’s clock",
                value: clock?.formatted(date: .abbreviated, time: .standard) ?? Self.unmeasured,
                isUnmeasured: clock == nil,
                separator: model.connection.lastErrorMessage != nil)
            if let error = model.connection.lastErrorMessage {
                // The daemon's words, verbatim and monospace. Never paraphrased.
                noteRow(
                    "Last error",
                    text: error,
                    age: model.connection.lastErrorAt.map {
                        Format.ago(since: $0, now: model.now)
                    })
            }
        }
    }

    /// `tls` says the listener *holds* a certificate; `tls_active` says *this*
    /// connection is encrypted. They are different facts and are shown
    /// separately — the degraded pairing gets the verbatim explanation. The
    /// words are the computer screen's (`PairingView.transport`), so the two
    /// screens never describe one connection differently.
    private var transport: String {
        guard model.daemonProfile.isConnected else { return Self.unmeasured }
        return PairingView.transport(
            encrypted: model.daemonProfile.connectionEncrypted,
            paired: model.connection.helloAck?.deviceID != nil,
            capabilities: model.connection.capabilities
        ).value
    }

    private var transportTone: CCTone {
        guard model.daemonProfile.isConnected else { return .neutral }
        if model.daemonProfile.connectionEncrypted { return .success }
        return model.connection.capabilities?.tls == true ? .warning : .neutral
    }

    @ViewBuilder
    private var capabilitySection: some View {
        VStack(alignment: .leading, spacing: CC.space.xs) {
            // Flush: the sheet's own 16pt page margin is already applied to this
            // stack, and `CCSectionHeader` owns the step from there to the
            // content column. A second `CC.space.md` here is how ten headers in
            // this build ended up on x=32 instead of x=52.
            CCSectionHeader("What your computer can do")
            CCCard(padding: 0) {
                if let capabilities = model.connection.capabilities {
                    VStack(spacing: 0) {
                        capabilityRow("Answer approvals", capabilities.canApproveReliably)
                        capabilityRow("Type into the session", capabilities.sendText)
                        // Normalized, not raw `push`: a relay daemon advertises
                        // `push = false` on purpose and would otherwise read here
                        // as "no", though it is exactly the daemon that does send.
                        capabilityRow("Push notifications", capabilities.pushMode != .none)
                        capabilityRow("Holds a certificate", capabilities.tls)
                        // These two are the difference between a Stop button
                        // that works and one that is offered and guaranteed
                        // broken, and a reader asking "why can't I stop this?"
                        // should find the answer in the same words the control used.
                        capabilityRow("Stop a Codex turn", capabilities.codexInterrupt)
                        capabilityRow("Say something to Codex", capabilities.codexCompose)
                        capabilityRow(
                            "This connection encrypted", capabilities.tlsActive, separator: false)
                    }
                } else {
                    // Verbatim, and deliberately not "no": an unknown is not a
                    // denial.
                    Text("Unknown - not connected.")
                        .ccType(CC.type.callout)
                        .foregroundStyle(CC.text.secondary)
                        .padding(CC.space.md)
                }
            }
            if model.daemonProfile.connectionEncrypted == false,
                model.connection.capabilities?.tls == true
            {
                Text("Your computer can encrypt this connection itself, but this iPhone isn’t using that.")
                    .ccType(CC.type.footnote)
                    .foregroundStyle(CC.color.warning)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, CC.space.md)
            }
        }
    }

    private var eventStreamSection: some View {
        section("Event stream") {
            CCFactRow(
                "Sessions with a gap", value: "\(gapCount)",
                tone: gapCount > 0 ? .danger : .neutral, separator: true)
            CCFactRow(
                "Latest event number",
                value: highestSeq.map(String.init) ?? Self.unmeasured,
                isUnmeasured: highestSeq == nil,
                separator: true)
            CCFactRow(
                "Sessions from cache", value: "\(cachedSessionCount)",
                tone: cachedSessionCount > 0 ? .warning : .neutral, separator: false)
        }
    }

    private var highestSeq: UInt64? { model.sessionDiagnostics.highestSeq }

    private var cachedSessionCount: Int { model.sessionDiagnostics.fromCache }

    private var fleetSection: some View {
        section("Fleet") {
            CCFactRow("Known sessions", value: "\(model.sessionDiagnostics.known)", separator: true)
            CCFactRow(
                "Blocked", value: "\(model.blockedCount)",
                tone: model.blockedCount > 0 ? .warning : .neutral, separator: true)
            CCFactRow(
                "Fleet list",
                value: model.hasLiveFleet
                    ? "live"
                    : "cached \(Format.age(since: model.fleetCachedAt, now: model.now))",
                tone: model.hasLiveFleet ? .success : .warning,
                separator: false)
        }
    }

    private var actions: some View {
        VStack(spacing: CC.rhythm.controls) {
            // Disabled with a reason, never dead — and when nothing disables it,
            // the tap sends one real notification through Apple to this phone:
            // stored token, provider key, APNs, banner, proven end to end.
            CCButton(
                testingPush ? "Sending" : "Send a test notification",
                variant: .secondary, size: .lg, fullWidth: true,
                disabledReason: CCDisabledReason(pushReason)
            ) {
                guard !testingPush else { return }
                testingPush = true
                testOutcome = nil
                Task {
                    let result = try? await model.connection.testPush()
                    testingPush = false
                    let outcome = Self.sentence(for: result)
                    testOutcome = outcome
                    // Nothing on screen moves on a refusal, and the banner a
                    // success promises is outside the app — either way a
                    // screen-reader user hears the outcome or nothing.
                    UIAccessibility.post(notification: .announcement, argument: outcome)
                }
            }
            if let testOutcome {
                // Held, not flashed — the same rule as the swipe's refusal: a
                // sentence that clears itself is one the reader can miss.
                Text(testOutcome)
                    .ccType(CC.type.footnote)
                    .foregroundStyle(CC.text.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if pushDeniedInSettings {
                // The one rung of the ladder the app cannot fix itself: the
                // user said no in Settings, and only Settings can unsay it.
                CCButton("Open notification settings", variant: .ghost, size: .lg, fullWidth: true)
                {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
            }
            if model.connection.capabilities?.pushMode == .relay,
                model.connection.helloAck?.deviceID != nil
            {
                // Relay only, and only once paired: this forgets the App Attest
                // credential and enrolls again from scratch — the fix for a
                // credential the relay has stopped trusting. Direct mode holds
                // nothing to reset, and a bootstrap connection has nothing to
                // enroll, so the action would do nothing there.
                CCButton(
                    "Reset notification registration", variant: .ghost, size: .lg, fullWidth: true
                ) {
                    model.resetNotificationRegistration()
                }
            }
            CCButton("Reconnect now", variant: .ghost, size: .lg, fullWidth: true) {
                model.connection.retryNow()
            }
            CCButton("Refresh sessions", variant: .ghost, size: .lg, fullWidth: true) {
                model.refreshFleet()
            }
        }
        .task { pushPermission = await model.pushAuthorizationStatus() }
    }

    /// The reader's sentence for each typed answer. `nil` result — a timeout or
    /// a dropped link — is a refusal too, and says so.
    private static func sentence(for result: TestPushResult?) -> String {
        switch result {
        case .accepted(let apnsID):
            let receipt = apnsID.map { " Apple’s receipt: \($0)." } ?? ""
            return "Accepted by Apple. The banner on this phone is the proof.\(receipt)"
        case .pushUnconfigured:
            return "Your computer isn’t set up to send notifications, so nothing was sent."
        case .notPairedDevice:
            return "This iPhone is connected without pairing. Pair it to test notifications."
        case .noRegisteredToken:
            return "Your computer can’t notify this iPhone yet. Turn on notifications, then try again."
        case .credentialInvalid:
            return "The relay no longer trusts this phone’s credential. Reset notification registration to enroll again."
        case .rateLimited(let secs):
            return "Tested a moment ago. Try again in \(secs)s."
        case .failed(let reason):
            return "The computer could not send it: \(reason)"
        case .unknown(let status):
            return "The computer answered “\(status)”, which this build does not know."
        case .none:
            return "No answer from your computer."
        }
    }

    private var pushDeniedInSettings: Bool { pushPermission == .denied }

    /// The ladder, each rung a fact the reader can act on. Live permission
    /// state, re-read on appearance — the stored boolean goes stale the moment
    /// the user visits Settings.
    private var pushReason: String? {
        guard let capabilities = model.connection.capabilities else {
            return "Not connected. Your computer hasn’t said what it can do yet."
        }
        guard capabilities.pushMode != .none else {
            return "Your computer doesn’t send notifications, so there is nothing to test."
        }
        guard capabilities.testsPush else {
            return "Your computer’s CodeConnect is too old to send a test. Update it."
        }
        // Relay mode has an enrollment step direct mode does not; its states fold
        // in here so the one button explains why it is waiting or stuck.
        if capabilities.pushMode == .relay {
            // A bootstrap/static connection has no device row, so enrollment can
            // never begin — say that plainly instead of "Setting up…" forever.
            guard model.connection.helloAck?.deviceID != nil else {
                return "This iPhone is connected without pairing. Pair it with your computer to receive notifications."
            }
            switch model.relayPushState {
            case .unsupported:
                return "This iPhone can’t use CodeConnect’s push relay, because it has no App Attest support. Everything else still works; a computer with its own Apple push key can notify you directly."
            case .enrolling:
                return "Enrolling this iPhone with the push relay"
            case .failed(let reason):
                return "Couldn’t enroll with the push relay: \(reason)"
            case .idle:
                // Relay mode with no credential yet: there is nothing for the
                // daemon to send to, so a test would only report a missing token.
                return "Setting up notifications on this iPhone"
            case .ready:
                break
            }
        }
        switch pushPermission {
        case .denied:
            return "Notifications are off for CodeConnect in iOS Settings, so a test could not show."
        case .notDetermined:
            return "Notifications have not been requested yet. Pair and allow them first."
        case nil:
            // The live read has not answered yet. A button that is enabled for
            // the first frame and disables itself is a button that lies for a
            // frame; unknown holds it shut instead.
            return "Checking notification permission"
        default:
            return nil
        }
    }

    // MARK: Row primitives

    private func section<Content: View>(
        _ title: String, @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: CC.space.xs) {
            // Flush — see `capabilitySection`. This helper draws LINK, EVENT
            // STREAM and FLEET, so the doubled inset was three of the eleven.
            CCSectionHeader(title)
            CCCard(padding: 0) {
                VStack(spacing: 0, content: content)
            }
        }
    }

    /// A daemon sentence, wrapped rather than squeezed into a value column.
    ///
    /// A `CCFactRow` with a `detail` body: the daemon's words are verbatim and
    /// monospace, never paraphrased, and they get a whole line rather than a
    /// right-aligned column that would truncate them.
    private func noteRow(_ label: String, text: String, age: String?) -> some View {
        // Named rather than trailing: `value` and `detail` are both single
        // closures, so a bare trailing closure cannot say which slot it is.
        CCFactRow(
            label, age: age, separator: false,
            detail: { CCMonoBlock(text, tone: .danger, isSmall: true) })
    }

    /// **Words, not check/x glyphs** — a glyph makes the reader translate; a
    /// word does not.
    private func capabilityRow(_ title: String, _ enabled: Bool, separator: Bool = true)
        -> some View
    {
        CCFactRow(
            title, separator: separator,
            accessibilityValueText: enabled ? "yes" : "no",
            value: {
                CCBadge(
                    enabled ? "Yes" : "No", tone: enabled ? .success : .neutral,
                    accessibilityText: enabled ? "available" : "not available")
            })
    }
}



