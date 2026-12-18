import AppKit
import CodeConnectKit
import Sparkle
import SwiftUI

/// Sparkle's updater, shown as one card in the list's foot and nothing else: no window, no notes, no progress.
/// Sparkle checks once a day and downloads in the background (`SUAutomaticallyUpdate`), so the card shows only once an
/// update is ready: Restart installs it and opens the new copy, and quitting installs it on the way out. A failed check
/// or download says nothing and is tried again at the next check; a failed install turns the card red with Sparkle's
/// own words.
/// CodeConnect › Check for Updates answers in the card's place: Checking, then Up to date for four seconds, or the
/// card. After an update the new copy opens with Updated to, once. Started with a Release app.
@MainActor @Observable
final class Updates: NSObject, SPUUserDriver, SPUUpdaterDelegate {
    /// What the list's foot shows; nil while there is nothing to say.
    enum Card: Equatable {
        /// A check the person asked for is under way.
        case checking
        /// That check found nothing newer; shown for four seconds.
        case upToDate
        /// Downloaded and waiting: Restart installs it.
        case ready(String)
        /// Restart was pressed; Sparkle is installing.
        case restarting(String)
        /// The install failed (or this copy cannot install from where it runs), in Sparkle's words; Try Again checks
        /// and installs at once.
        case failed(String?, reason: String)
        /// This launch opened on a version newer than the last: shown once.
        case updated(String)

        /// It waits for the person: an update ready, or one that couldn't install.
        var waits: Bool {
            switch self {
            case .ready, .restarting, .failed: true
            default: false
            }
        }
    }

    private(set) var card: Card?
    /// When a check last answered (nothing newer, or an update), for Settings' line: a check that failed is not one.
    private(set) var lastChecked: Date?
    /// The version that check found newer than this copy; nil when it found nothing newer. Settings says Up to date only
    /// without one, or once this copy is it.
    private(set) var newer: String?

    /// Settings' line under the version: "Up to date. Checked 2m ago; …" once Sparkle has checked, when as the app's
    /// sentences say it ("just now" within a minute); "Checked 2m ago and found 0.19.72; …" while what that check found
    /// newer downloads, or after its download failed; before any check, only that it checks.
    static func checkedLine(_ updates: Updates?, at now: Date) -> String {
        let daily = "CodeConnect also checks once a day on its own."
        guard let updates, let checked = updates.lastChecked else { return "CodeConnect checks once a day on its own." }
        let ago = now.timeIntervalSince(checked) < 60 ? "just now" : Format.ago(since: checked, now: now)
        guard let newer = updates.newer, newer != current else { return "Up to date. Checked \(ago); \(daily)" }
        return "Checked \(ago) and found \(newer); \(daily)"
    }

    /// The release page a version's What's New ↗ opens, in the browser.
    static func releasePage(_ version: String) -> URL {
        URL(string: "https://github.com/faisalmumtaz89/CodeConnect/releases/tag/v\(version)")!
    }

    /// This copy's version.
    static var current: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "" }

    /// Sparkle's immediate install for a background download: Restart's action, good for as long as the download is.
    @ObservationIgnored private var immediateInstall: (() -> Void)?
    /// Sparkle's answer for an update the person's check found: Restart's action before the immediate install, spent
    /// once used or when its session ends.
    @ObservationIgnored private var reply: ((SPUUserUpdateChoice) -> Void)?
    /// The version the person's check found, while it downloads.
    @ObservationIgnored private var found: String?
    /// The check under way is the person's (menu, Settings or Try Again), not Sparkle's daily one.
    @ObservationIgnored private var personsCheck = false
    @ObservationIgnored private var updater: SPUUpdater?
    /// What the window hands the new copy (`UpdateHandoff`), asked as Restart is pressed.
    @ObservationIgnored var handoff: (() -> UpdateHandoff)?
    @ObservationIgnored private var clearing: Task<Void, Never>?

    /// The version the last launch ran, kept so the next one can say Updated to.
    private static let lastLaunchedKey = "updates.lastLaunched"
    /// When a check last answered, kept across launches.
    private static let lastCheckedKey = "updates.lastChecked"
    /// What it found newer, kept across launches.
    private static let newerKey = "updates.newer"

    /// The updater for this launch: a Release app's, and a Debug app's only when `-CC_UPDATE_FEED` names its feed, so no
    /// test launch, render or rig otherwise asks codeconnect.sh. A Debug launch with `-CC_UPDATE_CARD` shows that card,
    /// and no updater starts.
    static func forThisLaunch() -> Updates? {
        #if DEBUG
            if let shown = RenderWindow.updateCard {
                let updates = Updates()
                updates.card = shown
                updates.lastChecked = RenderWindow.updateCheckedAgo.map { Date.now.addingTimeInterval(-$0) }
                return updates
            }
            guard RenderWindow.updateFeed != nil else { return nil }
        #endif
        let updates = Updates()
        updates.noteThisLaunch(defaults: .standard)
        let updater = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: updates, delegate: updates)
        updates.updater = updater
        // An updater that cannot start shows nothing this launch, as a check that fails does.
        try? updater.start()
        updates.lastChecked = UserDefaults.standard.object(forKey: lastCheckedKey) as? Date
        updates.newer = UserDefaults.standard.string(forKey: newerKey)
        return updates
    }

    /// Updated to, once: this launch runs a different version from the last one, which Sparkle's install is the only
    /// way to bring about. The first launch says nothing.
    func noteThisLaunch(defaults: UserDefaults) {
        let current = Self.current
        if let last = defaults.string(forKey: Self.lastLaunchedKey), last != current { card = .updated(current) }
        defaults.set(current, forKey: Self.lastLaunchedKey)
    }

    /// CodeConnect › Check for Updates and Settings' button: a check that answers in the card's place. An update
    /// already ready stays as it is, and so does a check Sparkle already has under way, which it would not start again.
    func checkNow() {
        switch card {
        case .ready, .restarting, .checking: return
        default: break
        }
        guard updater?.canCheckForUpdates == true else { return }
        card = .checking
        personsCheck = true
        updater?.checkForUpdates()
    }

    /// This Mac's CodeConnect updated itself past the app: Sparkle checks now, quietly, and the card shows once the
    /// app's update is downloaded.
    func checkInBackground() {
        guard updater?.canCheckForUpdates == true else { return }
        updater?.checkForUpdatesInBackground()
    }

    /// Restart: installs the update and opens the new copy.
    func restart() {
        guard case .ready(let version) = card else { return }
        install(version)
    }

    /// Try Again on a failed install: checks and installs at once.
    func tryAgain() {
        guard case .failed(let version, _) = card else { return }
        install(version ?? found ?? "")
    }

    /// Installs now, handing the new copy the open session: with Sparkle's answer or its immediate
    /// install in hand, at once; otherwise through a check, whose update is installed as soon as it is downloaded.
    /// Restarting is what says a press waits on that check. While Sparkle has a session under way and nothing in
    /// hand, the card stays as it was.
    private func install(_ version: String) {
        if reply == nil, immediateInstall == nil, updater?.canCheckForUpdates != true { return }
        card = .restarting(version)
        handoff?().save(defaults: .standard)
        if let reply {
            self.reply = nil
            reply(.install)
        } else if let immediateInstall {
            immediateInstall()
        } else {
            personsCheck = true
            updater?.checkForUpdates()
        }
    }

    /// A press waits on Sparkle: what it finds or downloads is installed at once.
    private var pressWaits: Bool {
        if case .restarting = card { true } else { false }
    }

    /// × or What's New ↗ on Updated to.
    func dismissUpdated() {
        if case .updated = card { card = nil }
    }

    #if DEBUG
        nonisolated func feedURLString(for updater: SPUUpdater) -> String? {
            MainActor.assumeIsolated { RenderWindow.updateFeed }
        }
    #endif

    /// Whether `error` means the update can't be installed from here, which the card says in red: an install that
    /// failed, or a copy running from where it was downloaded or from a read-only place, told only to the person's own
    /// check (Sparkle refuses every check from there, before it knows of any update). A failed check, download or
    /// verification is tried again at the next check, unsaid; so is an install the person cancelled.
    func showsFailure(_ error: NSError) -> Bool {
        guard error.domain == SUSparkleErrorDomain, let code = SUError(rawValue: OSStatus(error.code)) else {
            return false
        }
        switch code {
        case .runningTranslocated, .runningFromDiskImageError: return personsCheck
        case .installationCanceledError: return false
        default: return (4000..<5000).contains(code.rawValue)
        }
    }

    /// Sparkle's own words for a failure: what went wrong, then what to do when it says.
    static func reason(_ error: NSError) -> String {
        [error.localizedDescription, error.localizedRecoverySuggestion].compactMap { $0 }.joined(separator: " ")
    }

    private func failed(_ error: NSError) {
        guard showsFailure(error) else { return }
        let version: String? = switch card {
        case .ready(let version), .restarting(let version): version
        case .failed(let version, _): version
        default: nil
        }
        reply = nil
        immediateInstall = nil
        // This copy goes on: what Restart wrote for the next one would reopen a session this one has since left.
        UpdateHandoff.discard(defaults: .standard)
        card = .failed(version ?? found, reason: Self.reason(error))
    }

    /// The person's check found nothing newer: Up to date for four seconds, then nothing.
    private func answerUpToDate() {
        card = .upToDate
        clearing?.cancel()
        clearing = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, let self, self.card == .upToDate else { return }
            self.card = nil
        }
    }

    /// Ready, unless a failure is showing: the red card comes first, until Try Again.
    private func ready(_ version: String) {
        if case .failed = card { return }
        card = .ready(version)
    }

    /// Sparkle's check answered, finding `newer` or nothing newer: when, and what, for Settings' line, kept across
    /// launches.
    private func noteChecked(_ updater: SPUUpdater, newer: String?) {
        guard let checked = updater.lastUpdateCheckDate else { return }
        lastChecked = checked
        self.newer = newer
        UserDefaults.standard.set(checked, forKey: Self.lastCheckedKey)
        UserDefaults.standard.set(newer, forKey: Self.newerKey)
    }

    // MARK: SPUUpdaterDelegate

    /// A check found an update: it answered, though its cycle may never finish in this copy (a download to install on
    /// quit holds the cycle open until the install, which ends the app).
    nonisolated func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        let version = item.displayVersionString
        MainActor.assumeIsolated { noteChecked(updater, newer: version) }
    }

    /// A background download is ready: Restart takes Sparkle's immediate install. Quitting installs it either way.
    nonisolated func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                             immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        let version = item.displayVersionString
        // Sparkle calls its delegate on the main thread, where the block is kept and later called.
        nonisolated(unsafe) let install = immediateInstallHandler
        MainActor.assumeIsolated {
            immediateInstall = install
            ready(version)
        }
        return true
    }

    nonisolated func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck,
                             error: (any Error)?) {
        MainActor.assumeIsolated {
            let answered = (error as NSError?).map {
                $0.domain == SUSparkleErrorDomain && $0.code == Int(SUError.noUpdateError.rawValue)
            } ?? true
            // A cycle that ends with no error after finding an update keeps what it found.
            if answered { noteChecked(updater, newer: error == nil ? newer : nil) }
            if let error { failed(error as NSError) }
            // A check that ended without an answer (an error unsaid) takes Checking away.
            if card == .checking { card = nil }
            personsCheck = false
        }
    }

    // MARK: SPUUserDriver

    /// Info.plist turns the daily check on, so Sparkle never asks; if it does, the answer is the same.
    func show(_ request: SPUUpdatePermissionRequest, reply: @escaping (SUUpdatePermissionResponse) -> Void) {
        reply(SUUpdatePermissionResponse(automaticUpdateChecks: true, sendSystemProfile: false))
    }

    func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {}

    /// A check found an update: downloaded at once if it isn't yet (Checking or Restarting stays until it is
    /// ready), installed at once when a press waits, or ready now.
    func showUpdateFound(with appcastItem: SUAppcastItem, state: SPUUserUpdateState,
                         reply: @escaping (SPUUserUpdateChoice) -> Void) {
        found = appcastItem.displayVersionString
        if state.stage == .notDownloaded || pressWaits {
            reply(.install)
            return
        }
        self.reply = reply
        ready(appcastItem.displayVersionString)
    }

    func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {}
    func showUpdateReleaseNotesFailedToDownloadWithError(_ error: any Error) {}

    /// Nothing newer: the person's check, or a press whose update has since been withdrawn, answers Up to date.
    func showUpdateNotFoundWithError(_ error: any Error, acknowledgement: @escaping () -> Void) {
        if card == .checking || card == nil || pressWaits { answerUpToDate() }
        acknowledgement()
    }

    func showUpdaterError(_ error: any Error, acknowledgement: @escaping () -> Void) {
        failed(error as NSError)
        acknowledgement()
    }

    func showDownloadInitiated(cancellation: @escaping () -> Void) {}
    func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) {}
    func showDownloadDidReceiveData(ofLength length: UInt64) {}
    func showDownloadDidStartExtractingUpdate() {}
    func showExtractionReceivedProgress(_ progress: Double) {}

    /// Downloaded (or extracted) for a check: installed at once when a press waits on it, else ready.
    func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
        if pressWaits {
            reply(.install)
            return
        }
        guard let version = found else { return reply(.dismiss) }
        self.reply = reply
        ready(version)
    }

    func showInstallingUpdate(withApplicationTerminated applicationTerminated: Bool,
                              retryTerminatingApplication: @escaping () -> Void) {
        if case .ready(let version) = card { card = .restarting(version) }
    }

    func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) {
        card = nil
        acknowledgement()
    }

    /// Sparkle's session ended: its answer is spent, so Restart's next press checks afresh; a press waiting on it is
    /// undone. A background download keeps its immediate install, which Sparkle offers again at its next check.
    func dismissUpdateInstallation() {
        reply = nil
        if case .restarting(let version) = card { card = .ready(version) }
    }

    /// Asked again while an update is under way: the app comes forward, where its card is.
    func showUpdateInFocus() { NSApp.activate() }
}

/// What Restart hands the new copy: the session open beside the list, so it opens where this one was. Written only as
/// Restart is pressed, removed when the install fails, and taken once by the next launch, which removes it; an ordinary
/// quit keeps nothing. The replies typed and not sent need no handing over: each run keeps its own (`RunDrafts`).
struct UpdateHandoff: Codable {
    var opened: String?
    /// Each run's unsent reply, by its key, from a copy older than runs keeping their own; this copy never writes it.
    var replies: [String: String]?

    private static let key = "updates.handoff"

    func save(defaults: UserDefaults) {
        defaults.set(try? JSONEncoder().encode(self), forKey: Self.key)
    }

    static func discard(defaults: UserDefaults) {
        defaults.removeObject(forKey: key)
    }

    /// The last Restart's handoff, once: it is removed as it is read, and the replies it hands over are kept for their
    /// runs where none is kept.
    @MainActor static func take(defaults: UserDefaults) -> UpdateHandoff? {
        guard let data = defaults.data(forKey: key) else { return nil }
        defaults.removeObject(forKey: key)
        let handoff = try? JSONDecoder().decode(UpdateHandoff.self, from: data)
        RunDrafts.keepReplies(handoff?.replies ?? [:], defaults: defaults)
        return handoff
    }
}

/// The update's one place: a card in the list's foot, above the account line, on the theme's raised ground with its
/// hairline. Its mark and Restart are the theme's accent, Restart's words the window's ink; red only for Couldn't
/// install. No ×, but on Updated to: it stays out of the work until it is acted on.
struct UpdateCard: View {
    let card: Updates.Card
    let updates: Updates

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Theme.size(8)) {
                Image(systemName: mark).font(.system(size: Theme.size(12.5))).foregroundStyle(markColor)
                    .frame(width: Theme.size(13), height: Theme.size(13))
                Text(title).font(Theme.ui(13, .medium)).foregroundStyle(Theme.text)
                    .lineHeight(.exact(points: Theme.size(15.5))).fadingLine()
                Spacer(minLength: Theme.size(4))
                switch card {
                case .ready(let version), .restarting(let version):
                    Text(version).font(Theme.ui(12)).foregroundStyle(Theme.text3)
                case .updated:
                    Button { updates.dismissUpdated() } label: {
                        Image(systemName: "xmark").font(.system(size: Theme.size(9), weight: .semibold))
                            .foregroundStyle(Theme.text3)
                            .frame(width: Theme.size(18), height: Theme.size(18))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.hover(radius: Theme.size(5), id: "update.dismiss"))
                    .help("Dismiss")
                    .accessibilityLabel("Dismiss")
                    .accessibilityIdentifier("update.dismiss")
                default:
                    EmptyView()
                }
            }
            if let line {
                Text(line).font(Theme.ui(12)).foregroundStyle(Theme.text3)
                    .lineHeight(.exact(points: Theme.size(17))).fixedSize(horizontal: false, vertical: true)
                    .padding(.top, Theme.size(4)).padding(.leading, Theme.size(21))
                    .accessibilityIdentifier("update.line")
            }
            actions
        }
        .padding(.vertical, Theme.size(11)).padding(.horizontal, Theme.size(12))
        .padding(1)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.size(10)))
        .overlay(RoundedRectangle(cornerRadius: Theme.size(10)).strokeBorder(Theme.hairline))
        .padding(.horizontal, Theme.size(10)).padding(.bottom, Theme.size(6))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("update.card")
    }

    @ViewBuilder private var actions: some View {
        switch card {
        case .ready(let version), .restarting(let version):
            HStack(spacing: Theme.size(8)) {
                WhatsNew(version: version, id: "update.whatsNew") {}
                Spacer(minLength: Theme.size(4))
                RestartButton(restarting: card == .restarting(version)) { updates.restart() }
            }
            .padding(.top, Theme.size(10)).padding(.leading, Theme.size(21))
        case .updated(let version):
            WhatsNew(version: version, id: "update.whatsNew") { updates.dismissUpdated() }
                .padding(.top, Theme.size(10)).padding(.leading, Theme.size(21))
        case .failed:
            HStack {
                Spacer(minLength: 0)
                ActionButton(title: "Try Again", key: nil, prominent: false, small: true, id: "update.tryAgain") {
                    updates.tryAgain()
                }
            }
            .padding(.top, Theme.size(10)).padding(.leading, Theme.size(21))
        case .checking, .upToDate:
            EmptyView()
        }
    }

    private var title: String {
        switch card {
        case .checking: "Checking"
        case .upToDate: "Up to date"
        case .ready, .restarting: "Update ready"
        case .failed(let version, _): version.map { "Couldn’t install \($0)" } ?? "Couldn’t install the update"
        case .updated(let version): "Updated to \(version)"
        }
    }

    private var line: String? {
        switch card {
        case .ready, .restarting: "Sessions keep running while it restarts."
        case .failed(_, let reason): reason
        default: nil
        }
    }

    private var mark: String {
        switch card {
        case .checking, .ready, .restarting: "arrow.down.circle"
        case .upToDate, .updated: "checkmark.circle"
        case .failed: "xmark.circle"
        }
    }

    private var markColor: Color {
        switch card {
        case .failed: Theme.red
        case .checking, .upToDate: Theme.text3
        default: Theme.accent
        }
    }
}

/// What's New ↗: that version's release page on GitHub, in the browser.
private struct WhatsNew: View {
    let version: String
    let id: String
    let opened: () -> Void

    var body: some View {
        Button {
            NSWorkspace.shared.open(Updates.releasePage(version))
            opened()
        } label: {
            Text("What’s New ↗").font(Theme.ui(12)).foregroundStyle(Theme.text2)
        }
        .buttonStyle(.plain)
        .pointerStyle(.link)
        .help(Updates.releasePage(version).absoluteString)
        .accessibilityIdentifier(id)
    }
}

/// Restart, in the theme's accent with the window's ink; Restarting, dimmed, while Sparkle installs.
private struct RestartButton: View {
    let restarting: Bool
    let press: () -> Void

    var body: some View {
        Button(action: press) {
            Text(restarting ? "Restarting" : "Restart").font(Theme.ui(11.5, .medium)).foregroundStyle(Theme.window)
                .padding(.horizontal, Theme.size(9))
                .frame(height: Theme.size(22))
                .background(Theme.accent, in: RoundedRectangle(cornerRadius: Theme.size(6)))
        }
        .buttonStyle(.hover(radius: Theme.size(6), over: true, id: "update.restart"))
        .disabled(restarting)
        .help(restarting ? "Installing the update" : "Install the update and open CodeConnect again")
        .accessibilityIdentifier("update.restart")
    }
}
