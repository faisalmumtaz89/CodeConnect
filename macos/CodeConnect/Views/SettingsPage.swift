import AppKit
import CodeConnectKit
import SwiftUI

/// Settings' sections, in the list's order, under their group headings.
enum SettingsSection: String, CaseIterable, Identifiable {
    case general, appearance, computers, devices, folders, accounts

    var id: String { "settings.section.\(rawValue)" }

    var title: String {
        switch self {
        case .general: "General"
        case .appearance: "Appearance"
        case .computers: "Computers"
        case .devices: DeviceGroup.tabTitle
        case .folders: FolderWords.paneTitle
        case .accounts: "Accounts"
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .appearance: "circle.lefthalf.filled"
        case .computers: "desktopcomputer"
        case .devices: "iphone"
        case .folders: "folder"
        case .accounts: "person.crop.circle"
        }
    }

    /// The heading a section starts, when it is the first under it.
    var group: String? {
        switch self {
        case .general, .appearance: nil
        case .computers, .devices, .folders: "Your computers"
        case .accounts: "Agents"
        }
    }
}

/// Settings in the main window, in the sidebar's place: a back row to the agents, then the sections under their
/// headings, and the run list's foot. One stop for the keyboard: ↑ and ↓ choose the section above or below.
struct SettingsList: View {
    @Binding var section: SettingsSection
    let close: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Beside the traffic lights, where the list's toggle stands over the agents.
            Button(action: close) {
                HStack(spacing: 7) {
                    Image(systemName: "chevron.left").font(.system(size: 10.5, weight: .semibold))
                    Text("Settings").font(Theme.ui(13, .semibold))
                }
                .foregroundStyle(Theme.text)
                .padding(.horizontal, 8)
                .frame(height: 28)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.hover(radius: 6, id: "settings.back"))
            .help("Back to your agents")
            .accessibilityLabel("Back to your agents")
            .accessibilityIdentifier("settings.back")
            .padding(.leading, 84)
            .padding(.trailing, 8)
            .frame(height: 52)
            VStack(alignment: .leading, spacing: 1) {
                ForEach(SettingsSection.allCases) { each in
                    if let group = each.group, group != previous(each)?.group {
                        Text(group).font(Theme.ui(11, .semibold)).foregroundStyle(Theme.text3)
                            .padding(.horizontal, 10)
                            .padding(.top, 14)
                            .padding(.bottom, 4)
                            .accessibilityAddTraits(.isHeader)
                    }
                    row(each)
                }
            }
            .padding(.horizontal, 8)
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

    private func row(_ each: SettingsSection) -> some View {
        let selected = section == each
        return Button {
            section = each
            focused = true
        } label: {
            HStack(spacing: 9) {
                Image(systemName: each.symbol).font(.system(size: 11.5)).foregroundStyle(Theme.text2)
                    .frame(width: 16)
                    .accessibilityHidden(true)
                Text(each.title).font(Theme.ui(12.5)).foregroundStyle(selected ? Theme.text : Theme.text2)
                Spacer()
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(selected ? Theme.selected : .clear, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(selected ? Theme.selectedBorder : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.hover(radius: 6, id: each.id))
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

/// The section chosen, as one centred column. General, Computers and Accounts are grouped cards of rows, a title and
/// one line on the left and one control on the right; Devices and Folders are the panes they were in the Settings
/// window. Appearance manages its own scroll container so the Theme Editor can pin its live preview stage above
/// scrolling color rows.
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
            .background(Theme.window)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    switch section {
                    case .general: titled(section.title) { GeneralSettings() }
                    case .appearance: EmptyView()
                    case .computers: titled(section.title) { ComputerSettings(add: add, pairAgain: pairAgain) }
                    case .devices: DevicesPane()
                    case .folders: FoldersPane()
                    case .accounts: titled(section.title) { AccountSettings() }
                    }
                }
                .frame(maxWidth: 640, alignment: .leading)
                .padding(.horizontal, 32)
                .padding(.top, 60)
                .padding(.bottom, 32)
                .frame(maxWidth: .infinity)
            }
            .background(Theme.window)
        }
    }

    /// The section's title, 15 pt semibold, 24 pt above its first card.
    private func titled<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 24) {
            Text(title).font(Theme.ui(15, .semibold)).foregroundStyle(Theme.text)
                .accessibilityAddTraits(.isHeader)
            content()
        }
    }
}

// MARK: - Rows

/// A group of Settings rows: its heading, if it has one, then a rounded card of rows with hairlines between them.
struct SettingsGroup<Rows: View>: View {
    var title: String? = nil
    @ViewBuilder let rows: Rows

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title {
                Text(title).font(Theme.ui(12, .semibold)).foregroundStyle(Theme.text3)
                    .padding(.leading, 4)
                    .accessibilityAddTraits(.isHeader)
            }
            VStack(spacing: 0) {
                Group(subviews: rows) { subviews in
                    ForEach(Array(subviews.enumerated()), id: \.offset) { index, subview in
                        if index > 0 { Rectangle().fill(Theme.hairline).frame(height: 1).padding(.horizontal, 14) }
                        subview
                    }
                }
            }
            .background(Theme.boxFill, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.hairline))
        }
    }
}

/// One Settings row: a title and one line on the left, one control (or none) on the right.
struct SettingsRow<Control: View>: View {
    let title: String
    let line: String?
    @ViewBuilder let control: Control

    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(Theme.ui(13)).foregroundStyle(Theme.text).lineLimit(1).truncationMode(.middle)
                if let line {
                    Text(line).font(Theme.ui(11.5)).foregroundStyle(Theme.text3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            control
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }
}

/// A state in words, quiet: no dot, for none is coloured.
struct SettingsState: View {
    let words: String

    var body: some View {
        Text(words).font(Theme.ui(12)).foregroundStyle(Theme.text2)
    }
}

// MARK: - General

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
        VStack(alignment: .leading, spacing: 24) {
            SettingsGroup(title: "Tailscale") {
                if let status {
                    SettingsRow(title: tailscaleTitle(status), line: tailscaleLine(status)) { tailscaleControl(status) }
                } else {
                    SettingsRow(title: "Tailscale", line: "CodeConnect hasn’t heard from this Mac’s service yet.") {
                        EmptyView()
                    }
                }
            }
            SettingsGroup(title: "Updates") {
                SettingsRow(title: version, line: "CodeConnect looks for a new version on its own, and Update lights up when there is one.") {
                    if let updates {
                        ActionButton(title: "Check for Updates…", key: nil, prominent: false, id: "settings.updates") {
                            updates.checkForUpdates()
                        }
                    }
                }
            }
            SettingsGroup(title: "This Mac") {
                SettingsRow(
                    title: "CodeConnect’s service",
                    line: "Runs your agents on this Mac and lets your iPhone and other computers reach them."
                ) {
                    ActionButton(title: "Set Up…", key: nil, prominent: false, id: "settings.setup") {
                        setup.reopen(machines: machines)
                    }
                }
            }
            SettingsGroup(title: "About") {
                SettingsRow(title: "Support", line: "Help with CodeConnect, and a way to reach us.") {
                    ActionButton(title: "Open", key: nil, prominent: false, id: "settings.support") {
                        NSWorkspace.shared.open(Self.support)
                    }
                }
                SettingsRow(title: "Privacy policy", line: "What CodeConnect keeps, and where.") {
                    ActionButton(title: "Open", key: nil, prominent: false, id: "settings.privacy") {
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

    /// Once signed in, what that trusts; otherwise what Tailscale's state is, in the Add sheet's words.
    private func tailscaleLine(_ status: TailscaleNote.Status) -> String {
        if case .signedIn = status { return TailscaleNote.trust }
        return status.line
    }

    private func tailscaleTitle(_ status: TailscaleNote.Status) -> String {
        if case .signedIn(let login?) = status { return login }
        return "Tailscale"
    }

    @ViewBuilder private func tailscaleControl(_ status: TailscaleNote.Status) -> some View {
        switch status {
        case .signedIn: SettingsState(words: "Connected")
        case .moving: SettingsState(words: "Connecting")
        default:
            if let action = TailscaleNote.action(status) {
                ActionButton(title: action.title, key: nil, prominent: false, id: "settings.tailscale") {
                    NSWorkspace.shared.open(action.url)
                }
            }
        }
    }
}

// MARK: - Computers

/// The paired computers, each with how its link is, why and the one thing to do while it is not working, and Remove…
/// for every one but this Mac; the computers Tailscale lists that have not joined, each with why and Try Again; then
/// Add Computer….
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
        VStack(alignment: .leading, spacing: 24) {
            SettingsGroup(title: "Paired with this Mac") {
                if computers.isEmpty {
                    SettingsRow(title: FleetWords.noComputersYet, line: nil) { EmptyView() }
                }
                ForEach(computers, id: \.machineID) { computer in
                    let id = computer.machineID ?? ""
                    let connected = computer.linkHealth.actionsEnabled
                    let state = connected ? "Connected" : "Offline"
                    let seen = connected ? nil : computer.connection.lastContactAt.map { "last seen \(Format.clock($0, now: Date()))" }
                    let line = [id == thisMac ? "This Mac" : nil, computer.machineSystem, seen].compactMap { $0 }
                    // A plain Offline notice says what the state already says: its action alone.
                    let why = computer.linkHealth.notice?.title
                    SettingsComputerRow(
                        os: computer.machineSystem?.lowercased(), name: computer.machineName ?? id,
                        line: line.isEmpty ? nil : line.joined(separator: " · "), connected: connected,
                        why: connected || why == state ? nil : why,
                        action: connected
                            ? nil
                            : computer.linkAction(pairAgain: pairAgain).map {
                                ($0.title, "settings.computer.\(id).\($0.name)", $0.run)
                            }
                    ) {
                        HStack(spacing: 12) {
                            Text(state).font(Theme.ui(12)).foregroundStyle(connected ? Theme.text2 : Theme.text3)
                            if id != thisMac {
                                ActionButton(
                                    title: "Remove…", key: nil, prominent: false, destructive: true,
                                    id: "settings.computer.\(id).remove"
                                ) { removing = computer }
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
            ActionButton(title: "Add Computer…", key: "⇧⌘N", prominent: false, id: "settings.computers.add", action: add)
        }
        .removesComputer($removing)
        #if DEBUG
            .task(id: computers.count) { if RenderWindow.confirm == "computer" { removing = computers.last } }
        #endif
        .task(id: computers.map(\.machineID)) {
            guard let root = setup.installer?.root else { return }
            address = await Task.detached { LocalDaemon.address(root: root) }.value ?? address
        }
    }
}

/// A computer's row: its mark, its name and line, and while its link is not working, why and the one thing to do under
/// them; one control on the right. One not connected is quiet: its mark and name in the lighter greys.
private struct SettingsComputerRow<Control: View>: View {
    let os: String?
    let name: String
    let line: String?
    let connected: Bool
    let why: String?
    let action: (title: String, id: String, run: () -> Void)?
    @ViewBuilder let control: Control

    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                ComputerMark(os: os, size: 12).foregroundStyle(connected ? Theme.text2 : Theme.text3)
                VStack(alignment: .leading, spacing: 3) {
                    Text(name).font(Theme.ui(13)).foregroundStyle(connected ? Theme.text : Theme.text2)
                        .lineLimit(1).truncationMode(.middle)
                    if let line { Text(line).font(Theme.ui(11.5)).foregroundStyle(Theme.text3) }
                    if why != nil || action != nil { notice }
                }
            }
            Spacer(minLength: 12)
            control
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    /// Why, quiet, and the one thing to do beside it; where why says what the action says, the action alone.
    private var notice: some View {
        let words = why.flatMap { LinkNotice.words($0, beside: action?.title) }
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            if let words {
                Text(words).font(Theme.ui(11.5)).foregroundStyle(Theme.text3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let action {
                Button(action.title.titleStyle, action: action.run)
                    .buttonStyle(.hover(bare: true, flush: words == nil ? .leading : [], id: action.id))
                    .font(Theme.ui(11.5))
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
/// new runs use, a click on another to use it, and Add Account…. Only the account in use is known to be signed in or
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

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            if let model, model.keepsAccounts, model.linkHealth.notice == nil {
                Text("Each agent uses the account marked here. Click another to move its sessions to it.")
                    .font(Theme.ui(13)).foregroundStyle(Theme.text2)
                ForEach(StartAgent.withAccounts) { agent in AgentAccounts(model: model, agent: agent) }
                // Antigravity, where it is installed on this Mac: its accounts, or, from a computer that keeps none of
                // them, its one sign-in of its own.
                if model.starter.availableAgents.contains(.antigravity) {
                    if model.keepsAntigravityAccounts {
                        AgentAccounts(model: model, agent: .antigravity)
                    } else {
                        AgentSignInGroup(model: model, agent: .antigravity)
                    }
                }
                if let problem = model.accountsProblem {
                    Text(problem).font(Theme.ui(12)).foregroundStyle(Theme.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("settings.accounts.problem")
                }
            } else {
                Text("The accounts Claude Code and Codex use on this Mac.")
                    .font(Theme.ui(13)).foregroundStyle(Theme.text2)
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
                        SettingsRow(title: "This Mac isn’t set up yet", line: "Set Up… in General sets it up.") { EmptyView() }
                    } else {
                        SettingsRow(title: "Asking this Mac…", line: nil) { EmptyView() }
                    }
                }
            }
        }
        // Asked again when the link comes back, so a refusal from before is gone once it asks.
        .task(id: "\(model?.machineID ?? "")\(model?.connection.phase.isConnected == true)") {
            model?.listProjects()
            await model?.loadAccounts()
        }
    }
}

/// An agent that keeps one sign-in of its own and no accounts here (Antigravity, minor 51), drawn as an accounts group
/// with its Default alone: its plan as the agent names it, "Signed in" when it names none, "Signed out", signing in,
/// or "As set up on this Mac" before the Mac has said. Its "…" holds Sign In… signed out and Sign Out… signed in; the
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
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                Text(agent.displayName).font(Theme.ui(12, .semibold)).foregroundStyle(Theme.text3)
                Spacer()
                AccountRow.headings(columns)
                Color.clear.frame(width: AccountRow.trailing, height: 1)
            }
            .padding(.leading, 4)
            VStack(spacing: 0) {
                if book != nil {
                    AccountRow(
                        model: model, agent: agent, id: nil, facts: facts, label: "Default",
                        signedOut: signIn?.signedOut ?? false, signingIn: signIn?.signingIn ?? false,
                        note: signIn?.line(plan: facts?.plan), columns: columns, inUse: true,
                        choose: {}, acts: model.signsAgentsIn ? signIn?.acts ?? [] : [], remove: {},
                        signOut: { signingOut = true })
                } else {
                    Text("Asking this Mac…").font(Theme.ui(13)).foregroundStyle(Theme.text3)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 10).padding(.vertical, 9)
                }
            }
            .padding(6)
            .background(Theme.boxFill, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.hairline))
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
/// columns captioned on the group's title line; the row in use marked by a check at its leading edge; a click on
/// another uses it. "…" on hover (and a right-click) holds Sign In Again… on a signed-out row and Remove… on an added
/// one. "Add Account…" is the group's quiet last row: it adds an account and starts its sign-in in the browser at once,
/// no name asked (the row reads its email once signed in). Under the group, a switch in progress in words. An agent with
/// a sign-in of its own (Antigravity) shows it on its Default: its line, Sign In… and Sign Out…, the sign-out confirmed.
private struct AgentAccounts: View {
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
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                Text(agent.displayName).font(Theme.ui(12, .semibold)).foregroundStyle(Theme.text3)
                Spacer()
                AccountRow.headings(columns)
                Color.clear.frame(width: AccountRow.trailing, height: 1)
            }
            .padding(.leading, 4)
            VStack(spacing: 0) {
                if let book {
                    let signIn = book.agentSignIn(for: agent)
                    AccountRow(
                        model: model, agent: agent, id: nil, facts: book.defaultFacts(for: agent), label: "Default",
                        signedOut: signIn?.signedOut ?? false, signingIn: signIn?.signingIn ?? false,
                        note: signIn?.line(plan: book.defaultFacts(for: agent)?.plan), columns: columns,
                        inUse: active == nil, choosable: signIn.map { $0.choosable || $0.signedOut } ?? true,
                        choose: { await model.chooseDefault(agent) },
                        acts: model.signsAgentsIn ? signIn?.acts ?? [] : [], remove: {},
                        signOut: { signingOut = true })
                    ForEach(book.accounts(for: agent)) { account in
                        AccountRow(
                            model: model, agent: agent, id: account.id, facts: account.facts, label: account.label,
                            signedOut: account.signedOut, signingIn: account.signingIn,
                            note: note(account, in: book), columns: columns, inUse: active == account.id,
                            choose: { await model.choose(account) }, acts: AccountRowAct.acts(for: account),
                            remove: { removing = account })
                    }
                    Button { Task { await model.addAndSignIn(agent: agent) } } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "plus").font(.system(size: 11, weight: .medium)).frame(width: AccountRow.lead)
                            Text("Add Account…").font(Theme.ui(13))
                            Spacer()
                        }
                        .foregroundStyle(Theme.text3)
                        .padding(.horizontal, 10).padding(.vertical, 9)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.hover(radius: 6, id: "settings.accounts.\(agent.rawValue).add"))
                    .disabled(!model.canAddAccount(agent: agent))
                    .accessibilityIdentifier("settings.accounts.\(agent.rawValue).add")
                } else {
                    // Not yet answered: no account is shown as in use before the computer says which.
                    Text("Asking this Mac…").font(Theme.ui(13)).foregroundStyle(Theme.text3)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 10).padding(.vertical, 9)
                }
            }
            .padding(6)
            .background(Theme.boxFill, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.hairline))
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

    /// A row's quiet second line when the account isn't a sign-in of its own.
    private func note(_ account: AgentAccount, in book: AccountBook) -> String? {
        if account.notSeparate { return AccountSwitchWords.notSeparate }
        return account.sameAsAnother ? AccountSwitchWords.sameSignIn : nil
    }

    private func line(_ text: String, _ color: Color, id: String) -> some View {
        Text(text).font(Theme.ui(11.5)).foregroundStyle(color).fixedSize(horizontal: false, vertical: true)
            .padding(.leading, 4)
            .accessibilityIdentifier("settings.accounts.\(agent.rawValue).\(id)")
    }
}

/// One account's row, the whole of it the choice: the email (else its name) and its plan, "Signed out" in amber, or
/// its quiet note beneath; the Default titled "Default", its email · plan beneath; its figures under the group's columns, right-aligned, an empty cell where it names no such
/// window. In use: the Settings selection fill and a leading check; a sign-in waiting on the browser: a spinner there.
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
    /// Remove…: asks first, by the page's card.
    let remove: () -> Void
    /// Sign Out… of an agent's own sign-in: asks first, by its group's card.
    var signOut: () -> Void = {}
    /// The columns' headings on the group's title line: "<length> used" over each.
    static func headings(_ columns: [String]) -> some View {
        HStack(spacing: 0) {
            ForEach(columns, id: \.self) { caption in
                Text("\(caption) used").lineLimit(1).frame(width: column, alignment: .trailing)
            }
        }
        .font(Theme.ui(10.5)).foregroundStyle(Theme.text3)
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

    static let lead: CGFloat = 16
    /// A figure's column: its longest countdown line ("resets in 47h 59m", 99 pt at 11.5 pt) and a 16 pt gap before
    /// the next, so two long lines side by side never read as one.
    static let column: CGFloat = 116
    /// The "…"'s slot and its gap, kept on every row so nothing moves.
    static let trailing: CGFloat = 6 + 10 + 30
    /// The "…"'s slot in the row, which its button stands centred over: as wide as the one it replaced, so the figures
    /// keep their places under the captions.
    private static let slot: CGFloat = 22

    private var rowID: String { "settings.accounts.\(agent.rawValue).\(id ?? "default")" }
    private var moreID: String { "\(rowID).more" }
    private var menuOpen: Bool { menu.shown?.owner == moreID }
    /// Under the pointer, or drawn as if (a test launch's `-CC_HOVER <row id>`).
    private var lit: Bool { hovered || HoverButtonStyle.forced(rowID) }

    var body: some View {
        let canChoose = !inUse && choosable
        Button {
            guard !inUse else { return }
            Task { await choose() }
        } label: {
            HStack(spacing: 8) {
                HStack(spacing: 10) {
                    ZStack {
                        Color.clear
                        if signingIn {
                            ProgressView().controlSize(.mini)
                        } else if inUse {
                            Image(systemName: "checkmark").font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.text)
                                .accessibilityLabel("In use")
                                .accessibilityIdentifier("\(rowID).inUse")
                        }
                    }
                    .frame(width: Self.lead, height: 16)
                    // Every row stands two lines tall; one with no second line centres its name on the row, as
                    // its figures are.
                    ZStack(alignment: .leading) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(" ").font(Theme.ui(13))
                            Text(" ").font(Theme.ui(11.5))
                        }
                        .hidden()
                        VStack(alignment: .leading, spacing: 2) {
                            Text(id == nil ? label : facts?.email ?? label).font(Theme.ui(13)).foregroundStyle(Theme.text)
                                .lineLimit(1).truncationMode(.middle)
                                .accessibilityIdentifier("\(rowID).email")
                            if !secondLine.isEmpty {
                                Text(secondLine).font(Theme.ui(11.5)).foregroundStyle(signedOut ? Theme.amber : Theme.text3)
                                    .lineLimit(1)
                                    .accessibilityIdentifier("\(rowID).line")
                            }
                        }
                    }
                    Spacer(minLength: 12)
                    figures
                }
                Color.clear.frame(width: Self.slot, height: 1)
            }
            .padding(.horizontal, 10).padding(.vertical, 9)
            .contentShape(Rectangle())
        }
        .accessibilityIdentifier(rowID)
        .buttonStyle(.hover(radius: 6, choosable: canChoose, id: rowID))
        .disabled(model.accountsBusy)
        // For VoiceOver, which does not hover: the "…"'s acts as the row's own.
        .accessibilityActions {
            ForEach(acts, id: \.self) { act in
                Button(act.title) { perform(act) }.accessibilityIdentifier("\(rowID).\(Self.name(act))Action")
            }
        }
        .overlay(alignment: .trailing) {
            if !acts.isEmpty, lit || menuOpen || HoverButtonStyle.forced(moreID) {
                more.padding(.trailing, 10 + (Self.slot - RunMore.width) / 2)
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
    /// (`limitsAvailable` false), else "Not reported yet"; nothing for a signed-out row.
    @ViewBuilder private var figures: some View {
        if signedOut {
            EmptyView()
        } else if let facts, !ReplyBar.limits(facts, now: .now).isEmpty {
            // Redrawn each minute while shown; each countdown is from the time of that drawing, since the schedule's own
            // date is the minute's start, up to 59 s earlier. The figures are the reply bar's (`ReplyBar.limits`).
            TimelineView(.everyMinute) { _ in
                let limits = ReplyBar.limits(facts, now: .now)
                HStack(spacing: 0) {
                    ForEach(columns, id: \.self) { caption in
                        let window = limits.first { $0.caption == caption }
                        let used = window?.usedPercent ?? 0
                        VStack(alignment: .trailing, spacing: 2) {
                            // Red once the window is spent, amber from 90%.
                            Text(window.map { "\($0.usedPercent)%" } ?? " ").font(Theme.ui(13)).monospacedDigit()
                                .foregroundStyle(used >= 100 ? Theme.red : used >= 90 ? Theme.amber : Theme.text2)
                            Text(window?.resets ?? " ")
                                .font(Theme.ui(11.5)).monospacedDigit().foregroundStyle(Theme.text3).lineLimit(1)
                        }
                        .frame(width: Self.column, alignment: .trailing)
                    }
                }
            }
            .accessibilityIdentifier("\(rowID).usage")
        } else {
            Text(facts?.limitsAvailable == false ? AccountSwitchWords.noPlanLimits : AccountSwitchWords.notReported)
                .font(Theme.ui(12)).foregroundStyle(Theme.text3)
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
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.text2)
                .frame(width: RunMore.width, height: 22)
                .background(menuOpen ? Theme.selected : .clear, in: RoundedRectangle(cornerRadius: 5))
                .contentShape(Rectangle())
        }
        .buttonStyle(.hover(radius: 5, id: moreID))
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

/// CodeConnect › Settings… (⌘,): the main window on Settings, opening the window first when it is closed.
struct SettingsCommands: Commands {
    @Environment(\.openWindow) private var openWindow
    @FocusedValue(\.windowCovered) private var windowCovered
    @Binding var settings: SettingsSection?

    var body: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button("Settings\u{2026}") {
                if settings == nil { settings = .general }
                openWindow(id: "main")
            }
            .keyboardShortcut(",")
            .disabled(windowCovered == true)
        }
    }
}

extension EnvironmentValues {
    /// The app's updater, for Settings' Updates row (CodeConnect › Check for Updates…); nil when this build has none.
    @Entry var updates: Updates?
}

extension AppModel {
    /// The one thing to do about a link that is not working (`LinkNotice.macAction`): Try Again where the link can be
    /// asked again, Open Tailscale where Tailscale is off and its app is here, Pair Again where the pairing or its
    /// address has to change. `name` ends the control's id.
    fileprivate func linkAction(pairAgain: @escaping (String) -> Void) -> (title: String, name: String, run: () -> Void)? {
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
