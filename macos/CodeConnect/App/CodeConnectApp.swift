import AppKit
import CodeConnectKit
import SwiftUI

@main
enum CodeConnectMain {
    @MainActor static func main() {
        Theme.configureTextRendering()
        CodeConnectApp.main()
    }
}

struct CodeConnectApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    /// No push registrar: notifications on the Mac need a wire and relay change no step has built.
    @State private var machines: Machines
    @State private var setup: Setup
    /// Sparkle's updater, shown as the list's update card alone: started with the app.
    @State private var updates: Updates?
    /// Check for Updates opens the window first, and its list, where the update card answers.
    @Environment(\.openWindow) private var openWindow
    @AppStorage(Panes.listHidden) private var listHidden = false
    /// Settings, in the main window in the sidebar's place, and its section: kept while the window is closed.
    @State private var settings: SettingsSection?
    /// Help › CodeConnect Support.
    private static let support = URL(string: "https://codeconnect.sh/support")!
    /// Where the main window was, kept while it is closed: it opens again on the same list and session.
    @State private var layout = ListLayout.kept
    @State private var filter: FleetFilter?
    @State private var opened: String?
    @State private var pendingAdd: AddKind?
    /// The window's start of an agent: what is chosen and typed, and the start sent.
    @State private var startDraft = StartDraft()
    @State private var started = false

    /// `machines` is made here, after a test launch has chosen its keychain and its data folder,
    /// because making it reads the one and writes the other; and after the pairing with this Mac's own
    /// daemon has followed it to where it answers now, so the app never dials an address it left.
    init() {
        #if DEBUG
            RenderWindow.isolateTestLaunch()
            AppearanceStore.shared.configure(
                defaults: RenderWindow.throwaway ? nil : .standard,
                override: RenderWindow.throwaway ? RenderWindow.appearancePreferences : nil,
                systemIsDark: RenderWindow.throwaway ? RenderWindow.systemIsDarkOverride : nil,
                systemIncreasedContrast: RenderWindow.throwaway ? RenderWindow.increaseContrastOverride : nil
            )
            _settings = State(initialValue: RenderWindow.settingsSection)
            _layout = State(initialValue: RenderWindow.layout)
            _opened = State(initialValue: RenderWindow.opened ?? UpdateHandoff.take(defaults: .standard)?.opened)
        #else
            AppearanceStore.shared.configure(defaults: .standard)
            // The session that was open when Restart installed this version.
            _opened = State(initialValue: UpdateHandoff.take(defaults: .standard)?.opened)
        #endif
        let installer = Installer.forThisLaunch()
        let pairing = PairingStore()
        if let installer { Setup.followThisMac(pairing, root: installer.root) }
        #if DEBUG
            _machines = State(initialValue: Machines(pairing: pairing, cache: EventCache(root: RenderWindow.appData)))
        #else
            _machines = State(initialValue: Machines(pairing: pairing))
        #endif
        _setup = State(initialValue: Setup(installer: installer, pairing: pairing))
        _updates = State(initialValue: Updates.forThisLaunch())
    }

    private func keepLayout() {
        #if DEBUG
            guard !RenderWindow.throwaway else { return }
        #endif
        layout.keep()
    }

    var body: some Scene {
        // The app's one window: no New Window, and no window tabs.
        Window("CodeConnect", id: "main") {
            ThemeRoot(content: RootView(
                layout: $layout, filter: $filter, opened: $opened, pendingAdd: $pendingAdd, settings: $settings,
                startDraft: startDraft))
                .environment(machines)
                .environment(setup)
                .environment(AppearanceStore.shared)
                .preferredColorScheme(AppearanceStore.shared.preferredColorScheme)
                .environment(\.updates, updates)
                // Pin to Top, Hide <project>, the sub-sessions unfolded and Group by and Sort by outlast the launch; a
                // render's do not.
                .onChange(of: layout.pinned) { keepLayout() }
                .onChange(of: layout.hidden) { keepLayout() }
                .onChange(of: layout.opened) { keepLayout() }
                .onChange(of: layout.grouping) { keepLayout() }
                .onChange(of: layout.sort) { keepLayout() }
                // Once a launch, not once a window: the window opened again keeps the computers as they are.
                .task {
                    guard !started else { return }
                    started = true
                    machines.bootstrap()
                    if Setup.runsThisLaunch { await setup.run(machines: machines) }
                    // This Mac's CodeConnect is newer than the app (it updates itself): the app follows.
                    if let installer = setup.installer, let updates,
                        await Task.detached(operation: { installer.newerThanApp }).value
                    {
                        updates.checkInBackground()
                    }
                }
        }
        .defaultSize(width: 1280, height: 820)
        .windowResizability(.contentMinSize)
        .commands {
            AddCommands(pending: $pendingAdd)
            SettingsCommands(settings: $settings)
            PaneCommands()
            // View › Refresh & Text Size
            CommandGroup(after: .sidebar) {
                Button("Refresh") { machines.refreshFleet() }
                    .keyboardShortcut("r")
                Divider()
                Button("Larger Text") { AppearanceStore.shared.updateTypography { $0.stepLarger() } }
                    .keyboardShortcut("+", modifiers: .command)
                Button("Smaller Text") { AppearanceStore.shared.updateTypography { $0.stepSmaller() } }
                    .keyboardShortcut("-", modifiers: .command)
                Button("Actual Size") { AppearanceStore.shared.updateTypography { $0.resetSizes() } }
                    .keyboardShortcut("0", modifiers: .command)
            }
            CommandGroup(after: .appInfo) {
                if let updates {
                    Button("Check for Updates") {
                        openWindow(id: "main")
                        listHidden = false
                        updates.checkNow()
                    }
                }
                Button("Set Up CodeConnect") { setup.reopen(machines: machines) }
            }
            // The app ships no Help book, so Help › CodeConnect Help would only say help isn't available: Help holds
            // the support page instead.
            CommandGroup(replacing: .help) {
                Button("CodeConnect Support") { NSWorkspace.shared.open(Self.support) }
            }
        }
    }
}

/// Coordinates AppKit's global `NSApp.appearance` and real-time macOS system appearance / Increase
/// Contrast observation with `AppearanceStore.shared` before frame 1 and even while the main window
/// is closed.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var appearanceObservation: NSKeyValueObservation?
    private var accessibilityObserver: NSObjectProtocol?
    private var lastAppliedAppAppearance: NSAppearance.Name??

    func applicationWillFinishLaunching(_ notification: Notification) {
        let store = AppearanceStore.shared
        #if DEBUG
            let isolateSystem = RenderWindow.throwaway
        #else
            let isolateSystem = false
        #endif

        if !isolateSystem {
            store.systemIsDark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            store.systemIncreasedContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast

            appearanceObservation = NSApp.observe(\.effectiveAppearance, options: [.new]) { app, _ in
                MainActor.assumeIsolated {
                    guard app.appearance == nil else { return }
                    let isDark = app.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                    AppearanceStore.shared.systemIsDark = isDark
                }
            }

            accessibilityObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
                object: nil,
                queue: .main
            ) { _ in
                MainActor.assumeIsolated {
                    AppearanceStore.shared.systemIncreasedContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
                }
            }
        }

        syncAppAppearance()
        trackAppearanceStore()

        #if DEBUG
            RenderWindow.keepInactive()
        #endif
    }

    private func trackAppearanceStore() {
        withObservationTracking {
            let store = AppearanceStore.shared
            _ = store.keepsAppAppearanceSystem
            _ = store.activeIsDark
            _ = store.effectiveIncreasedContrast
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.syncAppAppearance()
                self.trackAppearanceStore()
            }
        }
    }

    private func syncAppAppearance() {
        let store = AppearanceStore.shared
        let target: NSAppearance.Name? = store.keepsAppAppearanceSystem
            ? nil
            : Theme.appearanceName(isDark: store.activeIsDark, increasedContrast: store.effectiveIncreasedContrast)

        guard lastAppliedAppAppearance != .some(target) else { return }
        lastAppliedAppAppearance = .some(target)
        NSApp.appearance = target.flatMap(NSAppearance.init(named:))

        // Synchronously refresh system polarity when returning to nil so KVO never lags on equal appearance.
        if target == nil {
            #if DEBUG
                if RenderWindow.throwaway { return }
            #endif
            store.systemIsDark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        }
    }

    /// Closing the main window leaves the app running in the Dock; ⌘Q quits. (An app whose one window scene is a
    /// `Window` quits with it otherwise.)
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

/// The main window, paired or not.
struct RootView: View {
    @Environment(Machines.self) private var machines
    @Environment(Setup.self) private var setup
    @Binding var layout: ListLayout
    @Binding var filter: FleetFilter?
    @Binding var opened: String?
    @Binding var pendingAdd: AddKind?
    @Binding var settings: SettingsSection?
    let startDraft: StartDraft

    var body: some View {
        MainWindow(
            layout: $layout, filter: $filter, opened: $opened, pendingAdd: $pendingAdd, settings: $settings,
            startDraft: startDraft)
            .confirmationHost()
            .frame(minWidth: 960, minHeight: 520)
            // A cold launch's splash, over the window from its first frame: until it is over, no control under it
            // draws a focus ring.
            .focusEffectDisabled(!LaunchSurface.state.over)
            .overlay { LaunchSurface() }
            .environment(machines.linkModel)
            // Set Up waits for the splash: its intro, then a cut to the sheet.
            .sheet(isPresented: Binding(get: { setup.shown && LaunchSurface.state.over }, set: { setup.shown = $0 })) {
                ThemeRoot(content: SetupView().environment(setup).environment(machines))
                    .environment(AppearanceStore.shared)
                    .preferredColorScheme(AppearanceStore.shared.preferredColorScheme)
            }
            #if DEBUG
                .renderLook()
                // A render of Computers or Folders is photographed by that page once its list is in.
                .background(
                    RenderWindow(
                        // A recording of the splash photographs its own frames and quits.
                        ready: RenderWindow.launchRecord == nil
                            && settings != .computers && settings != .folders
                            && (!RenderWindow.waitsForComputer || machines.pairingError != nil || connected)
                            && (!Setup.runsThisLaunch || setup.settled),
                        showsSheet: (RenderWindow.pairing == nil ? RenderWindow.opensAddComputer : !connected)
                            || setup.shown))
            #endif
    }

    #if DEBUG
        /// A render waiting for a computer is photographed once it has connected, without the sheet
        /// a pairing that went through closes.
        private var connected: Bool { machines.linkModel.connection.phase.isConnected }
    #endif
}
