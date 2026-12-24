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
                // The chevron in the sections' icon column and the name on their names (`row`).
                HStack(spacing: Theme.size(10)) {
                    Image(systemName: "chevron.left").font(.system(size: Theme.size(10.5), weight: .medium)).foregroundStyle(Theme.text2)
                        .frame(width: Theme.size(15))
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
                Text(each.title).font(Theme.ui(13)).foregroundStyle(selected ? Theme.text : Theme.restingTitle())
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

/// The page type's switch, 30×18: off, the chrome ink at 14% (the strong rule's with Increase Contrast) with its knob at
/// the left; on, the accent with its knob at the right. The knob is white in light; in dark it is the text colour off and
/// the window's on.
struct SettingsSwitch: View {
    let label: String
    let id: String
    @Binding var isOn: Bool

    var body: some View {
        Button {
            isOn.toggle()
        } label: {
            ZStack(alignment: isOn ? .trailing : .leading) {
                Capsule().fill(isOn ? Theme.accent : Theme.switchTrack)
                Circle()
                    .fill(Theme.palette.isDark ? (isOn ? Theme.window : Theme.text) : .white)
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
                    Text("Active").font(Theme.ui(11, .medium))
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Active")
                .foregroundStyle(Theme.text2)
                .frame(height: Theme.size(17))
                .fixedSize()
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// The chosen row's tag, after its name (Active in Accounts): a capsule of the theme's chrome ink at 6%, 11.5 pt
/// medium in the second grey, no outline.
struct SelectedRowTag: View {
    let words: String

    init(_ words: String) { self.words = words }

    var body: some View {
        Text(words).font(Theme.ui(11.5, .medium)).foregroundStyle(Theme.text2)
            .padding(.horizontal, Theme.size(8)).frame(height: Theme.size(18))
            .background(Theme.tagFill, in: Capsule())
            .fixedSize()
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
                SettingsRow(title: version, line: Updates.checkedLine(updates, at: context.date)) {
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

/// A computer's ⋯ (28 pt, t2): its menu holds Remove <name> in red, which asks first and waits while sessions of the
/// computer are in sandboxes. It stays pressed (the selection
/// fill, t1) while its menu is open and while that ask is.
private struct ComputerMore: View {
    @Environment(RowMenu.self) private var menu
    @Environment(Machines.self) private var machines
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
        let held = ComputerRemoval.inSandboxes(machines.sessionsInSandboxes(of: computer.machineID))
        items.append(
            RowMenu.Item(
                id: "settings.computer.\(id).remove", title: "Remove \(name)", symbol: PanelSymbol.remove,
                destructive: true, enabled: held == nil, detail: held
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
                // Keep the scroll position and presented sheets across a request.
                AccountsPage(model: model, book: book)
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
}

/// Settings › Accounts: each agent a group of its accounts, with a column for each usage window its accounts report, then
/// Add Account; under the card, Spread usage where the agent has more than one account. The account in use wears Active:
/// clicking a row, the Active one too, moves the agent's sessions still on another account to it (a signed-out one asks
/// to sign in again instead), dragging a row reorders it, and its ⋯ holds Use for New Sessions, which leaves running
/// sessions where they are, and Remove.
struct AccountsPage: View {
    let model: AppModel
    let book: AccountBook
    @State private var reconnecting: AgentAccount?
    /// The Claude account being allowed in sandboxes.
    @State private var allowing: AgentAccount?
    @State private var removing: AgentAccount?

    private var agents: [StartAgent] {
        [.claude, .codex, .antigravity, .grok, .hermes, .omp, .opencode, .qwenCode, .copilot]
            .filter { model.starter.availableAgents.contains($0) || !book.accounts(for: $0).isEmpty }
    }

    var body: some View {
        ScrollView {
            SettingsColumn(
                title: SettingsSection.accounts.title,
                intro: AccountSwitchWords.intro(spreading: book.everyAgentSpreads)
            ) {
                if let problem = model.accountsProblem ?? model.projectsProblem {
                    Text(problem).font(Theme.ui(13)).foregroundStyle(Theme.red)
                        .accessibilityIdentifier("settings.accounts.problem")
                }
                if agents.isEmpty, model.projectsProblem == nil {
                    SettingsRow(title: "No agents available", line: nil) { EmptyView() }
                }
                ForEach(agents) {
                    AgentAccounts(
                        model: model, book: book, agent: $0, reconnecting: $reconnecting, allowing: $allowing, removing: $removing)
                }
            }
        }
        .sheet(item: $reconnecting) { row in
            if let agent = StartAgent(rawValue: row.agent) {
                AddAccountSheet(model: model, agent: agent, reconnecting: row)
            }
        }
        .sheet(item: $allowing) { AddAccountSheet(model: model, allowingInSandboxes: $0) }
        .confirmation($removing) { account in
            Confirmation(
                title: "Remove \(account.rowTitle)?", message: "This removes \(account.rowTitle) from CodeConnect.",
                answers: [
                    .init(title: "Cancel", kind: .cancel, id: "settings.accounts.remove.cancel"),
                    .init(title: "Remove", kind: .destructive, id: "settings.accounts.remove.confirm") {
                        Task { await model.removeAccount(accountID: account.id) }
                    },
                ])
        }
    }
}

/// One agent's group: its name over the headings of its usage columns, its accounts in the order the person put them,
/// Add Account, and under the card the switch and the move in progress.
private struct AgentAccounts: View {
    let model: AppModel
    let book: AccountBook
    let agent: StartAgent
    @Binding var reconnecting: AgentAccount?
    @Binding var allowing: AgentAccount?
    @Binding var removing: AgentAccount?

    var body: some View {
        let prefs = book.placement(for: agent)
        let rows = prefs.rows.compactMap { entry in book.accounts.first { $0.id == entry.accountID } }
        let columns = book.usageColumns(for: agent)
        let signingIn = rows.contains(where: \.signingIn)
        VStack(alignment: .leading, spacing: Theme.size(12)) {
            SettingsGroup(
                title: agent.displayName,
                accessory: {
                    HStack(spacing: 0) {
                        ForEach(columns, id: \.self) { minutes in
                            Text("\(AccountSwitchWords.caption(minutes: minutes)) used").font(Theme.ui(12.5)).foregroundStyle(Theme.text3)
                                .frame(width: AccountRow.columnWidth, alignment: .trailing)
                        }
                        Color.clear.frame(width: AccountRow.trailingSpace, height: 1)
                    }
                }
            ) {
                ForEach(rows) { row in
                    AccountRow(
                        model: model, book: book, agent: agent, row: row, rows: rows, columns: columns,
                        reconnecting: $reconnecting, allowing: $allowing, removing: $removing)
                }
                HStack {
                    AddAccountButton(model: model, agent: agent)
                        .opacity(signingIn ? 0 : 1).accessibilityHidden(signingIn)
                        .overlay(alignment: .leading) {
                            if signingIn { ProgressView().controlSize(.small).accessibilityLabel("Signing in") }
                        }
                    Spacer()
                }
                .padding(.horizontal, Theme.size(16))
                .frame(minHeight: Theme.size(46))
            }
            // Also while Spread usage is on with one account left: the computer keeps the setting, and this is where it ends.
            if rows.count > 1 || prefs.spread {
                HStack {
                    Text("Spread usage across my subscriptions").font(Theme.ui(13)).foregroundStyle(Theme.text2)
                    Spacer()
                    SettingsSwitch(
                        label: "Spread usage across my subscriptions", id: "settings.accounts.\(agent.rawValue).spread",
                        isOn: Binding(
                            get: { prefs.spread },
                            set: { value in Task { await model.updateAccountSettings(agent: agent, spread: value) } })
                    )
                    .disabled(model.accountsBusy)
                }
                .padding(.leading, Theme.size(2)).padding(.trailing, Theme.size(16))
            }
            if let move = model.accountSwitch(for: agent) {
                if let sentence = move.sentence {
                    Text(sentence).font(Theme.ui(13)).foregroundStyle(Theme.text3).padding(.leading, Theme.size(2))
                }
                if let failure = move.failure {
                    Text(failure).font(Theme.ui(13)).foregroundStyle(Theme.amber).padding(.leading, Theme.size(2))
                }
            }
        }
    }
}

/// An account's row: its name, with the Active tag when it is the one in use, over its address and plan (or, signed
/// out, that in amber); a figure over its reset time for each usage column; and its ⋯.
private struct AccountRow: View {
    let model: AppModel
    let book: AccountBook
    let agent: StartAgent
    let row: AgentAccount
    let rows: [AgentAccount]
    let columns: [Int]
    @Binding var reconnecting: AgentAccount?
    @Binding var allowing: AgentAccount?
    @Binding var removing: AgentAccount?
    @Environment(RowMenu.self) private var menu

    static var columnWidth: CGFloat { Theme.size(118) }
    /// The gap before the ⋯ and the ⋯ itself, at the row's trailing end.
    static var trailingSpace: CGFloat { Theme.size(14) + AccountMore.side }

    var body: some View {
        Button(action: choose) {
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: Theme.size(3)) {
                    HStack(spacing: Theme.size(8)) {
                        Text(row.rowTitle).font(Theme.ui(13)).foregroundStyle(Theme.text).fadingLine()
                        if book.showsActive(row, for: agent) { SelectedRowTag("Active") }
                    }
                    if row.needsSignIn {
                        Text("Signed out").font(Theme.ui(13)).foregroundStyle(Theme.amber)
                    } else if let detail = row.rowDetail {
                        Text(detail).font(Theme.ui(13)).foregroundStyle(Theme.text3).fadingLine()
                    }
                }
                Spacer(minLength: Theme.size(12))
                figures
                Color.clear.frame(width: Self.trailingSpace, height: 1)
            }
            .padding(.horizontal, Theme.size(10))
            .padding(.vertical, Theme.size(11))
            .frame(maxWidth: .infinity, minHeight: Theme.size(60), alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.hover(radius: Theme.size(6), id: row.settingsID))
        .disabled(row.signingIn)
        .accessibilityIdentifier(row.settingsID)
        .draggable(row.id)
        .dropDestination(for: String.self) { ids, _ in
            guard let source = rows.first(where: { $0.id == ids.first }), source.id != row.id,
                let index = rows.firstIndex(of: row) else { return false }
            Task { await model.updateAccountSettings(agent: agent, id: source.id, position: index) }
            return true
        }
        .onRightClick { open(at: CGRect(origin: $0, size: .zero), trailing: false) }
        .overlay(alignment: .trailing) {
            AccountMore(
                id: moreID, name: row.rowTitle, pressed: menu.shown?.owner == moreID || removing?.id == row.id,
                disabled: model.accountsBusy
            ) { open(at: $0, trailing: true) }
            .padding(.trailing, Theme.size(10))
        }
        .padding(.horizontal, Theme.size(6))
    }

    private var moreID: String { row.settingsID + ".more" }

    /// The row's menu: Use for New Sessions, checked when new sessions use the account; for a Claude account Allow in
    /// Sandboxes, checked while it is allowed; and Remove, in red and set apart.
    private func open(at rect: CGRect, trailing: Bool) {
        guard !model.accountsBusy else { return }
        let used = book.usesForNewSessions(row, for: agent)
        let spread = book.placement(for: agent).spread
        var items: [RowMenu.Item] = [
            .init(
                id: row.settingsID + ".use", title: "Use for New Sessions", symbol: used ? "checkmark" : "", destructive: false,
                // Without Spread usage the account in use can only be left by choosing another.
                enabled: !row.needsSignIn && !row.signingIn && (spread || !used)
            ) { Task { await model.setUsedForNewSessions(row, !used) } }
        ]
        if model.allowsInSandboxes(agent) {
            items.append(.init(
                id: row.settingsID + ".sandboxes", title: SandboxStateWords.allow, symbol: row.sandboxes ? "checkmark" : "cloud",
                destructive: false, enabled: !row.signingIn
            ) { allowing = row })
        }
        items.append(.init(
            id: row.settingsID + ".remove", title: "Remove \(row.rowTitle)", symbol: PanelSymbol.remove, destructive: true
        ) { removing = row })
        menu.toggle(rect, owner: moreID, items: items, trailing: trailing)
    }

    private func choose() {
        if row.needsSignIn {
            if !model.accountsBusy { reconnecting = row }
        } else if !book.placement(for: agent).spread {
            // The Active row too: its agent's sessions still on another account move to it, and the computer moves none
            // already there. With Spread usage on several accounts are in use, so there is none to move the sessions to.
            Task { await model.choose(row) }
        }
    }

    /// One column per window length of the group; a row with none of its own says why or waits.
    @ViewBuilder private var figures: some View {
        if row.needsSignIn {
            EmptyView()
        } else if columns.isEmpty || row.facts?.windows.isEmpty != false {
            note
        } else {
            TimelineView(.everyMinute) { time in
                HStack(spacing: 0) {
                    ForEach(columns, id: \.self) { minutes in
                        figure(row.facts?.windows.first { $0.windowMinutes == minutes }, now: time.date)
                    }
                }
            }
        }
    }

    @ViewBuilder private func figure(_ window: UsageWindow?, now: Date) -> some View {
        VStack(alignment: .trailing, spacing: Theme.size(2)) {
            if let window {
                Text("\(window.usedPercent)%").font(Theme.ui(13.5)).foregroundStyle(window.usedPercent >= 100 ? Theme.red : Theme.text)
                if let reset = AccountSwitchWords.resets(window, now: now) {
                    Text(reset).font(Theme.ui(12.5)).foregroundStyle(Theme.text3)
                }
            }
        }
        .frame(width: Self.columnWidth, alignment: .trailing)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(window.map { "\($0.usedPercent)% of \(AccountSwitchWords.caption(minutes: $0.windowMinutes).lowercased()) limit used" } ?? "")
        .accessibilityValue(window.flatMap { AccountSwitchWords.resets($0, now: now) } ?? "")
    }

    /// What stands where figures would: the agent's word that its plan has no limits or that it reports no usage, or, while
    /// they are being read, a placeholder.
    @ViewBuilder private var note: some View {
        if row.facts?.limitsAvailable == false {
            Text(AccountSwitchWords.noPlanLimits).font(Theme.ui(12.5)).foregroundStyle(Theme.text3)
        } else if row.factsPending {
            UsageLoadingBar(index: rows.firstIndex(of: row) ?? 0)
                .frame(width: Theme.size(104), height: Theme.size(8))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Loading usage")
        } else if let note = AccountSwitchWords.noUsageNote(for: agent) {
            Text(note).font(Theme.ui(12.5)).foregroundStyle(Theme.text3)
        }
    }
}

/// A row's ⋯ (28 pt, t2); it stays pressed while its menu is open.
private struct AccountMore: View {
    let id: String
    let name: String
    let pressed: Bool
    let disabled: Bool
    let open: (CGRect) -> Void
    @State private var frame: CGRect = .zero

    static var side: CGFloat { Theme.size(28) }

    var body: some View {
        Button { open(frame) } label: {
            Image(systemName: "ellipsis").font(.system(size: Theme.size(12), weight: .semibold))
                .foregroundStyle(pressed ? Theme.text : Theme.text2)
                .frame(width: Self.side, height: Self.side)
                .background(pressed ? Theme.selected : .clear, in: RoundedRectangle(cornerRadius: Theme.size(7)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.hover(radius: Theme.size(7), id: id))
        .focusable(false)
        .disabled(disabled)
        .help("More")
        .accessibilityLabel("Account menu for \(name)")
        .accessibilityIdentifier(id)
        .accessibilityValue(pressed ? "open" : "closed")
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame = $0 }
        #if DEBUG
            .task {
                guard RenderWindow.openAccountMenu == id else { return }
                // After the render has sized and placed its window, as a click comes on a window at rest.
                try? await Task.sleep(for: .seconds(1))
                open(frame)
            }
        #endif
    }
}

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

