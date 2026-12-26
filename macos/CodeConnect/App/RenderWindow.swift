#if DEBUG
    import AppKit
    import CodeConnectKit
    import ScreenCaptureKit
    import SwiftUI

    /// The render harness, inside the app: launched with `-CC_RENDER_WINDOW <png-path>`, the app
    /// photographs its own window, title bar included, into that PNG once the screen is `ready`,
    /// then quits. `-CC_RENDER_WINDOW_SIZE <width>x<height>` sets the window's content size first.
    /// `-CC_RENDER_PAIR "<address> <code>"` submits that pairing at launch, as typed into the form,
    /// and the screen is ready once the computer has answered. An attached sheet is in the photograph
    /// where it sits, composed by the window server with the window.
    ///
    /// Launch it with `open -g` and never activate it: the window is placed at the back of the
    /// window stack before it becomes visible, so it takes no focus and never covers anything. It
    /// is photographed by the window server (ScreenCaptureKit, the app's own windows, which needs
    /// no permission), so materials such as the sidebar's glass are drawn as they really are.
    /// Controls draw as in the key window (`renderLook()`); the window's own buttons and title,
    /// which follow whether the app is really active, draw as in an inactive one.
    struct RenderWindow: NSViewRepresentable {
        var ready = true
        /// Whether the photograph has a sheet in it: Add, or the setup checklist.
        var showsSheet = false

        /// True when this launch is taking a render.
        static var isRendering: Bool { UserDefaults.standard.string(forKey: "CC_RENDER_WINDOW") != nil }

        /// Whether the app was ever the active one during this render. A render must never take
        /// focus: the app cannot be activated (`keepInactive`), and the render says if it was.
        @MainActor private(set) static var everActive = false

        /// Called before any window exists: a render's app can never become the active one, and
        /// any moment it was is recorded.
        @MainActor static func keepInactive() {
            guard isRendering else { return }
            NSApp.setActivationPolicy(.prohibited)
            NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
            ) { _ in
                MainActor.assumeIsolated { everActive = true }
            }
        }

        /// `-CC_ADD_COMPUTER YES`: the window opens its Add-a-computer sheet at launch. A render waits
        /// for that sheet, and for the one `-CC_RENDER_PAIR` opens.
        static var opensAddComputer: Bool {
            UserDefaults.standard.bool(forKey: "CC_ADD_COMPUTER") || opensOnIPhone || pairing != nil
        }

        /// `-CC_ADD_IPHONE YES`: the same sheet, on its iPhone side.
        static var opensOnIPhone: Bool { UserDefaults.standard.bool(forKey: "CC_ADD_IPHONE") }

        /// `-CC_ADD_AGENT YES`: New Session at launch: the start form, its first message given the keyboard.
        static var opensOnAgent: Bool { UserDefaults.standard.bool(forKey: "CC_ADD_AGENT") }

        /// `-CC_RESIZE_AFTER <seconds>`: that long after launch, the main window grows 40 pt wider, as a person
        /// dragging its edge does (an open panel closes).
        static var resizeAfter: Double { UserDefaults.standard.double(forKey: "CC_RESIZE_AFTER") }
        /// `-CC_FOLDER_PANEL YES`: the start form opens with its folder panel open.
        static var opensFolderPanel: Bool { UserDefaults.standard.bool(forKey: "CC_FOLDER_PANEL") }
        /// `-CC_START_MESSAGE <words>`: the start form's first message, typed.
        static var startMessage: String? { UserDefaults.standard.string(forKey: "CC_START_MESSAGE") }
        /// `-CC_START_SEND YES`: the start form presses Start once it can (with `-CC_START_OUTCOME` for its answer).
        static var startSends: Bool { UserDefaults.standard.bool(forKey: "CC_START_SEND") }

        /// `-CC_RENDER_FOLDER <folder>`: Start an agent chooses that recent folder once listed, and starts nothing.
        static var chosenFolder: String? { UserDefaults.standard.string(forKey: "CC_RENDER_FOLDER") }
        /// `-CC_PICK_FOLDER <path>`: Start an agent's Choose a folder takes that path in place of the folder panel, a
        /// window a test launch never opens.
        static var pickedFolder: String? { UserDefaults.standard.string(forKey: "CC_PICK_FOLDER") }
        /// `-CC_MODEL_MENU YES`: Start an agent opens with its model menu open.
        static var opensModelMenu: Bool { UserDefaults.standard.bool(forKey: "CC_MODEL_MENU") }
        /// `-CC_SESSION_MODEL_MENU YES`: a Claude Code or Codex run's reply box opens its model picker.
        static var opensSessionModelMenu: Bool { UserDefaults.standard.bool(forKey: "CC_SESSION_MODEL_MENU") }
        /// `-CC_MODE_MENU YES`: Start an agent opens with its permission mode menu open.
        static var opensModeMenu: Bool { UserDefaults.standard.bool(forKey: "CC_MODE_MENU") }
        /// `-CC_SESSION_MODE_MENU YES`: a run's reply box opens its permission mode menu.
        static var opensSessionModeMenu: Bool { UserDefaults.standard.bool(forKey: "CC_SESSION_MODE_MENU") }
        /// `-CC_SESSION_MODE_SWITCH <mode>`: a run's reply box has that permission mode chosen and confirmed once the render has sized its window.
        static var switchesSessionMode: String? { UserDefaults.standard.string(forKey: "CC_SESSION_MODE_SWITCH") }
        /// `-CC_PICKER_QUERY <words>`: the model picker opens with these words typed in its search.
        static var pickerQuery: String? { UserDefaults.standard.string(forKey: "CC_PICKER_QUERY") }
        /// `-CC_PICKER_PROVIDER <agent>`: the model picker opens with that agent chosen on its rail.
        static var pickerProvider: StartAgent? {
            UserDefaults.standard.string(forKey: "CC_PICKER_PROVIDER").flatMap(StartAgent.init(rawValue:))
        }
        /// `-CC_COMPUTER_PICKER YES`: Start an agent opens with its Computer picker open (two computers: `-CC_FIXTURE_SECOND_MACHINE`).
        static var opensComputerPicker: Bool { UserDefaults.standard.bool(forKey: "CC_COMPUTER_PICKER") }
        /// `-CC_BRANCH_MENU YES`: the start form's Branch menu open.
        static var opensBranchMenu: Bool { UserDefaults.standard.bool(forKey: "CC_BRANCH_MENU") }
        /// `-CC_BRANCH_LIST YES`: the branch menu opens on "From a branch"'s list of branches.
        static var opensBranchList: Bool { UserDefaults.standard.bool(forKey: "CC_BRANCH_LIST") }
        /// `-CC_BROWSE <path>`: the start form opens browsing that folder of a computer that is not this Mac; `~` is
        /// its home. `-CC_BROWSE_HIDDEN YES` shows hidden folders, `-CC_BROWSE_UNASKED YES` with fixtures leaves the
        /// listing unanswered (the Kit's `listFolder`), so the form stays on reading it, and `-CC_NEW_FOLDER <name>` opens
        /// New Folder's card with that name typed (`-CC_NEW_FOLDER ""` for none).
        static var browsed: String? { UserDefaults.standard.string(forKey: "CC_BROWSE") }
        static var browsesHidden: Bool { UserDefaults.standard.bool(forKey: "CC_BROWSE_HIDDEN") }
        static var browseUnasked: Bool { UserDefaults.standard.bool(forKey: "CC_BROWSE_UNASKED") }
        static var newFolderName: String? { UserDefaults.standard.string(forKey: "CC_NEW_FOLDER") }
        /// `-CC_BRANCH_PLACE <branch>`: the start form's place, the repository's worktree on that branch.
        /// `-CC_BRANCH_NAME <name>`: a new worktree being named, as typed.
        static func branch(in git: StartGit?, place: inout StartPlace?, newName: inout String?) {
            let defaults = UserDefaults.standard
            if let branch = defaults.string(forKey: "CC_BRANCH_PLACE"),
                let checkout = git?.others(than: "").first(where: { $0.branch == branch })
            {
                place = .existing(checkout)
            }
            if let name = defaults.string(forKey: "CC_BRANCH_NAME") { newName = name }
        }
        /// `-CC_TOOL_INPUT YES`: a Claude card opens its "Full tool input".
        static var opensToolInput: Bool { UserDefaults.standard.bool(forKey: "CC_TOOL_INPUT") }
        /// `-CC_FIELD_UNFOCUSED YES`: an opened run's reply field is not given the keyboard, as when the run is opened
        /// by a click on its row; a request then holds the reply box's place.
        static var leavesFieldUnfocused: Bool { UserDefaults.standard.bool(forKey: "CC_FIELD_UNFOCUSED") }
        /// `-CC_RUN_MENU <session uid>`: that run's "…", once shown (`-CC_HOVER fleet.row.<uid>`), opens its menu a
        /// moment later, as a click does; the open menu's frame, its control's and the window's are printed once
        /// (`panel: …; control: …; window: …`).
        static var openRunMenu: String? { UserDefaults.standard.string(forKey: "CC_RUN_MENU") }
        /// `-CC_COMPUTER_ROW_MENU <machine id>`: that computer's ⋯ menu in Settings › Computers opens a moment after launch.
        static var openComputerMenu: String? { UserDefaults.standard.string(forKey: "CC_COMPUTER_ROW_MENU") }

        /// `-CC_SANDBOX_ROW_MENU <id>`: Settings › Integrations opens the ⋯ menu whose control has that accessibility id
        /// (`settings.sandboxes.<provider>.more`).
        static var openSandboxMenu: String? { UserDefaults.standard.string(forKey: "CC_SANDBOX_ROW_MENU") }

        /// `-CC_ACCOUNT_ROW_MENU <id>`: Settings › Accounts opens the ⋯ menu whose control has that accessibility id
        /// (`settings.accounts.<agent>.<account>.more`).
        static var openAccountMenu: String? { UserDefaults.standard.string(forKey: "CC_ACCOUNT_ROW_MENU") }
        /// `-CC_LIST_END YES`: the run list opens scrolled to its end.
        static var listAtEnd: Bool { UserDefaults.standard.bool(forKey: "CC_LIST_END") }
        /// `-CC_CONFIRM remove|removeNote|clear|mode|handoff|computer|device|batch|batchRun`: that ask or notice is up at launch,
        /// about the first run listed, the open run (`-CC_OPEN`), the last computer, or the first device Settings lists.
        static var confirmComputer: String? { UserDefaults.standard.string(forKey: "CC_CONFIRM_COMPUTER") }
        static var confirm: String? { UserDefaults.standard.string(forKey: "CC_CONFIRM") }
        /// `-CC_SELECT all|<n>`: the list opens choosing, with all or the first `n` removable sessions shown chosen; with
        /// `-CC_CONFIRM batch` the one ask for them is up, with `-CC_CONFIRM batchRun` they are removed at once.
        static var select: Int?? {
            guard let value = UserDefaults.standard.string(forKey: "CC_SELECT") else { return nil }
            return .some(Int(value))
        }
        /// `-CC_COMPUTER_MENU YES`: the list head's computer menu ("All ▾") opens a moment after launch, as a click
        /// opens it.
        static var opensComputerMenu: Bool { UserDefaults.standard.bool(forKey: "CC_COMPUTER_MENU") }

        /// `-CC_SETTINGS YES`: the window opens on Settings, photographed once its section has what it shows:
        /// Computers, or the section `-CC_SETTINGS_TAB general|appearance|integrations|computers|folders|accounts` names.
        /// `-CC_SETTINGS_AFTER <seconds>`: the window turns to Settings that long after launch, over whatever opened
        /// meanwhile (the computer menu by `-CC_COMPUTER_MENU`).
        static var settingsAfter: Double? {
            UserDefaults.standard.object(forKey: "CC_SETTINGS_AFTER") == nil
                ? nil : UserDefaults.standard.double(forKey: "CC_SETTINGS_AFTER")
        }

        /// `-CC_THEME_EDITOR YES`: opens the Appearance Theme Editor immediately for visual verification renders.
        static var opensThemeEditor: Bool { UserDefaults.standard.bool(forKey: "CC_THEME_EDITOR") }
        static var opensThemeEditorAdvanced: Bool { UserDefaults.standard.bool(forKey: "CC_THEME_EDITOR_ADVANCED") }
        static var forcesLowContrastDemo: Bool { UserDefaults.standard.bool(forKey: "CC_LOW_CONTRAST_DEMO") }
        static var opensStartPreview: Bool { UserDefaults.standard.bool(forKey: "CC_START_PREVIEW") }
        /// `-CC_SCROLL_END YES`: Settings › Appearance opens scrolled to its end, for a render of its lower half.
        static var scrollsToEnd: Bool { UserDefaults.standard.bool(forKey: "CC_SCROLL_END") }

        static var settingsSection: SettingsSection? {
            let named = UserDefaults.standard.string(forKey: "CC_SETTINGS_TAB").flatMap(SettingsSection.init(rawValue:))
            guard UserDefaults.standard.bool(forKey: "CC_SETTINGS") || devices != nil || folders != nil || named != nil
            else { return nil }
            return named ?? (folders != nil ? .folders : .computers)
        }

        /// `-CC_FOLDERS <folders>`: the `folder_trust` frame's `folders` per computer id, or one list for all computers, read from
        /// the arguments as given; Settings opens on Folders.
        static var folders: [String: [FolderAnswer]]? {
            let arguments = ProcessInfo.processInfo.arguments
            guard let flag = arguments.firstIndex(of: "-CC_FOLDERS"), flag + 1 < arguments.count else { return nil }
            let data = Data(arguments[flag + 1].utf8)
            let decoder = JSONDecoder()
            if let lists = try? decoder.decode([String: [FolderAnswer]].self, from: data) { return lists }
            return (try? decoder.decode([FolderAnswer].self, from: data)).map { ["": $0] }
        }

        /// `-CC_SETUP_ROWS "service=missing:<sentence>;claude=ready:Ready;codex=checking;antigravity=…;path=missing:<sentence>"`: the
        /// checklist opens with these answers, settled, and runs nothing.
        static var setupRows: [String: Setup.Row]? {
            guard let text = UserDefaults.standard.string(forKey: "CC_SETUP_ROWS") else { return nil }
            var rows: [String: Setup.Row] = [:]
            for entry in text.split(separator: ";") {
                let parts = entry.split(separator: "=", maxSplits: 1).map(String.init)
                guard parts.count == 2 else { continue }
                let state = parts[1].split(separator: ":", maxSplits: 1).map(String.init)
                let sentence = state.count == 2 ? state[1] : ""
                rows[parts[0]] =
                    switch state[0] {
                    case "ready": .ready(sentence)
                    case "missing": .missing(sentence)
                    default: .checking
                    }
            }
            return rows
        }

        /// `-CC_DEVICES <frame>`: the `devices` frame this Mac's daemon is taken to answer (a recorded one, from
        /// fixtures/wire/devices.json), read from the arguments as given; Settings opens on Computers.
        /// `-CC_DEVICES_ASK block|allow`: with the first allowed or blocked entry's question open.
        static var devices: [PairedDevice]? {
            let arguments = ProcessInfo.processInfo.arguments
            guard let flag = arguments.firstIndex(of: "-CC_DEVICES"), flag + 1 < arguments.count,
                case .devices(let devices)? = try? JSONDecoder().decode(DeviceReply.self, from: Data(arguments[flag + 1].utf8))
            else { return nil }
            return devices
        }
        static var devicesAsk: String? { UserDefaults.standard.string(forKey: "CC_DEVICES_ASK") }

        /// `-CC_PEERS <frame>`: the `peers` frame this Mac's daemon is taken to have sent last (a recorded one,
        /// from fixtures/wire/peers.json), in place of the one it sends. Read from the arguments as given.
        static var peers: PeerDirectory? {
            let arguments = ProcessInfo.processInfo.arguments
            guard let flag = arguments.firstIndex(of: "-CC_PEERS"), flag + 1 < arguments.count else { return nil }
            return try? JSONDecoder().decode(PeerDirectory.self, from: Data(arguments[flag + 1].utf8))
        }

        /// `-CC_LOOPBACK YES`: this Mac's daemon is taken to answer devices only at loopback, as before Tailscale:
        /// the Tailscale note reads it so, and Add an iPhone has no code an iPhone could reach.
        static var onLoopback: Bool { UserDefaults.standard.bool(forKey: "CC_LOOPBACK") }
        static var pairHost: String { UserDefaults.standard.string(forKey: "CC_PAIR_HOST") ?? "100.64.0.1" }

        /// `-CC_PAIR_CODE <code>`: Add an iPhone shows this code at a tailnet address, in place of one from the daemon.
        static var pairCode: String? { UserDefaults.standard.string(forKey: "CC_PAIR_CODE") }

        /// `-CC_TAILSCALE_APP YES`: this Mac is taken to have the Tailscale app (at a path never opened); without
        /// it, a render has none.
        static var tailscaleApp: URL? {
            UserDefaults.standard.bool(forKey: "CC_TAILSCALE_APP") ? URL(fileURLWithPath: "/Applications/Tailscale.app") : nil
        }

        /// `-CC_MACHINE_STATS <frame>`: the `machine_stats` frame every computer is taken to have answered last (one
        /// serialised by ccd), in place of its own; a row still shows it only while its link is live. Read from the
        /// arguments as given.
        static var machineStats: MachineStats? {
            let arguments = ProcessInfo.processInfo.arguments
            guard let flag = arguments.firstIndex(of: "-CC_MACHINE_STATS"), flag + 1 < arguments.count else { return nil }
            return try? JSONDecoder().decode(MachineStats.self, from: Data(arguments[flag + 1].utf8))
        }

        /// The list as a launch opens it: a render's from its flags, with nothing pinned or hidden but what `-CC_PIN
        /// <id,…>` pins (session ids, first first) and `-CC_HIDE <name,…>` hides (by the names the list gives them);
        /// grouped by `-CC_GROUP project|computer|status|none`, sorted by `-CC_SORT latestActivity|created`, the
        /// sub-sessions of `-CC_UNFOLD <id,…>` unfolded; `-CC_SEARCH <words>` searching for them.
        static var layout: ListLayout {
            let defaults = UserDefaults.standard
            var layout = throwaway ? ListLayout() : .kept
            layout.search = defaults.string(forKey: "CC_SEARCH")
            if let pinned = defaults.string(forKey: "CC_PIN") { layout.pinned = pinned.split(separator: ",").map(String.init) }
            if let unfolded = defaults.string(forKey: "CC_UNFOLD") {
                layout.opened = Set(unfolded.split(separator: ",").map(String.init))
            }
            if let grouping = defaults.string(forKey: "CC_GROUP").flatMap(SessionList.Grouping.init(rawValue:)) {
                layout.grouping = grouping
            }
            if let sort = defaults.string(forKey: "CC_SORT").flatMap(SessionList.Sort.init(rawValue:)) { layout.sort = sort }
            return layout
        }

        /// `-CC_HIDE <name,…>`: those projects, by the names the list gives them, open hidden.
        static var hides: Set<String> {
            Set((UserDefaults.standard.string(forKey: "CC_HIDE") ?? "").split(separator: ",").map(String.init))
        }

        /// `-CC_SESSIONS_MENU YES`: Sessions' "…" opens its menu a moment after launch, as a click opens it.
        static var opensSessionsMenu: Bool { UserDefaults.standard.bool(forKey: "CC_SESSIONS_MENU") }

        /// `-CC_REVEAL <name>=<n>,…`: those groups open with their finished sessions revealed `n` times.
        static var reveals: [String: Int] {
            var reveals: [String: Int] = [:]
            for pair in (UserDefaults.standard.string(forKey: "CC_REVEAL") ?? "").split(separator: ",") {
                let parts = pair.split(separator: "=", maxSplits: 1)
                if parts.count == 2, let count = Int(parts[1]) { reveals[String(parts[0])] = count }
            }
            return reveals
        }

        /// `-CC_FILTER <name>`: the list opens narrowed to the computer of that name, as the iPhone's flag does.
        static var filter: String? { UserDefaults.standard.string(forKey: "CC_FILTER") }

        /// `-CC_FOLDS_OPEN YES`: every diff opens with its folded stretches of unchanged lines opened, as clicks open them.
        static var foldsOpen: Bool { UserDefaults.standard.bool(forKey: "CC_FOLDS_OPEN") }
        /// `-CC_CONVERSATION_UP <points>`: a moment after the open run's conversation opens, the reader scrolls up that
        /// far from its end, as a reader's scroll does.
        static var conversationUp: CGFloat? {
            UserDefaults.standard.object(forKey: "CC_CONVERSATION_UP") == nil
                ? nil : CGFloat(UserDefaults.standard.double(forKey: "CC_CONVERSATION_UP"))
        }
        /// `-CC_HUNK menu|comment|sent`: the diff's first hunk header in the Changes tab, a moment after it is placed,
        /// opens its menu, or its comment field, or says its comment was sent.
        static var hunk: String? { UserDefaults.standard.string(forKey: "CC_HUNK") }
        @MainActor static var hunkActed = false
        /// `-CC_HUNK_DRAFT <text>`: the comment field opens holding these words.
        static var hunkDraft: String? { UserDefaults.standard.string(forKey: "CC_HUNK_DRAFT") }
        /// `-CC_HUNK_REFUSED <reason>`: the comment field opens as after a send refused for this reason.
        static var hunkRefusal: String? { UserDefaults.standard.string(forKey: "CC_HUNK_REFUSED") }

        /// `-CC_OPEN <key>`: the run with this key opens beside the list.
        static var opened: String? { UserDefaults.standard.string(forKey: "CC_OPEN") }
        /// `-CC_ATTACH_FILES <path>,<path>`: the reply box of the run `-CC_OPEN` opened, or the start form, takes these
        /// files once its computer takes files, as if chosen with the paperclip (the file panel is a window a test launch
        /// never opens). A run opened later, as a start's own, takes none.
        static var attachedFiles: [URL] {
            (UserDefaults.standard.string(forKey: "CC_ATTACH_FILES") ?? "").split(separator: ",")
                .map { URL(fileURLWithPath: String($0)) }
        }
        /// `-CC_DROP_NAMES <name>,<name>`: files by these names stand over every drop target that takes files, as if
        /// dragged there (a test launch has no drag): its plate shows, counted, and its box's rim lights.
        static var droppedNames: [String] {
            (UserDefaults.standard.string(forKey: "CC_DROP_NAMES") ?? "").split(separator: ",").map(String.init)
        }
        /// `-CC_SESSION_TAB changes`: the opened run shows its changes panel.
        static var opensChanges: Bool { UserDefaults.standard.string(forKey: "CC_SESSION_TAB") == "changes" }
        /// `-CC_TERMINAL YES`: the opened run's shell is open at the panel's foot. `-CC_TERMINAL_TYPE <text>`: once it is
        /// open, these words are typed into it, then Return (`\n` for more lines).
        static var terminalOpen: Bool { UserDefaults.standard.bool(forKey: "CC_TERMINAL") }
        static var terminalTyped: String? {
            UserDefaults.standard.string(forKey: "CC_TERMINAL_TYPE")?.replacingOccurrences(of: "\\n", with: "\n")
        }
        /// `-CC_SLASH_LIT <row>`: with a `/` reply, the slash palette lights this row, as ↓ would.
        static var slashLit: Int { UserDefaults.standard.integer(forKey: "CC_SLASH_LIT") }
        /// `-CC_REPLY <text>`: the opened run's reply box holds these words, as typed (`\n` for a new line).
        static var reply: String? {
            UserDefaults.standard.string(forKey: "CC_REPLY")?.replacingOccurrences(of: "\\n", with: "\n")
        }
        /// The cold launch's splash for a render (`LaunchSurface`): `-CC_LAUNCH_T <seconds>` draws it at that moment;
        /// `-CC_LAUNCH_SETTLE <seconds>` is when the fleet is taken to have caught up (0: at once), drawn as a live
        /// launch draws it: the hold until then, the exit from then; `-CC_LAUNCH_RECORD <folder>` plays it a frame at a
        /// time, 30 a second, photographing the window into launch-<000…>.png there from
        /// `-CC_LAUNCH_RECORD_FROM <seconds>`, then quits.
        static var launchT: Double? {
            UserDefaults.standard.object(forKey: "CC_LAUNCH_T") == nil ? nil : UserDefaults.standard.double(forKey: "CC_LAUNCH_T")
        }
        static var launchSettle: Double? {
            UserDefaults.standard.object(forKey: "CC_LAUNCH_SETTLE") == nil
                ? nil : UserDefaults.standard.double(forKey: "CC_LAUNCH_SETTLE")
        }
        static var launchRecord: String? { UserDefaults.standard.string(forKey: "CC_LAUNCH_RECORD") }
        /// `-CC_LAUNCH_RECORD_FPS <n>`: the recording's frames a second, 30 unless given (60 steps it by ~16 ms).
        static var launchRecordFPS: Double {
            let given = UserDefaults.standard.double(forKey: "CC_LAUNCH_RECORD_FPS")
            return given > 0 ? given : 30
        }
        static var launchRecordFrom: Double { UserDefaults.standard.double(forKey: "CC_LAUNCH_RECORD_FROM") }
        /// A render shows the splash only when it asks for it; every other render opens on the app.
        static var showsLaunch: Bool { launchT != nil || launchRecord != nil }

        /// `-CC_PANEL model|mode|more`: the opened run's settings panel of that name is open.
        static var panel: SettingsPanel? {
            switch UserDefaults.standard.string(forKey: "CC_PANEL") {
            case "model": .model
            case "mode": .mode
            case "more": .more
            default: nil
            }
        }

        /// `-CC_UPDATE_FEED <url>`: the updater starts, with this feed in place of the app's; it checks when asked
        /// (Check for Updates).
        static var updateFeed: String? { UserDefaults.standard.string(forKey: "CC_UPDATE_FEED") }
        /// `-CC_UPDATE_CARD checking|uptodate|ready|restarting|failed|updated`: the list's foot shows that update card,
        /// for `-CC_UPDATE_VERSION <version>` (0.19.43 without it); a failed one gives Sparkle's words for a copy run
        /// from where it was downloaded. No updater starts.
        static var updateCard: Updates.Card? {
            let defaults = UserDefaults.standard
            let version = defaults.string(forKey: "CC_UPDATE_VERSION") ?? "0.19.43"
            switch defaults.string(forKey: "CC_UPDATE_CARD") {
            case "checking": return .checking
            case "uptodate": return .upToDate
            case "ready": return .ready(version)
            case "restarting": return .restarting(version)
            case "updated": return .updated(version)
            case "failed":
                return .failed(version, reason: defaults.string(forKey: "CC_UPDATE_REASON") ?? ("CodeConnect can’t be updated if it’s running from the location it "
                    + "was downloaded to. Quit CodeConnect, move it into your Applications folder, relaunch it from "
                    + "there and try again."))
            default: return nil
            }
        }
        /// `-CC_UPDATE_CHECKED <seconds>`: Sparkle last checked that long ago, for Settings' line.
        static var updateCheckedAgo: TimeInterval? {
            UserDefaults.standard.object(forKey: "CC_UPDATE_CHECKED").map { _ in
                UserDefaults.standard.double(forKey: "CC_UPDATE_CHECKED")
            }
        }

        /// `-CC_HOVER <id>,<id>`: the buttons with these identifiers draw as if the pointer were on them, since a test
        /// launch has no pointer.
        static var hovered: Set<String> {
            Set((UserDefaults.standard.string(forKey: "CC_HOVER") ?? "").split(separator: ",").map(String.init))
        }

        /// `-CC_COPIED <id>,<id>`: the Copy buttons with these identifiers draw their check, as just after a press,
        /// without a press: nothing reaches the pasteboard.
        static var copied: Set<String> {
            Set((UserDefaults.standard.string(forKey: "CC_COPIED") ?? "").split(separator: ",").map(String.init))
        }

        /// `-CC_FORCE <id>=pressed,<id>=disabled`: the buttons with these identifiers draw pressed, or disabled, since a
        /// test launch can neither hold a click nor reach every state that disables a control.
        static var forced: [String: String] {
            Dictionary(
                (UserDefaults.standard.string(forKey: "CC_FORCE") ?? "").split(separator: ",").compactMap { pair in
                    let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
                    return parts.count == 2 ? (parts[0], parts[1]) : nil
                }, uniquingKeysWith: { $1 })
        }

        /// `-CC_APPEARANCE system|light|dark`, `-CC_THEME <id>`, `-CC_CODE_FONT menlo|sf-mono|<family>`,
        /// `-CC_CODE_SIZE <pt>`, `-CC_READING_SIZE <pt>`, `-CC_TERMINAL_SIZE <pt>`, `-CC_INCREASE_CONTRAST YES`,
        /// `-CC_SYSTEM_LIGHT YES`, `-CC_START_SCREEN <style>[,<motion>[,<strength>[,<color>]]]` (the raw
        /// values of `StartAnimationStyle` and the three with it), `-CC_INTERFACE_SIZE <percent>` (80|90|100|110|125):
        /// deterministic appearance overrides for throwaway renders.
        static var appearancePreferences: AppearancePreferences {
            let defaults = UserDefaults.standard
            var prefs = AppearancePreferences.default
            if let mode = defaults.string(forKey: "CC_APPEARANCE").flatMap(AppearanceMode.init(rawValue:)) {
                prefs.mode = mode
            }
            if let themeID = defaults.string(forKey: "CC_THEME"), !themeID.isEmpty {
                prefs.darkThemeID = themeID
                prefs.lightThemeID = themeID
            }
            if let fontRaw = defaults.string(forKey: "CC_CODE_FONT"), !fontRaw.isEmpty {
                switch fontRaw {
                case "menlo": prefs.typography.codeFont = .menlo
                case "sf-mono": prefs.typography.codeFont = .sfMono
                default: prefs.typography.codeFont = .custom(fontRaw)
                }
            }
            if defaults.object(forKey: "CC_CODE_SIZE") != nil {
                prefs.typography = TypographyPreferences(
                    readingSize: prefs.typography.readingSize,
                    codeFont: prefs.typography.codeFont,
                    codeSize: defaults.double(forKey: "CC_CODE_SIZE"),
                    terminalSize: prefs.typography.terminalSize
                )
            }
            if defaults.object(forKey: "CC_INTERFACE_SIZE") != nil {
                prefs.interfaceScale = defaults.double(forKey: "CC_INTERFACE_SIZE") / 100
            }
            if defaults.object(forKey: "CC_READING_SIZE") != nil {
                prefs.typography = TypographyPreferences(
                    readingSize: defaults.double(forKey: "CC_READING_SIZE"),
                    codeFont: prefs.typography.codeFont,
                    codeSize: prefs.typography.codeSize,
                    terminalSize: prefs.typography.terminalSize
                )
            }
            if defaults.object(forKey: "CC_TERMINAL_SIZE") != nil {
                prefs.typography = TypographyPreferences(
                    readingSize: prefs.typography.readingSize,
                    codeFont: prefs.typography.codeFont,
                    codeSize: prefs.typography.codeSize,
                    terminalSize: defaults.double(forKey: "CC_TERMINAL_SIZE")
                )
            }
            if defaults.bool(forKey: "CC_INCREASE_CONTRAST") {
                prefs.increaseContrast = true
            }
            if let start = defaults.string(forKey: "CC_START_SCREEN") {
                let parts = start.split(separator: ",").map(String.init)
                if let style = parts.first.flatMap(StartAnimationStyle.init(rawValue:)) { prefs.startScreen.style = style }
                if parts.count > 1, let motion = StartAnimationMotion(rawValue: parts[1]) { prefs.startScreen.motion = motion }
                if parts.count > 2, let strength = StartAnimationIntensity(rawValue: parts[2]) {
                    prefs.startScreen.intensity = strength
                }
                if parts.count > 3, let color = StartAnimationColor(rawValue: parts[3]) { prefs.startScreen.color = color }
            }
            if defaults.bool(forKey: "CC_SEPARATE_THEMES") {
                prefs.separateLightDark = true
                if let lightID = defaults.string(forKey: "CC_LIGHT_THEME"), !lightID.isEmpty {
                    prefs.lightThemeID = lightID
                }
                if let darkID = defaults.string(forKey: "CC_DARK_THEME"), !darkID.isEmpty {
                    prefs.darkThemeID = darkID
                }
            }
            if defaults.bool(forKey: "CC_SEED_CUSTOM_THEMES") {
                let warmStudio = AppTheme.paper.duplicatedAsCustom(
                    preferredPolarity: .dark,
                    dualPolarity: true,
                    name: "Studio Amber"
                )
                let duskMono = AppTheme.midnight.duplicatedAsCustom(
                    preferredPolarity: .dark,
                    dualPolarity: false,
                    name: "Dusk Night"
                )
                prefs.customThemes = [warmStudio, duskMono]
            }
            return prefs
        }

        static var systemIsDarkOverride: Bool {
            !UserDefaults.standard.bool(forKey: "CC_SYSTEM_LIGHT")
        }

        static var increaseContrastOverride: Bool {
            UserDefaults.standard.bool(forKey: "CC_SYSTEM_INCREASE_CONTRAST")
        }

        /// The address and code `-CC_RENDER_PAIR` asks the pairing form to submit.
        static var pairing: (address: String, code: String)? {
            guard let words = UserDefaults.standard.string(forKey: "CC_RENDER_PAIR")?.split(separator: " "),
                words.count == 2
            else { return nil }
            return (String(words[0]), String(words[1]))
        }

        /// True when the render shows a real computer, one it pairs with (`-CC_RENDER_PAIR`): it is ready
        /// once that computer has answered, connected or refused.
        static var waitsForComputer: Bool { pairing != nil }

        /// Where a test launch keeps the app's data (its cache) instead of the owner's Library; nil for
        /// an ordinary launch.
        private(set) static var appData: URL?
        /// True when `appData` is this launch's own, removed when its render ends.
        private(set) static var throwaway = false

        /// The keychain and the data folder a test launch uses, chosen before anything reads or writes
        /// either (`CodeConnectApp.init`), from the launch's arguments, never from saved defaults. Any
        /// `-CC_` flag means no keychain at all and a throwaway data folder, removed when the render
        /// ends, and an installation id of its own, never written to the app's defaults. An ordinary
        /// launch keeps the app's own keychain, data and id.
        static func isolateTestLaunch() {
            guard ProcessInfo.processInfo.arguments.contains(where: { $0.hasPrefix("-CC_") }) else { return }
            Keychain.service = nil
            let id = UUID().uuidString
            appData = FileManager.default.temporaryDirectory
                .appendingPathComponent("codeconnect-test-\(id)", isDirectory: true)
            throwaway = true
            UserDefaults.standard.register(defaults: [DeviceIdentity.key: id])
            FileHandle.standardError.write(Data("test launch: keychain none, data \(appData?.path ?? "")\n".utf8))
        }

        /// Removes a throwaway data folder: a render's, as it quits.
        static func removeThrowawayData() {
            guard throwaway, let appData else { return }
            try? FileManager.default.removeItem(at: appData)
        }

        func makeNSView(context: Context) -> Probe { Probe() }
        func updateNSView(_ probe: Probe, context: Context) {
            probe.showsSheet = showsSheet
            probe.ready = ready
        }

        final class Probe: NSView {
            var ready = false {
                didSet { renderIfReady() }
            }
            var showsSheet = false
            private var placed = false
            private var started = false
            private var backdrop: NSWindow?

            override func viewDidMoveToWindow() {
                super.viewDidMoveToWindow()
                guard let window, RenderWindow.isRendering, !placed else { return }
                // Invisible until it is behind everything else on the screen.
                window.alphaValue = 0
                DispatchQueue.main.async {
                    // After SwiftUI has named the window for saving its frame: a render leaves no
                    // frame behind for the next launch to restore.
                    window.setFrameAutosaveName("")
                    if let size = UserDefaults.standard.string(forKey: "CC_RENDER_WINDOW_SIZE")?.split(separator: "x")
                        .compactMap({ Double($0) }), size.count == 2
                    {
                        window.setContentSize(NSSize(width: size[0], height: size[1]))
                    }
                    // Wholly on the screen: the part of a window past the screen's edge is not
                    // drawn, and the photograph would show nothing there.
                    if let visible = window.screen?.visibleFrame {
                        window.setFrameTopLeftPoint(NSPoint(x: visible.minX, y: visible.maxY))
                    }
                    window.orderBack(nil)
                    // Glass and other materials blur what is behind a window. Behind this one is a
                    // plain window of one colour, the app's own, so a render shows the same thing
                    // every time and never what else is on the screen.
                    let backdrop = NSWindow(
                        contentRect: window.frame, styleMask: [.borderless], backing: .buffered, defer: false)
                    backdrop.isReleasedWhenClosed = false
                    backdrop.hasShadow = false
                    backdrop.ignoresMouseEvents = true
                    backdrop.backgroundColor = AppearanceStore.shared.activePalette.isLegacyDefaultDark
                        ? NSColor(srgbRed: 0.11, green: 0.11, blue: 0.12, alpha: 1)
                        : Theme.nsColor(AppearanceStore.shared.activePalette.windowColor)
                    backdrop.order(.below, relativeTo: window.windowNumber)
                    self.backdrop = backdrop
                    window.alphaValue = 1
                    self.placed = true
                    self.renderIfReady()
                }
            }

            private func renderIfReady() {
                guard ready, placed, !started, let window, UserDefaults.standard.string(forKey: "CC_RENDER_WINDOW") != nil
                else { return }
                // The sheet an option opens at launch is attached a moment after the window shows,
                // and the one a pairing closes takes a moment to go.
                if (window.attachedSheet != nil) != showsSheet {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { self.renderIfReady() }
                    return
                }
                started = true
                // A start still reading its folder's repository (`-CC_GIT_PENDING`), a browsed folder never asked for
                // (`-CC_BROWSE_UNASKED`) shows a turning ring, which never stops changing.
                RenderWindow.renderAndQuit(
                    window,
                    still: !UserDefaults.standard.bool(forKey: "CC_GIT_PENDING") && !RenderWindow.browseUnasked)
            }
        }

        /// Photographs `window` into the render's PNG, then quits: 0 once written, 1 if it could not be. `still`: the
        /// photograph waits for a frame that stops changing; a screen with a turning ring never stops, so it is taken once
        /// the window has had a moment to draw.
        /// What this launch drew wrongly in a way no picture shows: said at once, and a render with any fails.
        @MainActor private(set) static var faults: [String] = []

        @MainActor static func fault(_ what: String) {
            faults.append(what)
            FileHandle.standardError.write(Data("fault: \(what)\n".utf8))
        }

        /// The faces Theme's fonts resolve to, as the views and AppKit's measurements build them, at every weight the
        /// app draws in: Inter regular, medium and semibold, a reply's bold, italic and bold italic, and Menlo. Each is
        /// printed (`face: …`); any other is a fault, so a missing font file or a weight that falls back fails every
        /// render.
        @MainActor static func checkFaces() {
            let context = EnvironmentValues().fontResolutionContext
            func resolved(_ font: Font) -> CTFont { font.resolve(in: context).ctFont }
            let wantedUI: [(face: CTFont, is: String)] = [
                (resolved(Theme.ui(13)), "Inter Variable 400"), (resolved(Theme.ui(13, .medium)), "Inter Variable 500"),
                (resolved(Theme.ui(13, .semibold)), "Inter Variable 600"), (Theme.uiFont(13, .semibold), "Inter Variable 600"),
                (resolved(Theme.ui(Prose.size).bold()), "Inter Variable 700"),
                (resolved(Theme.ui(Prose.size).italic()), "Inter Variable 400 italic"),
                (resolved(Theme.ui(Prose.size).bold().italic()), "Inter Variable 700 italic"),
            ]
            for want in wantedUI {
                let face = described(want.face)
                print("face: \(face)")
                if face != want.is { fault("a Theme font resolves to \(face), not \(want.is)") }
            }
            let swiftUIMono = resolved(Theme.mono(12))
            let appKitMono = Theme.monoFont(12)
            let swiftUIMonoName = described(swiftUIMono)
            let appKitMonoName = described(appKitMono)
            print("face: \(swiftUIMonoName)")
            print("face: \(appKitMonoName)")
            if AppearanceStore.shared.activeTypography.codeFont == .menlo {
                if swiftUIMonoName != "Menlo-Regular" { fault("a Theme font resolves to \(swiftUIMonoName), not Menlo-Regular") }
                if appKitMonoName != "Menlo-Regular" { fault("a Theme font resolves to \(appKitMonoName), not Menlo-Regular") }
            } else {
                if !CTFontGetSymbolicTraits(swiftUIMono).contains(.traitMonoSpace) {
                    fault("custom code font \(swiftUIMonoName) fell back to a non-monospace face")
                }
                if !CTFontGetSymbolicTraits(appKitMono).contains(.traitMonoSpace) {
                    fault("AppKit code font \(appKitMonoName) fell back to a non-monospace face")
                }
            }
        }

        /// A variable face by its family and weight (`wght`, its default where none is set), and "italic" where it is
        /// one; any other by its name.
        private static func described(_ face: CTFont) -> String {
            let wght = NSNumber(value: 0x7767_6874)
            guard let axes = CTFontCopyVariationAxes(face) as? [[String: Any]],
                let axis = axes.first(where: { ($0[kCTFontVariationAxisIdentifierKey as String] as? NSNumber) == wght })
            else { return CTFontCopyPostScriptName(face) as String }
            let set = (CTFontCopyVariation(face) as? [NSNumber: NSNumber])?[wght]
            let weight = set ?? (axis[kCTFontVariationAxisDefaultValueKey as String] as? NSNumber) ?? 0
            let italic = CTFontGetSymbolicTraits(face).contains(.traitItalic) ? " italic" : ""
            return "\(CTFontCopyFamilyName(face) as String) \(weight.intValue)\(italic)"
        }

        @MainActor static func renderAndQuit(_ window: NSWindow, still: Bool = true) {
            guard let path = UserDefaults.standard.string(forKey: "CC_RENDER_WINDOW") else { return }
            checkFaces()
            Task { @MainActor in
                // `-CC_RENDER_DELAY <seconds>`: what a screen shows a while after it is ready.
                try? await Task.sleep(for: .seconds(UserDefaults.standard.double(forKey: "CC_RENDER_DELAY")))
                do {
                    guard faults.isEmpty else { throw RenderFailure(faults.joined(separator: "; ")) }
                    let rep = try await RenderWindow.photograph(window, still: still)
                    guard let png = rep.representation(using: .png, properties: [:]) else {
                        throw RenderFailure("could not encode the PNG")
                    }
                    try png.write(to: URL(fileURLWithPath: path))
                    let active = RenderWindow.everActive || NSApp.isActive
                    print("render: \(rep.pixelsWide)x\(rep.pixelsHigh) -> \(path) active=\(active)")
                    RenderWindow.removeThrowawayData()
                    exit(0)
                } catch {
                    FileHandle.standardError.write(Data("render: \(error)\n".utf8))
                    RenderWindow.removeThrowawayData()
                    exit(1)
                }
            }
        }

        private struct RenderFailure: Error, CustomStringConvertible {
            let description: String
            init(_ description: String) { self.description = description }
        }

        /// The window as the screen shows it, with its attached sheet where it sits: the window
        /// server composes this app's windows in the window's frame, and nothing else on the screen.
        @MainActor static func photograph(_ window: NSWindow, still: Bool = true) async throws
            -> NSBitmapImageRep
        {
            if let sheet = window.attachedSheet { try await settle { sheet.frame } }
            let windows = [window] + (window.attachedSheet.map { [$0] } ?? [])
            var last: Data?
            for attempt in 0..<40 {
                let content = try await SCShareableContent.currentProcess
                let ids = Set(windows.map { CGWindowID($0.windowNumber) })
                let included = content.windows.filter { ids.contains($0.windowID) }
                guard included.count == windows.count else { throw RenderFailure("the window is not on screen") }
                guard let screen = window.screen,
                    let display = content.displays.first(where: {
                        $0.displayID == screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
                    })
                else { throw RenderFailure("the window's display is not available") }
                let filter = SCContentFilter(display: display, including: included)
                let config = SCStreamConfiguration()
                // The window's frame in the display's points, measured from its top left.
                config.sourceRect = CGRect(
                    x: window.frame.minX - screen.frame.minX, y: screen.frame.maxY - window.frame.maxY,
                    width: window.frame.width, height: window.frame.height)
                config.width = Int(window.frame.width * window.backingScaleFactor)
                config.height = Int(window.frame.height * window.backingScaleFactor)
                config.showsCursor = false
                config.backgroundColor = .clear
                let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                let bytes = image.dataProvider?.data as Data?
                if let bytes, bytes == last || (!still && attempt == 5) { return NSBitmapImageRep(cgImage: image) }
                last = bytes
                try await Task.sleep(for: .milliseconds(100))
            }
            throw RenderFailure("the window never stopped changing")
        }

        /// Waits until a value stops changing: a sheet's frame once it has slid into place.
        @MainActor private static func settle(_ value: () -> NSRect) async throws {
            var last = value()
            for _ in 0..<40 {
                try await Task.sleep(for: .milliseconds(50))
                let now = value()
                if now == last { return }
                last = now
            }
            throw RenderFailure("the sheet never came to rest")
        }
    }

    extension View {
        /// In a render, controls draw as they do in the key window. Apply it to a window's root and
        /// to each sheet's content: a sheet is a window of its own.
        func renderLook() -> some View { modifier(RenderLook()) }
    }

    private struct RenderLook: ViewModifier {
        func body(content: Content) -> some View {
            if RenderWindow.isRendering {
                content.environment(\.controlActiveState, .key)
            } else {
                content
            }
        }
    }
#endif
