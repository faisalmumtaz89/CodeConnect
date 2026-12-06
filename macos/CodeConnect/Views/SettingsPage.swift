import AppKit
import CodeConnectKit
import SwiftUI

/// Settings' sections, in the list's order, under their group headings.
enum SettingsSection: String, CaseIterable, Identifiable {
    case general, appearance, computers, folders, accounts

    var id: String { "settings.section.\(rawValue)" }

    var title: String {
        switch self {
        case .general: "General"
        case .appearance: "Appearance"
        case .computers: "Computers"
        case .folders: FolderWords.paneTitle
        case .accounts: "Accounts"
        }
    }

    var icon: Image { Image(self == .general ? "nut" : "settings-\(rawValue)") }

    /// The heading a section starts, when it is the first under it.
    var group: String? {
        switch self {
        case .general, .appearance: nil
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

/// This Mac's agents and the accounts they start on. A service that keeps accounts per agent (minor 48) is asked for
/// them each time the section opens: per agent its Default, then the accounts added, oldest first, a check on the one
/// new runs use, a click on another to use it, and Add Account. Only the account in use is known to be signed in or
/// not, by the agents' own answer; the others carry no such word. An older service shows which agents are signed in,
/// and nothing it cannot change.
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

    /// Where the computer keeps accounts per agent and its link is up, the accounts; otherwise its agents' sign-ins.
    private var keeps: Bool { model.map { $0.keepsAccounts && $0.linkHealth.notice == nil } ?? false }

    var body: some View {
        Group {
            if let model, keeps, model.supportsAccountSettings, let book = model.accountBook {
                AccountInspectorPage(model: model, book: book)
            } else {
                ScrollView { legacy }
            }
        }
        // Asked again when the link comes back, so a refusal from before is gone once it asks.
        .task(id: "\(model?.machineID ?? "")\(model?.connection.phase.isConnected == true)") {
            model?.listProjects()
            await model?.loadAccounts()
        }
        // And when the person comes back from a sign-in in Terminal: the computer reads the sign-ins again.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await model?.loadAccounts() }
        }
    }

    private var legacy: some View {
        SettingsColumn(
            title: SettingsSection.accounts.title,
            intro: keeps
                ? "Each agent uses the account marked here. Click another to move its sessions to it."
                : "The accounts Claude Code and Codex use on this Mac."
        ) {
            if let model, keeps {
                // Every agent installed on this Mac, by one rule: its accounts where the computer keeps them (its
                // descriptor says), else its Default and how it signs in.
                ForEach(StartAgent.allCases.filter(model.starter.availableAgents.contains)) { agent in
                    if model.keepsAccounts(for: agent) {
                        AgentAccounts(model: model, agent: agent)
                    } else {
                        AgentSignInGroup(model: model, agent: agent)
                    }
                }
                if let problem = model.accountsProblem {
                    Text(problem).font(Theme.ui(13)).foregroundStyle(Theme.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("settings.accounts.problem")
                }
            } else {
                SettingsGroup(title: "On this Mac") {
                    if let model, let notice = model.linkHealth.notice {
                        // Its link is down or not yet up: what the computers' rows say about it, in the place of an
                        // answer its service can't stand behind now. The rows come back when it answers again.
                        SettingsRow(title: notice.title, line: notice.sentence) { EmptyView() }
                    } else if let model, !model.starter.agents.isEmpty {
                        ForEach(model.starter.agents, id: \.agent) { status in
                            let installed = model.starter.availableAgents.contains(status.agent)
                            // A missing agent's own sentence says why; a signed-in state needs none.
                            SettingsRow(title: status.agent.displayName, line: installed ? nil : status.detail) {
                                SettingsState(words: AccountWords.state(status, installed: installed))
                            }
                        }
                    } else if model == nil, setup.settled {
                        SettingsRow(title: "This Mac isn’t set up yet", line: "Set Up in General sets it up.") { EmptyView() }
                    } else {
                        SettingsRow(title: "Asking this Mac", line: nil) { EmptyView() }
                    }
                }
            }
        }

    }
}

/// An agent that keeps one sign-in of its own and no accounts here (Antigravity, minor 51), drawn as an accounts group
/// with its Default alone: its plan as the agent names it, "Signed in" when it names none, "Signed out", signing in,
/// or "As set up on this Mac" before the Mac has said. Its "…" holds Sign In signed out and Sign Out signed in; the
/// sign-out is confirmed. No account is added or chosen here.
private struct AgentSignInGroup: View {
    let model: AppModel
    let agent: StartAgent
    @State private var signingOut = false

    var body: some View {
        let book = model.accountBook
        let signIn = book?.agentSignIn(for: agent)
        let facts = book?.defaultFacts(for: agent)
        let columns = AccountRow.columns([facts].compactMap { $0 })
        VStack(alignment: .leading, spacing: Theme.size(12)) {
            HStack(alignment: .center, spacing: 0) {
                Text(agent.displayName).font(Theme.ui(14, .medium)).foregroundStyle(Theme.text)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                AccountRow.headings(columns)
            }
            .padding(.leading, Theme.size(2))
            .padding(.trailing, Theme.size(16))
            SettingsCard {
                if book != nil {
                    AccountRow(
                        model: model, agent: agent, id: nil, facts: facts, label: "Default",
                        signedOut: signIn?.signedOut ?? false, signingIn: signIn?.signingIn ?? false,
                        note: signIn?.line(plan: facts?.plan) ?? agent.signInLine, columns: columns, inUse: true,
                        choose: {}, acts: model.signsAgentsIn ? signIn?.acts ?? [] : [], remove: {},
                        signOut: { signingOut = true })
                } else {
                    Text("Asking this Mac").font(Theme.ui(13)).foregroundStyle(Theme.text3)
                        .frame(maxWidth: .infinity, minHeight: Theme.size(60), alignment: .leading).padding(.horizontal, Theme.size(16))
                }
            }
        }
        .confirmation(Binding(get: { signingOut ? agent : nil }, set: { signingOut = $0 != nil })) { agent in
            Confirmation(
                title: "Sign Out of \(agent.displayName)?",
                message: "\(agent.displayName) sessions on this Mac stop working until it’s signed in again.",
                answers: [
                    .init(title: "Cancel", kind: .cancel, id: "settings.accounts.signOut.cancel"),
                    .init(title: "Sign Out", kind: .destructive, id: "settings.accounts.signOut.confirm") {
                        Task { await model.signOutAgent(agent) }
                    },
                ])
        }
        #if DEBUG
            .task { if RenderWindow.confirm == "signOut" { signingOut = true } }
        #endif
    }
}

/// One agent's accounts on this Mac, as design A draws them (decision 307): its Default, then the accounts added,
/// each by the email its agent signs in as and its plan beneath; the share used of each window the agent names, in
/// columns captioned on the group's title line; the row in use marked beside its name; a click on
/// another uses it. "…" on hover (and a right-click) holds Sign In Again on a signed-out row and Remove on an added
/// one. "Add Account" is the group's quiet last row: it adds an account and starts its sign-in in the browser at once,
/// no name asked (the row reads its email once signed in). Under the group, a switch in progress in words. An agent with
/// a sign-in of its own (Antigravity) shows it on its Default: its line, Sign In and Sign Out, the sign-out confirmed.
struct AgentAccounts: View {
    let model: AppModel
    let agent: StartAgent
    @State private var removing: AgentAccount?
    @State private var signingOut = false

    /// The windows the agent names across its accounts, in the order it names them: the group's columns.
    private func columns(_ book: AccountBook) -> [String] {
        AccountRow.columns(([book.defaultFacts(for: agent)] + book.accounts(for: agent).map(\.facts)).compactMap { $0 })
    }

    var body: some View {
        let book = model.accountBook
        let active = book?.activeID(for: agent)
        let columns = book.map(columns) ?? []
        VStack(alignment: .leading, spacing: Theme.size(12)) {
            HStack(alignment: .center, spacing: 0) {
                Text(agent.displayName).font(Theme.ui(14, .medium)).foregroundStyle(Theme.text)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                AccountRow.headings(columns)
            }
            .padding(.leading, Theme.size(2))
            .padding(.trailing, Theme.size(16))
            SettingsCard {
                if let book {
                    let signIn = book.agentSignIn(for: agent)
                    AccountRow(
                        model: model, agent: agent, id: nil, facts: book.defaultFacts(for: agent), label: "Default",
                        signedOut: signIn?.signedOut ?? false, signingIn: signIn?.signingIn ?? false,
                        note: signIn?.line(plan: book.defaultFacts(for: agent)?.plan), columns: columns,
                        inUse: active == nil, choosable: signIn?.choosable ?? true,
                        choose: { await model.chooseDefault(agent) },
                        acts: model.signsAgentsIn ? signIn?.acts ?? [] : [], remove: {},
                        signOut: { signingOut = true })
                    ForEach(book.accounts(for: agent)) { account in
                        AccountRow(
                            model: model, agent: agent, id: account.id, facts: account.facts, label: account.displayName,
                            signedOut: account.signedOut, signingIn: account.signingIn,
                            note: account.identityNote ?? (account.notSeparate ? AccountSwitchWords.notSeparate : nil), columns: columns, inUse: active == account.id,
                            choosable: !account.signedOut && !account.signingIn, choose: { await model.choose(account) }, acts: AccountRowAct.acts(for: account),
                            remove: { removing = account })
                    }
                    Button { Task { await model.addAccount(agent: agent) } } label: {
                        HStack(spacing: Theme.size(14)) {
                            Image(systemName: "plus").font(.system(size: Theme.size(11))).foregroundStyle(Theme.text3)
                                .frame(width: AccountRow.lead)
                            Text("Add Account").font(Theme.ui(13)).foregroundStyle(Theme.text2)
                            Spacer()
                        }
                        .padding(.horizontal, Theme.size(16))
                        .frame(height: Theme.size(48))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.hover(radius: Theme.size(6), id: "settings.accounts.\(agent.rawValue).add"))
                    .disabled(!model.canAddAccount(agent: agent))
                    .accessibilityIdentifier("settings.accounts.\(agent.rawValue).add")
                } else {
                    // Not yet answered: no account is shown as in use before the computer says which.
                    Text("Asking this Mac").font(Theme.ui(13)).foregroundStyle(Theme.text3)
                        .frame(maxWidth: .infinity, minHeight: Theme.size(60), alignment: .leading).padding(.horizontal, Theme.size(16))
                }
            }
            if let move = switchInProgress {
                if let sentence = move.sentence { line(sentence, Theme.text3, id: "switching") }
                if let failure = move.failure { line(failure, Theme.amber, id: "switchFailed") }
            }
        }
        .confirmation(Binding(get: { removing }, set: { removing = $0 })) { account in
            Confirmation(
                title: "Remove \(account.facts?.email ?? account.label)?",
                message: "\(agent.displayName) signs it out of this Mac. New sessions use another account.",
                answers: [
                    .init(title: "Cancel", kind: .cancel, id: "settings.accounts.remove.cancel"),
                    .init(title: "Remove", kind: .destructive, id: "settings.accounts.remove.confirm") {
                        Task { await model.removeAccount(accountID: account.id) }
                    },
                ])
        }
        .confirmation(Binding(get: { signingOut ? agent : nil }, set: { signingOut = $0 != nil })) { agent in
            Confirmation(
                title: "Sign Out of \(agent.displayName)?",
                message: "\(agent.displayName) sessions on this Mac stop working until it’s signed in again.",
                answers: [
                    .init(title: "Cancel", kind: .cancel, id: "settings.accounts.signOut.cancel"),
                    .init(title: "Sign Out", kind: .destructive, id: "settings.accounts.signOut.confirm") {
                        Task { await model.signOutAgent(agent) }
                    },
                ])
        }
    }

    /// The switch in progress, as the sessions' own summaries say it.
    private var switchInProgress: AccountSwitch? {
        #if DEBUG
            if let fixture = AccountSwitch.fixture { return fixture }
        #endif
        return model.accountSwitch(for: agent)
    }

    private func line(_ text: String, _ color: Color, id: String) -> some View {
        Text(text).font(Theme.ui(13)).foregroundStyle(color).fixedSize(horizontal: false, vertical: true)
            .padding(.leading, Theme.size(2))
            .accessibilityIdentifier("settings.accounts.\(agent.rawValue).\(id)")
    }
}

/// One account's row, the whole of it the choice: the email (else its name) and its plan, "Signed out" in amber, or
/// its quiet note beneath; the Default titled "Default", its email · plan beneath; its figures under the group's columns, right-aligned, an empty cell where it names no such
/// window. In use: the Settings selection fill and an Active mark beside the name; a sign-in waiting on the browser: a spinner there.
/// Under the pointer: a choosable row takes the hover fill and pointing hand, and a row with acts shows a "…" at the
/// trailing edge opening the window's row menu (`RowMenu`), as a run's does (`RunMore`); a right-click on the row opens
/// the same menu at the pointer. The "…" stands over the row's button, never inside it, so a click anywhere on it never
/// chooses the row.
private struct AccountRow: View {
    let model: AppModel
    let agent: StartAgent
    let id: String?
    let facts: AccountFacts?
    let label: String
    let signedOut: Bool
    let signingIn: Bool
    let note: String?
    let columns: [String]
    let inUse: Bool
    /// Whether clicking this row when not in use acts (`false` on a Default whose own sign-in is already waiting on the
    /// browser).
    var choosable = true
    /// What a click does: use it, or sign a signed-out one in again (`AppModel.choose`).
    let choose: () async -> Void
    /// What its "…" offers (`AccountRowAct.acts`); none, no "…".
    let acts: [AccountRowAct]
    /// Remove: asks first, by the page's card.
    let remove: () -> Void
    /// Sign Out of an agent's own sign-in: asks first, by its group's card.
    var signOut: () -> Void = {}
    /// The columns' headings on the group's title line: "<length> used" over each.
    static func headings(_ columns: [String]) -> some View {
        HStack(spacing: Theme.size(10)) {
            ForEach(columns, id: \.self) { caption in
                Text("\(caption) used").fadingLine().frame(width: column, alignment: .trailing)
            }
        }
        .font(Theme.ui(12.5)).foregroundStyle(Theme.text3)
    }

    /// The windows `all` name, in the order they name them, by caption: a group's columns.
    static func columns(_ all: [AccountFacts]) -> [String] {
        var seen: [String] = []
        for limit in all.flatMap({ ReplyBar.limits($0, now: .now) }) where !seen.contains(limit.caption) {
            seen.append(limit.caption)
        }
        return seen
    }
    @Environment(RowMenu.self) private var menu
    @State private var hovered = false
    @State private var moreFrame: CGRect = .zero

    static var lead: CGFloat { Theme.size(14) }
    /// A figure's column, as the board draws it: its longest countdown line ("resets in 47h 59m" at 12.5 pt) fits.
    static var column: CGFloat { Theme.size(104) }
    private var rowID: String { "settings.accounts.\(agent.rawValue).\(id ?? "default")" }
    private var moreID: String { "\(rowID).more" }
    private var menuOpen: Bool { menu.shown?.owner == moreID }
    /// Under the pointer, or drawn as if (a test launch's `-CC_HOVER <row id>`).
    private var lit: Bool { hovered || HoverButtonStyle.forced(rowID) }

    private var showsMore: Bool { !acts.isEmpty && (lit || menuOpen || HoverButtonStyle.forced(moreID)) }

    var body: some View {
        let canChoose = !inUse && choosable
        Button {
            guard canChoose else { return }
            Task { await choose() }
        } label: {
            HStack(spacing: Theme.size(14)) {
                ZStack {
                    Color.clear
                    if signingIn {
                        ProgressView().controlSize(.mini)
                    }
                }
                .frame(width: Self.lead, height: Theme.size(16))
                .opacity(showsMore ? 0 : 1)
                // Every row stands two lines tall; one with no second line centres its name on the row, as
                // its figures are.
                ZStack(alignment: .leading) {
                    VStack(alignment: .leading, spacing: Theme.size(3)) {
                        Text(" ").font(Theme.ui(13))
                        Text(" ").font(Theme.ui(13))
                    }
                    .hidden()
                    VStack(alignment: .leading, spacing: Theme.size(3)) {
                        SettingsItemName(active: model.accountBook?.showsActive(id, for: agent, signedOut: signedOut) == true) {
                            Text(id == nil ? label : facts?.email ?? label).font(Theme.ui(13)).foregroundStyle(Theme.text)
                                .fadingLine(start: true)
                        }
                        .accessibilityIdentifier("\(rowID).email")
                        if !secondLine.isEmpty {
                            Text(secondLine).font(Theme.ui(13)).foregroundStyle(signedOut ? Theme.amber : Theme.text3)
                                .fadingLine()
                                .accessibilityIdentifier("\(rowID).line")
                        }
                    }
                }
                Spacer(minLength: Theme.size(12))
                figures
            }
            .padding(.horizontal, Theme.size(16)).padding(.vertical, Theme.size(11))
            .frame(minHeight: Theme.size(60))
            .contentShape(Rectangle())
        }
        .accessibilityIdentifier(rowID)
        .buttonStyle(.hover(radius: Theme.size(6), choosable: canChoose, id: rowID))
        .disabled(model.accountsBusy)
        // For VoiceOver, which does not hover: the "…"'s acts as the row's own.
        .accessibilityActions {
            ForEach(acts, id: \.self) { act in
                Button(act.title) { perform(act) }.accessibilityIdentifier("\(rowID).\(Self.name(act))Action")
            }
        }
        .overlay(alignment: .leading) {
            if showsMore {
                more.padding(.leading, Theme.size(16) + (Self.lead - RunMore.width) / 2)
            }
        }
        .overlay(alignment: .trailing) {
            if signedOut, id != nil || acts.contains(.signIn) {
                Button(id == nil ? "Sign In" : "Sign In Again") {
                    Task {
                        if let id { await model.signInAccount(accountID: id) }
                        else { await model.signInAgent(agent) }
                    }
                }
                .buttonStyle(.hover(radius: Theme.size(5), id: "\(rowID).reconnect"))
                .font(Theme.ui(13)).padding(.trailing, Theme.size(50))
                .disabled(model.accountsBusy)
                .accessibilityIdentifier("\(rowID).reconnect")
            }
        }
        .onRightClick { point in
            guard !acts.isEmpty, !model.accountsBusy else { return }
            show(at: CGRect(origin: point, size: .zero))
        }
        .onHover { hovered = $0 }
    }

    /// Its share used of each column's window, right-aligned, on the name's line, and beneath it, on the plan's, how long
    /// until that window resets (`AccountSwitchWords.resets`, kept current each minute while the page is shown); an
    /// empty cell where it names no such window. Or, in their place, "No plan limits" where its agent says none apply
    /// (`limitsAvailable` false), else "Not reported yet"; nothing for a signed-out row, nor for an agent CodeConnect
    /// reads nothing of (`StartAgent.signInLine`).
    @ViewBuilder private var figures: some View {
        if signedOut || agent.signInLine != nil {
            EmptyView()
        } else if let facts, !ReplyBar.limits(facts, now: .now).isEmpty {
            // Redrawn each minute while shown; each countdown is from the time of that drawing, since the schedule's own
            // date is the minute's start, up to 59 s earlier. The figures are the reply bar's (`ReplyBar.limits`).
            TimelineView(.everyMinute) { _ in
                let limits = ReplyBar.limits(facts, now: .now)
                HStack(spacing: Theme.size(14)) {
                    ForEach(columns, id: \.self) { caption in
                        let window = limits.first { $0.caption == caption }
                        let used = window?.usedPercent ?? 0
                        VStack(alignment: .trailing, spacing: Theme.size(3)) {
                            // Red once the window is spent, amber from 90%.
                            Text(window.map { "\($0.usedPercent)%" } ?? " ").font(Theme.ui(13.5)).monospacedDigit()
                                .foregroundStyle(used >= 100 ? Theme.red : used >= 90 ? Theme.amber : Theme.text)
                            Text(window?.resets ?? " ")
                                .font(Theme.ui(12.5)).monospacedDigit().foregroundStyle(Theme.text3).fadingLine()
                        }
                        .frame(width: Self.column, alignment: .trailing)
                    }
                }
            }
            .accessibilityIdentifier("\(rowID).usage")
        } else {
            Text(facts?.limitsAvailable == false ? AccountSwitchWords.noPlanLimits : AccountSwitchWords.notReported)
                .font(Theme.ui(13)).foregroundStyle(Theme.text3)
                .accessibilityIdentifier("\(rowID).usage")
        }
    }

    /// The plan in the agent's own word, capitalized, after the Default's email ("email · Plan"); "Signed out"; or the
    /// row's note; "As set up on this Mac" for a Default whose agent hasn't said.
    private var secondLine: String {
        if signedOut { return "Signed out" }
        if let note { return note }
        if signingIn { return AccountSwitchWords.signingIn }
        let plan = facts?.plan.map { $0.prefix(1).uppercased() + $0.dropFirst() }
        guard id == nil else { return plan ?? "" }
        let said = [facts?.email, plan].compactMap { $0 }.joined(separator: " · ")
        return said.isEmpty ? "As set up on this Mac" : said
    }

    /// The row's "…", the app's row-menu button (`RunMore`'s size, hover and open state): it opens the menu below itself.
    private var more: some View {
        Button { show(at: moreFrame) } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: Theme.size(12), weight: .semibold))
                .foregroundStyle(Theme.text2)
                .frame(width: RunMore.width, height: Theme.size(22))
                .background(menuOpen ? Theme.selected : .clear, in: RoundedRectangle(cornerRadius: Theme.size(5)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.hover(radius: Theme.size(5), id: moreID))
        .focusable(false)
        .disabled(model.accountsBusy)
        .help("More")
        .accessibilityLabel("More")
        .accessibilityIdentifier(moreID)
        .accessibilityValue(menuOpen ? "open" : "closed")
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { moreFrame = $0 }
        #if DEBUG
            .task {
                // A Default's, by `default:<agent>`.
                guard RenderWindow.openAccountMenu == (id ?? "default:\(agent.rawValue)") else { return }
                // After the render has sized and placed its window, as a click comes on a window at rest.
                try? await Task.sleep(for: .seconds(1))
                show(at: moreFrame)
            }
        #endif
    }

    /// The row's menu by `rect` (its "…", or a right-click's point as a zero-size rect).
    private func show(at rect: CGRect) {
        let items = acts.map { act in
            RowMenu.Item(
                id: "\(rowID).\(Self.name(act))", title: act.title,
                symbol: Self.symbol(act), destructive: act == .remove || act == .signOut
            ) { perform(act) }
        }
        menu.toggle(rect, owner: moreID, items: items)
    }

    private func perform(_ act: AccountRowAct) {
        switch act {
        case .signInAgain:
            guard let id else { return }
            Task { await model.signInAccount(accountID: id) }
        case .remove:
            remove()
        case .signIn:
            Task { await model.signInAgent(agent) }
        case .signOut:
            signOut()
        }
    }

    private static func name(_ act: AccountRowAct) -> String {
        switch act {
        case .signInAgain: "signInAgain"
        case .remove: "remove"
        case .signIn: "signIn"
        case .signOut: "signOut"
        }
    }

    private static func symbol(_ act: AccountRowAct) -> String {
        switch act {
        case .remove: PanelSymbol.remove
        case .signOut: PanelSymbol.signOut
        case .signInAgain, .signIn: PanelSymbol.signIn
        }
    }
}

#if DEBUG
    extension AccountSwitch {
        /// `-CC_ACCOUNTS_SWITCH <target>,<waiting>,<moved>[,<failed session>…]`: a render's page as a switch toward
        /// `target` stands.
        static var fixture: AccountSwitch? {
            guard let raw = UserDefaults.standard.string(forKey: "CC_ACCOUNTS_SWITCH") else { return nil }
            let parts = raw.split(separator: ",").map(String.init)
            guard parts.count >= 3, let waiting = Int(parts[1]), let moved = Int(parts[2]) else { return nil }
            return AccountSwitch(target: parts[0], waiting: waiting, moved: moved, failed: Array(parts.dropFirst(3)))
        }
    }
#endif

/// An agent's sign-in, from the fields that mean it: installed or not, then signed in, signed out, or not said (an
/// older service, or an agent it couldn't ask).
private enum AccountWords {
    static func state(_ status: StartAgentStatus, installed: Bool) -> String {
        guard installed else { return "Not installed" }
        switch status.signedIn {
        case true?: return "Signed in"
        case false?: return "Not signed in"
        case nil: return "Not known"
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

private struct AccountChoice: Hashable {
    let agent: StartAgent
    let id: String?
    var key: String { "settings.accounts.\(agent.rawValue).\(id ?? "default")" }
}

private extension AgentAccount {
    var identityNote: String? {
        let duplicate = sameAs.map { "Same Claude account as \($0)" }
        if reconnectRequired { return ["Reconnect required", duplicate].compactMap { $0 }.joined(separator: " · ") }
        return duplicate
    }
}

private extension AccountBook {
    func showsActive(_ id: String?, for agent: StartAgent, signedOut: Bool) -> Bool {
        !signedOut && !placement(for: agent).spread && activeID(for: agent) == id && accounts.first { $0.id == id }?.sameAs == nil
    }
}

struct AccountInspectorPage: View {
    let model: AppModel
    let book: AccountBook
    @State private var selection: AccountChoice?

    private var agents: [StartAgent] {
        [.claude, .codex, .antigravity, .grok, .hermes, .omp, .opencode, .qwenCode, .copilot]
            .filter(model.starter.availableAgents.contains)
    }
    private var selected: AccountChoice? {
        if let selection, agents.contains(selection.agent),
            book.placement(for: selection.agent).rows.contains(where: { $0.accountID == selection.id }) { return selection }
        return agents.first.map { AccountChoice(agent: $0, id: book.activeID(for: $0)) }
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
                        VStack(alignment: .leading, spacing: Theme.size(7)) {
                            Text("Accounts").font(Theme.ui(22, .medium)).tracking(Theme.size(-0.22)).frame(height: Theme.size(28))
                            Text("Select an account to see its limits and settings. Drag to change its order.")
                                .font(Theme.ui(14)).foregroundStyle(Theme.text3).frame(minHeight: Theme.size(20))
                        }
                        layout {
                            VStack(spacing: Theme.size(5)) {
                                ForEach(agents) { agent in
                                    if agent != agents.first { Rectangle().fill(Theme.hairline).frame(height: 1).padding(.top, Theme.size(1)) }
                                    group(agent) { choice in
                                        selection = choice
                                        if narrow { page.scrollTo("settings.accounts.inspector", anchor: .top) }
                                    }
                                }
                            }
                            .padding(Theme.size(7))
                            .frame(maxWidth: .infinity)
                            .frame(width: narrow ? nil : (width - gap) * 1.15 / 2.15)
                            .accountSurface()
                            if let selected {
                                AccountInspector(model: model, book: book, agent: selected.agent, id: selected.id, problem: model.accountsProblem)
                                    .id(selected).frame(maxWidth: .infinity, alignment: .leading)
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
    }

    private func group(_ agent: StartAgent, select: @escaping (AccountChoice) -> Void) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: Theme.size(8)) {
                AgentIcon(AgentKind(agent), size: Theme.size(15)).frame(width: Theme.size(17))
                Text(agent.displayName).font(Theme.ui(14, .medium))
                Spacer()
                if model.keepsAccounts(for: agent) {
                    Button {
                        let before = Set(book.accounts(for: agent).map(\.id))
                        selection = AccountChoice(agent: agent, id: book.activeID(for: agent))
                        Task {
                            if await model.addAccount(agent: agent),
                                let added = model.accountBook?.accounts(for: agent).first(where: { !before.contains($0.id) }) {
                                selection = AccountChoice(agent: agent, id: added.id)
                            }
                        }
                    } label: {
                        Image(systemName: "plus").frame(width: Theme.size(26), height: Theme.size(26))
                    }
                    .buttonStyle(.hover(radius: Theme.size(6), id: "settings.accounts.\(agent.rawValue).add"))
                    .accessibilityLabel("Add Account").accessibilityIdentifier("settings.accounts.\(agent.rawValue).add")
                    .help("Add Account").disabled(!model.canAddAccount(agent: agent))
                }
            }.padding(.horizontal, Theme.size(8)).frame(height: Theme.size(36))
            ForEach(book.placement(for: agent).rows, id: \.accountID) { placement in
                let choice = AccountChoice(agent: agent, id: placement.accountID)
                let account = book.accounts.first { $0.id == choice.id }
                let facts = book.facts(for: agent, accountID: choice.id)
                let signedOut = account?.signedOut ?? (book.agentSignIn(for: agent)?.signedOut == true)
                let managed = model.keepsAccounts(for: agent)
                let sub = account?.identityNote ?? [choice.id == nil ? facts?.email : nil, facts?.plan].compactMap { $0 }.joined(separator: " · ")
                HStack(spacing: Theme.size(8)) {
                    Button { select(choice) } label: {
                        HStack(spacing: Theme.size(8)) {
                            if managed {
                                Canvas { context, size in
                                    for x in [size.width / 2 - 2, size.width / 2 + 2] {
                                        for y in [size.height / 2 - 4, size.height / 2, size.height / 2 + 4] {
                                            context.fill(Path(ellipseIn: CGRect(x: x - 0.7, y: y - 0.7, width: 1.4, height: 1.4)), with: .foreground)
                                        }
                                    }
                                }.frame(height: Theme.size(22))
                                    .foregroundStyle(Theme.text3).frame(width: Theme.size(14))
                                    .draggable(choice.key)
                            }
                            VStack(alignment: .leading, spacing: Theme.size(3)) {
                                SettingsItemName(active: managed && book.showsActive(choice.id, for: agent, signedOut: signedOut)) {
                                    Text(account?.displayName ?? "Default")
                                        .font(Theme.ui(13)).fadingLine()
                                }
                                HStack(spacing: Theme.size(3)) {
                                    Text(sub.isEmpty && !managed ? agent.signInLine ?? "" : sub + (signedOut && !sub.isEmpty ? " ·" : ""))
                                        .fadingLine()
                                    if signedOut { Text("Signed out").foregroundStyle(Theme.amber).fixedSize() }
                                }.font(Theme.ui(12)).foregroundStyle(Theme.text3)
                            }
                            Spacer(minLength: 0)
                            if !signedOut, let window = facts?.windows.max(by: { $0.usedPercent < $1.usedPercent }) {
                                Text("\(window.usedPercent)% \(AccountSwitchWords.caption(minutes: window.windowMinutes).lowercased())")
                                    .foregroundStyle(usageColor(window.usedPercent))
                            } else if managed && !signedOut { Text("Usage unavailable · uses your order").foregroundStyle(Theme.text3).fadingLine() }
                        }.font(Theme.ui(11.5))
                        .padding(.horizontal, Theme.size(7)).frame(minHeight: Theme.size(52))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.hover(radius: Theme.size(6), id: choice.key))
                    .accessibilityIdentifier(choice.key)
                    if signedOut || account?.reconnectRequired == true {
                        Button {
                            selection = choice
                            Task {
                                if let id = choice.id { await model.signInAccount(accountID: id) } else { await model.signInAgent(agent) }
                            }
                        } label: { Text("Sign in again").accountAction() }
                        .buttonStyle(.hover(radius: Theme.size(7), id: choice.key + ".reconnect"))
                        .disabled(model.accountsBusy)
                        .accessibilityIdentifier(choice.key + ".reconnect")
                    }
                }
                .background(selected == choice ? Theme.selected : .clear, in: RoundedRectangle(cornerRadius: Theme.size(6)))
                .modifier(AccountMenu(model: model, book: book, choice: choice, inRow: true))
                .dropDestination(for: String.self) { keys, _ in
                    let rows = book.placement(for: agent).rows
                    guard let source = rows.first(where: { AccountChoice(agent: agent, id: $0.accountID).key == keys.first }),
                        let to = rows.firstIndex(of: placement), source != placement else { return false }
                    Task { await model.updateAccountSettings(agent: agent, id: source.accountID, position: to) }
                    return true
                }
            }
        }
    }
}

@MainActor private func usageColor(_ percent: Int) -> Color { percent >= 100 ? Theme.red : percent >= 90 ? Theme.amber : Theme.text2 }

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
    let id: String?
    let problem: String?

    private var row: AgentAccount? { book.accounts.first { $0.id == id } }
    private var prefs: AgentAccountSettings { book.placement(for: agent) }
    private var index: Int? { prefs.rows.firstIndex { $0.accountID == id } }
    private var title: String { row?.displayName ?? "Default" }
    private var facts: AccountFacts? { book.facts(for: agent, accountID: id) }
    private var signIn: AgentSignIn? { id == nil ? book.agentSignIn(for: agent) : nil }
    private var signedOut: Bool { row?.signedOut ?? signIn?.signedOut ?? false }
    private var managed: Bool { model.keepsAccounts(for: agent) }
    private var key: String { AccountChoice(agent: agent, id: id).key }
    private var divider: some View { Rectangle().fill(Theme.hairline).frame(height: 1) }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.size(16)) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: Theme.size(10)) {
                    AgentIcon(AgentKind(agent), size: Theme.size(18)).frame(width: Theme.size(30), height: Theme.size(30))
                        .background(Theme.hover, in: RoundedRectangle(cornerRadius: Theme.size(8)))
                    VStack(alignment: .leading, spacing: 0) {
                        Text(agent.displayName).font(Theme.ui(11.5)).foregroundStyle(Theme.text3).frame(height: Theme.size(16))
                        SettingsItemName(active: managed && book.showsActive(id, for: agent, signedOut: signedOut)) {
                            Text(title).font(Theme.ui(14, .medium)).fadingLine().frame(height: Theme.size(20))
                        }
                    }
                    Spacer(minLength: 0)
                    if managed || !(signIn?.acts.isEmpty ?? true) { menu }
                }.padding(Theme.size(18))
                divider
                VStack(alignment: .leading, spacing: Theme.size(14)) {
                    if signedOut || row?.reconnectRequired == true || row?.signingIn == true || signIn?.signingIn == true || !managed {
                        heading("Sign-in")
                        VStack(alignment: .leading, spacing: Theme.size(12)) {
                            if agent == .copilot, signIn?.signedIn == nil {
                                Text(Prose.inline("Signs in with `copilot login` in a terminal.", size: 12))
                                    .font(Theme.ui(12)).foregroundStyle(Theme.text3)
                            } else {
                                Text(row?.signingIn == true || signIn?.signingIn == true ? AccountSwitchWords.signingIn :
                                    row?.reconnectRequired == true ? "Reconnect required" : signedOut ? "Signed out" : signIn?.line(plan: facts?.plan) ?? agent.signInLine ?? "As set up on this Mac")
                                    .foregroundStyle(signedOut ? Theme.amber : Theme.text2)
                            }
                            if signedOut || row?.reconnectRequired == true {
                                Button { reconnect() } label: { Text(id == nil ? "Sign in" : "Sign in again").accountAction() }
                                    .buttonStyle(.hover(radius: Theme.size(6), id: key + ".signInAgain"))
                                    .accessibilityIdentifier(key + ".signInAgain")
                            }
                        }
                    } else if let windows = facts?.windows, !windows.isEmpty {
                        heading(agent == .antigravity ? "Usage this period · Gemini" : "Usage this period")
                        TimelineView(.everyMinute) { _ in
                            VStack(spacing: Theme.size(16)) {
                                ForEach(windows, id: \.windowMinutes) { window in
                                    meter(window, now: .now)
                                }
                            }
                        }
                    } else {
                        heading("Account order")
                        Text(row?.notSeparate == true ? AccountSwitchWords.notSeparate :
                            facts?.limitsAvailable == false ? AccountSwitchWords.noPlanLimits : "Usage unavailable · uses your order")
                            .foregroundStyle(Theme.text2)
                    }
                    if !managed {
                        Text("\(agent.shortName) uses Default on this Mac.").foregroundStyle(Theme.text3)
                    }
                    if let problem {
                        HStack(alignment: .firstTextBaseline, spacing: Theme.size(8)) {
                            Circle().fill(Theme.amber).frame(width: Theme.size(6), height: Theme.size(6))
                            Text(problem).foregroundStyle(Theme.text2).lineSpacing(Theme.size(3))
                                .fixedSize(horizontal: false, vertical: true).padding(.vertical, Theme.size(1.5))
                        }
                        .padding(.horizontal, Theme.size(13)).padding(.vertical, Theme.size(12))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Theme.hover, in: RoundedRectangle(cornerRadius: Theme.size(7)))
                        .overlay(RoundedRectangle(cornerRadius: Theme.size(7)).strokeBorder(Theme.hairline))
                        .padding(.top, Theme.size(1))
                        .accessibilityIdentifier("settings.accounts.problem")
                        .id("settings.accounts.problem")
                    }
                    if let move = model.accountSwitch(for: agent) {
                        if let sentence = move.sentence { Text(sentence).foregroundStyle(Theme.text3) }
                        if let failure = move.failure { Text(failure).foregroundStyle(Theme.amber) }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                    .padding([.horizontal, .top], Theme.size(18)).padding(.bottom, Theme.size(managed ? 18 : 16))
                if managed {
                    divider
                    HStack {
                        Text("Use for new sessions")
                        Spacer()
                        SettingsSwitch(label: "Use for new sessions", id: key + ".enabled", isOn: Binding(
                            get: { !signedOut && (index.map { prefs.rows[$0].enabled } ?? false) },
                            set: { value in Task { await model.updateAccountSettings(agent: agent, id: id, enabled: value) } }))
                            .disabled(signedOut || row?.signingIn == true || signIn?.signingIn == true || model.accountsBusy)
                    }.padding(.horizontal, Theme.size(18)).padding(.vertical, Theme.size(13))
                }
            }.accountSurface()
            if managed {
                VStack(alignment: .leading, spacing: Theme.size(4)) {
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: Theme.size(4)) {
                            heading("Spread usage across my subscriptions")
                            Text("\(agent.displayName) on this Mac").foregroundStyle(Theme.text3).frame(minHeight: Theme.size(18))
                        }
                        Spacer()
                        SettingsSwitch(label: "Spread usage across my subscriptions", id: key + ".spread", isOn: Binding(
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

    private var menu: some View {
        Image(systemName: "ellipsis").frame(width: Theme.size(26), height: Theme.size(26))
            .modifier(AccountMenu(model: model, book: book, choice: AccountChoice(agent: agent, id: id), inRow: false))
    }

    private func reconnect() {
        Task {
            if let id { await model.signInAccount(accountID: id) } else { await model.signInAgent(agent) }
        }
    }

    private func meter(_ window: UsageWindow, now: Date) -> some View {
        let color = usageColor(window.usedPercent)
        return VStack(alignment: .leading, spacing: Theme.size(6)) {
            HStack {
                Text("\(AccountSwitchWords.caption(minutes: window.windowMinutes)) used")
                Spacer()
                Text("\(window.usedPercent)%").foregroundStyle(color).fontWeight(.medium)
            }.frame(height: Theme.size(16))
            GeometryReader { size in
                ZStack(alignment: .leading) {
                    Capsule().fill(Theme.codeGround)
                    Capsule().fill(color).frame(width: size.size.width * CGFloat(max(0, min(100, window.usedPercent))) / 100)
                }
            }.frame(height: Theme.size(5))
            if window.resetsAt > 0, window.windowMinutes >= 10080 {
                Text("Resets \(Date(timeIntervalSince1970: Double(window.resetsAt)).formatted(.dateTime.weekday(.abbreviated)))")
                    .font(Theme.ui(11.5)).frame(height: Theme.size(16))
            } else if (3600..<86400).contains(window.resetsAt - Int(now.timeIntervalSince1970)) {
                let minutes = (window.resetsAt - Int(now.timeIntervalSince1970)) / 60
                Text("Resets in \(minutes / 60)h \(String(format: "%02d", minutes % 60))m").font(Theme.ui(11.5)).frame(height: Theme.size(16))
            } else if let reset = AccountSwitchWords.resets(window, now: now) {
                Text(reset.prefix(1).uppercased() + reset.dropFirst()).font(Theme.ui(11.5)).frame(height: Theme.size(16))
            }
        }.foregroundStyle(Theme.text3)
    }
}

private struct AccountMenu: ViewModifier {
    let model: AppModel
    let book: AccountBook
    let choice: AccountChoice
    let inRow: Bool
    @Environment(RowMenu.self) private var menu
    @State private var rect = CGRect.zero
    @State private var removing = false
    @State private var signingOut = false

    private var agent: StartAgent { choice.agent }
    private var id: String? { choice.id }
    private var row: AgentAccount? { book.accounts.first { $0.id == id } }
    private var title: String { row?.displayName ?? "Default" }
    private var signIn: AgentSignIn? { id == nil ? book.agentSignIn(for: agent) : nil }

    func body(content: Content) -> some View {
        Group {
            if inRow {
                content.onRightClick { show(at: CGRect(origin: $0, size: .zero)) }
            } else {
                Button { show(at: rect) } label: { content }
                    .buttonStyle(.hover(radius: Theme.size(6), id: choice.key + ".more"))
                    .disabled(model.accountsBusy)
                    .accessibilityLabel("Account menu for \(title)").accessibilityIdentifier(choice.key + ".more")
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { rect = $0 }
            }
        }
        .confirmation(Binding(get: { removing ? row : nil }, set: { removing = $0 != nil })) { account in
            Confirmation(title: "Remove \(title)?", message: "\(agent.displayName) signs it out of this Mac. New sessions use another account.",
                answers: [.init(title: "Cancel", kind: .cancel, id: "settings.accounts.remove.cancel"),
                    .init(title: "Remove", kind: .destructive, id: "settings.accounts.remove.confirm") { Task { await model.removeAccount(accountID: account.id) } }])
        }
        .confirmation(Binding(get: { signingOut ? agent : nil }, set: { signingOut = $0 != nil })) { agent in
            Confirmation(title: "Sign Out of \(agent.displayName)?", message: "\(agent.displayName) sessions on this Mac stop working until it’s signed in again.",
                answers: [.init(title: "Cancel", kind: .cancel, id: "settings.accounts.signOut.cancel"),
                    .init(title: "Sign Out", kind: .destructive, id: "settings.accounts.signOut.confirm") { Task { await model.signOutAgent(agent) } }])
        }
    }

    private func show(at rect: CGRect) {
        guard !model.accountsBusy else { return }
        let prefs = book.placement(for: agent)
        let signedOut = row?.signedOut ?? signIn?.signedOut ?? false
        var actions: [RowMenu.Item] = []
        func add(_ key: String, _ title: String, _ symbol: String, enabled: Bool = true,
                 destructive: Bool = false, _ perform: @escaping () -> Void) {
            actions.append(.init(id: choice.key + "." + key, title: title, symbol: symbol,
                                 destructive: destructive, enabled: enabled, perform: perform))
        }
        if model.keepsAccounts(for: agent), let index = prefs.rows.firstIndex(where: { $0.accountID == id }) {
            if !prefs.spread, prefs.rows[index].enabled, book.activeID(for: agent) != id {
                add("activate", "Use this account", "checkmark", enabled: !signedOut && row?.signingIn != true && row?.notSeparate != true) {
                    Task { await model.activateAccount(agent: agent, accountID: id) }
                }
            }
            add("moveUp", "Move up", "arrow.up", enabled: index > 0) {
                Task { await model.updateAccountSettings(agent: agent, id: id, position: index - 1) }
            }
            add("moveDown", "Move down", "arrow.down", enabled: index + 1 < prefs.rows.count) {
                Task { await model.updateAccountSettings(agent: agent, id: id, position: index + 1) }
            }
        }
        if signedOut || row?.reconnectRequired == true {
            add("signIn", id == nil ? "Sign in" : "Sign in again", PanelSymbol.signIn) {
                Task { if let id { await model.signInAccount(accountID: id) } else { await model.signInAgent(agent) } }
            }
        }
        if id != nil { add("remove", "Remove account", PanelSymbol.remove, destructive: true) { removing = true } }
        if signIn?.acts.contains(.signOut) == true {
            add("signOut", "Sign Out", PanelSymbol.signOut, destructive: true) { signingOut = true }
        }
        if !actions.isEmpty { menu.toggle(rect, owner: choice.key + ".more", items: actions, trailing: !inRow) }
    }
}
