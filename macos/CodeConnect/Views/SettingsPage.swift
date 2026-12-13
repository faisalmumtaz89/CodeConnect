import AppKit
import CodeConnectKit
import SwiftUI

/// Settings' sections, in the list's order, under their group headings.
enum SettingsSection: String, CaseIterable, Identifiable {
    case general, appearance, integrations, computers, folders, accounts

    var id: String { "settings.section.\(rawValue)" }

    var title: String {
        switch self {
        case .general: "General"
        case .appearance: "Appearance"
        case .integrations: "Integrations"
        case .computers: "Computers"
        case .folders: FolderWords.paneTitle
        case .accounts: "Accounts"
        }
    }

    var icon: Image {
        switch self {
        case .general: Image("nut")
        case .integrations: Image(systemName: "puzzlepiece.extension")
        default: Image("settings-\(rawValue)")
        }
    }

    /// The heading a section starts, when it is the first under it.
    var group: String? {
        switch self {
        case .general, .appearance, .integrations: nil
        case .computers, .folders: "Your computers"
        case .accounts: "Agents"
        }
    }
}

/// Settings in the main window, in the sidebar's place: the title row, a tools row whose ‹ Settings goes back to the
/// agents, then the sections under their headings, and the run list's foot. One stop for the keyboard: ↑ and ↓ choose
/// the section above or below.
struct SettingsList: View {
    @Binding var section: SettingsSection
    let close: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Color.clear.frame(height: Theme.titleRowHeight)
            Button(action: close) {
                HStack(spacing: Theme.size(7)) {
                    Image(systemName: "chevron.left").font(.system(size: Theme.size(10.5), weight: .medium)).foregroundStyle(Theme.text2)
                        .frame(width: Theme.size(13))
                    Text("Settings").font(Theme.ui(13, .medium)).foregroundStyle(Theme.text)
                }
                .padding(.horizontal, Theme.size(6))
                .frame(height: Theme.size(28))
                .contentShape(Rectangle())
            }
            .buttonStyle(.hover(radius: Theme.size(7), id: "settings.back"))
            .help("Back to your agents")
            .accessibilityLabel("Back to your agents")
            .accessibilityIdentifier("settings.back")
            .padding(.leading, Theme.size(14))
            .frame(height: Theme.size(40))
            VStack(alignment: .leading, spacing: 0) {
                ForEach(SettingsSection.allCases) { each in
                    if let group = each.group, group != previous(each)?.group {
                        Text(group).font(Theme.ui(12.5)).foregroundStyle(Theme.text3)
                            .padding(.leading, Theme.size(12))
                            .padding(.bottom, Theme.size(6))
                            .frame(height: Theme.size(30), alignment: .bottomLeading)
                            .padding(.top, Theme.size(14))
                            .accessibilityAddTraits(.isHeader)
                    }
                    row(each)
                }
            }
            .padding(.horizontal, Theme.size(8))
            .padding(.top, Theme.size(16))
            .focusable()
            .focused($focused)
            .focusEffectDisabled()
            .onMoveCommand { direction in
                let all = SettingsSection.allCases
                guard let at = all.firstIndex(of: section) else { return }
                switch direction {
                case .up: section = all[max(at - 1, 0)]
                case .down: section = all[min(at + 1, all.count - 1)]
                default: break
                }
            }
            Spacer()
            ListFoot(openSettings: close)
        }
        .background(Theme.sidebar)
        // The keyboard comes here from whatever had it under Settings.
        .onAppear { focused = true }
    }

    private func previous(_ each: SettingsSection) -> SettingsSection? {
        let all = SettingsSection.allCases
        return all.firstIndex(of: each).flatMap { $0 > 0 ? all[$0 - 1] : nil }
    }

    /// 29 pt: an 11 pt outline glyph in a 13 pt box in t3, 12 before the name in 13 pt t2; the open page in t1 on the
    /// selection fill.
    private func row(_ each: SettingsSection) -> some View {
        let selected = section == each
        return Button {
            section = each
            focused = true
        } label: {
            HStack(spacing: Theme.size(10)) {
                each.icon.resizable().scaledToFit()
                    .frame(width: Theme.size(each == .general ? 14 : 13))
                    .frame(width: Theme.size(15))
                    .foregroundStyle(selected ? Theme.text : Theme.text3)
                    .accessibilityHidden(true)
                Text(each.title).font(Theme.ui(13)).foregroundStyle(selected ? Theme.text : Theme.text2)
                Spacer()
            }
            .padding(.leading, Theme.size(12))
            .padding(.trailing, Theme.size(12.5))
            .frame(height: Theme.size(29))
            .background(selected ? Theme.selected : .clear, in: RoundedRectangle(cornerRadius: Theme.size(7)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.hover(radius: Theme.size(7), id: each.id))
        .focusable(false)
        .accessibilityIdentifier(each.id)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Navigation away from Settings › Appearance when the Theme Editor may hold unsaved edits.
enum SettingsNavigationTarget: Equatable {
    case section(SettingsSection)
    case close
}

/// Inter's line box, with the ascent and descent each rounded to the display's pixel grid at the chosen interface size.
struct SettingsLineBox: ViewModifier {
    let fontSize: CGFloat
    @Environment(\.displayScale) private var displayScale

    func body(content: Content) -> some View {
        let font = Theme.uiFont(fontSize)
        let ascent = (font.ascender * displayScale).rounded()
        let descent = (-font.descender * displayScale).rounded()
        return content.lineHeight(.exact(points: (ascent + descent) / displayScale))
    }
}

/// The section chosen, in its page column (`SettingsColumn`). Appearance manages its own scroll container so the
/// Theme Editor can pin its live preview stage above scrolling color rows.
struct SettingsPage: View {
    let section: SettingsSection
    let add: () -> Void
    let pairAgain: (String) -> Void
    @Binding var appearanceEditorActive: Bool
    @Binding var pendingNavigation: SettingsNavigationTarget?
    let onNavigate: (SettingsNavigationTarget) -> Void

    var body: some View {
        if section == .appearance {
            AppearanceSettings(
                editorActive: $appearanceEditorActive,
                pendingNavigation: $pendingNavigation,
                onNavigate: onNavigate
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if section == .accounts {
            AccountSettings()
        } else {
            ScrollView {
                switch section {
                case .general: SettingsColumn(title: section.title) { GeneralSettings() }
                case .appearance: EmptyView()
                case .integrations: SettingsColumn(title: section.title) { IntegrationsSettings() }
                case .computers: SettingsColumn(title: section.title) { ComputerSettings(add: add, pairAgain: pairAgain) }
                case .folders: FoldersPane()
                case .accounts: EmptyView()
                }
            }
        }
    }
}

// MARK: - The page type

/// A Settings page: a 720 pt column, 64 pt from the card's top: its title, 24 pt medium t1, and its intro, 14 pt t3,
/// then its groups, 36 pt apart.
struct SettingsColumn<Content: View>: View {
    let title: String
    var intro: String? = nil
    var bottomInset: CGFloat = 60
    @ViewBuilder let content: Content

    static var width: CGFloat { Theme.size(720) }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.size(36)) {
            VStack(alignment: .leading, spacing: Theme.size(8)) {
                Text(title).font(Theme.ui(22, .medium)).tracking(Theme.size(-0.22)).foregroundStyle(Theme.text)
                    .modifier(SettingsLineBox(fontSize: 22))
                    .accessibilityAddTraits(.isHeader)
                if let intro {
                    Text(intro).font(Theme.ui(14)).foregroundStyle(Theme.text3)
                        .modifier(SettingsLineBox(fontSize: 14)).fixedSize(horizontal: false, vertical: true)
                }
            }
            content
        }
        .frame(maxWidth: Self.width, alignment: .leading)
        .padding(.horizontal, Theme.size(32))
        .padding(.top, Theme.size(64))
        .padding(.bottom, Theme.size(bottomInset))
        .frame(maxWidth: .infinity)
    }
}

/// A group of Settings rows: its name, 14 pt medium t1, over its line, 13 pt t3, with an accessory at the right end
/// (+ Add, a table's column names); 12 pt below, a card (radius 10, the card fill, a 1 pt hairline) of rows with
/// hairlines between them, 16 pt in.
struct SettingsGroup<Accessory: View, Rows: View>: View {
    var title: String? = nil
    var line: String? = nil
    @ViewBuilder let accessory: Accessory
    @ViewBuilder let rows: Rows

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.size(12)) {
            if title != nil || line != nil {
                HStack(alignment: .center, spacing: Theme.size(10)) {
                    VStack(alignment: .leading, spacing: Theme.size(4)) {
                        if let title {
                            Text(title).font(Theme.ui(14, .medium)).foregroundStyle(Theme.text)
                                .modifier(SettingsLineBox(fontSize: 14))
                                .accessibilityAddTraits(.isHeader)
                        }
                        if let line {
                            Text(line).font(Theme.ui(13)).foregroundStyle(Theme.text3)
                                .modifier(SettingsLineBox(fontSize: 13))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    accessory
                }
                .padding(.leading, Theme.size(2))
                .padding(.trailing, Theme.size(16))
            }
            SettingsCard { rows }
        }
    }
}

extension SettingsGroup where Accessory == EmptyView {
    init(title: String? = nil, line: String? = nil, @ViewBuilder rows: () -> Rows) {
        self.init(title: title, line: line, accessory: { EmptyView() }, rows: rows)
    }
}

/// The page type's card: rows with 1 pt hairlines between them, 16 pt in, on the card ground, radius 10, a 1 pt hairline.
struct SettingsCard<Rows: View>: View {
    @ViewBuilder let rows: Rows

    var body: some View {
        VStack(spacing: 0) {
            Group(subviews: rows) { subviews in
                ForEach(Array(subviews.enumerated()), id: \.offset) { index, subview in
                    if index > 0 {
                        Rectangle().fill(Theme.hairline).frame(height: 1)
                            .frame(height: Theme.size(1)).padding(.horizontal, Theme.size(16))
                    }
                    subview
                }
            }
        }
        .background(Theme.cardGround, in: RoundedRectangle(cornerRadius: Theme.size(10)))
        .overlay(RoundedRectangle(cornerRadius: Theme.size(10)).strokeBorder(Theme.hairline))
    }
}

/// One Settings row, at least 60 pt: an icon in a 16 pt slot if it has one, its title, 13 pt t1, over its line, 13 pt
/// t3, and one control (or none) at the right; 11 pt above and below, 16 pt at the sides.
struct SettingsRow<Lead: View, Control: View>: View {
    let title: Text
    let line: Text?
    @ViewBuilder let lead: Lead
    @ViewBuilder let control: Control

    var body: some View {
        HStack(alignment: .center, spacing: Theme.size(14)) {
            lead
            VStack(alignment: .leading, spacing: Theme.size(3)) {
                title.fadingLine()
                if let line { line.lineSpacing(Theme.size(2)).fixedSize(horizontal: false, vertical: true) }
            }
            Spacer(minLength: 0)
            control
        }
        .padding(.horizontal, Theme.size(16))
        .padding(.vertical, Theme.size(11))
        .frame(minHeight: Theme.size(60))
    }
}

extension SettingsRow {
    /// A row's words in the page type's faces.
    static func title(_ words: String, dim: Bool = false) -> Text {
        Text(words).font(Theme.ui(13)).foregroundStyle(dim ? Theme.text3 : Theme.text)
    }

    static func line(_ words: String) -> Text {
        Text(words).font(Theme.ui(13)).foregroundStyle(Theme.text3)
    }
}

extension SettingsRow where Lead == EmptyView {
    init(title: String, line: String?, @ViewBuilder control: () -> Control) {
        self.init(title: Self.title(title), line: line.map { Self.line($0) }, lead: { EmptyView() }, control: control)
    }
}

/// The page type's button: 28 pt, radius 7, the selection fill, 13 pt t1 words (red when it can't be taken back).
struct SettingsButton: View {
    let title: String
    var destructive = false
    let id: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title).font(Theme.ui(13)).foregroundStyle(destructive ? Theme.red : Theme.text)
                .padding(.horizontal, Theme.size(11))
                .frame(height: Theme.size(28))
                .background(Theme.selected, in: RoundedRectangle(cornerRadius: Theme.size(7)))
                .fixedSize()
        }
        .buttonStyle(.hover(radius: Theme.size(7), id: id))
        .accessibilityIdentifier(id)
    }
}

/// The page type's segmented control: 26 pt segments of 13 pt words in a track (radius 8, 2 in) on the hover fill; the
/// chosen one on the selection fill (radius 6) in t1, the rest t2.
struct SettingsSegmented<Option: Equatable>: View {
    /// The track's corners (its segments' are 6), as the boards draw every Settings segmented control.
    static var radius: CGFloat { Theme.size(8) }
    let options: [Option]
    let chosen: Option?
    let title: (Option) -> String
    /// What VoiceOver says for a segment, where its words alone don't say which row it is on.
    var spoken: ((Option) -> String)? = nil
    let id: (Option) -> String
    let choose: (Option) -> Void

    var body: some View {
        SegmentedTrack(options: options, chosen: chosen, fill: Theme.hover, id: id, choose: choose, radius: Self.radius) {
            option, isChosen in
            Text(title(option)).font(Theme.ui(13)).foregroundStyle(isChosen ? Theme.text : Theme.text2)
                .padding(.horizontal, Theme.size(11))
                .frame(height: Theme.size(26))
                .accessibilityLabel(spoken?(option) ?? title(option))
        }
        .fixedSize()
    }
}

/// The page type's switch, 30×18: on, the prominent fill with its knob on the right; off, the button fill and border.
struct SettingsSwitch: View {
    let label: String
    let id: String
    @Binding var isOn: Bool

    var body: some View {
        Button {
            isOn.toggle()
        } label: {
            ZStack(alignment: isOn ? .trailing : .leading) {
                Capsule()
                    .fill(isOn ? Theme.prominentFill : Theme.buttonFill)
                    .overlay(Capsule().strokeBorder(isOn ? Color.clear : Theme.buttonBorder))
                Circle()
                    .fill(isOn ? Theme.onProminent : Theme.text2)
                    .frame(width: Theme.size(14), height: Theme.size(14))
                    .padding(Theme.size(2))
            }
            .frame(width: Theme.size(30), height: Theme.size(18))
            .contentShape(Capsule())
        }
        .accessibilityLabel(label)
        .accessibilityValue(isOn ? "On" : "Off")
        .accessibilityAddTraits(.isToggle)
        .accessibilityIdentifier(id)
        .buttonStyle(.hover(radius: Theme.size(9), over: isOn, id: id))
    }
}

/// The name and first-line check for the item in use.
struct SettingsItemName<Name: View>: View {
    let active: Bool
    var account = false
    @ViewBuilder let name: Name

    var body: some View {
        HStack(spacing: Theme.size(8)) {
            name
            if active {
                let unit = Theme.size(11) / 16
                HStack(spacing: Theme.size(3)) {
                    Path { path in
                        path.move(to: CGPoint(x: 3 * unit, y: 8 * unit))
                        path.addLine(to: CGPoint(x: 6 * unit, y: 11 * unit))
                        path.addLine(to: CGPoint(x: 13 * unit, y: 4 * unit))
                    }
                    .stroke(style: StrokeStyle(lineWidth: 1.4 * unit, lineCap: .round, lineJoin: .round))
                    .frame(width: Theme.size(11), height: Theme.size(11))
                    .accessibilityHidden(true)
                    if !account { Text("Active").font(Theme.ui(11, .medium)) }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(account ? "Active account" : "Active")
                .foregroundStyle(Theme.text2)
                .frame(height: Theme.size(17))
                .fixedSize()
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// A state in words, quiet: no dot, for none is coloured.
struct SettingsState: View {
    let words: String
    var dim = false

    var body: some View {
        Text(words).font(Theme.ui(13)).foregroundStyle(dim ? Theme.text3 : Theme.text2).fixedSize()
    }
}

// MARK: - General

/// Settings › General › Updates, mirroring the list's update card: the version and when Sparkle last checked, with
/// Check for Updates; with an update ready, that version and Restart to Update; with one that couldn't install,
/// Sparkle's words and Try Again.
private struct UpdatesRow: View {
    let version: String
    let updates: Updates?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            switch updates?.card {
            case .ready(let next)?, .restarting(let next)?:
                SettingsRow(title: "CodeConnect \(next) is ready", line: "Sessions keep running while it restarts.") {
                    SettingsButton(title: "Restart to Update", id: "settings.updates") {
                        updates?.restart()
                    }
                    .disabled(updates?.card == .restarting(next))
                }
            case .failed(let next, let reason)?:
                let title = next.map { "Couldn’t install \($0)" } ?? "Couldn’t install the update"
                SettingsRow(title: title, line: reason) {
                    SettingsButton(title: "Try Again", id: "settings.updates") {
                        updates?.tryAgain()
                    }
                }
            default:
                SettingsRow(title: version, line: checkedLine(at: context.date)) {
                    if let updates {
                        SettingsButton(title: "Check for Updates", id: "settings.updates") {
                            updates.checkNow()
                        }
                        .disabled(updates.card == .checking)
                    }
                }
            }
        }
    }

    /// "Up to date. Checked just now; …" once Sparkle has checked; before that, only that it checks.
    private func checkedLine(at now: Date) -> String {
        let daily = "CodeConnect also checks once a day on its own."
        guard let checked = updates?.lastChecked else { return "CodeConnect checks once a day on its own." }
        let ago = now.timeIntervalSince(checked) < 60
            ? "just now" : RelativeDateTimeFormatter().localizedString(for: checked, relativeTo: now)
        return "Up to date. Checked \(ago); \(daily)"
    }
}

/// This Mac's Tailscale in a sentence, CodeConnect's version and its updates, its service, and where to find help.
private struct GeneralSettings: View {
    @Environment(Machines.self) private var machines
    @Environment(Setup.self) private var setup
    @Environment(\.updates) private var updates
    @State private var address: LocalDaemon.Address?
    private static let support = URL(string: "https://codeconnect.sh/support")!
    private static let privacy = URL(string: "https://codeconnect.sh/privacy")!

    private var version: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String).map { "CodeConnect \($0)" }
            ?? "CodeConnect"
    }

    /// What this Mac's own daemon last said about its Tailscale.
    private var status: TailscaleNote.Status? {
        var directory = setup.thisMac(at: address).flatMap { machines.model(for: $0)?.tailnet }
        #if DEBUG
            if let peers = RenderWindow.peers { directory = peers }
        #endif
        // Read as the Add sheet reads it.
        return directory.map { TailscaleNote.Status($0, onLoopback: TailscaleNote.onLoopback(address)) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.size(36)) {
            // This Mac's Tailscale, its version and its service: one card.
            SettingsGroup(title: "This Mac") {
                if let status {
                    SettingsRow(title: "Tailscale", line: tailscaleLine(status)) { tailscaleControl(status) }
                } else {
                    SettingsRow(title: "Tailscale", line: "CodeConnect hasn’t heard from this Mac’s service yet.") {
                        EmptyView()
                    }
                }
                UpdatesRow(version: version, updates: updates)
                SettingsRow(
                    title: "CodeConnect’s service",
                    line: "Runs your agents here so your iPhone and other computers can reach them."
                ) {
                    SettingsButton(title: "Set Up", id: "settings.setup") {
                        setup.reopen(machines: machines)
                    }
                }
            }
            SettingsGroup(title: "About") {
                SettingsRow(title: "Support", line: "Help with CodeConnect, and a way to reach us.") {
                    SettingsButton(title: "Open", id: "settings.support") {
                        NSWorkspace.shared.open(Self.support)
                    }
                }
                SettingsRow(title: "Privacy policy", line: "What CodeConnect keeps, and where.") {
                    SettingsButton(title: "Open", id: "settings.privacy") {
                        NSWorkspace.shared.open(Self.privacy)
                    }
                }
            }
        }
        .task {
            guard let root = setup.installer?.root else { return }
            while !Task.isCancelled {
                address = await Task.detached { LocalDaemon.address(root: root) }.value
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    /// Once signed in, the account and what that trusts, in one line; otherwise what Tailscale's state is, in the Add
    /// sheet's words.
    private func tailscaleLine(_ status: TailscaleNote.Status) -> String {
        guard case .signedIn(let login) = status else { return status.line }
        return login.map { "\($0) · every account on this Mac can reach your sessions" }
            ?? "Every account on this Mac can reach your sessions"
    }

    @ViewBuilder private func tailscaleControl(_ status: TailscaleNote.Status) -> some View {
        switch status {
        case .signedIn: SettingsState(words: "Connected")
        case .moving: SettingsState(words: "Connecting")
        default:
            if let action = TailscaleNote.action(status) {
                SettingsButton(title: action.title, id: "settings.tailscale") {
                    NSWorkspace.shared.open(action.url)
                }
            }
        }
    }
}

// MARK: - Computers

/// Two roles, one group each. Runs your sessions: the paired computers, each with how its link is, why and the one
/// thing to do while it is not working, and, for every one but this Mac, a ⋯ whose menu removes it, asking first; + Add
/// by the group's name adds one. The computers Tailscale lists that have not joined follow, each with why and Try
/// Again. Then Can reach this Mac and Blocked (`ReachingDevices`).
private struct ComputerSettings: View {
    @Environment(Machines.self) private var machines
    @Environment(Setup.self) private var setup
    let add: () -> Void
    let pairAgain: (String) -> Void
    @State private var removing: AppModel?
    @State private var address: LocalDaemon.Address?

    var body: some View {
        let computers = machines.models.filter(\.showsFleet)
        let unjoined = machines.unjoinedComputers
        let thisMac = setup.thisMac(at: address)
        VStack(alignment: .leading, spacing: Theme.size(36)) {
            SettingsGroup(
                title: "Runs your sessions", line: "Your agents run on these. Each one you add is paired with this Mac.",
                accessory: { addButton }
            ) {
                if computers.isEmpty {
                    SettingsRow(title: FleetWords.noComputersYet, line: nil) { EmptyView() }
                }
                ForEach(computers, id: \.machineID) { computer in
                    let id = computer.machineID ?? ""
                    let connected = computer.linkHealth.actionsEnabled
                    let state = connected ? "Connected" : "Offline"
                    let line = [id == thisMac ? "This Mac" : nil, computer.machineSystem].compactMap { $0 }
                    let why = computer.linkHealth.notice?.title
                    let action = connected ? nil : computer.linkAction(pairAgain: pairAgain)
                    let retryInMenu = id != thisMac && why == state && action?.name == "tryAgain"
                    SettingsComputerRow(
                        os: computer.machineSystem?.lowercased(), name: computer.machineName ?? id,
                        line: line.isEmpty ? nil : line.joined(separator: " · "), isThisMac: id == thisMac,
                        lastSeen: connected ? nil : computer.connection.lastContactAt, connected: connected,
                        why: connected || why == state ? nil : why,
                        action: retryInMenu ? nil : action.map { ($0.title, "settings.computer.\(id).\($0.name)", $0.perform) }
                    ) {
                        HStack(spacing: Theme.size(14)) {
                            SettingsState(words: state, dim: !connected)
                            if id != thisMac {
                                ComputerMore(computer: computer, id: id, retry: retryInMenu ? action?.perform : nil, removing: $removing)
                            } else {
                                Color.clear.frame(width: ComputerMore.side, height: ComputerMore.side)
                            }
                        }
                    }
                    // The notice's whole sentence, as the sidebar's row said it: which computer to update, what to
                    // turn on.
                    .help(connected ? "" : computer.linkHealth.notice?.sentence ?? "")
                }
            }
            if !unjoined.isEmpty {
                SettingsGroup(title: PeerWords.onYourTailscale) {
                    ForEach(unjoined) { peer in
                        let id = "settings.unjoined.\(peer.computer.host)"
                        SettingsComputerRow(
                            os: nil, name: peer.computer.name, line: nil, connected: false, why: peer.reason,
                            action: (PeerWords.tryAgain, "\(id).tryAgain", { machines.tryAgain(peer) })
                        ) { EmptyView() }
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier(id)
                    }
                }
            }
            ReachingDevices()
        }
        .removesComputer($removing)
        #if DEBUG
            .task(id: computers.count) {
                if RenderWindow.confirm == "computer" {
                    removing = computers.last
                } else if let id = RenderWindow.confirmComputer {
                    removing = computers.first { $0.machineID == id }
                }
            }
        #endif
        .task(id: computers.map(\.machineID)) {
            guard let root = setup.installer?.root else { return }
            address = await Task.detached { LocalDaemon.address(root: root) }.value ?? address
        }
    }

    /// + Add, quiet, by the group's name: today's Add Computer sheet (⇧⌘N).
    private var addButton: some View {
        Button(action: add) {
            HStack(spacing: Theme.size(6)) {
                Image(systemName: "plus").font(.system(size: Theme.size(11))).foregroundStyle(Theme.text3)
                Text("Add").font(Theme.ui(13)).foregroundStyle(Theme.text2)
            }
            .padding(.horizontal, Theme.size(4))
            .frame(height: Theme.size(24))
            .contentShape(Rectangle())
        }
        .buttonStyle(.hover(radius: Theme.size(6), id: "settings.computers.add"))
        .help("Add Computer ⇧⌘N")
        .accessibilityLabel("Add Computer")
        .accessibilityIdentifier("settings.computers.add")
    }
}

/// A computer's ⋯ (28 pt, t2): its menu holds Remove <name> in red, which asks first. It stays pressed (the selection
/// fill, t1) while its menu is open and while that ask is.
private struct ComputerMore: View {
    @Environment(RowMenu.self) private var menu
    let computer: AppModel
    let id: String
    let retry: (() -> Void)?
    @Binding var removing: AppModel?
    @State private var frame: CGRect = .zero

    static var side: CGFloat { Theme.size(28) }
    private var owner: String { "settings.computer.\(id).more" }
    private var pressed: Bool { menu.shown?.owner == owner || removing === computer }

    var body: some View {
        Button(action: show) {
            Image(systemName: "ellipsis").font(.system(size: Theme.size(12), weight: .semibold))
                .foregroundStyle(pressed ? Theme.text : Theme.text2)
                .frame(width: Self.side, height: Self.side)
                .background(pressed ? Theme.selected : .clear, in: RoundedRectangle(cornerRadius: Theme.size(7)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.hover(radius: Theme.size(7), id: owner))
        .focusable(false)
        .help("More")
        .accessibilityLabel("More")
        .accessibilityIdentifier(owner)
        .accessibilityValue(pressed ? "open" : "closed")
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame = $0 }
        #if DEBUG
            .task {
                guard RenderWindow.openComputerMenu == id else { return }
                // After the render has sized and placed its window, as a click comes on a window at rest.
                try? await Task.sleep(for: .seconds(1))
                show()
            }
        #endif
    }

    private func show() {
        let name = computer.machineName ?? id
        var items: [RowMenu.Item] = []
        if let retry {
            items.append(.init(id: "settings.computer.\(id).tryAgain", title: PeerWords.tryAgain,
                               symbol: "arrow.clockwise", destructive: false, perform: retry))
        }
        items.append(
            RowMenu.Item(
                id: "settings.computer.\(id).remove", title: "Remove \(name)", symbol: PanelSymbol.remove,
                destructive: true
            ) { removing = computer }
        )
        menu.toggle(frame, owner: owner, items: items, trailing: true)
    }
}

/// A computer's row: its mark, its name and line, and while its link is not working, why and the one thing to do under
/// them; one control on the right. One not connected is quiet: its mark and name in t3.
private struct SettingsComputerRow<Control: View>: View {
    let os: String?
    let name: String
    let line: String?
    var isThisMac = false
    var lastSeen: Date? = nil
    let connected: Bool
    let why: String?
    let action: (title: String, id: String, run: () -> Void)?
    @ViewBuilder let control: Control

    var body: some View {
        HStack(alignment: .center, spacing: Theme.size(14)) {
            ComputerMark(os: os, size: 14)
                .foregroundStyle(connected ? Theme.text2 : Theme.text3)
                .frame(width: Theme.size(16))
            VStack(alignment: .leading, spacing: Theme.size(3)) {
                SettingsItemName(active: isThisMac) {
                    Text(name).font(Theme.ui(13)).foregroundStyle(connected ? Theme.text : Theme.text3)
                        .fadingLine(start: true)
                }
                if line != nil || lastSeen != nil {
                    AgeText(since: lastSeen) { now in
                        [line, lastSeen.map { "last seen \(Format.ago(since: $0, now: now))" }]
                            .compactMap { $0 }.joined(separator: " · ")
                    }.font(Theme.ui(13)).foregroundStyle(Theme.text3)
                }
                if why != nil || action != nil { notice }
            }
            Spacer(minLength: Theme.size(12))
            control
        }
        .padding(.horizontal, Theme.size(16))
        .padding(.vertical, Theme.size(11))
        .frame(minHeight: Theme.size(60))
    }

    /// Why, quiet, and the one thing to do beside it; where why says what the action says, the action alone.
    private var notice: some View {
        let words = why.flatMap { LinkNotice.words($0, beside: action?.title) }
        return HStack(alignment: .firstTextBaseline, spacing: Theme.size(8)) {
            if let words {
                Text(words).font(Theme.ui(13)).foregroundStyle(Theme.text3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let action {
                Button(action.title.titleStyle, action: action.run)
                    .buttonStyle(.hover(bare: true, id: action.id))
                    .font(Theme.ui(13))
                    .foregroundStyle(Theme.text2)
                    .fixedSize()
                    .accessibilityIdentifier(action.id)
            }
        }
    }
}

// MARK: - Accounts

private struct AccountSettings: View {
    @Environment(Machines.self) private var machines
    @Environment(Setup.self) private var setup

    /// This Mac's own computer, by the id its service has, whether or not its link is up now; in a render, the
    /// fixtures' first, which stands for it.
    private var model: AppModel? {
        #if DEBUG
            if RenderWindow.isRendering { return machines.models.first }
        #endif
        return setup.localMachineID.flatMap { machines.model(daemonID: $0) }
    }

    var body: some View {
        let book = model?.accountBook
        let waitingForAgents = book?.accounts.isEmpty == true
            && model?.connection.capabilities?.startsSessions == true
            && model?.starter.projects == nil && model?.projectsProblem == nil
        let ready = model?.keepsAccounts == true && book != nil && !waitingForAgents
            && model?.linkHealth.notice == nil
        ZStack {
            if let model, let book {
                // Keep selection, scroll position and presented sheets across a request.
                AccountInspectorPage(model: model, book: book)
                    .opacity(ready ? 1 : 0).disabled(!ready).accessibilityHidden(!ready)
            }
            if !ready {
                ScrollView {
                    SettingsColumn(title: SettingsSection.accounts.title) {
                        if let notice = model?.linkHealth.notice {
                            SettingsRow(title: notice.title, line: notice.sentence) {
                                if model?.linkHealth.level == .connecting {
                                    ProgressView().controlSize(.small).accessibilityHidden(true)
                                }
                            }
                        } else if let problem = model?.accountsProblem {
                            Text(problem).foregroundStyle(Theme.red)
                        } else if model == nil, setup.settled {
                            SettingsRow(title: "This Mac isn’t set up yet", line: "Set Up in General sets it up.") { EmptyView() }
                        } else if let model, model.connection.capabilities != nil, !model.keepsAccounts {
                            SettingsRow(title: "Accounts unavailable on this Mac", line: nil) { EmptyView() }
                        } else {
                            HStack(spacing: Theme.size(8)) {
                                ProgressView().controlSize(.small).accessibilityHidden(true)
                                Text("Loading accounts…").font(Theme.ui(13)).foregroundStyle(Theme.text)
                            }
                            .padding(.horizontal, Theme.size(16))
                            .frame(minHeight: Theme.size(60))
                        }
                    }
                }
            }
        }
        // Asked again when the link comes back, so a refusal from before is gone once it asks.
        .task(id: "\(model?.machineID ?? "")\(model?.connection.phase.isConnected == true)") {
            guard let model, model.connection.phase.isConnected else { return }
            model.listProjects()
            await model.loadAccounts()
            await model.keepAccountsFresh()
        }
    }
}

/// CodeConnect › Settings (⌘,): the main window on Settings, opening the window first when it is closed.
struct SettingsCommands: Commands {
    @Environment(\.openWindow) private var openWindow
    @FocusedValue(\.windowCovered) private var windowCovered
    @Binding var settings: SettingsSection?

    var body: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button("Settings") {
                if settings == nil { settings = .general }
                openWindow(id: "main")
            }
            .keyboardShortcut(",")
            .disabled(windowCovered == true)
        }
    }
}

extension EnvironmentValues {
    /// The app's updater, for Settings' Updates row (CodeConnect › Check for Updates); nil when this build has none.
    @Entry var updates: Updates?
}

extension AppModel {
    /// The one thing to do about a link that is not working (`LinkNotice.macAction`): Try Again where the link can be
    /// asked again, Open Tailscale where Tailscale is off and its app is here, Pair Again where the pairing or its
    /// address has to change. `name` ends the control's id.
    fileprivate func linkAction(pairAgain: @escaping (String) -> Void) -> (title: String, name: String, perform: () -> Void)? {
        let app = TailscaleApp.url
        switch LinkNotice.macAction(linkHealth.notice?.action, tailscaleFound: app != nil) {
        case .tryAgain: return (PeerWords.tryAgain, "tryAgain", { self.connection.retryNow() })
        case .openTailscale:
            guard let app else { return nil }
            return (LinkNotice.openTailscale, "openTailscale", { NSWorkspace.shared.open(app) })
        case .pairAgain:
            guard let address = endpoint?.typedAddress else { return nil }
            return (LinkHealth.pairAgain, "pairAgain", { pairAgain(address) })
        case nil: return nil
        }
    }
}

private extension AgentAccount {
    var settingsID: String { "settings.accounts.\(agent).\(id)" }
    var needsSignIn: Bool { signedOut || reconnectRequired }
}

private extension AccountBook {
    func showsActive(_ row: AgentAccount, for agent: StartAgent) -> Bool {
        let prefs = placement(for: agent)
        return accounts(for: agent).count > 1 && !row.needsSignIn && !row.signingIn
            && !prefs.spread && activeID(for: agent) == row.id
    }
}

private extension UsageWindow {
    var usedLimit: String { "\(usedPercent)% of \(AccountSwitchWords.caption(minutes: windowMinutes).lowercased()) limit used" }
}

struct AccountInspectorPage: View {
    let model: AppModel
    let book: AccountBook
    @State private var selection: (id: String, agent: StartAgent)?
    @State private var reconnecting: AgentAccount?

    private var agents: [StartAgent] {
        [.claude, .codex, .antigravity, .grok, .hermes, .omp, .opencode, .qwenCode, .copilot]
            .filter { model.starter.availableAgents.contains($0) || !book.accounts(for: $0).isEmpty }
    }

    private var selected: AgentAccount? {
        if let selection, let row = book.accounts.first(where: { $0.id == selection.id }) { return row }
        let preferred = selection.map { [$0.agent] } ?? []
        for agent in preferred + agents {
            let rows = book.accounts(for: agent)
            if let row = rows.first(where: { $0.id == book.activeID(for: agent) }) ?? rows.first { return row }
        }
        return nil
    }

    var body: some View {
        ScrollViewReader { page in
            GeometryReader { size in
                let narrow = size.size.width < Theme.size(690)
                let width = min(size.size.width - Theme.size(64), Theme.size(900))
                let gap = Theme.size(22)
                let layout = narrow ? AnyLayout(VStackLayout(alignment: .leading, spacing: Theme.size(16))) :
                    AnyLayout(HStackLayout(alignment: .top, spacing: gap))
                let inset = Theme.size(10)
                ScrollView {
                    VStack(alignment: .leading, spacing: Theme.size(26)) {
                        Text("Accounts").font(Theme.ui(22, .medium)).tracking(Theme.size(-0.22))
                            .accessibilityAddTraits(.isHeader)
                        if let problem = model.accountsProblem ?? model.projectsProblem {
                            Text(problem).font(Theme.ui(13)).foregroundStyle(Theme.red)
                                .accessibilityIdentifier("settings.accounts.problem").id("settings.accounts.problem")
                        }
                        layout {
                            VStack(spacing: Theme.size(5)) {
                                if agents.isEmpty, model.projectsProblem == nil {
                                    Text("No agents available").font(Theme.ui(13)).padding(Theme.size(8))
                                }
                                ForEach(agents) { agent in
                                    if agent != agents.first { Rectangle().fill(Theme.hairline).frame(height: 1).padding(.top, Theme.size(1)) }
                                    group(agent) { choice in
                                        selection = (choice.id, agent)
                                        if narrow { page.scrollTo("settings.accounts.inspector", anchor: .top) }
                                    }
                                }
                            }
                            .padding(Theme.size(7))
                            .frame(maxWidth: .infinity)
                            .frame(width: narrow || selected == nil ? nil : (width - gap) * 1.15 / 2.15)
                            .accountSurface()
                            if let selected, let agent = StartAgent(rawValue: selected.agent) {
                                AccountInspector(model: model, book: book, agent: agent, row: selected)
                                    .id(selected.id).frame(maxWidth: .infinity, alignment: .leading)
                                    .visualEffect { inspector, proxy in
                                        let visible = proxy.bounds(of: .scrollView) ?? .zero
                                        // A tall inspector travels with the list until its last control fits.
                                        let top = visible.minY + min(inset, visible.height - proxy.size.height - inset)
                                        return inspector.offset(y: narrow ? 0 : max(0, top))
                                    }
                                    .id("settings.accounts.inspector")
                            }
                        }
                    }
                    .foregroundStyle(Theme.text).frame(maxWidth: Theme.size(900), alignment: .leading)
                    .padding(.horizontal, Theme.size(32)).padding(.top, Theme.size(64)).padding(.bottom, inset)
                    .frame(maxWidth: .infinity)
                }
                .onChange(of: model.accountsProblem) { _, problem in
                    if narrow, problem != nil { page.scrollTo("settings.accounts.problem", anchor: .top) }
                }
            }
        }
        .padding(.vertical, 1)
        .sheet(item: $reconnecting) { row in
            if let agent = StartAgent(rawValue: row.agent) {
                AddAccountSheet(model: model, agent: agent, reconnecting: row)
            }
        }
    }

    private func group(_ agent: StartAgent, select: @escaping (AgentAccount) -> Void) -> some View {
        let placement = book.placement(for: agent)
        let rows = placement.rows.compactMap { entry in book.accounts.first { $0.id == entry.accountID } }
        return VStack(spacing: 0) {
            HStack(spacing: Theme.size(8)) {
                AgentIcon(AgentKind(agent), size: Theme.size(15)).frame(width: Theme.size(17))
                Text(agent.displayName).font(Theme.ui(14, .medium)).accessibilityAddTraits(.isHeader)
                Spacer()
                let signingIn = book.accounts(for: agent).contains(where: \.signingIn)
                AddAccountButton(model: model, agent: agent, added: select)
                    .opacity(signingIn ? 0 : 1).accessibilityHidden(signingIn)
                    .overlay(alignment: .trailing) {
                        if signingIn { ProgressView().controlSize(.small).accessibilityLabel("Signing in") }
                    }
            }.padding(.horizontal, Theme.size(8)).frame(height: Theme.size(36))
            ForEach(rows) { row in
                let reconnectLabel = Text("Sign in again").accountAction()
                Button { select(row) } label: {
                    HStack(alignment: .firstTextBaseline, spacing: Theme.size(7)) {
                        if rows.count > 1 {
                            Image(systemName: "line.3.horizontal").font(Theme.ui(10)).foregroundStyle(Theme.text3)
                                .draggable(row.id).help("Drag to reorder").accessibilityHidden(true)
                        }
                        VStack(alignment: .leading, spacing: Theme.size(3)) {
                            SettingsItemName(active: book.showsActive(row, for: agent), account: true) {
                                Text(row.displayName).font(Theme.ui(13)).fadingLine()
                            }
                            if !row.needsSignIn, let plan = row.facts?.plan, !plan.isEmpty {
                                Text(plan).font(Theme.ui(12)).foregroundStyle(Theme.text3).fadingLine()
                            }
                        }
                        Spacer(minLength: 0)
                        if !row.needsSignIn, let window = row.facts?.windows.max(by: { $0.usedPercent < $1.usedPercent }) {
                            Text(window.usedLimit).font(Theme.ui(11.5)).foregroundStyle(usageColor(window.usedPercent)).fadingLine()
                        } else if !row.needsSignIn, row.facts?.limitsAvailable == false {
                            Text(AccountSwitchWords.noPlanLimits).font(Theme.ui(11.5)).foregroundStyle(Theme.text3)
                        } else if row.factsPending && !row.needsSignIn {
                            UsageLoadingBar(index: rows.firstIndex(of: row) ?? 0)
                                .frame(width: Theme.size(104), height: Theme.size(8))
                                .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + Theme.size(4.2) }
                                .accessibilityElement(children: .ignore)
                                .accessibilityLabel("Loading usage")
                        }
                        // Reserve the trailing button’s width so a long account name ends before it.
                        if row.needsSignIn { reconnectLabel.fixedSize().hidden() }
                    }
                    .padding(.horizontal, Theme.size(7))
                    .frame(maxWidth: .infinity, minHeight: Theme.size(48), alignment: .leading)
                    .background(selected?.id == row.id ? Theme.selected : .clear, in: RoundedRectangle(cornerRadius: Theme.size(6)))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.hover(radius: Theme.size(6), id: row.settingsID))
                .accessibilityIdentifier(row.settingsID)
                .overlay(alignment: .trailing) {
                    if row.needsSignIn && !row.signingIn {
                        Button {
                            select(row)
                            reconnecting = row
                        } label: { reconnectLabel }
                        .buttonStyle(.hover(radius: Theme.size(7), id: row.settingsID + ".reconnect"))
                        .disabled(model.accountsBusy)
                        .accessibilityIdentifier(row.settingsID + ".reconnect")
                        .padding(.trailing, Theme.size(7))
                    }
                }
                .modifier(AccountMenu(model: model, book: book, agent: agent, row: row, inRow: true))
                .dropDestination(for: String.self) { ids, _ in
                    guard let source = rows.first(where: { $0.id == ids.first }), source.id != row.id,
                        let index = rows.firstIndex(of: row) else { return false }
                    Task { await model.updateAccountSettings(agent: agent, id: source.id, position: index) }
                    return true
                }
                .padding(.bottom, Theme.size(2))
            }
            if rows.count > 1 {
                Text("Drag to reorder").font(Theme.ui(11)).foregroundStyle(Theme.text3)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(Theme.size(8))
            }
        }
    }
}

@MainActor private func usageColor(_ percent: Int) -> Color { percent >= 100 ? Theme.red : percent >= 90 ? Theme.amber : Theme.text2 }

/// Shimmer skeleton bar for pending account usage; stands still as a plain placeholder when Reduce Motion is on.
private struct UsageLoadingBar: View {
    let index: Int
    var fill: Color = Theme.text3.opacity(0.14)
    var peak: Double = 0.36
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static var drawnStill: Bool {
        #if DEBUG
            RenderWindow.isRendering
        #else
            false
        #endif
    }

    var body: some View {
        if reduceMotion || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            Capsule().fill(fill)
        } else {
            TimelineView(.animation(paused: Self.drawnStill)) { context in
                Capsule()
                    .fill(fill)
                    .overlay(alignment: .leading) {
                        GeometryReader { geo in
                            let w = geo.size.width
                            let band = w * 0.55
                            LinearGradient(
                                stops: [
                                    .init(color: .clear, location: 0),
                                    .init(color: Theme.text2.opacity(peak), location: 0.5),
                                    .init(color: .clear, location: 1),
                                ],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                            .frame(width: band)
                            .offset(x: sweepOffset(at: context.date, width: w, band: band))
                        }
                    }
                    .clipShape(Capsule())
            }
        }
    }

    private func sweepOffset(at date: Date, width: CGFloat, band: CGFloat) -> CGFloat {
        if Self.drawnStill {
            let phase: CGFloat = [0.28, 0.52, 0.74, 0.40][index % 4]
            return (phase - 0.25) * width
        }
        let raw = (date.timeIntervalSinceReferenceDate / 2.0 - Double(index) * 0.12)
            .truncatingRemainder(dividingBy: 1.0)
        let progress = raw < 0 ? raw + 1 : raw
        let eased = CGFloat(0.5 - 0.5 * cos(.pi * progress))
        return -band + eased * (width + band)
    }
}

private extension View {
    func accountAction() -> some View {
        font(Theme.ui(12.5)).foregroundStyle(Theme.text).padding(.horizontal, Theme.size(10))
            .frame(height: Theme.size(27)).background(Theme.selected, in: RoundedRectangle(cornerRadius: Theme.size(7)))
    }

    func accountSurface() -> some View {
        background(Theme.cardGround, in: RoundedRectangle(cornerRadius: Theme.size(10)))
            .overlay(RoundedRectangle(cornerRadius: Theme.size(10)).strokeBorder(Theme.hairline))
    }
}

struct AccountInspector: View {
    let model: AppModel
    let book: AccountBook
    let agent: StartAgent
    let row: AgentAccount

    private var usageHeading: String { agent == .antigravity ? "Usage this period · Gemini" : "Usage this period" }
    private var prefs: AgentAccountSettings { book.placement(for: agent) }
    private var divider: some View { Rectangle().fill(Theme.hairline).frame(height: 1) }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.size(16)) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: Theme.size(10)) {
                    AgentIcon(AgentKind(agent), size: Theme.size(18)).frame(width: Theme.size(30), height: Theme.size(30))
                        .background(Theme.hover, in: RoundedRectangle(cornerRadius: Theme.size(8)))
                    VStack(alignment: .leading, spacing: 0) {
                        Text(agent.displayName).font(Theme.ui(11.5)).foregroundStyle(Theme.text3).frame(height: Theme.size(16))
                        SettingsItemName(active: book.showsActive(row, for: agent), account: true) {
                            Text(row.displayName).font(Theme.ui(14, .medium)).fadingLine().frame(height: Theme.size(20))
                        }
                        if !row.needsSignIn, let plan = row.facts?.plan, !plan.isEmpty {
                            Text(plan).font(Theme.ui(11.5)).foregroundStyle(Theme.text3).fadingLine().frame(height: Theme.size(16))
                        }
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "ellipsis").frame(width: Theme.size(26), height: Theme.size(26))
                        .modifier(AccountMenu(model: model, book: book, agent: agent, row: row, inRow: false))
                }.padding(Theme.size(18))
                if !row.needsSignIn, let windows = row.facts?.windows, !windows.isEmpty {
                    divider
                    VStack(alignment: .leading, spacing: Theme.size(14)) {
                        heading(usageHeading)
                        TimelineView(.everyMinute) { time in
                            VStack(spacing: Theme.size(16)) {
                                ForEach(windows, id: \.windowMinutes) { window in meter(window, now: time.date) }
                            }
                        }
                    }.padding(Theme.size(18))
                } else if !row.needsSignIn, row.facts?.limitsAvailable == false {
                    divider
                    Text(AccountSwitchWords.noPlanLimits).foregroundStyle(Theme.text3).padding(Theme.size(18))
                } else if row.factsPending && !row.needsSignIn {
                    divider
                    VStack(alignment: .leading, spacing: Theme.size(14)) {
                        heading(usageHeading)
                        VStack(alignment: .leading, spacing: Theme.size(8)) {
                            UsageLoadingBar(index: 0)
                                .frame(width: Theme.size(104), height: Theme.size(8))
                            UsageLoadingBar(index: 1, fill: Theme.codeGround, peak: 0.28)
                                .frame(height: Theme.size(5))
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Loading usage")
                    }.padding(Theme.size(18))
                } else if !row.needsSignIn, let note = AccountSwitchWords.noUsageNote(for: agent) {
                    divider
                    Text(note).foregroundStyle(Theme.text3).padding(Theme.size(18))
                }
                if let move = model.accountSwitch(for: agent) {
                    if let sentence = move.sentence { Text(sentence).foregroundStyle(Theme.text3).padding(Theme.size(12)) }
                    if let failure = move.failure { Text(failure).foregroundStyle(Theme.amber).padding(Theme.size(12)) }
                }
                if prefs.spread {
                    divider
                    HStack {
                        Text("Use for new sessions")
                        Spacer()
                        if row.signingIn {
                            ProgressView().controlSize(.small).accessibilityLabel("Signing in")
                        } else {
                            SettingsSwitch(label: "Use for new sessions", id: row.settingsID + ".enabled", isOn: Binding(
                                get: { !row.needsSignIn && prefs.rows.first(where: { $0.accountID == row.id })?.enabled == true },
                                set: { value in Task { await model.updateAccountSettings(agent: agent, id: row.id, enabled: value) } }))
                                .disabled(row.needsSignIn || model.accountsBusy)
                        }
                    }.padding(.horizontal, Theme.size(18)).padding(.vertical, Theme.size(13))
                }
            }.accountSurface()
            if prefs.spread || book.accounts(for: agent).count > 1 {
                VStack(alignment: .leading, spacing: Theme.size(4)) {
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: Theme.size(4)) {
                            heading("Spread usage across my subscriptions")
                            Text("\(agent.displayName) on this Mac").foregroundStyle(Theme.text3).frame(minHeight: Theme.size(18))
                        }
                        Spacer()
                        SettingsSwitch(label: "Spread usage across my subscriptions", id: row.settingsID + ".spread", isOn: Binding(
                            get: { prefs.spread }, set: { value in Task { await model.updateAccountSettings(agent: agent, spread: value) } }))
                            .disabled(model.accountsBusy)
                    }
                    Text(!prefs.spread ? "New sessions use the active account." : [.claude, .codex, .antigravity].contains(agent) ?
                        "New sessions use the enabled account with the most room for the model. Your order breaks ties." :
                        "\(agent.displayName) uses enabled accounts in the order shown.")
                        .foregroundStyle(Theme.text3).lineSpacing(Theme.size(3)).fixedSize(horizontal: false, vertical: true)
                }.padding(.horizontal, Theme.size(18)).padding(.top, Theme.size(16)).padding(.bottom, Theme.size(15)).accountSurface()
            }
        }
        .font(Theme.ui(12.5)).foregroundStyle(Theme.text)
    }

    private func heading(_ text: String) -> some View { Text(text).font(Theme.ui(13, .medium)).frame(minHeight: Theme.size(20)).accessibilityAddTraits(.isHeader) }

    private func meter(_ window: UsageWindow, now: Date) -> some View {
        let color = usageColor(window.usedPercent)
        return VStack(alignment: .leading, spacing: Theme.size(6)) {
            Text(window.usedLimit).foregroundStyle(color)
                .frame(maxWidth: .infinity, minHeight: Theme.size(16), alignment: .leading)
            GeometryReader { size in
                ZStack(alignment: .leading) {
                    Capsule().fill(Theme.codeGround)
                    Capsule().fill(color).frame(width: size.size.width * CGFloat(max(0, min(100, window.usedPercent))) / 100)
                }
            }.frame(height: Theme.size(5))
            if let reset = AccountSwitchWords.resets(window, now: now) {
                Text(reset.prefix(1).uppercased() + reset.dropFirst()).font(Theme.ui(11.5)).frame(height: Theme.size(16))
            }
        }.foregroundStyle(Theme.text3)
    }
}

private struct AccountMenu: ViewModifier {
    let model: AppModel
    let book: AccountBook
    let agent: StartAgent
    let row: AgentAccount
    let inRow: Bool
    @Environment(RowMenu.self) private var menu
    @State private var rect = CGRect.zero
    @State private var removing: AgentAccount?

    func body(content: Content) -> some View {
        Group {
            if inRow {
                content.onRightClick { show(at: CGRect(origin: $0, size: .zero)) }
            } else {
                Button { show(at: rect) } label: { content }
                    .buttonStyle(.hover(radius: Theme.size(6), id: row.settingsID + ".more"))
                    .disabled(model.accountsBusy)
                    .accessibilityLabel("Account menu for \(row.displayName)").accessibilityIdentifier(row.settingsID + ".more")
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { rect = $0 }
            }
        }
        .confirmation($removing) { account in
            Confirmation(title: "Remove \(account.displayName)?", message: "This removes \(account.displayName) from CodeConnect.",
                answers: [.init(title: "Cancel", kind: .cancel, id: "settings.accounts.remove.cancel"),
                    .init(title: "Remove", kind: .destructive, id: "settings.accounts.remove.confirm") { Task { await model.removeAccount(accountID: account.id) } }])
        }
    }

    private func show(at rect: CGRect) {
        guard !model.accountsBusy else { return }
        let prefs = book.placement(for: agent)
        var actions: [RowMenu.Item] = []
        func add(_ key: String, _ title: String, _ symbol: String, enabled: Bool = true,
                 destructive: Bool = false, _ perform: @escaping () -> Void) {
            actions.append(.init(id: row.settingsID + "." + key, title: title, symbol: symbol,
                                 destructive: destructive, enabled: enabled, perform: perform))
        }
        let rows = book.accounts(for: agent)
        if let index = prefs.rows.firstIndex(where: { $0.accountID == row.id }) {
            if !prefs.spread, book.activeID(for: agent) != row.id {
                add("activate", "Use this account", "checkmark", enabled: !row.needsSignIn && !row.signingIn) {
                    Task { await model.activateAccount(agent: agent, accountID: row.id) }
                }
            }
            if rows.count > 1 {
                add("moveUp", "Move up", "arrow.up", enabled: index > 0) {
                    Task { await model.updateAccountSettings(agent: agent, id: row.id, position: index - 1) }
                }
                add("moveDown", "Move down", "arrow.down", enabled: index + 1 < prefs.rows.count) {
                    Task { await model.updateAccountSettings(agent: agent, id: row.id, position: index + 1) }
                }
            }
        }
        add("remove", "Remove account", PanelSymbol.remove, destructive: true) { removing = row }
        menu.toggle(rect, owner: row.settingsID + ".more", items: actions, trailing: !inRow)
    }
}
