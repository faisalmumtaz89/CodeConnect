import CodeConnectKit
import SwiftUI

/// How the person has laid the list out: the projects folded, how many times each project's
/// ended sessions were revealed, and where the open session stood when it was opened, which it keeps while it is
/// open, and what it is searching for (nil, no field). The app's, so a hidden list or a closed window comes back to it.
/// The projects pinned (first first) and hidden
/// (with the name each had when hidden), by project key, are kept across launches too (`kept`, `keep`).
struct ListLayout: Equatable {
    var folded: Set<String> = []
    var revealed: [String: Int] = [:]
    var held: ProjectList.Held?
    var search: String?
    var pinned: [String] = []
    var hidden: [String: String] = [:]

    private static let pinnedKey = "projects.pinned"
    private static let hiddenKey = "projects.hidden"

    /// A launch's list: Pin to Top and Hide Project as they were last kept.
    static var kept: ListLayout {
        let defaults = UserDefaults.standard
        return ListLayout(
            pinned: defaults.stringArray(forKey: pinnedKey) ?? [],
            hidden: defaults.dictionary(forKey: hiddenKey) as? [String: String] ?? [:])
    }

    func keep() {
        UserDefaults.standard.set(pinned, forKey: Self.pinnedKey)
        UserDefaults.standard.set(hidden, forKey: Self.hiddenKey)
    }
}

/// The window's session list, 256 pt down its leading side: its title row, which holds the window's buttons and the
/// list's toggle (`MainWindow`'s); its tools row, the computer it is narrowed to ("All computers ▾") with Search and New
/// Session; then every session on every paired computer under its project (`ProjectList`), each project under a header
/// that folds it and sticks while its sessions scroll under it, its ended sessions revealed in place ("N earlier ›");
/// in its foot this Mac's Tailscale and Settings.
struct FleetList: View {
    @Environment(Machines.self) private var machines
    @Binding var layout: ListLayout
    /// The computer the list is narrowed to, if any; the Mac narrows by computer alone.
    @Binding var filter: FleetFilter?
    /// The session open beside the list, if any.
    @Binding var opened: String?
    let newRun: () -> Void
    /// New Session Here: the start form, on the computer and in the folder given.
    let newSessionIn: (_ machineID: String?, _ folder: String) -> Void
    let addComputer: () -> Void
    let openSettings: () -> Void
    /// The row under the pointer, and the row whose "…" panel is open.
    @State private var hovered: String?
    /// The window's one row menu, which a session's "…" or a right-click on its row opens.
    @Environment(RowMenu.self) private var menu
    /// The list has the keyboard: one stop, taken by a click on a row and kept across an arrow's move.
    @FocusState private var listFocused: Bool
    /// Search's field has the keyboard.
    @FocusState private var searchFocused: Bool
    /// The project ⌘↑ and ⌘↓ moved the keys to, which ← and → fold and open; nil, the open session's.
    @State private var keyed: String?
    /// The projects folded among search's results, which leave the list's own folds as they were.
    @State private var searchFolded: Set<String> = []
    /// A confirmation or a sheet covers the window: its own Esc stands.
    @FocusedValue(\.windowCovered) private var covered
    /// The agents are on screen (not under Settings).
    @Environment(\.agentsShown) private var agentsShown
    /// The session End Session… is asking about, and what its computer said when it did not end.
    @State private var ending: FleetRow?
    @State private var endNote: String?
    /// The session Remove… is asking about, and what its computer said when it was not removed.
    @State private var removing: FleetRow?
    @State private var removeNote: String?
    /// Choosing ended sessions to remove together (⌘-click on one): what is chosen, the batch asked about, whether it
    /// is on its way, and what the last batch did not remove, by session, with the computer's reason.
    @State private var selecting = false
    @State private var chosen: Set<String> = []
    @State private var removingMany: [String]?
    @State private var batchRunning = false
    @State private var batchRefused: [String: String] = [:]
    /// What the last batch did to the sessions it did: "removed" or "archived", for what it did not.
    @State private var batchDid = "removed"
    /// Archive N Ended Sessions… asking about a project's, once each one's repository has been read; and, when none
    /// of them can go, why each stays.
    @State private var archiving: ArchiveAsk?
    @State private var archiveNone: String?

    /// The machine id the list is narrowed to.
    private var computer: String? {
        if case .computer(let id) = filter { return id }
        return nil
    }

    /// The list as it stands, the open session held at `held`; searching for `search`, the sessions that match.
    private func projects(held: ProjectList.Held?, search: String = "") -> ProjectList {
        ProjectList(
            machines.fleet, computer: computer, pinned: layout.pinned,
            hidden: Set(layout.hidden.keys), revealed: layout.revealed, deck: machines.deck.map(\.sessionKey), held: held,
            search: search)
    }

    var body: some View {
        let list = projects(held: layout.held)
        // While words are searched for, what matches, in the list's place.
        let found = layout.search.map { projects(held: nil, search: $0) }.flatMap { $0.found == nil ? nil : $0 }
        let shown = found ?? list
        // The sessions as the list shows them, for the arrows; a folded project shows only what needs the person.
        let rows = shown.projects.flatMap { project in
            (found == nil ? layout.folded : searchFolded).contains(project.id)
                ? project.steps.filter(ProjectList.needsYou) : project.steps
        }
        let selectable = rows.filter(removable).map(\.id)
        let picked = selectable.filter(chosen.contains)
        VStack(spacing: 0) {
            // The title row: the window's buttons, and the list's toggle at its end (the window's own overlay).
            Color.clear.frame(height: Theme.titleRowHeight)
            // The tools row, in the list's 256 pt whatever the list's width, so the computer menu opens from the same
            // place, over whatever is beside the list.
            HStack(spacing: 0) {
                // The computer's name has the row's room before the spacer does.
                ComputerFilter(filter: $filter, hidden: $layout.hidden, addComputer: addComputer).layoutPriority(1)
                Spacer(minLength: Theme.size(4))
                tool("magnifyingglass", id: "fleet.search", help: "\(RunListWords.search) (⌘F)", label: RunListWords.search,
                    on: layout.search != nil, action: openSearch)
                    .keyboardShortcut("f", modifiers: .command)
                tool("square.and.pencil", id: "fleet.newRun", help: "New Session (⌘N)", label: "New Session", action: newRun)
            }
            .padding(.leading, Theme.size(14))
            .padding(.trailing, Theme.size(13.5))
            .frame(width: Theme.size(256), height: Theme.size(40))
            .frame(maxWidth: .infinity, alignment: .leading)
            // Its dropdown opens over the rows below it.
            .zIndex(1)
            // What the last batch did not remove, and why, under the head.
            if let note = batchNote(machines.fleet) {
                VStack(alignment: .leading, spacing: Theme.size(2)) {
                    Text(note.title).font(Theme.ui(12, .medium)).foregroundStyle(Theme.amber)
                    Text(note.reasons).font(Theme.ui(12)).foregroundStyle(Theme.text2).lineLimit(2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Theme.size(18))
                .padding(.vertical, Theme.size(8))
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("fleet.batchNote")
            }

            if layout.search != nil { searchRow(found) }

            if machines.fleet.allSatisfy(\.summary.archived) {
                // The list's text edge, 20 in, and 24 below the tools row, as the empty list's board draws it.
                NoAgentsYet(newAgent: newRun)
                    .padding(.leading, Theme.size(20))
                    .padding(.trailing, Theme.size(20.5))
                    .padding(.top, Theme.size(24))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                // The list stays beneath what search found, as it was left, scrolled where it was, for Esc to bring back.
                ZStack {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                        ForEach(list.projects) { project in
                            let folded = layout.folded.contains(project.id)
                            // Folded, only what needs the person stays, and no N earlier.
                            let drawn = folded ? project.rows.filter(ProjectList.needsYou) : project.rows
                            Section {
                                ForEach(drawn) { row in
                                    runRow(row, in: project, drawn: drawn, choosable: selectable.contains(row.id))
                                }
                                if !folded { earlier(project) }
                                // 20 pt above the next header.
                                Color.clear.frame(height: Theme.size(20))
                            } header: {
                                ProjectHeader(
                                    project: project, folded: folded, keyed: listFocused && keyed == project.id,
                                    toggle: {
                                        if folded { layout.folded.remove(project.id) } else { layout.folded.insert(project.id) }
                                    },
                                    newHere: { newSessionIn(project.machineID, project.folder) },
                                    more: { rect in
                                        projectMenu(
                                            project, named: project.name, others: list.projects.map(\.id),
                                            inResults: false, at: rect)
                                    })
                            }
                        }
                        if list.projects.isEmpty, let narrowedName {
                            Text(RunListWords.noneOn(narrowedName)).font(Theme.ui(12.5)).foregroundStyle(Theme.text3)
                                .padding(.horizontal, Theme.size(20))
                                .frame(height: Theme.size(30))
                                .accessibilityIdentifier("fleet.none")
                        }
                    }
                    // 20 above the first header, as above every other one; room below the last row.
                    .padding(.top, Theme.size(20))
                    .padding(.bottom, Theme.size(4))
                }
                // The list's own 10 pt under the tools, where a stuck header stops too.
                .contentMargins(.top, Theme.size(10), for: .scrollContent)
                #if DEBUG
                    .defaultScrollAnchor(RenderWindow.listAtEnd ? .bottom : nil)
                #endif
                .opacity(found == nil ? 1 : 0)
                .allowsHitTesting(found == nil)
                // Out of VoiceOver's reach, children and all, while search stands in its place.
                .accessibilityElement(children: found == nil ? .contain : .ignore)
                .accessibilityHidden(found != nil)
                // Out of sight under search: nothing in it moves.
                .environment(\.agentsShown, agentsShown && found == nil)
                if let found {
                    // Each project whole, hidden ones too: what a result header acts on.
                    let every = ProjectList(
                        machines.fleet, computer: computer, pinned: layout.pinned, revealed: layout.revealed,
                        deck: machines.deck.map(\.sessionKey))
                    results(found, list: every, selectable: selectable)
                }
                }
                // Sessions scrolling past a stuck header stay under it, never over the list's head.
                .clipped()
                // One stop for the keyboard: ↑ and ↓ move the open session through the sessions as the list shows
                // them, and the list keeps the keyboard as the session opens beside it; ⌘↑ and ⌘↓ move the keys to the
                // project before or after, whose header shows it, and ← and → fold and open that project, or the open
                // session's.
                .focusable()
                .focused($listFocused)
                .focusEffectDisabled()
                .onKeyPress(keys: [.upArrow, .downArrow]) { press in
                    guard press.modifiers == .command else { return .ignored }
                    let ids = shown.projects.map(\.id)
                    let at = (keyed ?? project(of: opened, in: shown)).flatMap { ids.firstIndex(of: $0) }
                    let down = press.key == .downArrow
                    let next = at.map { $0 + (down ? 1 : -1) } ?? (down ? 0 : ids.count - 1)
                    if ids.indices.contains(next) { keyed = ids[next] }
                    return .handled
                }
                .onMoveCommand { direction in
                    switch direction {
                    case .up, .down:
                        keyed = nil
                        opened = ListStep.step(from: opened, in: rows.map(\.id), down: direction == .down)
                    case .left, .right:
                        guard let id = keyed ?? project(of: opened, in: shown) else { return }
                        if found != nil {
                            if direction == .left { searchFolded.insert(id) } else { searchFolded.remove(id) }
                        } else {
                            if direction == .left { layout.folded.insert(id) } else { layout.folded.remove(id) }
                        }
                    @unknown default:
                        return
                    }
                    keepListFocus()
                }
            }

            // While choosing: how many are chosen and Done; every removable session at once, and what is chosen
            // removed together.
            if selecting {
                HStack(spacing: Theme.size(8)) {
                    Text("\(picked.count) selected").font(Theme.ui(12, .medium)).foregroundStyle(Theme.text3)
                        .accessibilityIdentifier("fleet.selected")
                    Spacer(minLength: 0)
                    // No Done while a batch runs: the batch holds the choice until it has answered. While the card
                    // asks, Esc is the card's.
                    if !batchRunning {
                        quietButton("Done", flush: .trailing, id: "fleet.selectDone") { endSelection() }
                            .keyboardShortcut(removingMany == nil ? .cancelAction : nil)
                    }
                }
                .padding(.leading, Theme.size(18))
                .padding(.trailing, Theme.size(14))
                .frame(height: Theme.size(30))
                HStack(spacing: Theme.size(8)) {
                    let all = !selectable.isEmpty && chosen.isSuperset(of: selectable)
                    ActionButton(title: all ? "Deselect All" : "Select All", key: nil, prominent: false, id: "fleet.selectAll") {
                        chosen = all ? [] : Set(selectable)
                    }
                    .keyboardShortcut("a", modifiers: .command)
                    .disabled(batchRunning)
                    Spacer(minLength: 0)
                    ActionButton(
                        title: batchRunning ? "Removing…" : "Remove \(picked.count)…", key: nil, prominent: false,
                        destructive: true, id: "fleet.removeChosen"
                    ) { removingMany = picked }
                    .disabled(picked.isEmpty || batchRunning)
                }
                .padding(.horizontal, Theme.size(12))
                .frame(height: Theme.size(40))
            }
            ListFoot(openSettings: openSettings)
        }
        .background(Theme.sidebar)
        // The open session holds its place while it is open, its project unfolded, from when the list has it: a
        // session just started is open before its row arrives.
        .onChange(of: opened.flatMap { key in machines.fleet.contains { $0.id == key } ? key : nil }, initial: true) {
            _, key in hold(key)
        }
        // No removable session shown, no choosing.
        .onChange(of: selectable.isEmpty) { _, none in if none { endSelection() } }
        #if DEBUG
            .task(id: rows.first?.id) {
                guard let row = rows.first else { return }
                switch RenderWindow.confirm {
                case "endRun": ending = opened.flatMap { key in rows.first { $0.id == key } } ?? row
                case "endNote": endNote = "It is still starting; end it once it has started."
                case "remove": removing = row
                case "removeNote": removeNote = FleetWords.removalRefused(.stillRunning)
                default: break
                }
                if let count = RenderWindow.select {
                    startSelection()
                    chosen = Set(selectable.prefix(count ?? selectable.count))
                    switch RenderWindow.confirm {
                    case "batch": removingMany = selectable.filter(chosen.contains)
                    case "batchRun": removeChosen(selectable.filter(chosen.contains))
                    default: break
                    }
                }
            }
            // `-CC_FOLD` and `-CC_REVEAL`, once the projects they name are listed.
            .task(id: list.projects.map(\.name)) {
                for project in list.projects {
                    if RenderWindow.folds.contains(project.name) { layout.folded.insert(project.id) }
                    if let reveals = RenderWindow.reveals[project.name] { layout.revealed[project.id] = reveals }
                    if RenderWindow.hides.contains(project.name) { layout.hidden[project.id] = project.name }
                }
            }
        #endif
        // Ending a session cannot be undone: it asks once (the approved words), then says only what went wrong. A
        // started session's card reads whether a report is pending from the list, asked for afresh as it opens.
        .onChange(of: ending?.id) {
            guard let row = ending, row.summary.startedBy != nil else { return }
            machines.model(for: row.machineID)?.refreshFleet()
        }
        .confirmation($ending) { row in
            Confirmation(
                endAsk(row),
                cancelID: "endRun.cancel",
                confirmID: "endRun.confirm"
            ) { endRun(row) }
        }
        // Archiving a project's ended sessions asks once, itemised (artboard 48), naming those that stay.
        .confirmation($archiving) { ask in
            Confirmation(
                FleetWords.archiveEndedAsk(
                    project: ask.project, count: ask.plan.going.count, computers: ask.computers,
                    staying: ask.plan.staying),
                cancelID: "archiveEnded.cancel", confirmID: "archiveEnded.confirm"
            ) { archive(ask.plan) }
        }
        .confirmation($archiveNone) { note in
            Confirmation(
                title: FleetWords.archiveEndedNone, message: note,
                answers: [.init(title: "OK", kind: .ok, id: "archiveEnded.ok")])
        }
        .confirmation($endNote) { note in
            Confirmation(
                title: FleetWords.endFailedTitle, message: note, answers: [.init(title: "OK", kind: .ok, id: "endRun.ok")])
        }
        // Removing forgets CodeConnect's own record of a session, never the agent's transcript: it asks once, in the
        // iPhone's words, then says only what went wrong.
        .confirmation($removing) { row in
            Confirmation(
                title: FleetWords.removeTitle(row.label.project),
                message: FleetWords.removeKeeps(row.summary.agent.displayName),
                answers: [
                    .init(title: "Cancel", kind: .cancel, id: "remove.cancel"),
                    .init(title: "Remove", kind: .destructive, id: "remove.confirm") { remove(row) },
                ])
        }
        // One ask for the whole choice: for one session, its own words; for several, the iPhone's.
        .confirmation($removingMany) { keys in
            let one = keys.count == 1 ? rows.first { $0.id == keys[0] } : nil
            return Confirmation(
                title: one.map { FleetWords.removeTitle($0.label.project) } ?? FleetWords.removeManyTitle(keys.count),
                message: one.map { FleetWords.removeKeeps($0.summary.agent.displayName) } ?? FleetWords.removeManyKeeps,
                answers: [
                    .init(title: "Cancel", kind: .cancel, id: "removeMany.cancel"),
                    .init(title: "Remove", kind: .destructive, id: "removeMany.confirm") { removeChosen(keys) },
                ])
        }
        .confirmation($removeNote) { note in
            Confirmation(
                title: FleetWords.removeFailedTitle, message: note, answers: [.init(title: "OK", kind: .ok, id: "remove.ok")])
        }
    }

    /// Under a project's sessions: its ended ones not yet shown ("N earlier ›", 25 more a click), and once any were
    /// revealed, Show fewer, which folds them back.
    @ViewBuilder private func earlier(_ project: ProjectList.Project) -> some View {
        let revealed = layout.revealed[project.id] ?? 0
        // Show fewer while it has something to fold: an ended session revealed in the list.
        let fewer = revealed > 0 && project.rows.contains { $0.status == .ended && !$0.summary.atLimit }
        if project.earlier > 0 || fewer {
            HStack(spacing: Theme.size(12)) {
                if project.earlier > 0 {
                    quietButton(
                        "\(project.earlier) earlier", chevron: true, flush: .leading,
                        id: "fleet.project.\(project.name).earlier"
                    ) {
                        layout.revealed[project.id] = revealed + 1
                    }
                    .accessibilityLabel(RunListWords.earlier(project.earlier))
                }
                if fewer {
                    quietButton(
                        RunListWords.showFewer, flush: project.earlier == 0 ? .leading : [],
                        id: "fleet.project.\(project.name).fewer"
                    ) {
                        layout.revealed[project.id] = nil
                    }
                }
            }
            .padding(.leading, Theme.size(12))
            .padding(.horizontal, Theme.size(8))
            .frame(height: Theme.size(30))
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// A word that acts, quiet as the list's notes, with the faint › after it where it reveals more; its light reaches
    /// past the word but not past a `flush` side, the list's edge.
    private func quietButton(
        _ title: String, chevron: Bool = false, flush: Edge.Set = [], id: String, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: Theme.size(4)) {
                Text(title).font(Theme.ui(12)).foregroundStyle(Theme.text3)
                if chevron {
                    Image(systemName: "chevron.right").font(.system(size: Theme.size(7), weight: .semibold)).foregroundStyle(Theme.faint)
                }
            }
        }
        .buttonStyle(.hover(bare: true, flush: flush, id: id))
        .focusable(false)
        .accessibilityIdentifier(id)
    }

    /// One of the tools row's buttons: an 11 pt glyph in a 13 pt box, in a 28 pt square, the selection's fill and the brightest ink
    /// while it is `on`.
    private func tool(
        _ symbol: String, id: String, help: String, label: String, on: Bool = false, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: Theme.size(11)))
                .foregroundStyle(on ? Theme.text : Theme.text2)
                .frame(width: Theme.size(13), height: Theme.size(13))
                .frame(width: Theme.size(28), height: Theme.size(28))
                .background(on ? Theme.selected : .clear, in: RoundedRectangle(cornerRadius: Theme.size(7)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.hover(radius: Theme.size(7), id: id))
        .focusable(false)
        .help(help)
        .accessibilityLabel(label)
        .accessibilityIdentifier(id)
    }

    /// The chosen computer's name, while the list is narrowed to one.
    private var narrowedName: String? {
        computer.flatMap { id in machines.models.first { $0.machineID == id }?.machineName }
    }

    /// Holds the session just opened where the list draws it now, and unfolds its project unless the fold shows it;
    /// none open, none held. The
    /// session already held stays where it is held.
    private func hold(_ key: String?) {
        guard layout.held?.session != key else { return }
        let drawn = projects(held: layout.held)
        layout.held = nil
        guard let key else { return }
        for (index, project) in drawn.projects.enumerated() {
            guard let at = project.rows.firstIndex(where: { $0.id == key }) else { continue }
            layout.held = .init(
                session: key, projectIndex: index, rowIndex: at, ended: project.rows[at].status == .ended,
                start: start(of: at, in: project))
            // A folded project still shows what needs the person: opening that keeps the fold.
            if !ProjectList.needsYou(project.rows[at]) { layout.folded.remove(project.id) }
            return
        }
        // Opened where the list does not show it (from search: an earlier session, a hidden project):
        // held where the list puts an open session, after what is revealed, its project in its own place.
        let shown = projects(held: .init(session: key, projectIndex: .max, rowIndex: .max))
        guard let project = shown.projects.first(where: { $0.rows.contains { $0.id == key } }),
            let at = project.rows.firstIndex(where: { $0.id == key })
        else { return }
        let index = drawn.projects.firstIndex { $0.id == project.id } ?? drawn.projects.count
        layout.held = .init(
            session: key, projectIndex: index, rowIndex: at, ended: project.rows[at].status == .ended,
            start: start(of: at, in: project))
        layout.folded.remove(project.id)
    }

    /// Where the row at `at` begins its unit: at its main's row, for a session its main started; at itself otherwise.
    private func start(of at: Int, in project: ProjectList.Project) -> Int {
        project.rows[at].summary.startedBy.flatMap { main in project.rows[..<at].firstIndex { $0.id == main.sessionUID } } ?? at
    }

    /// One run's row, among the `drawn` rows of its project: a click opens it (or, while choosing, chooses it), its "…" on hover or a right-click holds what
    /// can be done to it.
    private func runRow(
        _ row: FleetRow, in project: ProjectList.Project, drawn: [FleetRow], choosable: Bool, highlight: String? = nil
    ) -> some View {
        let selected = opened == row.id
        let model = machines.model(for: row.machineID)
        let endable = model?.canEndRun(row.summary) == true
        // The iPhone's rule for its Remove: ended (or adopted), on a computer whose ccd removes runs. Never with End
        // run: a run CodeConnect started is removable only once it has ended.
        let removable = row.summary.isRemovable && model?.daemonProfile.removesSessions == true
        // Its computer not reached: nothing of it moves, its section and age as they were.
        let offline = model?.linkHealth.level == .offline
        let more = hovered == row.id || menu.shown?.owner == "fleet.row.\(row.id).more"
            || HoverButtonStyle.forced("fleet.row.\(row.id)")
            || HoverButtonStyle.forced("fleet.row.\(row.id).more")
        let activate = {
            if selecting || (choosable && NSEvent.modifierFlags.contains(.command)) {
                // Choosing: a click chooses or lets go; ⌘-click starts choosing with it.
                guard choosable, !batchRunning else { return }
                if !selecting { startSelection() }
                if chosen.contains(row.id) { chosen.remove(row.id) } else { chosen.insert(row.id) }
                return
            }
            opened = selected ? nil : row.id
            keyed = nil
            keepListFocus()
        }
        return Button(action: activate) {
            FleetLine(
                row: row, project: ProjectList.projectName(row), selected: selected, roomForMore: more && !selecting,
                os: model?.machineOS, offline: offline,
                chosen: selecting && choosable ? chosen.contains(row.id) : nil,
                refusal: batchRefused[row.id], resets: model?.limitFoot(for: row.id, now: .now)?.resetsAt,
                highlight: highlight, guide: FleetLine.Guide(row, in: drawn),
                greyed: project.greyed.contains(row.id))
        }
        .buttonStyle(.hover(radius: Theme.size(8), choosable: !selecting || (choosable && !batchRunning), id: "fleet.row.\(row.id)"))
        .focusable(false)
        .accessibilityElement(children: .contain)
        .accessibilityAction { activate() }
        .accessibilityIdentifier("fleet.row.\(row.id)")
        .accessibilityAddTraits(selected ? .isSelected : [])
        // The run's "…" (decisions 185 and 217): on hover, its panel holding Copy Working Directory, Copy Branch Name
        // while the run is on a branch, then End Session… while the run is live, or Remove… once it has ended (an adopted
        // run's at any time); for VoiceOver, which does not hover, those are the row's own actions.
        .accessibilityActions {
            Button("Copy Working Directory") { copyToPasteboard(row.summary.cwd) }
                .accessibilityIdentifier("fleet.row.\(row.id).copyWorkingDirectoryAction")
            if let branch = row.summary.gitBranch {
                Button("Copy Branch Name") { copyToPasteboard(branch) }
                    .accessibilityIdentifier("fleet.row.\(row.id).copyBranchNameAction")
            }
            if endable {
                Button("End Session…") { ending = row }
                    .accessibilityIdentifier("fleet.row.\(row.id).endRunAction")
            }
            if removable {
                Button("Remove…") { removing = row }
                    .accessibilityIdentifier("fleet.row.\(row.id).removeAction")
            }
        }
        // In its age's place on the first line.
        .overlay(alignment: .topTrailing) {
            if more && !selecting {
                RunMore(
                    id: "fleet.row.\(row.id).more", action: endable ? .endRun : removable ? .remove : nil,
                    copies: row.summary.cwd, branch: row.summary.gitBranch
                ) { if endable { ending = row } else { removing = row } }
                .padding(.trailing, Theme.size(10))
                .padding(.top, FleetLine.firstLineMiddle - Theme.size(11))
            }
        }
        // The same menu, at the pointer; none while choosing.
        .onRightClick { point in
            guard !selecting else { return }
            RunMore.show(
                menu, at: CGRect(origin: point, size: .zero), id: "fleet.row.\(row.id).more",
                action: endable ? .endRun : removable ? .remove : nil, copies: row.summary.cwd,
                branch: row.summary.gitBranch
            ) { if endable { ending = row } else { removing = row } }
        }
        .onHover { hovered = $0 ? row.id : (hovered == row.id ? nil : hovered) }
        .padding(.horizontal, Theme.size(8))
        // 2 pt from the row above, so a lit row never touches the open one.
        .padding(.top, row.id == drawn.first?.id ? 0 : Theme.size(2))
    }

    /// What search found, in the list's place: each project with its matches, the matched words lit. A header's + and
    /// "…" act on the whole project as the list has it, not on its matches.
    private func results(_ found: ProjectList, list: ProjectList, selectable: [String]) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                ForEach(found.projects) { project in
                    let folded = searchFolded.contains(project.id)
                    let whole = list.projects.first { $0.id == project.id } ?? project
                    let drawn = folded ? project.rows.filter(ProjectList.needsYou) : project.rows
                    Section {
                        ForEach(drawn) { row in
                            runRow(
                                row, in: project, drawn: drawn, choosable: selectable.contains(row.id),
                                highlight: layout.search)
                        }
                        Color.clear.frame(height: Theme.size(20))
                    } header: {
                        ProjectHeader(
                            project: project, folded: folded, keyed: listFocused && keyed == project.id, counts: true,
                            toggle: {
                                if folded { searchFolded.remove(project.id) } else { searchFolded.insert(project.id) }
                            },
                            newHere: { newSessionIn(whole.machineID, whole.folder) },
                            more: { rect in
                                projectMenu(
                                    whole, named: project.name, others: found.projects.map(\.id), inResults: true,
                                    at: rect)
                            })
                    }
                }
                Text(RunListWords.searchCovers).font(Theme.ui(12)).foregroundStyle(Theme.text3).lineSpacing(Theme.size(2.5))
                    .padding(.leading, Theme.size(20))
                    .padding(.trailing, Theme.size(20.5))
                    .padding(.top, Theme.size(-6))
                    .accessibilityIdentifier("fleet.search.covers")
            }
            .padding(.top, Theme.size(22))
            .padding(.bottom, Theme.size(4))
        }
    }

    /// Search's field above the projects: the words, how many sessions match, and Esc, which clears it and brings the
    /// list back as it was. ↑ and ↓ move the open session through what it found; Return opens the first.
    private func searchRow(_ found: ProjectList?) -> some View {
        let results = (found?.projects ?? []).flatMap { project in
            searchFolded.contains(project.id) ? project.steps.filter(ProjectList.needsYou) : project.steps
        }.map(\.id)
        // Esc is search's while its field has the keyboard, or while nothing else in the window would take it.
        let escapes = covered != true && (searchFocused || opened == nil && !selecting)
        return HStack(spacing: Theme.size(8)) {
            Image(systemName: "magnifyingglass").font(.system(size: Theme.size(12.5))).foregroundStyle(Theme.text3)
            TextField(
                // Its last words, written as it leaves the keyboard, never open search again once it is closed.
                "", text: Binding(get: { layout.search ?? "" }, set: { if layout.search != nil { layout.search = $0 } }),
                prompt: Text(RunListWords.search).foregroundStyle(Theme.text3)
            )
            .textFieldStyle(.plain)
            .font(Theme.ui(13.5))
            .foregroundStyle(Theme.text)
            .focused($searchFocused)
            // While it has the keyboard, Esc is its own: the window's Esc (close the session) waits.
            .focusedValue(\.composerHoldsEscape, searchFocused ? true : nil)
            .accessibilityLabel(RunListWords.search)
            .accessibilityIdentifier("fleet.search.field")
            // Return opens the first match, unless ↑ or ↓ already opened one.
            .onSubmit { if let first = results.first, !results.contains(opened ?? "") { opened = first } }
            .onKeyPress(keys: [.upArrow, .downArrow]) { press in
                // ⇧, ⌥ and ⌘ with an arrow stay the field's own: selecting, moving the caret.
                guard press.modifiers.isEmpty else { return .ignored }
                opened = ListStep.step(from: opened, in: results, down: press.key == .downArrow)
                return .handled
            }
            if let count = found?.found {
                Text(RunListWords.found(count)).font(Theme.ui(12)).foregroundStyle(Theme.text3).fixedSize()
                    .accessibilityIdentifier("fleet.search.found")
            }
            Button(action: closeSearch) {
                Text("Esc")
                    .font(Theme.ui(10.5, .medium))
                    .foregroundStyle(Theme.text2)
                    .padding(.horizontal, Theme.size(4))
                    .frame(minWidth: Theme.size(16), minHeight: Theme.size(16))
                    .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.size(3.5)))
                    .overlay(RoundedRectangle(cornerRadius: Theme.size(3.5)).strokeBorder(Theme.hairline))
            }
            .buttonStyle(.hover(radius: Theme.size(3.5), over: true, id: "fleet.search.clear"))
            .keyboardShortcut(escapes ? .cancelAction : nil)
            .focusable(false)
            .help("Clear Search")
            .accessibilityLabel("Clear Search")
            .accessibilityIdentifier("fleet.search.clear")
        }
        .padding(.leading, Theme.size(9))
        .padding(.trailing, Theme.size(6))
        .frame(height: Theme.size(32))
        .background(Theme.hover, in: RoundedRectangle(cornerRadius: Theme.size(8)))
        .overlay(RoundedRectangle(cornerRadius: Theme.size(8)).strokeBorder(Theme.hairline))
        .padding(.leading, Theme.size(14))
        .padding(.trailing, Theme.size(14.5))
        .padding(.top, Theme.size(14))
    }

    private func openSearch() {
        if layout.search == nil { layout.search = "" }
        searchFocused = true
    }

    private func closeSearch() {
        layout.search = nil
        searchFolded = []
        keyed = nil
        keepListFocus()
    }

    /// The project the session `key` is listed in.
    private func project(of key: String?, in list: ProjectList) -> String? {
        list.projects.first { $0.rows.contains { $0.id == key } }?.id
    }

    /// A project's menu by `rect` (its "…", or a right-click's point): New Session Here, Pin to Top or Unpin, Collapse
    /// Other Projects, then Archive N Ended Sessions… while it has ended sessions in worktrees of their own on computers
    /// that archive, and Hide Project, or Unhide Project on a hidden one shown because something in it needs you.
    /// `named`: the header's own name, which its "…" is known by; `others`, the projects shown beside it, which Collapse
    /// Other Projects folds, among search's results when `inResults`, leaving every other fold as it was.
    private func projectMenu(
        _ project: ProjectList.Project, named: String, others: [String], inResults: Bool, at rect: CGRect
    ) {
        let id = "fleet.project.\(named).more"
        let hidden = layout.hidden[project.id] != nil
        let archivable = project.archivable.filter { machines.model(for: $0.machineID)?.archivesRuns == true }
        let archive = archivable.isEmpty ? nil : RowMenu.Item(
            id: "\(id).archiveEnded", title: FleetWords.archiveEnded(archivable.count), symbol: "archivebox",
            destructive: false, apart: true
        ) { prepareArchive(project.name, archivable) }
        menu.toggle(rect, owner: id, items: [
            RowMenu.Item(id: "\(id).newSessionHere", title: RunListWords.newSessionHere, symbol: "plus", destructive: false) {
                newSessionIn(project.machineID, project.folder)
            },
            RowMenu.Item(
                id: "\(id).pin", title: RunListWords.pin(project.pinned), symbol: project.pinned ? "pin.slash" : "pin",
                destructive: false
            ) {
                layout.pinned.removeAll { $0 == project.id }
                if !project.pinned { layout.pinned.insert(project.id, at: 0) }
            },
            RowMenu.Item(
                id: "\(id).collapseOthers", title: RunListWords.collapseOthers, symbol: "chevron.up.chevron.down",
                destructive: false
            ) {
                let fold = Set(others).subtracting([project.id])
                if inResults { searchFolded.formUnion(fold) } else { layout.folded.formUnion(fold) }
            },
            archive,
            RowMenu.Item(
                id: "\(id).hide", title: RunListWords.hide(hidden), symbol: hidden ? "eye" : "eye.slash",
                destructive: false, apart: archive == nil
            ) {
                layout.hidden[project.id] = hidden ? nil : project.name
            },
        ].compactMap { $0 })
    }

    /// Reads each of `rows`' repositories afresh on its computer, then asks about those that can go, naming those that
    /// stay; when none can, says why each stays.
    private func prepareArchive(_ project: String, _ rows: [FleetRow]) {
        Task {
            var gits: [String: RunGit] = [:]
            for row in rows {
                if let git = await machines.model(for: row.machineID)?.readRunGit(key: row.id) { gits[row.id] = git }
            }
            let plan = ArchiveEnded(rows, gits: gits)
            let computers = Set(plan.going.compactMap { going in rows.first { $0.id == going.key }?.machineName })
            if plan.going.isEmpty {
                archiveNone = plan.staying.joined(separator: " ")
            } else {
                archiving = ArchiveAsk(project: project, computers: computers.sorted(), plan: plan)
            }
        }
    }

    /// Archives each that can go in turn, as Archive Session does, and only while it is still ended and needs nothing
    /// (one resumed since the card was read stays); what was not archived is named under the list's head, with the
    /// computer's reason.
    private func archive(_ plan: ArchiveEnded) {
        batchDid = "archived"
        batchRunning = true
        batchRefused = [:]
        Task {
            var refused: [String: String] = [:]
            for going in plan.going {
                guard let model = machines.model(for: going.machineID) else { continue }
                // Read just before its turn: one resumed since the card was read stays, and says so.
                guard machines.fleet.first(where: { $0.id == going.key })
                    .map({ $0.status == .ended && !ProjectList.needsYou($0) && !$0.summary.archived }) == true
                else {
                    refused[going.key] = FleetWords.archiveSkippedResumed
                    continue
                }
                if let why = await model.archive(key: going.key, branch: going.branch, headOID: going.headOID) {
                    refused[going.key] = why
                }
            }
            batchRunning = false
            batchRefused = refused
        }
    }

    /// Gives the list the keyboard, and gives it again once the window has laid out the run that opened: the new pane
    /// beside the list otherwise hands the keyboard to the first control left in the window.
    private func keepListFocus() {
        listFocused = true
        DispatchQueue.main.async { listFocused = true }
    }

    /// The End card for `row` (board 53): a session another one started says that one gets its report, while it has a
    /// last message not yet sent (read live: the list is asked for as the card opens), and merges its work; a session
    /// whose started sessions are still open says they end too; any other, the shipped card.
    private func endAsk(_ row: FleetRow) -> AskWords {
        let agent = row.summary.agent.displayName
        let fleet = machines.fleet
        if let by = (fleet.first { $0.id == row.id } ?? row).summary.startedBy,
            let main = fleet.first(where: { $0.summary.sessionUID == by.sessionUID })
        {
            return StartedSessionWords.endAsk(
                row.title, agent: agent, main: StartAskWords.shortTitle(main.title), reports: by.reportPending)
        }
        let open = fleet.filter {
            $0.summary.startedBy?.sessionUID == row.summary.sessionUID && $0.summary.lifecycle != .exited
                && !$0.summary.archived
        }
        return StartedSessionWords.endMainAsk(row.title, agent: agent, open: open.map(\.title))
    }

    private func endRun(_ row: FleetRow) {
        guard let model = machines.model(for: row.machineID) else { return }
        Task { endNote = await model.endRun(row.summary) }
    }

    private func remove(_ row: FleetRow) {
        guard let model = machines.model(for: row.machineID) else { return }
        Task { removeNote = FleetWords.removalRefused(await model.removeSession(row.summary)) }
    }

    /// Ended, on a computer that removes runs.
    private func removable(_ row: FleetRow) -> Bool {
        row.status == .ended && !row.summary.atLimit && row.summary.isRemovable
            && machines.model(for: row.machineID)?.daemonProfile.removesSessions == true
    }

    private func startSelection() {
        menu.close()
        batchRefused = [:]
        selecting = true
    }

    private func endSelection() {
        selecting = false
        chosen = []
        batchRefused = [:]
    }

    /// Removes each chosen run in turn; whatever was not removed stays chosen, with its reason on its row.
    private func removeChosen(_ keys: [String]) {
        batchDid = "removed"
        batchRunning = true
        batchRefused = [:]
        Task {
            let refused = await machines.removeSessions(keys: keys)
            batchRunning = false
            batchRefused = refused
            if selecting { chosen = Set(refused.keys) }
            if let note = batchNote(machines.fleet) {
                NSAccessibility.post(
                    element: NSApp.mainWindow as Any, notification: .announcementRequested,
                    userInfo: [.announcement: "\(note.title). \(note.reasons)", .priority: NSAccessibilityPriorityLevel.high])
            }
        }
    }

    /// What the last batch did not remove, among these rows, as the iPhone says it.
    private func batchNote(_ rows: [FleetRow]) -> (title: String, reasons: String)? {
        // After an archive, one archived since says nothing more; a removal's refusals stand, archived or not.
        let kept = rows.filter { batchDid != "archived" || !$0.summary.archived }.compactMap { batchRefused[$0.id] }
        guard !kept.isEmpty else { return nil }
        return ("\(kept.count) not \(batchDid)", Set(kept).sorted().joined(separator: " · "))
    }
}

/// Archive N Ended Sessions…'s question: the project, the computers whose worktrees go, and which go and stay.
private struct ArchiveAsk {
    let project: String
    let computers: [String]
    let plan: ArchiveEnded
}

/// A project's header, 30 pt: its name, bright, which folds and opens the project (folded, a faint › after it), and
/// at its end + (New Session Here) and "…" (the project's menu, as a right-click on it opens it); among search's
/// results, how many of its sessions match in their place. It sticks to the list's top while its sessions scroll under
/// it, opaque, a hairline under it.
private struct ProjectHeader: View {
    let project: ProjectList.Project
    let folded: Bool
    /// The keys are on it (⌘↑ ⌘↓): the selected fill.
    var keyed = false
    /// Search's results: its count is its matches.
    var counts = false
    let toggle: () -> Void
    let newHere: () -> Void
    /// Opens the project's menu by a rect, in the window's coordinates.
    let more: (CGRect) -> Void
    @Environment(RowMenu.self) private var menu
    @State private var moreFrame: CGRect = .zero

    private var moreID: String { "fleet.project.\(project.name).more" }

    /// What VoiceOver reads after its name: folded or open, then how many need the person, or its count.
    private var spoken: String {
        let count = project.needsYou > 0 && !counts
            ? RunListWords.needYou(project.needsYou) : RunListWords.runs(project.sessions)
        return "\(folded ? "folded" : "open"), \(count)"
    }

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 0) {
                Text(project.name).font(Theme.ui(13, .medium)).foregroundStyle(Theme.text).lineLimit(1)
                    .truncationMode(.middle)
                if folded {
                    Image(systemName: "chevron.right").font(.system(size: Theme.size(7), weight: .semibold))
                        .foregroundStyle(Theme.faint)
                        .padding(.leading, Theme.size(6))
                }
                Spacer(minLength: Theme.size(4))
                if counts {
                    Text("\(project.sessions)").font(Theme.ui(12.5)).foregroundStyle(Theme.text3).monospacedDigit()
                        .fixedSize()
                        .padding(.trailing, Theme.size(5))
                } else {
                    // Room for + and "…", drawn over the header so their clicks are their own.
                    Color.clear.frame(width: Theme.size(48), height: Theme.size(24))
                }
            }
            .padding(.leading, Theme.size(12))
            .padding(.trailing, Theme.size(7.5))
            .frame(height: Theme.size(30))
            .background(keyed ? Theme.selected : .clear, in: RoundedRectangle(cornerRadius: Theme.size(7)))
            // Stuck at the list's top over sessions scrolling under it: a hairline under it, read from where it is
            // drawn, frame by frame.
            .overlay(alignment: .bottom) {
                Rectangle().fill(Theme.hairline).frame(height: 1).offset(y: Theme.size(1))
                    .visualEffect { content, proxy in content.opacity(proxy.frame(in: .scrollView).minY <= 31 ? 1 : 0) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.hover(radius: Theme.size(7), id: "fleet.project.\(project.name)"))
        .focusable(false)
        .help(project.folder)
        .accessibilityLabel(project.name)
        .accessibilityValue(spoken)
        .accessibilityIdentifier("fleet.project.\(project.name)")
        // Among search's results it has no "…": its menu opens by the header itself.
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { if counts { moreFrame = $0 } }
        // VoiceOver has the acts as the header's own too.
        .accessibilityActions {
            Button(RunListWords.newSessionHere, action: newHere)
                .accessibilityIdentifier("fleet.project.\(project.name).newSessionAction")
            Button("More") { more(moreFrame) }
                .accessibilityIdentifier("\(moreID)Action")
        }
        .overlay(alignment: .trailing) {
            if !counts {
                HStack(spacing: 0) {
                    act("plus", size: 12.5, id: "fleet.project.\(project.name).newSession", help: RunListWords.newSessionHere,
                        action: newHere)
                    act("ellipsis", size: 13, id: moreID, help: "More") { more(moreFrame) }
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { moreFrame = $0 }
                }
                .padding(.trailing, Theme.size(7.5))
            }
        }
        .onRightClick { point in more(CGRect(origin: point, size: .zero)) }
        #if DEBUG
            .task {
                guard RenderWindow.projectMenu == project.name else { return }
                // After the render has sized and placed its window, as a click comes on a window at rest.
                try? await Task.sleep(for: .seconds(1))
                more(moreFrame)
            }
        #endif
        .padding(.horizontal, Theme.size(8))
        .padding(.bottom, Theme.size(4))
        // Opaque, so the sessions it is stuck over do not show through it.
        .background(Theme.sidebar)
    }

    /// One of its acts: a 24 pt square in the quiet ink, the selection's fill while its menu is open.
    private func act(_ symbol: String, size: CGFloat, id: String, help: String, action: @escaping () -> Void) -> some View {
        let open = menu.shown?.owner == id
        return Button(action: action) {
            Image(systemName: symbol).font(.system(size: Theme.size(size))).foregroundStyle(open ? Theme.text : Theme.text3)
                .frame(width: Theme.size(24), height: Theme.size(24))
                .background(open ? Theme.selected : .clear, in: RoundedRectangle(cornerRadius: Theme.size(6)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.hover(radius: Theme.size(6), id: id))
        .focusable(false)
        .help(help)
        .accessibilityLabel(help)
        .accessibilityIdentifier(id)
    }
}

/// The tools row's "All computers ▾": the computer the list is narrowed to, by its mark and name, or All computers; it
/// takes the selection's fill while open, and opens the computer
/// menu below itself, its leading edge on the button's, 6 pt down. The menu's rows: All computers, with every
/// computer's runs; each computer, its mark, its name over its runs (or, not reached, when it was last seen), and its
/// CPU, RAM and disk, read afresh while the menu is open; then Add Computer….
private struct ComputerFilter: View {
    @Environment(Machines.self) private var machines
    @Binding var filter: FleetFilter?
    /// The hidden projects, by key, with their names: the menu's way back to each.
    @Binding var hidden: [String: String]
    let addComputer: () -> Void
    @State private var open = false
    @State private var height: CGFloat = 0

    private var chosen: AppModel? {
        guard case .computer(let id) = filter else { return nil }
        return machines.models.first { $0.machineID == id }
    }

    var body: some View {
        Button { open.toggle() } label: {
            HStack(spacing: Theme.size(6)) {
                ComputerMark(os: chosen?.machineOS, size: 12).foregroundStyle(Theme.text2)
                // The name cut at its end.
                Text(chosen?.machineName ?? RunListWords.allTitle).font(Theme.ui(13, .medium)).foregroundStyle(Theme.text)
                    .lineLimit(1).truncationMode(.tail)
                Image(systemName: "chevron.down").font(.system(size: Theme.size(7), weight: .semibold)).foregroundStyle(Theme.faint)
            }
            .padding(.horizontal, Theme.size(6))
            .frame(height: Theme.size(28))
            .background(open ? Theme.selected : .clear, in: RoundedRectangle(cornerRadius: Theme.size(7)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.hover(radius: Theme.size(7), id: "fleet.computers"))
        .focusable(false)
        .help(chosen?.machineName ?? RunListWords.allTitle)
        .accessibilityIdentifier("fleet.computers")
        .accessibilityValue(open ? "open" : "closed")
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        .overlay(alignment: .topLeading) {
            if open { menu.openPanel().offset(y: height + Theme.panelGap) }
        }
        .closesPanel($open)
        #if DEBUG
            .task {
                guard RenderWindow.opensComputerMenu else { return }
                // After the render has sized and placed its window, as a click comes on a window at rest.
                try? await Task.sleep(for: .seconds(1))
                open = true
            }
        #endif
    }

    private var menu: some View {
        let computers = machines.models.filter(\.showsFleet)
        let fleet = machines.fleet
        let all = RunList.activeCount(fleet, on: nil)
        return VStack(alignment: .leading, spacing: 0) {
            choice(0, id: "fleet.computers.all", chosen: filter == nil, to: nil) {
                MenuRow(chosen: filter == nil) {
                    ComputerMark(os: nil).foregroundStyle(Theme.text2)
                    Text(RunListWords.allTitle).font(Theme.ui(12.5)).foregroundStyle(Theme.text).lineLimit(1)
                } trailing: {
                    Text(RunListWords.runs(all)).font(Theme.ui(11.5)).foregroundStyle(Theme.text3)
                }
            }
            MenuDivider().padding(.vertical, Theme.size(4))
            ForEach(Array(computers.enumerated()), id: \.element.machineID) { index, computer in
                let id = computer.machineID ?? ""
                choice(index + 1, id: "fleet.computers.\(id)", chosen: filter == .computer(id), to: .computer(id)) {
                    ComputerChoice(
                        computer: computer, chosen: filter == .computer(id),
                        count: RunList.activeCount(fleet, on: id))
                }
            }
            MenuDivider().padding(.vertical, Theme.size(4))
            Button(action: chooseAdd) {
                MenuRow(chosen: false) {
                    Image(systemName: "plus").font(.system(size: Theme.size(11))).foregroundStyle(Theme.text2)
                    Text("Add Computer…").font(Theme.ui(12.5)).foregroundStyle(Theme.text).lineLimit(1)
                }
            }
            .buttonStyle(.panelRow)
            .panelRow(computers.count + 1, id: "fleet.computers.addComputer", choose: chooseAdd)
            .accessibilityIdentifier("fleet.computers.addComputer")
            if !hidden.isEmpty {
                MenuDivider().padding(.vertical, Theme.size(4))
                MenuHeader(text: RunListWords.hiddenProjects)
                ForEach(Array(hidden.sorted { ($0.value, $0.key) < ($1.value, $1.key) }.enumerated()), id: \.element.key) {
                    index, project in
                    let unhide = {
                        hidden[project.key] = nil
                        open = false
                    }
                    Button(action: unhide) {
                        MenuRow(chosen: false) {
                            Image(systemName: "eye.slash").font(.system(size: Theme.size(11))).foregroundStyle(Theme.text2)
                            Text(project.value).font(Theme.ui(12.5)).foregroundStyle(Theme.text).lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    .buttonStyle(.panelRow)
                    .panelRow(computers.count + 2 + index, id: "fleet.computers.hidden.\(project.value)", choose: unhide)
                    .help(RunListWords.hide(true))
                    .accessibilityIdentifier("fleet.computers.hidden.\(project.value)")
                }
            }
        }
        .frame(minWidth: Theme.size(280))
        .fixedSize()
        .menuCard()
        // Every click inside the card is its own: one on a header or a gap does nothing below it.
        .contentShape(RoundedRectangle(cornerRadius: MenuMetrics.cardRadius))
        .onTapGesture {}
        .pointerStyle(.default)
    }

    private func chooseAdd() {
        open = false
        addComputer()
    }

    /// The menu's row `index`: a click narrows the list to `to`, or to every run.
    private func choice(
        _ index: Int, id: String, chosen: Bool, to narrowed: FleetFilter?, @ViewBuilder label: () -> some View
    ) -> some View {
        let choose = {
            filter = narrowed
            open = false
        }
        return Button(action: choose, label: label)
            .buttonStyle(.panelRow)
            .panelRow(index, id: id, choose: choose)
            .accessibilityIdentifier(id)
            .accessibilityAddTraits(chosen ? .isSelected : [])
    }
}

/// A computer in the list head's menu: its mark and name over how many runs it has, with its load at the row's end
/// while it is reached; not reached, it is greyed and says so, and its line says when it was last seen, or how many
/// runs wait for it. Its load is read afresh while the row is shown, as long as the menu is open.
private struct ComputerChoice: View {
    let computer: AppModel
    let chosen: Bool
    let count: Int

    /// Not offline: a link connecting, quiet or refused is still this computer's, and says so in Settings.
    private var live: Bool { computer.linkHealth.level != .offline }

    /// What the row shows of the computer's latest sample: only while its link is live, so no figure outlasts the
    /// link that brought it.
    private var load: MachineLoad? {
        guard computer.linkHealth.level == .live else { return nil }
        var stats = computer.machineStats
        #if DEBUG
            if let shown = RenderWindow.machineStats { stats = shown }
        #endif
        guard let stats else { return nil }
        return MachineLoad(
            cpu: stats.cpu, memoryUsed: stats.memoryUsed, memoryTotal: stats.memoryTotal,
            diskUsed: stats.diskUsed, diskTotal: stats.diskTotal)
    }

    private var second: String? {
        live
            ? RunListWords.runs(count)
            : RunListWords.offlineLine(lastSeen: computer.connection.lastContactAt, waiting: count, now: .now)
    }

    var body: some View {
        let load = load
        Group {
            if let second {
                MenuRow(chosen: chosen) { name } second: { Text(second) } trailing: { trailing(load) }
            } else {
                MenuRow(chosen: chosen) { name } trailing: { trailing(load) }
            }
        }
        .help([computer.machineSystem, load?.line].compactMap { $0 }.joined(separator: " · "))
        .task { await computer.keepMachineStatsFresh() }
    }

    /// Its mark and name, greyed while it is offline; a link reached but not working says its own word after the name
    /// ("· Pair again", "· Blocked").
    @ViewBuilder private var name: some View {
        ComputerMark(os: computer.machineOS).foregroundStyle(live ? Theme.text2 : Theme.text3)
        Text(computer.machineName ?? "Unknown computer").font(Theme.ui(12.5))
            .foregroundStyle(live ? Theme.text : Theme.text3).lineLimit(1)
        if live, let word = computer.linkHealth.machineWord {
            Text("· \(word)").font(Theme.ui(12.5)).foregroundStyle(Theme.text3).fixedSize()
        }
    }

    /// At the row's end: its load while it is reached, "Offline" while it is not (artboard 01).
    @ViewBuilder private func trailing(_ load: MachineLoad?) -> some View {
        if !live {
            Text(computer.linkHealth.word).font(Theme.ui(11.5)).foregroundStyle(Theme.text3).fixedSize()
        } else if let load {
            HStack(spacing: Theme.size(10)) {
                if let cpu = load.cpu { LoadMeter(label: "CPU", used: cpu) }
                if let memory = load.memory { LoadMeter(label: "RAM", used: memory) }
                if let disk = load.disk { LoadMeter(label: "Disk", used: disk) }
            }
            .padding(.leading, Theme.size(16))
        }
    }
}

/// One figure of a computer's load: its name and share on one line over a 44 pt bar, amber at 90% or more, when the
/// computer needs you, and quiet grey below that.
private struct LoadMeter: View {
    let label: String
    let used: Double

    var body: some View {
        let high = used >= 0.9
        VStack(alignment: .leading, spacing: Theme.size(3)) {
            HStack(spacing: Theme.size(3)) {
                Text(label).foregroundStyle(Theme.text3)
                Text(MachineLoad.percent(used)).foregroundStyle(high ? Theme.amber : Theme.text2)
            }
            .font(Theme.mono(10.5))
            .fixedSize()
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.palette.usageTrack)
                Capsule().fill(high ? Theme.amber : Theme.text3).frame(width: Theme.size(44) * min(max(used, 0), 1))
            }
            .frame(width: Theme.size(44), height: Theme.size(2.5))
        }
    }
}

/// The list's foot, and Settings' under its own list: the update's card while it has something to say (`UpdateCard`);
/// this Mac's Tailscale as its own daemon says it (`peers`), read as the Add sheet reads it, the whole sign-in, or in
/// its place what is wrong in the words a computer's link uses; then the gear, into Settings or, in Settings, back out.
/// Nothing until the daemon has said, but the gear. Where this Mac's daemon answers is read every five seconds, as the
/// Add sheet reads it, so its move from loopback onto Tailscale shows.
struct ListFoot: View {
    @Environment(Machines.self) private var machines
    @Environment(Setup.self) private var setup
    /// The app's updater, whose card stands above the foot while it has something to say.
    @Environment(\.updates) private var updates
    let openSettings: () -> Void
    @State private var address: LocalDaemon.Address?

    /// What this Mac's own daemon last said about its Tailscale.
    private var directory: PeerDirectory? {
        #if DEBUG
            if let peers = RenderWindow.peers { return peers }
        #endif
        return setup.thisMac(at: address).flatMap { machines.model(for: $0)?.tailnet }
    }

    var body: some View {
        let status = directory.map { TailscaleNote.Status($0, onLoopback: TailscaleNote.onLoopback(address)) }
        VStack(spacing: 0) {
            if let updates, let card = updates.card { UpdateCard(card: card, updates: updates) }
            HStack(spacing: Theme.size(7)) {
                if let status {
                    Text(status.footWords).font(Theme.ui(12)).foregroundStyle(Theme.text3)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(status.footWords)
                        .accessibilityLabel(status.spokenFoot)
                        .accessibilityIdentifier("fleet.tailscale")
                }
                Spacer(minLength: Theme.size(4))
                Button { openSettings() } label: {
                    Image(systemName: "gearshape").font(.system(size: Theme.size(14))).foregroundStyle(Theme.text3)
                        .frame(width: Theme.size(28), height: Theme.size(28))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.hover(radius: Theme.size(7), id: "fleet.settings"))
                .help("Settings")
                .accessibilityLabel("Settings")
                .accessibilityIdentifier("fleet.settings")
            }
            .padding(.leading, Theme.size(20))
            .padding(.trailing, Theme.size(13.5))
            .frame(height: Theme.size(44))
        }
        .accessibilityElement(children: .contain)
        .task {
            guard let root = setup.installer?.root else { return }
            while !Task.isCancelled {
                // A read that gets no answer (the service restarting onto Tailscale) keeps what it last said: the foot
                // changes only on an answer.
                if let read = await Task.detached(operation: { LocalDaemon.address(root: root) }).value { address = read }
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }
}

extension TailscaleNote.Status {
    /// What VoiceOver reads for the foot's words.
    fileprivate var spokenFoot: String {
        switch self {
        case .signedIn(let login): login.map { "Tailscale connected, signed in as \($0)" } ?? "Tailscale connected"
        default: "Tailscale: \(footWords)"
        }
    }

    /// The foot's words: the whole sign-in once signed in; otherwise what is wrong.
    fileprivate var footWords: String {
        switch self {
        case .signedIn(let login): login ?? "Signed in to Tailscale"
        case .notConnected, .notInstalled: LinkNotice.connectTailscale
        case .moving: "Connecting"
        case .tagged: "Not signed in as you"
        }
    }
}

/// One session on two lines, 46 pt: its title and how long since it last did anything; under it, small, its project
/// and its computer's mark and name, and flush at the line's end its agent's icon and its state's mark (`RowMark`),
/// when it has one. A running session has no mark: its title shimmers (`Shimmer`). Text too long for its line fades out
/// (`Fading`).
private struct FleetLine: View {
    let row: FleetRow
    /// Its project's name, on its second line.
    let project: String
    /// Open beside the list: the selected fill, its title in the brightest ink, as when it needs the person.
    let selected: Bool
    /// The session's "…" stands in its age's place, which hides while it shows: nothing else in the row moves.
    let roomForMore: Bool
    /// Its computer's system ("linux" or a Mac's), for its mark.
    var os: String? = nil
    /// Its computer is not reached: nothing of it moves, it dims to the quiet ink, and its second line says so.
    var offline = false
    /// While choosing sessions to remove: whether this one is chosen; its box takes the agent icon's place.
    var chosen: Bool? = nil
    /// Why the last batch did not remove it, in its computer's place.
    var refusal: String? = nil
    /// When the usage limit the session is at resets, in place of its age; nil when that is not known.
    var resets: Date? = nil
    /// Search's words, lit where the title has them.
    var highlight: String? = nil
    /// Started by the session above: on its guide line.
    var guide: Guide? = nil
    /// A main shown only for a session it started that Search keeps.
    var greyed = false
    @State private var lastTick = Date()

    static var height: CGFloat { Theme.size(46) }
    /// How far in a session another one started sits.
    static var nestIndent: CGFloat { Theme.size(22) }
    /// The first line's middle, down from the row's top: where the guide's tick and the "…" stand.
    static var firstLineMiddle: CGFloat { Theme.size(13) }

    /// Where a started session sits on its main's guide line: whether the line goes on below it.
    struct Guide {
        let more: Bool

        /// Nil for a row no session above it started.
        init?(_ row: FleetRow, in rows: [FleetRow]) {
            guard let main = row.summary.startedBy?.sessionUID, let at = rows.firstIndex(where: { $0.id == row.id }),
                rows[..<at].contains(where: { $0.id == main })
            else { return nil }
            more = at + 1 < rows.count && rows[at + 1].summary.startedBy?.sessionUID == main
        }
    }

    private var since: Date { row.lastActive }

    /// Its title, search's words in the brightest ink on amber where they first come in it.
    private var lit: AttributedString {
        var title = AttributedString(row.title)
        let words = highlight?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !words.isEmpty, let range = title.range(of: words, options: [.caseInsensitive, .diacriticInsensitive]) {
            title[range][AttributeScopes.SwiftUIAttributes.BackgroundColorAttribute.self] = Theme.palette.searchHighlight
            title[range][AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = Theme.text
        }
        return title
    }

    /// Running, on a computer that is reached: the title shimmers.
    private var moving: Bool { row.status == .running && !offline }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.size(4)) {
            HStack(spacing: Theme.size(8)) {
                // The name fills the row up to its age: no spacer of its own, which would cost the row's gap twice.
                Fading(fills: true) {
                    Shimmer(on: moving) {
                        Text(lit).font(Theme.ui(13))
                    } base: { offline ? Theme.text3 : (selected || ProjectList.needsYou(row)) && !moving ? Theme.text : Theme.text2 }
                }
                Text(time(now: AgeTick.renderTime(lastTick: lastTick)))
                    .font(Theme.ui(12))
                    .foregroundStyle(Theme.text3)
                    .monospacedDigit()
                    // As wide as the "…" that stands in its place, so the "…" never covers the title.
                    .frame(minWidth: RunMore.width, alignment: .trailing)
                    .opacity(roomForMore ? 0 : 1)
            }
            // Its project, then its computer: the project gives way first, and the computer only once the project
            // has none left to give. A started session is always in its main's project, so it names its computer alone.
            HStack(spacing: Theme.size(6)) {
                if let refusal {
                    Fading { Text(refusal).foregroundStyle(Theme.amber) }.layoutPriority(1)
                } else {
                    if guide == nil { Fading { Text(project) }.layoutPriority(1) }
                    // The word "offline" never fades with a long name.
                    HStack(spacing: Theme.size(4)) {
                        Fading {
                            HStack(spacing: Theme.size(4)) {
                                if guide == nil { Text("·").foregroundStyle(Theme.faint).accessibilityHidden(true) }
                                ComputerMark(os: os, size: 10)
                                Text(row.machineName ?? "")
                            }
                        }
                        if offline { Text(RunListWords.offline).fixedSize() }
                    }
                    .layoutPriority(2)
                }
                Spacer(minLength: Theme.size(6))
                // A row with no mark keeps it, with no width, for VoiceOver, which reads it as the session's state.
                let marked = RowMark.shows(status: row.status, limited: row.summary.atLimit)
                HStack(spacing: marked ? Theme.size(6) : 0) {
                    Group {
                        if let chosen {
                            ChooseBox(on: chosen).accessibilityIdentifier("fleet.row.\(row.id).chosen")
                        } else {
                            AgentIcon(row.summary.agent, size: Theme.size(12)).help(row.summary.agent.productName)
                        }
                    }
                    .frame(height: Theme.size(16))
                    RowMark(status: row.status, limited: row.summary.atLimit)
                        .frame(width: marked ? nil : 0)
                        .accessibilityIdentifier("fleet.row.\(row.id).status")
                }
            }
            .font(Theme.ui(12))
            .foregroundStyle(Theme.text3)
            .frame(height: Theme.size(16))
        }
        .opacity(greyed ? 0.45 : 1)
        .padding(.leading, Theme.size(12))
        .padding(.trailing, Theme.size(12.5))
        .frame(height: Self.height)
        .background(selected ? Theme.selected : .clear, in: RoundedRectangle(cornerRadius: Theme.size(8)))
        .overlay(RoundedRectangle(cornerRadius: Theme.size(8)).strokeBorder(selected ? Theme.selectedBorder : .clear))
        // Started by the session above: 22 pt in, on the guide line 8 pt before it, which runs on to the next started
        // session or ends at the tick that goes to this row's middle.
        .padding(.leading, guide == nil ? 0 : Self.nestIndent)
        .overlay(alignment: .topLeading) {
            if let guide {
                Path { path in
                    let x = Self.nestIndent - Theme.size(7.5)
                    path.move(to: CGPoint(x: x, y: Theme.size(-2)))
                    path.addLine(to: CGPoint(x: x, y: guide.more ? Self.height + Theme.size(2) : Self.height - Theme.size(23)))
                    path.move(to: CGPoint(x: x - 0.5, y: Theme.size(22.5)))
                    path.addLine(to: CGPoint(x: x + Theme.size(6.5), y: Theme.size(22.5)))
                }
                .stroke(Theme.palette.guideLine, lineWidth: 1)
            }
        }
        .task(id: AgeClock(since: since, scale: .age)) {
            await AgeTick.follow(AgeClock(since: since, scale: .age)) { lastTick = $0 }
        }
    }

    /// At a usage limit, when it resets ("6:00 PM", "Mon"); else how long since the session last did anything.
    private func time(now: Date) -> String {
        guard row.summary.atLimit, let resets else { return Format.age(since: since, now: now) }
        return Format.clock(resets, now: now)
    }
}

/// Text on one line that, when the line is too short for it, fades out over its last 24 pt instead of ending in an
/// ellipsis. It takes no more room than it needs; `fills` takes all the line offers it.
private struct Fading<Label: View>: View {
    var fills = false
    @ViewBuilder let label: Label
    @State private var whole: CGFloat = 0
    @State private var room: CGFloat = 0

    var body: some View {
        let cut = whole > room + 0.5
        label
            .lineLimit(1)
            .fixedSize()
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { whole = $0 }
            .frame(minWidth: 0, maxWidth: fills ? .infinity : whole, alignment: .leading)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { room = $0 }
            .clipped()
            .mask {
                LinearGradient(
                    stops: [
                        .init(color: .black, location: 0),
                        .init(color: .black, location: cut ? max(0, 1 - Theme.size(24) / max(room, 1)) : 1),
                        .init(color: cut ? .clear : .black, location: 1),
                    ], startPoint: .leading, endPoint: .trailing)
            }
    }
}

/// A session's state in the list, in a 10 pt slot at its second line's end: an amber dot when it needs the person,
/// an amber ring when it is their turn, a red × when it failed, a red ring at its usage limit. A session that runs
/// (its title shimmers) or is done draws none, and its row gives it no room (`shows`). Read as the word it stands for.
struct RowMark: View {
    let status: FleetStatus
    var limited = false

    static func shows(status: FleetStatus, limited: Bool) -> Bool {
        limited || [.blocked, .idle, .failed].contains(status)
    }

    var body: some View {
        ZStack {
            if limited {
                Circle().strokeBorder(Theme.red, lineWidth: 1.25).frame(width: Theme.size(7), height: Theme.size(7))
            } else {
                switch status {
                case .blocked: Circle().fill(Theme.amber).frame(width: Theme.size(7), height: Theme.size(7))
                case .idle: Circle().strokeBorder(Theme.amber, lineWidth: 1.25).frame(width: Theme.size(7), height: Theme.size(7))
                case .failed:
                    Path { path in
                        let (a, b) = (Theme.size(1), Theme.size(6))
                        path.move(to: CGPoint(x: a, y: a))
                        path.addLine(to: CGPoint(x: b, y: b))
                        path.move(to: CGPoint(x: b, y: a))
                        path.addLine(to: CGPoint(x: a, y: b))
                    }
                    .stroke(Theme.red, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                    .frame(width: Theme.size(7), height: Theme.size(7))
                default: EmptyView()
                }
            }
        }
        .frame(width: Theme.size(10), height: Theme.size(10))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(limited ? "Usage limit reached" : status == .idle ? "Your turn" : status.label)
    }
}

/// A running session's title: a soft band of the brightest ink, white at its middle in a dark theme, about a third of
/// the title wide, sweeps across the title from left to right every 2.4 s, easing in and out. With Reduce Motion, or
/// `on` false, the title stands still: in the brightest ink while running, else in `base`; while the list is out of
/// sight (`agentsShown`), it stands still too, so no animation runs unseen.
struct Shimmer<Label: View>: View {
    let on: Bool
    @ViewBuilder let label: () -> Label
    let base: () -> Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The list is on screen: not under Settings, nor under search's results.
    @Environment(\.agentsShown) private var shown

    var body: some View {
        if on && !reduceMotion && shown {
            label().foregroundStyle(base())
                .overlay {
                    SweepBand(
                        // The board's stops: the title's own ink at both ends, so the band fades into it.
                        colors: [base(), Theme.text, Theme.palette.isDark ? .white : Theme.text, Theme.text, base()],
                        still: Self.drawnStill
                    )
                    .mask { label() }
                    .allowsHitTesting(false)
                }
        } else {
            label().foregroundStyle(on ? Theme.text : base())
        }
    }

    /// A render's picture holds the band mid-sweep, as the board draws it: a window that never stops changing is
    /// never photographed.
    private static var drawnStill: Bool {
        #if DEBUG
            RenderWindow.isRendering
        #else
            false
        #endif
    }
}

/// A running title's band, drawn and moved by Core Animation: its sweep runs in the render server, so the row is never
/// redrawn for it. 44% of the title wide, from just off its leading edge to just past its trailing one every 2.4 s,
/// easing in and out; `still`, it stands where the board draws it, mid-sweep.
private struct SweepBand: NSViewRepresentable {
    let colors: [Color]
    let still: Bool

    func makeNSView(context: Context) -> SweepView { SweepView() }

    func updateNSView(_ view: SweepView, context: Context) {
        view.set(colors: colors.map { NSColor($0).cgColor }, still: still)
    }

    final class SweepView: NSView {
        private let band = CAGradientLayer()
        private var still = false
        /// The width the running sweep was set for; a new width sets it again.
        private var swept: CGFloat = 0

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            band.startPoint = CGPoint(x: 0, y: 0.5)
            band.endPoint = CGPoint(x: 1, y: 0.5)
            band.locations = [0, 0.36, 0.5, 0.64, 1]
            layer?.addSublayer(band)
        }

        required init?(coder: NSCoder) { nil }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func set(colors: [CGColor], still: Bool) {
            band.colors = colors
            guard still != self.still else { return }
            self.still = still
            swept = 0
            needsLayout = true
        }

        override func layout() {
            super.layout()
            let width = bounds.width
            let wide = width * 0.44
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            band.bounds = CGRect(x: 0, y: 0, width: wide, height: bounds.height)
            band.position = CGPoint(x: still ? width * 0.22 + wide / 2 : -wide / 2, y: bounds.midY)
            CATransaction.commit()
            guard !still, width > 0, width != swept else { return }
            swept = width
            let sweep = CABasicAnimation(keyPath: "position.x")
            sweep.fromValue = -wide / 2
            sweep.toValue = width + wide / 2
            sweep.duration = 2.4
            sweep.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            sweep.repeatCount = .infinity
            band.add(sweep, forKey: "sweep")
        }
    }
}

/// A run's "…": it opens the window's row menu (`RowMenu`) below itself,
/// holding End Session… or Remove… (`PanelItem`, destructive), each of which asks before anything is sent; a run's menu
/// first offers Copy Working Directory, its folder as the computer names it, as the iPhone's run offers it, and is
/// there for every run, so a run that can be neither ended nor removed from here has that item alone. A right-click
/// on the row opens the same menu at the pointer (`RunMore.show`).
struct RunMore: View {
    enum Action {
        case endRun, remove

        var title: String { self == .endRun ? "End Session…" : "Remove…" }
        var id: String { self == .endRun ? "endRun" : "remove" }
        var symbol: String { self == .endRun ? PanelSymbol.endRun : PanelSymbol.remove }
    }

    static var width: CGFloat { Theme.size(26) }
    let id: String
    /// What the menu does to the row's subject after any copy: none for a run that can be neither ended nor removed
    /// from here (its computer's link is down, or its ccd cannot stop it), whose menu only copies its folder.
    let action: Action?
    /// A run's folder, which the menu's first item copies; none for a computer.
    var copies: String? = nil
    /// The branch the run is on, which the menu's next item copies; none on a detached head, or before git was read.
    var branch: String? = nil
    let perform: () -> Void
    #if DEBUG
        /// A render's `-CC_RUN_MENU <uid>` names this run's "…": once shown, it opens a moment later, as a click
        /// opens it.
        private var opensAtLaunch: Bool { RenderWindow.openRunMenu.map { id == "fleet.row.\($0).more" } == true }
    #endif
    @Environment(RowMenu.self) private var menu
    @State private var frame: CGRect = .zero

    private var open: Bool { menu.shown?.owner == id }

    var body: some View {
        Button { Self.show(menu, at: frame, id: id, action: action, copies: copies, branch: branch, perform: perform)
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: Theme.size(12), weight: .semibold))
                .foregroundStyle(Theme.text2)
                .frame(width: Self.width, height: Theme.size(22))
                .background(open ? Theme.selected : .clear, in: RoundedRectangle(cornerRadius: Theme.size(5)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.hover(radius: Theme.size(5), id: id))
        // Inside a list that is one stop for the keyboard: reached by the pointer and by VoiceOver's action.
        .focusable(false)
        .help("More")
        .accessibilityLabel("More")
        .accessibilityIdentifier(id)
        .accessibilityValue(open ? "open" : "closed")
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame = $0 }
        #if DEBUG
            .task {
                guard opensAtLaunch else { return }
                // After the render has sized and placed its window, as a click comes on a window at rest.
                try? await Task.sleep(for: .seconds(1))
                Self.show(menu, at: frame, id: id, action: action, copies: copies, branch: branch, perform: perform)
            }
        #endif
    }

    /// The row's menu by `rect` (its "…", or a right-click's point as a zero-size rect): Copy Working Directory when
    /// it `copies` a folder, Copy Branch Name when it knows a `branch`, then the act on the row's own subject through
    /// `perform`.
    @MainActor static func show(
        _ menu: RowMenu, at rect: CGRect, id: String, action: Action?, copies: String? = nil, branch: String? = nil,
        perform: @escaping () -> Void
    ) {
        let copy = copies.map { folder in
            RowMenu.Item(id: "\(id).copyWorkingDirectory", title: "Copy Working Directory", symbol: PanelSymbol.copy,
                         destructive: false) { copyToPasteboard(folder) }
        }
        let copyBranch = branch.map { branch in
            RowMenu.Item(id: "\(id).copyBranchName", title: "Copy Branch Name", symbol: PanelSymbol.copy,
                         destructive: false) { copyToPasteboard(branch) }
        }
        let act = action.map { action in
            RowMenu.Item(id: "\(id).\(action.id)", title: action.title, symbol: action.symbol, destructive: true,
                         perform: perform)
        }
        menu.toggle(rect, owner: id, items: [copy, copyBranch, act].compactMap { $0 })
    }

}

/// A run's box while choosing runs to remove, in its agent icon's place.
private struct ChooseBox: View {
    let on: Bool

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: Theme.size(3.5)).fill(on ? Theme.text : .clear)
            RoundedRectangle(cornerRadius: Theme.size(3.5)).strokeBorder(on ? Theme.text : Theme.text3, lineWidth: 1.5)
            if on {
                Image(systemName: "checkmark").font(.system(size: Theme.size(7.5), weight: .heavy)).foregroundStyle(Theme.window)
            }
        }
        .frame(width: Theme.size(13), height: Theme.size(13))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(on ? "Chosen" : "Not chosen")
    }
}

/// A run's state as the fleet orders it (`FleetStatus`), drawn small: amber when it waits on you; a red ring when the
/// run is at its usage limit, whatever its last turn's state.
struct StateIcon: View {
    let status: FleetStatus
    /// Its computer is not reached: drawn in its stopping form, dim, as nothing of it can move; read as its status.
    var offline = false
    var limited = false
    /// The person stopped its last turn (`FleetRow.wasStopped`): a finished run's outline holds the Stop button's own
    /// square in place of the check, read "Stopped". Its status, and where it sorts, are unchanged.
    var stopped = false

    var body: some View {
        ZStack {
            if limited {
                Circle().strokeBorder(Theme.red, lineWidth: 1.5)
            } else {
                mark
            }
        }
        .frame(width: Theme.size(13), height: Theme.size(13))
        .help(label)
        // One element, read as the word it stands for: its marks alone read as symbol names ("Selected").
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
    }

    private var label: String { limited ? "Usage limit reached" : showsStop ? SessionWords.stopped : status.label }

    private var showsStop: Bool { stopped && !offline && (status == .done || status == .doneUnreviewed) }

    @ViewBuilder private var mark: some View {
        if showsStop {
            ZStack {
                Circle().strokeBorder(Theme.text3, lineWidth: 1.5)
                RoundedRectangle(cornerRadius: Theme.size(1)).fill(Theme.text3).frame(width: Theme.size(4.5), height: Theme.size(4.5))
            }
        } else {
            statusMark
        }
    }

    @ViewBuilder private var statusMark: some View {
        ZStack {
            switch offline && status != .ended ? .stopping : status {
            case .blocked:
                Circle().strokeBorder(Theme.amber, lineWidth: 1.5)
                Circle().fill(Theme.amber).frame(width: Theme.size(5), height: Theme.size(5))
            case .running:
                Circle().strokeBorder(Theme.text3.opacity(0.5), lineWidth: 1.5)
                Circle().trim(from: 0, to: 0.62).stroke(Theme.text, lineWidth: 1.5).rotationEffect(.degrees(-90))
                    .padding(Theme.size(0.75))
            case .stopping:
                Circle().strokeBorder(Theme.text3.opacity(0.5), lineWidth: 1.5)
            case .failed:
                Circle().fill(Theme.red)
                Image(systemName: "xmark").font(.system(size: Theme.size(6.5), weight: .heavy)).foregroundStyle(Theme.window)
            case .doneUnreviewed:
                Circle().fill(Theme.text2)
                Image(systemName: "checkmark").font(.system(size: Theme.size(6.5), weight: .heavy)).foregroundStyle(Theme.window)
            case .done:
                Circle().strokeBorder(Theme.text3, lineWidth: 1.5)
                Image(systemName: "checkmark").font(.system(size: Theme.size(6.5), weight: .heavy)).foregroundStyle(Theme.text3)
            case .idle:
                Circle().strokeBorder(Theme.text3, style: StrokeStyle(lineWidth: 1.5, dash: [2, 2]))
            case .ended:
                Circle().fill(Theme.text3)
                Image(systemName: "checkmark").font(.system(size: Theme.size(6.5), weight: .heavy)).foregroundStyle(Theme.window)
            }
        }
    }
}

/// Which agent a run is: the agent's own icon (`AgentIcon`), or for an agent without one its system symbol, grey in the
/// same circle, named by its product on hover.
struct AgentMark: View {
    let agent: AgentKind

    var body: some View {
        AgentIcon(agent, size: Theme.size(AgentIcon.markSize))
            .foregroundStyle(Theme.text2)
            .frame(width: Theme.size(18), height: Theme.size(18))
            .background(Circle().fill(Theme.buttonFill))
            .help(agent.productName)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(agent.productName)
    }

}
