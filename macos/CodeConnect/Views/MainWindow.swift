import CodeConnectKit
import SwiftUI

/// The main window: the run list (`FleetList`) down its leading side, and the run open beside it, or with none open the
/// start form (`StartPane`); or Settings in their place; before any computer is paired, what to do first in the list's
/// place. A run is started from the start form: the list head's + and File > New Session (⌘N) leave Settings, close the
/// open run and give the form the keyboard. A computer is added from a sheet: the list head's computer menu and File >
/// Add Computer (⇧⌘N); an iPhone from File > Add iPhone.
struct MainWindow: View {
    @Environment(Machines.self) private var machines
    @Environment(Setup.self) private var setup
    /// The one "…" menu a row of the list opens, drawn over the whole window.
    @State private var rowMenu = RowMenu()
    @State private var adding: AddKind?
    /// The window's start of an agent, the app's, so a closed window opens on the same start.
    let startDraft: StartDraft
    /// The address Add a computer starts with, when a refused computer asked to pair again.
    @State private var repairing: String?
    /// The list's layout, what it is narrowed to, and the session open beside it: the app's, so a closed window opens
    /// on them again.
    @Binding var layout: ListLayout
    /// The computer the list is narrowed to, if any.
    @Binding var filter: FleetFilter?
    /// The run open beside the list, by its key; none, and the list fills the window.
    @Binding var opened: String?
    /// What the File menu asked to add while the window was closed: the window opens its sheet on it.
    @Binding var pendingAdd: AddKind?
    /// Settings, in the panes' place, and its section; nil, and the window shows the agents.
    @Binding var settings: SettingsSection?
    /// The runs whose changes panel is open: each run keeps its own, opened or closed, as it was left.
    @State private var changesOpen: Set<String> = []
    /// The open run's changes panel stands in its conversation's place (`ChangesInPlace`): Esc gives the conversation
    /// back first.
    @State private var changesInPlace = false
    /// Whether the open run's composer is using Esc: its commands list is open or its field has focus.
    @FocusedValue(\.composerHoldsEscape) private var composerHoldsEscape
    /// Whether an inline Settings sub-view (such as the Theme Editor) or text field holds Esc before closing Settings.
    @FocusedValue(\.settingsHoldsEscape) private var settingsHoldsEscape
    /// True while Settings › Appearance has the inline Theme Editor open; lets SettingsList route through its discard guard.
    @State private var appearanceEditorActive = false
    @State private var pendingSettingsNavigation: SettingsNavigationTarget?
    /// Raised by Return in the run list: the open run's reply box takes the cursor.
    @State private var replyFocus = 0
    @Environment(ConfirmationQueue.self) private var asks
    /// The window's height, from which the room for a sheet is worked out.
    @State private var height: CGFloat = 0
    /// The app's updater: while the list is hidden, its card waiting in the list's foot dots the list's toggle.
    @Environment(\.updates) private var updates
    @AppStorage(Panes.listHidden) private var listHidden = false
    @AppStorage(Panes.runHidden) private var runHidden = false

    init(
        layout: Binding<ListLayout>, filter: Binding<FleetFilter?>, opened: Binding<String?>, pendingAdd: Binding<AddKind?>,
        settings: Binding<SettingsSection?>, startDraft: StartDraft
    ) {
        _settings = settings
        self.startDraft = startDraft
        _layout = layout
        _filter = filter
        _opened = opened
        _pendingAdd = pendingAdd
        #if DEBUG
            _adding = State(
                initialValue: RenderWindow.opensOnIPhone
                    ? .iPhone : RenderWindow.opensOnAgent ? .agent : RenderWindow.opensAddComputer ? .computer : nil)
        #endif
    }

    var body: some View {
        HStack(spacing: 0) {
            if machines.showsFleet {
                let open = opened.flatMap { key in machines.fleet.first { $0.id == key } }
                let model = open.flatMap { machines.model(forSession: $0.id) }
                let showsRun = model != nil && !runHidden
                // The list hides only beside a run that shows: the window is never left empty.
                let showsList = !listHidden || !showsRun
                // With no run open, the start form is beside the list.
                let showsStart = open == nil
                if showsList {
                    // Its computer menu opens over the pane beside it.
                    let besideAPane = showsRun || showsStart
                    runList(besideAPane: besideAPane).zIndex(1)
                    if besideAPane { sidebarRule.background(Theme.sidebar) }
                }
                if let open, let model, showsRun {
                    SessionPane(row: open, model: model, changesOpen: changesOpen(of: open.id))
                        .id(open.id)
                        .environment(\.replyFocusRequest, replyFocus)
                        .environment(\.openSession, OpenSession { opened = $0 })
                        .environment(
                            \.startsNewSession,
                            StartsNewSession { choice, computer in
                                startDraft.computerID = computer
                                startDraft.chooseFolder(SessionList.home(open), on: computer)
                                startDraft.edit(on: computer) { $0.model = choice }
                                opened = nil
                            }
                        )
                        .environment(\.headerClearance, clearance(first: !showsList, inset: Theme.mainCardInset))
                        .mainCard()
                } else if showsStart {
                    StartPane(draft: startDraft, addComputer: { adding = .computer }, started: started)
                }
            } else {
                EmptyFleet(adding: $adding)
            }
        }
        .onPreferenceChange(ChangesInPlace.self) { changesInPlace = $0 }
        // Settings is drawn over the agents, which stay as they were left (a draft, where a conversation was read, what
        // was open), hidden and out of reach, for the back row and Esc to return to.
        .opacity(settings == nil ? 1 : 0)
        .disabled(settings != nil)
        .accessibilityHidden(settings != nil)
        .overlay {
            if let section = settings {
                HStack(spacing: 0) {
                    SettingsList(
                        section: Binding(
                            get: { section },
                            set: { next in
                                guard next != section else { return }
                                if section == .appearance && appearanceEditorActive {
                                    pendingSettingsNavigation = .section(next)
                                } else {
                                    settings = next
                                }
                            }
                        )
                    ) {
                        if section == .appearance && appearanceEditorActive {
                            pendingSettingsNavigation = .close
                        } else {
                            settings = nil
                        }
                    }
                    .frame(width: Theme.size(256))
                    .overlay(alignment: .trailing) { sidebarRule }
                    SettingsPage(
                        section: section,
                        add: { adding = .computer },
                        pairAgain: pairAgain,
                        appearanceEditorActive: $appearanceEditorActive,
                        pendingNavigation: $pendingSettingsNavigation,
                        onNavigate: { target in
                            appearanceEditorActive = false
                            switch target {
                            case .section(let next): settings = next
                            case .close: settings = nil
                            }
                        }
                    )
                    .mainCard()
                }
                .background(Theme.window)
            }
        }
        // The list's toggle at the end of the list's title row, or, with the list hidden, beside the window's buttons;
        // the list hides only while a run is open, never from Settings. The run hides from the View menu alone: its top
        // right is the changes panel's toggle.
        .overlay(alignment: .topLeading) {
            let hidden = settings == nil && listHidden && runIsOpen
            ListToggle(title: listHidden ? "Show List" : "Hide List", dot: hidden && updates?.card?.waits == true) {
                listHidden.toggle()
                if listHidden { runHidden = false }
            }
            .disabled(!runIsOpen || settings != nil)
            .padding(.leading, hidden ? Theme.size(84) : FleetList.width - Theme.size(13.5) - Theme.size(28))
            .padding(.top, (Theme.titleRowHeight - Theme.size(28)) / 2)
        }
        .focusedSceneValue(\.runIsOpen, runIsOpen)
        .focusedSceneValue(\.settingsShown, settings != nil)
        // Restart hands the new copy the open session and every unsent reply.
        .onAppear {
            updates?.handoff = { [machines, $opened] in
                let replies = machines.fleet.reduce(into: [String: String]()) { replies, row in
                    if let reply = machines.model(forSession: row.id)?.drafts(for: row.id)?.reply, !reply.isEmpty {
                        replies[row.id] = reply
                    }
                }
                return UpdateHandoff(opened: $opened.wrappedValue, replies: replies)
            }
        }
        // While an ask or a sheet covers the window, Settings waits for it.
        .focusedSceneValue(\.windowCovered, asks.isAsking || adding != nil || setup.shown)
        .background(Theme.window)
        .ignoresSafeArea()
        .onGeometryChange(for: CGFloat.self) {
            $0.size.height + $0.safeAreaInsets.top + $0.safeAreaInsets.bottom
        } action: {
            height = $0
        }
        .toolbar(removing: .title)
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .background(
            WindowChrome(
                background: Theme.palette.windowColor,
                forcedAppearance: AppearanceStore.shared.keepsAppAppearanceSystem
                    && (AppearanceStore.shared.activeIsDark != AppearanceStore.shared.systemIsDark || AppearanceStore.shared.effectiveIncreasedContrast)
                    ? Theme.appearanceName(
                        isDark: AppearanceStore.shared.activeIsDark,
                        increasedContrast: AppearanceStore.shared.effectiveIncreasedContrast)
                    : (AppearanceStore.shared.effectiveIncreasedContrast
                        ? Theme.appearanceName(isDark: AppearanceStore.shared.activeIsDark, increasedContrast: true)
                        : nil)
            )
        )
        .rowMenuHost(rowMenu)
        // Whether the agents are on screen, for what they do only while seen (`agentsShown`): outside the row menu's
        // host, which closes with every other panel.
        .environment(\.agentsShown, settings == nil)
        .focusedSceneValue(\.adding, $adding)
        // New Session is the start form in the main area: Settings and the open run close, and the form takes the
        // keyboard. Before any computer is added there is no form: New Session adds a computer first.
        .onChange(of: adding, initial: true) { _, kind in
            guard kind == .agent else { return }
            guard machines.showsFleet else {
                adding = .computer
                return
            }
            adding = nil
            if settings == .appearance && appearanceEditorActive {
                pendingSettingsNavigation = .close
                return
            }
            settings = nil
            opened = nil
            startDraft.requestKeyboard()
        }
        .onChange(of: pendingAdd != nil, initial: true) {
            guard let pendingAdd else { return }
            adding = pendingAdd
            self.pendingAdd = nil
        }
        // Until every computer has caught up, or been waited out, the list says it is connecting.
        .task { await machines.waitOutLaunch() }
        .onChange(of: opened) {
            if opened != nil { settings = nil }
            // A run opened shows, even with its pane hidden; with none open, the list shows again.
            if opened != nil { runHidden = false } else { listHidden = false }
            // The start's own run, opened from the list as it launches: the start is done, so New Session shows a fresh
            // form rather than the start's progress opening it again.
            // The form reconciles withdrawn starts with the current draft when it returns.
            if let opened, let sent = startDraft.sent, !sent.withdrawn,
                case .started(let uid, _)? = machines.models.lazy.compactMap({ $0.starter.starts[sent.requestID] }).first?.outcome,
                uid == opened
            {
                startDraft.didOpen()
            }
        }
        // A computer removed, here or from Settings: the list lets go of its narrowing to it and of its run, which
        // has left the list with it.
        .onChange(of: machines.models.compactMap(\.machineID)) { before, after in
            let removed = Set(before).subtracting(after)
            guard !removed.isEmpty else { return }
            if case .computer(let id) = filter, removed.contains(id) { filter = nil }
            if let opened, !machines.fleet.contains(where: { $0.id == opened }) { self.opened = nil }
        }
        // Esc closes the open run, or first gives its conversation back where its changes stand in its place; a sheet's own
        // Esc is its Cancel, and an ask's its safe answer. Not while the composer or a field of the changes is using it:
        // Esc closes its list, or leaves its field, first. Nor while the run's shell has the keyboard: there Esc is the
        // program's (an editor's own), and a window shortcut would take it before the shell saw it.
        .background {
            // Esc in Settings goes back to the agents, unless an ask, sheet, or inline editor/field holds it.
            if settings != nil, adding == nil, !asks.isAsking, settingsHoldsEscape != true {
                Button("Back") { settings = nil }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("settings.close")
                    .opacity(0)
                    .allowsHitTesting(false)
            } else if let opened, changesInPlace, adding == nil, composerHoldsEscape != true, !Shells.shared.holdsKeys,
                !asks.isAsking
            {
                Button("Conversation") { changesOpen.remove(opened) }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("session.changes.close")
                    .opacity(0)
                    .allowsHitTesting(false)
            } else if opened != nil, adding == nil, composerHoldsEscape != true, !Shells.shared.holdsKeys,
                !asks.isAsking
            {
                Button("Close") { opened = nil }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("session.close")
                    .opacity(0)
                    .allowsHitTesting(false)
            }
        }
        #if DEBUG
            .task {
                guard let after = RenderWindow.settingsAfter else { return }
                try? await Task.sleep(for: .seconds(after))
                settings = .general
            }
            .task {
                guard RenderWindow.resizeAfter > 0 else { return }
                try? await Task.sleep(for: .seconds(RenderWindow.resizeAfter))
                guard let window = NSApp.windows.first(where: \.canBecomeMain) else { return }
                var frame = window.frame
                frame.size.width += 40
                window.setFrame(frame, display: true)
            }
            .task {
                // A test launch's fleet is in place a moment after the window is.
                try? await Task.sleep(for: .seconds(1))
                if let name = RenderWindow.filter {
                    filter = machines.models.first { $0.machineName == name }?.machineID.map { .computer($0) }
                }
            }
        #endif
        .sheet(item: $adding, onDismiss: { repairing = nil }) { _ in
            ThemeRoot(content: AddSheet(address: $repairing))
                .environment(AppearanceStore.shared)
                .preferredColorScheme(AppearanceStore.shared.preferredColorScheme)
                // A sheet stands in the middle of the window: clear of the 52-point header above it, so as far from the
                // bottom edge.
                .environment(\.sheetRoom, height - 2 * Theme.titleRowHeight)
                #if DEBUG
                    .renderLook()
                #endif
        }
    }

    /// The session just started is open, in the list of every session, unfiltered.
    private func started(_ run: String) {
        startDraft.didOpen()
        layout.search = nil
        filter = nil
        opened = run
    }

    /// Whether a run's changes panel is open.
    private func changesOpen(of run: String) -> Binding<Bool> {
        Binding(
            get: { changesOpen.contains(run) },
            set: { if $0 { changesOpen.insert(run) } else { changesOpen.remove(run) } })
    }

    private var sidebarRule: some View {
        Theme.hairline.frame(width: 1).allowsHitTesting(false)
    }

    /// The run list: beside an open run, or the start form, the grid's 256; alone, it fills the window. The arrows open
    /// a run; Return then puts the cursor in its reply box, which is there only while the run's changes don't stand in
    /// its place. Only a plain Return: ⌘↩ is the open run's own (a card's Allow).
    private func runList(besideAPane: Bool) -> some View {
        FleetList(
            layout: $layout, filter: $filter, opened: $opened, newRun: { adding = .agent },
            newSessionIn: { machine, folder in
                if let machine {
                    startDraft.computerID = machine
                    startDraft.chooseFolder(folder, on: machine)
                }
                adding = .agent
            },
            addComputer: { adding = .computer }, openSettings: { settings = .general }
        )
        .frame(width: besideAPane ? FleetList.width : nil)
        .environment(\.headerClearance, clearance(first: true))
        .onKeyPress(keys: [.return]) { press in
            // Not while a field in the list has the keyboard (search's): its Return is its own.
            guard press.modifiers.isEmpty, opened != nil, !changesInPlace, composerHoldsEscape != true else {
                return .ignored
            }
            replyFocus += 1
            return .handled
        }
    }

    /// A refused computer paired again: the Add Computer sheet, its address already in the code form.
    private func pairAgain(_ address: String) {
        repairing = address
        adding = .computer
    }
}

extension MainWindow {
    /// A run is open beside the list, whether or not its pane shows.
    fileprivate var runIsOpen: Bool {
        opened.flatMap { key in machines.fleet.first { $0.id == key } }.flatMap { machines.model(forSession: $0.id) } != nil
    }

    /// Where a pane's header keeps clear of the window's own controls: its text and controls start 16 pt after the
    /// list's toggle beside the window's buttons (which ends 112 pt in) when the pane comes first. Only the header band
    /// moves; the pane's content keeps its own inset, under the hairline that closes the band. `inset`: how far in from
    /// the window the pane's own edge stands (the main card's).
    fileprivate func clearance(first: Bool, inset: CGFloat = 0) -> EdgeInsets {
        EdgeInsets(top: 0, leading: first ? Theme.size(128) - inset : 0, bottom: 0, trailing: 0)
    }
}

extension FocusedValues {
    /// What the main window is adding: the File menu's New Session opens its start form; Add Computer and Add iPhone its
    /// sheet.
    @Entry var adding: Binding<AddKind?>?
}

/// File > New Session (⌘N), Add Computer (⇧⌘N) and Add iPhone, in place of New Window: the app has one window,
/// and these open its start form or its sheet, opening the window first when it is closed or behind another.
/// Unavailable while its sheet is open.
struct AddCommands: Commands {
    @FocusedValue(\.adding) private var adding
    @Environment(\.openWindow) private var openWindow
    @Binding var pending: AddKind?

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Group {
                Button("New Session") { add(.agent) }
                    .keyboardShortcut("n", modifiers: .command)
                Button("Add Computer") { add(.computer) }
                    .keyboardShortcut("n", modifiers: [.command, .shift])
                Button("Add iPhone") { add(.iPhone) }
            }
            .disabled(adding?.wrappedValue != nil)
        }
    }

    private func add(_ kind: AddKind) {
        if let adding {
            adding.wrappedValue = kind
        } else {
            pending = kind
            openWindow(id: "main")
        }
    }
}

/// What the list shows before there is anything in it: what CodeConnect needs, and the way to
/// give it.
private struct EmptyFleet: View {
    @Binding var adding: AddKind?

    var body: some View {
        VStack(spacing: 0) {
            // The header band, empty: the window's buttons and the list's toggle stand in it.
            Color.clear.frame(height: Theme.size(52))
            Rectangle().fill(Theme.hairline).frame(height: 1)

            VStack(spacing: Theme.size(12)) {
                Image(systemName: "desktopcomputer")
                    .font(.system(size: Theme.size(30), weight: .light))
                    .foregroundStyle(Theme.text3)
                    .padding(.bottom, Theme.size(4))
                    .accessibilityHidden(true)
                Text(FleetWords.noComputersYet).font(Theme.ui(15, .semibold)).foregroundStyle(Theme.text)
                Text(
                    "Add the Mac or Linux computer your agents run on. Its sessions appear here, with what needs you marked."
                )
                .font(Theme.ui(12.5))
                .foregroundStyle(Theme.text2)
                .multilineTextAlignment(.center)
                .lineSpacing(Theme.size(3))
                .frame(maxWidth: Theme.size(380))
                ActionButton(title: AddKind.computer.title, key: AddKind.computer.shortcut, prominent: true, id: "empty.addComputer") {
                    adding = .computer
                }
                .padding(.top, Theme.size(6))
            }
            // A container: flat under the window, the hidden image above was still read by VoiceOver.
            .accessibilityElement(children: .contain)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Theme.window)
    }
}

/// A button with its key on a cap, where one reaches it: white and solid for the one thing to do, a faint white
/// for the rest.
struct ActionButton: View {
    let title: String
    let key: String?
    let prominent: Bool
    /// Acts and cannot be taken back: the plain face with its words in red, as every destructive button on the Mac is
    /// drawn. Never prominent, never Return.
    var destructive = false
    /// A title the button is as wide as, too: a button whose word changes (Trust, Don't Trust) keeps one width.
    var sizedFor: String? = nil
    /// The small face, for a band's own row (a panel's tabs): 22 pt tall, 11.5 pt words.
    var small = false
    var usesTitleStyle = true
    /// What a driver finds it by.
    let id: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: Theme.size(7)) {
                ZStack {
                    if let sizedFor { Text(sizedFor.titleStyle).font(Theme.ui(small ? 11.5 : 12.5, .medium)).hidden() }
                    Text(usesTitleStyle ? title.titleStyle : title).font(Theme.ui(small ? 11.5 : 12.5, .medium))
                }
                if let key { KeyCap(key, onLight: prominent) }
            }
            .foregroundStyle(prominent ? Theme.onProminent : destructive ? Theme.red : Theme.text)
            .padding(.horizontal, Theme.size(small ? 9 : 11))
            .frame(height: small ? Theme.size(22) : Theme.size(26))
            .background(prominent ? Theme.prominentFill : Theme.buttonFill, in: RoundedRectangle(cornerRadius: Theme.size(6)))
            .overlay(RoundedRectangle(cornerRadius: Theme.size(6)).strokeBorder(prominent ? Color.clear : Theme.buttonBorder))
        }
        // The faint face shows the hover's fill through it; the white one, opaque, lightens instead.
        .buttonStyle(.hover(over: prominent, id: id))
        .accessibilityIdentifier(id)
    }
}
