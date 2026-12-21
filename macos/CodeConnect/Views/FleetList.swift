import CodeConnectKit
import SwiftUI
import UniformTypeIdentifiers

/// How the person has laid the list out. Kept across launches (`kept`, `keep`): the sessions pinned (first first), the
/// projects hidden (by key, with the name each had when hidden), the sub-sessions unfolded (by their parent), and how
/// the list is grouped and sorted. For this launch only: how many times each group's finished sessions were revealed,
/// where the open session stood when it was opened, which it keeps while it is open, and what it is searching for (nil,
/// no field). The app's, so a hidden list or a closed window comes back to it.
struct ListLayout: Equatable {
    var revealed: [String: Int] = [:]
    var held: SessionList.Held?
    var search: String?
    var pinned: [String] = []
    var hidden: [String: String] = [:]
    var opened: Set<String> = []
    var grouping: SessionList.Grouping = .project
    var sort: SessionList.Sort = .latestActivity

    /// A launch's list as it was last kept (`ListKept`).
    static var kept: ListLayout {
        let kept = ListKept(.standard)
        return ListLayout(
            pinned: kept.pinned, hidden: kept.hidden, opened: kept.opened, grouping: kept.grouping, sort: kept.sort)
    }

    func keep() {
        ListKept(pinned: pinned, hidden: hidden, opened: opened, grouping: grouping, sort: sort).keep(in: .standard)
    }
}

/// The window's session list, 256 pt down its leading side: its title row, which holds the window's buttons and the
/// list's toggle (`MainWindow`'s); its tools row, the computer it is narrowed to ("All computers ▾") with Search and New
/// Session; then Pinned, when anything is, and Sessions, every session on every paired computer kept together by what
/// the list is grouped by (`SessionList`), with no headings but Group by Status's labels, each group's finished sessions
/// revealed in place ("N more in <group> ›"); in its foot this Mac's Tailscale and Settings.
struct FleetList: View {
    /// Content width beside another pane. The trailing divider completes the 256 pt column.
    static var width: CGFloat { Theme.size(256) - 1 }

    @Environment(Machines.self) private var machines
    @Binding var layout: ListLayout
    /// The computer the list is narrowed to, if any; the Mac narrows by computer alone.
    @Binding var filter: FleetFilter?
    /// The session open beside the list, if any.
    @Binding var opened: String?
    let newRun: () -> Void
    /// New Session in <project>: the start form, on the computer and in the folder given.
    let newSessionIn: (_ machineID: String?, _ folder: String) -> Void
    let addComputer: () -> Void
    let openSettings: () -> Void
    /// The providers added, for the Default a move out goes to.
    @State private var providers = SandboxProviders.app()
    /// The row under the pointer, and the row whose "…" panel is open.
    @State private var hovered: String?
    /// The window's one row menu, which a session's "…" or a right-click on its row opens.
    @Environment(RowMenu.self) private var menu
    /// The list has the keyboard: one stop, taken by a click on a row and kept across an arrow's move.
    @FocusState private var listFocused: Bool
    /// Search's field has the keyboard.
    @FocusState private var searchFocused: Bool
    /// The list is scrolled from its top: a hairline under the tools row.
    @State private var scrolled = false
    /// A confirmation or a sheet covers the window: its own Esc stands.
    @FocusedValue(\.windowCovered) private var covered
    /// The agents are on screen (not under Settings).
    @Environment(\.agentsShown) private var agentsShown
    /// The session End Session is asking about, and what its computer said when it did not end.
    @State private var ending: FleetRow?
    @State private var endNote: String?
    /// The session the Move item asks about, with the card's words, and what went wrong when it could not begin.
    @State private var moving: FleetRow?
    @State private var endingInSandbox: FleetRow?
    /// The session Remove is asking about, and what its computer said when it was not removed.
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
    /// Archive N Ended Sessions asking about a project's, or the whole list's, once each one's repository has been
    /// read; and, when none of them can go, why each stays.
    @State private var archiving: ArchiveAsk?
    @State private var archiveNone: String?

    /// The machine id the list is narrowed to.
    private var computer: String? {
        if case .computer(let id) = filter { return id }
        return nil
    }

    /// The list as it stands, the open session held at `held`; searching for `search`, the sessions that match.
    private func sessions(held: SessionList.Held?, search: String = "") -> SessionList {
        SessionList(
            machines.fleet, grouping: layout.grouping, sort: layout.sort, computer: computer, pinned: layout.pinned,
            hidden: Set(layout.hidden.keys), revealed: layout.revealed, opened: layout.opened, held: held, search: search)
    }

    var body: some View {
        let list = sessions(held: layout.held)
        // While words are searched for, what matches, in the list's place.
        let found = layout.search.map { sessions(held: nil, search: $0) }.flatMap { $0.found == nil ? nil : $0 }
        let shown = found ?? list
        // The sessions as the list shows them, for the arrows: Pinned, then each group, an unfolded parent's
        // sub-sessions after it; not a parent shown greyed.
        let rows = (shown.pinned + shown.groups.flatMap(\.entries)).flatMap { entry in
            (entry.greyed ? [] : [entry.row]) + (entry.open ? entry.children : [])
        }
        let selectable = rows.filter(removable).map(\.id)
        let picked = selectable.filter(chosen.contains)
        let context = MenuContext(list: list, keys: SessionList.keys(machines.fleet))
        VStack(spacing: 0) {
            // The title row: the window's buttons, and the list's toggle at its end (the window's own overlay).
            Color.clear.frame(height: Theme.titleRowHeight)
            // The tools row, in the list's 256 pt whatever the list's width, so the computer menu opens from the same
            // place, over whatever is beside the list.
            HStack(spacing: 0) {
                // The computer's name has the row's room before the spacer does.
                ComputerFilter(filter: $filter, addComputer: addComputer).layoutPriority(1)
                Spacer(minLength: Theme.size(4))
                tool(.sidebarSearch, id: "fleet.search", help: "\(RunListWords.search) (⌘F)", label: RunListWords.search,
                    on: layout.search != nil, action: openSearch)
                    .keyboardShortcut("f", modifiers: .command)
                tool(.sidebarCompose, id: "fleet.newRun", help: "New Session (⌘N)", label: "New Session", action: newRun)
            }
            .padding(.leading, Theme.size(14))
            .padding(.trailing, Theme.size(13.5))
            .frame(width: Self.width, height: Theme.size(40))
            .frame(maxWidth: .infinity, alignment: .leading)
            // Once the list has scrolled from its top, a hairline under the tools: the headings went up with the list.
            .overlay(alignment: .bottom) {
                if scrolled && found == nil { Rectangle().fill(Theme.hairline).frame(height: 1) }
            }
            // Its dropdown opens over the rows below it.
            .zIndex(1)
            // What the last batch did not remove, and why, under the head.
            if let note = batchNote(machines.fleet) {
                VStack(alignment: .leading, spacing: Theme.size(2)) {
                    Text(note.title).font(Theme.ui(12, .medium)).foregroundStyle(Theme.amber)
                    Text(note.reasons).font(Theme.ui(12)).foregroundStyle(Theme.text2).fadingLines(2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Theme.size(18))
                .padding(.vertical, Theme.size(8))
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("fleet.batchNote")
            }

            if layout.search != nil { searchRow(found) }

            if found == nil, machines.fleet.allSatisfy(\.summary.archived) {
                // Before any session: the Sessions heading and one quiet line (S14e).
                VStack(alignment: .leading, spacing: 0) {
                    sessionsHeading(top: 4, archivable: [])
                    NoAgentsYet()
                        .padding(.horizontal, Theme.size(20))
                        .padding(.top, Theme.size(6))
                }
                .padding(.top, Theme.size(2))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                listView(list, found: found, shown: shown, rows: rows, context: context, selectable: selectable)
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
                        title: batchRunning ? "Removing" : "Remove \(picked.count)", key: nil, prominent: false,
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
        // The open session holds its place while it is open, its parent unfolded, from when the list has it: a
        // session just started is open before its row arrives.
        .onChange(of: opened.flatMap { key in machines.fleet.contains { $0.id == key } ? key : nil }, initial: true) {
            _, key in hold(key)
        }
        // A new Group by places the open session afresh: it holds that place while it stays open.
        .onChange(of: layout.grouping) { hold(opened) }
        // Archiving a session unpins it; ending it does not.
        .onChange(of: machines.fleet.filter { $0.summary.archived && layout.pinned.contains($0.id) }.map(\.id)) {
            _, archived in layout.pinned.removeAll { archived.contains($0) }
        }
        // No removable session shown, no choosing.
        .onChange(of: selectable.isEmpty) { _, none in if none { endSelection() } }
        #if DEBUG
            .task(id: rows.first?.id) {
                guard let row = rows.first else { return }
                switch RenderWindow.confirm {
                case "endRun": askEnd(opened.flatMap { key in rows.first { $0.id == key } } ?? row)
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
            // `-CC_REVEAL` and `-CC_HIDE`, once the groups they name are listed.
            .task(id: list.groups.map(\.name)) {
                for group in list.groups {
                    if let reveals = RenderWindow.reveals[group.name] { layout.revealed[group.id] = reveals }
                    if layout.grouping == .project, RenderWindow.hides.contains(group.name) {
                        layout.hidden[group.id] = group.name
                    }
                }
            }
        #endif
        // Ending a session cannot be undone: it asks once (the approved words), then says only what went wrong. A
        // started session's card reads whether a report is pending from the list, asked for afresh as it opens.
        .onChange(of: ending?.id) {
            guard let row = ending, row.summary.startedBy != nil else { return }
            machines.model(forSession: row.id)?.refreshFleet()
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
        // Moving a session between a computer and a sandbox, and ending one in a sandbox, ask once, itemised (C8, C11,
        // C12); the steps then show in the session's own timeline.
        .movesSession($moving, providers: providers) { opened = $0.id }
        .endsSandboxSession($endingInSandbox)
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

    /// The list, scrolled on its own, and over it, while words are searched for, what they found; one stop for the
    /// keyboard.
    private func listView(
        _ list: SessionList, found: SessionList?, shown: SessionList, rows: [FleetRow], context: MenuContext,
        selectable: [String]
    ) -> some View {
        // The list stays beneath what search found, as it was left, scrolled where it was, for Esc to bring back.
        ZStack {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                sessionRows(list, context: context, selectable: selectable)
                if list.groups.isEmpty, list.pinned.isEmpty, let narrowedName {
                    Text(RunListWords.noneOn(narrowedName)).font(Theme.ui(12.5)).foregroundStyle(Theme.text3)
                        .padding(.horizontal, Theme.size(20))
                        .frame(height: Theme.size(30))
                        .accessibilityIdentifier("fleet.none")
                }
            }
            .padding(.top, Theme.size(2))
            .padding(.bottom, Theme.size(4))
        }
        .onScrollGeometryChange(for: Bool.self) { $0.contentOffset.y + $0.contentInsets.top > 0.5 } action: {
            scrolled = $1
        }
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
        if let found { results(found, context: context, selectable: selectable) }
        }
        .clipped()
        // One stop for the keyboard: ↑ and ↓ move the open session through the sessions as the list shows
        // them, and the list keeps the keyboard as the session opens beside it; → and ← open and fold the open
        // session's sub-sessions.
        .focusable()
        .focused($listFocused)
        .focusEffectDisabled()
        .onMoveCommand { direction in
            switch direction {
            case .up, .down:
                opened = ListStep.step(from: opened, in: rows.map(\.id), down: direction == .down)
            case .left, .right:
                guard found == nil else { return }
                let parents = (shown.pinned + shown.groups.flatMap(\.entries)).filter { !$0.children.isEmpty }
                guard let key = opened, parents.contains(where: { $0.id == key }) else { return }
                if direction == .left { layout.opened.remove(key) } else { layout.opened.insert(key) }
            @unknown default:
                return
            }
            keepListFocus()
        }
    }

    /// What a row's menu reads about its project: the list as it stands (each project's ended sessions to archive) and
    /// every session's project key. Read once a pass, not once a row.
    struct MenuContext {
        let list: SessionList
        let keys: [String: String]
    }

    /// Pinned, when anything is, then Sessions with its menu, then each group: Group by Status's label over it, its
    /// rows, and its "N more" line; 8 pt between groups. Search's results are the groups alone, their matches lit.
    @ViewBuilder private func sessionRows(
        _ list: SessionList, context: MenuContext, selectable: [String], highlight: String? = nil
    ) -> some View {
        if highlight == nil {
            if !list.pinned.isEmpty {
                heading(RunListWords.pinned, top: 4)
                // Dragged onto another pinned session, a pinned session takes its place: the pin order is the person's.
                ForEach(list.pinned) { entry in
                    VStack(spacing: 0) { entryRows(entry, context: context, selectable: selectable) }
                        .draggable(PinnedDrag(id: entry.id))
                        .dropDestination(for: PinnedDrag.self) { dropped, _ in
                            guard let moved = dropped.first?.id, moved != entry.id,
                                let from = layout.pinned.firstIndex(of: moved), let to = layout.pinned.firstIndex(of: entry.id)
                            else { return false }
                            layout.pinned.remove(at: from)
                            layout.pinned.insert(moved, at: to)
                            return true
                        }
                }
            }
            // 16 from Pinned's last row, which keeps 2 of them below itself.
            sessionsHeading(top: list.pinned.isEmpty ? 4 : 14, archivable: list.archivable)
        }
        ForEach(Array(list.groups.enumerated()), id: \.element.id) { index, group in
            if let bucket = group.bucket {
                // 12 from the group above: its last row keeps 2 of them, a "N more" line none.
                let above = index > 0 ? list.groups[index - 1] : nil
                statusLabel(
                    bucket, count: group.entries.count + group.more,
                    top: above.map { $0.more > 0 || $0.showsFewer ? 12 : 10 } ?? 2)
            } else if index > 0 {
                Color.clear.frame(height: Theme.size(8))
            }
            ForEach(group.entries) { entry in
                entryRows(entry, context: context, selectable: selectable, highlight: highlight,
                          computerFirst: layout.grouping == .computer && highlight == nil)
            }
            more(group)
        }
    }

    /// A session's row, and under it, unfolded, the sessions it started, on its guide line.
    @ViewBuilder private func entryRows(
        _ entry: SessionList.Entry, context: MenuContext, selectable: [String], highlight: String? = nil,
        computerFirst: Bool = false
    ) -> some View {
        runRow(entry.row, entry: entry, computerFirst: computerFirst, context: context,
               choosable: selectable.contains(entry.row.id), highlight: highlight)
        if entry.open {
            ForEach(Array(entry.children.enumerated()), id: \.element.id) { index, child in
                runRow(
                    child, guide: .init(first: index == 0, more: index + 1 < entry.children.count),
                    context: context,
                    choosable: selectable.contains(child.id), highlight: highlight)
            }
        }
    }

    /// Pinned or Sessions, 28 tall, `top` above and 2 below, 13 medium in the brightest ink.
    private func heading(_ title: String, top: CGFloat) -> some View {
        Text(title).font(Theme.ui(13, .medium)).foregroundStyle(Theme.text).fadingLine()
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, Theme.size(12))
            .frame(height: Theme.size(28))
            .padding(.top, Theme.size(top))
            .padding(.bottom, Theme.size(2))
            .padding(.horizontal, Theme.size(8))
            .accessibilityAddTraits(.isHeader)
    }

    /// Sessions, with the list's own menu at its end, its "…" over the ages (S14f).
    private func sessionsHeading(top: CGFloat, archivable: [FleetRow]) -> some View {
        let archiving = archivable.filter { machines.model(forSession: $0.id)?.archivesRuns == true }
        return HStack(spacing: Theme.size(7)) {
            Text(RunListWords.sessions).font(Theme.ui(13, .medium)).foregroundStyle(Theme.text).fadingLine()
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityAddTraits(.isHeader)
            SessionsMenu(
                grouping: $layout.grouping, sort: $layout.sort, hidden: $layout.hidden, archive: archiving.count
            ) { prepareArchive(nil, archiving) }
            .padding(.trailing, Theme.size(2))
        }
        .padding(.leading, Theme.size(12))
        .padding(.trailing, Theme.size(4))
        .frame(height: Theme.size(28))
        .padding(.top, Theme.size(top))
        .padding(.bottom, Theme.size(2))
        .padding(.horizontal, Theme.size(8))
        // Its menu opens over the rows below it.
        .zIndex(1)
    }

    /// Group by Status's quiet label over a bucket: its name and how many sessions it holds, 24 tall, `top` above it.
    private func statusLabel(_ bucket: SessionList.Bucket, count: Int, top: CGFloat) -> some View {
        HStack(spacing: Theme.size(7)) {
            Text(RunListWords.bucket(bucket)).font(Theme.ui(12, .medium)).fadingLine()
                .frame(maxWidth: .infinity, alignment: .leading)
            Text("\(count)").font(Theme.ui(12)).monospacedDigit()
        }
        .foregroundStyle(Theme.text3)
        .padding(.leading, Theme.size(12))
        // The board's 4, then 8 after a 7 pt gap: the count stands clear of the ages.
        .padding(.trailing, Theme.size(19))
        .frame(height: Theme.size(24))
        .padding(.top, Theme.size(top))
        .padding(.bottom, Theme.size(2))
        .padding(.horizontal, Theme.size(8))
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    /// Under a group's rows: its finished sessions not yet shown ("N more in <group> ›", 25 more a click), and once any
    /// were revealed, Show fewer, which folds them back.
    @ViewBuilder private func more(_ group: SessionList.Group) -> some View {
        if group.more > 0 || group.showsFewer {
            let name = group.name.isEmpty ? "all" : group.name
            HStack(spacing: Theme.size(12)) {
                if group.more > 0 {
                    let words = group.name.isEmpty
                        ? RunListWords.more(group.more)
                        : layout.grouping == .computer && group.bucket == nil
                            ? RunListWords.more(group.more, on: group.name) : RunListWords.more(group.more, in: group.name)
                    quietButton(words, chevron: true, flush: .leading, id: "fleet.group.\(name).more") {
                        layout.revealed[group.id, default: 0] += 1
                    }
                }
                if group.showsFewer {
                    quietButton(
                        RunListWords.showFewer, flush: group.more == 0 ? .leading : [], id: "fleet.group.\(name).fewer"
                    ) { layout.revealed[group.id] = nil }
                    // Whole beside "N more", whose words give way.
                    .layoutPriority(Theme.disclosuresFade ? 1 : 0)
                }
            }
            .padding(.leading, Theme.size(12))
            .padding(.horizontal, Theme.size(8))
            .frame(height: Theme.size(26))
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// A word that acts, in the list's disclosure ink and size, with the chevron after it where it reveals more (its
    /// words' own "›" drawn as that); its light reaches past the word but not past a `flush` side, the list's edge.
    private func quietButton(
        _ title: String, chevron: Bool = false, flush: Edge.Set = [], id: String, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: Theme.size(4)) {
                let words = Text(chevron && title.hasSuffix(" ›") ? String(title.dropLast(2)) : title)
                    .font(Theme.ui(Theme.disclosureSize)).foregroundStyle(Theme.disclosure)
                if Theme.disclosuresFade { words.fadingLine() } else { words }
                if chevron {
                    Image(.sidebarChevron).resizable()
                        .frame(width: Theme.size(Theme.chevronSize), height: Theme.size(Theme.chevronSize))
                        .foregroundStyle(Theme.chevron)
                }
            }
        }
        .buttonStyle(.hover(bare: true, flush: flush, id: id))
        .focusable(false)
        .accessibilityLabel(title)
        .accessibilityIdentifier(id)
    }

    /// One of the tools row's buttons: an 11 pt glyph in a 13 pt box, in a 28 pt square, the selection's fill and the brightest ink
    /// while it is `on`.
    private func tool(
        _ image: ImageResource, id: String, help: String, label: String, on: Bool = false, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(image).resizable()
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

    /// Holds the session just opened where the list draws it now, and unfolds its parent when it is a sub-session;
    /// none open, none held. The session already held stays where it is held. One the list does not draw (from
    /// search, or in a hidden project) is first shown where an open session goes, then held there.
    private func hold(_ key: String?) {
        guard layout.held?.session != key || layout.held?.grouping != layout.grouping else { return }
        let drawn = sessions(held: layout.held)
        layout.held = nil
        guard let key else { return }
        var held = drawn.hold(key, grouping: layout.grouping)
        if held.group.isEmpty, !drawn.pinned.contains(where: { $0.id == key }) {
            held = sessions(held: held).hold(key, grouping: layout.grouping)
        }
        layout.held = held
        let list = sessions(held: held)
        if let parent = (list.pinned + list.groups.flatMap(\.entries)).first(where: { $0.children.contains { $0.id == key } }) {
            layout.opened.insert(parent.id)
        }
    }

    /// One session's row: a click opens it (or, while choosing, chooses it); its "…" on hover or a right-click holds
    /// what can be done to it and to its project. A parent (`entry` with sub-sessions) carries a chevron in the row's
    /// left gutter that unfolds them; a sub-session sits on its parent's `guide` line.
    private func runRow(
        _ row: FleetRow, entry: SessionList.Entry? = nil, guide: FleetLine.Guide? = nil,
        computerFirst: Bool = false, context: MenuContext,
        choosable: Bool, highlight: String? = nil
    ) -> some View {
        let selected = opened == row.id
        let model = machines.model(forSession: row.id)
        let endable = row.summary.sandboxProvider != nil
            ? row.summary.lifecycle == .live || machines.canEndStart(row) : model?.canEndRun(row.summary) == true
        // The iPhone's rule for its Remove: ended (or adopted), on a computer whose ccd removes runs. Never with End
        // run: a run CodeConnect started is removable only once it has ended.
        let removable = row.summary.isRemovable && model?.daemonProfile.removesSessions == true
        let standing = machines.standing(session: row.id)
        // Its computer not reached: nothing of it moves, its age as it was. A paused sandbox is not offline: it keeps its
        // own status, and its standing says where it is (C10).
        let offline = model?.linkHealth.level == .offline && standing?.paused != true
        let parent = entry.flatMap { $0.children.isEmpty ? nil : $0 }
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
            keepListFocus()
        }
        let act = { if endable { askEnd(row) } else { removing = row } }
        return Button(action: activate) {
            FleetLine(
                row: row, project: SessionList.projectName(row),
                computerFirst: computerFirst, selected: selected,
                bright: entry?.needsYou ?? SessionList.needsYou(row), mark: entry?.markOf ?? row,
                subSessions: parent.flatMap { $0.open ? nil : $0.children.count }, roomForMore: more && !selecting,
                os: machines.model(for: row.machineID)?.machineOS, offline: offline,
                chosen: selecting && choosable ? chosen.contains(row.id) : nil,
                refusal: batchRefused[row.id], resets: model?.limitFoot(for: row.id, now: .now)?.resetsAt,
                standing: standing,
                highlight: highlight, guide: guide, greyed: entry?.greyed ?? false)
        }
        .buttonStyle(.hover(radius: Theme.size(8), choosable: !selecting || (choosable && !batchRunning), id: "fleet.row.\(row.id)"))
        .focusable(false)
        .accessibilityElement(children: .contain)
        .accessibilityAction { activate() }
        .accessibilityIdentifier("fleet.row.\(row.id)")
        .accessibilityAddTraits(selected ? .isSelected : [])
        // The session's "…" (decisions 185 and 217, board 46): on hover, its panel; for VoiceOver, which does not
        // hover, the same as the row's own actions that are not dimmed.
        .accessibilityActions {
            ForEach(rowMenu(row, context: context, endable: endable, removable: removable, perform: act).filter(\.enabled)) { item in
                Button(item.title, action: item.perform).accessibilityIdentifier("\(item.id)Action")
            }
        }
        // In its age's place on the first line.
        .overlay(alignment: .topTrailing) {
            if more && !selecting {
                RunMore(id: "fleet.row.\(row.id).more", items: rowMenu(row, context: context, endable: endable, removable: removable, perform: act))
                    .padding(.trailing, Theme.size(10))
                    .padding(.top, FleetLine.firstLineMiddle - Theme.size(11))
            }
        }
        // The same menu, at the pointer; none while choosing.
        .onRightClick { point in
            guard !selecting else { return }
            menu.toggle(
                CGRect(origin: point, size: .zero), owner: "fleet.row.\(row.id).more",
                items: rowMenu(row, context: context, endable: endable, removable: removable, perform: act))
        }
        .onHover { hovered = $0 ? row.id : (hovered == row.id ? nil : hovered) }
        .modifier(FleetLine.Branch(guide: guide))
        .padding(.horizontal, Theme.size(8))
        // A parent's chevron, in the row's left gutter, so the text edge never moves.
        .overlay(alignment: .topLeading) {
            // Search shows every match unfolded: no chevron there.
            if let parent, highlight == nil {
                Button {
                    if parent.open { layout.opened.remove(parent.id) } else { layout.opened.insert(parent.id) }
                } label: {
                    Image(.sidebarChevron).resizable()
                        .frame(width: Theme.size(Theme.chevronSize), height: Theme.size(Theme.chevronSize))
                        .foregroundStyle(Theme.disclosure)
                        .rotationEffect(.degrees(parent.open ? 90 : 0))
                        // Centred 14 in, on the first line's middle, at either size.
                        .padding(.top, Theme.size(13 - Theme.chevronSize / 2))
                        .padding(.leading, Theme.size(14 - Theme.chevronSize / 2))
                        .frame(width: Theme.size(20), height: FleetLine.height, alignment: .topLeading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.hover(radius: Theme.size(4), id: "fleet.row.\(row.id).subSessions"))
                .focusable(false)
                .help(RunListWords.subSessions(shown: parent.open))
                .accessibilityLabel(RunListWords.subSessions(shown: parent.open))
                .accessibilityIdentifier("fleet.row.\(row.id).subSessions")
            }
        }
        // 2 pt from the row below, so a lit row never touches the open one.
        .padding(.bottom, Theme.size(2))
    }

    /// A session's menu (boards 14, 46 and C7): Copy Working Directory, Copy Branch Name while it is on a branch, Pin to
    /// Top or Unpin unless it is archived; End Session while it is live or Remove once it has ended, apart and last, as
    /// every menu's red item stands; then for its project New Session in <project>, Archive N Ended Sessions while it has
    /// any, and Hide <project>.
    private func rowMenu(
        _ row: FleetRow, context: MenuContext, endable: Bool, removable: Bool, perform: @escaping () -> Void
    ) -> [RowMenu.Item] {
        let id = "fleet.row.\(row.id).more"
        let pinned = layout.pinned.contains(row.id)
        let name = SessionList.projectName(row)
        let key = context.keys[row.id] ?? SessionList.key(row)
        let archivable = context.list.archivable(project: key)
            .filter { machines.model(forSession: $0.id)?.archivesRuns == true }
        let action: RunMore.Action? = endable ? .endRun : removable ? .remove : nil
        let sandbox = sandboxItems(row, id: id)
        return sandbox + [
            RowMenu.Item(id: "\(id).copyWorkingDirectory", title: "Copy Working Directory", symbol: PanelSymbol.copy,
                         destructive: false, apart: !sandbox.isEmpty) { copyToPasteboard(row.summary.cwd) },
            row.summary.gitBranch.map { branch in
                RowMenu.Item(id: "\(id).copyBranchName", title: "Copy Branch Name", symbol: PanelSymbol.copy,
                             destructive: false) { copyToPasteboard(branch) }
            },
            row.summary.archived ? nil : RowMenu.Item(
                id: "\(id).pin", title: RunListWords.pin(pinned), symbol: pinned ? "pin.slash" : "pin", destructive: false
            ) {
                layout.pinned.removeAll { $0 == row.id }
                if !pinned { layout.pinned.insert(row.id, at: 0) }
            },
            action.map { action in
                let blocked = action == .endRun ? machines.endBlocked(row) : nil
                return RowMenu.Item(id: "\(id).\(action.id)", title: action.title, symbol: action.symbol, destructive: true,
                                    enabled: blocked == nil, detail: blocked, perform: perform)
            },
            RowMenu.Item(id: "\(id).newSessionIn", title: RunListWords.newSession(in: name), symbol: "plus",
                         destructive: false, apart: true) { newSessionIn(row.machineID, SessionList.home(row)) },
            archivable.isEmpty ? nil : RowMenu.Item(
                id: "\(id).archiveEnded", title: FleetWords.archiveEnded(archivable.count), symbol: "archivebox",
                destructive: false) { prepareArchive(name, archivable) },
            RowMenu.Item(id: "\(id).hide", title: RunListWords.hide(project: name), symbol: "eye.slash",
                         destructive: false) { layout.hidden[key] = name },
        ].compactMap { $0 }
    }

    /// A live session's sandbox block (board C7): in a sandbox, where it runs and the way home; on a computer, the way
    /// to the Default provider.
    private func sandboxItems(_ row: FleetRow, id: String) -> [RowMenu.Item] {
        guard let block = machines.sandboxBlock(for: row, providers: providers) else { return [] }
        let info = block.size.map {
            RowMenu.Item(id: "\(id).sandbox", title: $0, symbol: "cloud", destructive: false, detail: block.ran, info: true) {}
        }
        let move = RowMenu.Item(id: "\(id).move", title: block.move.title, symbol: "arrow.right", destructive: false,
                                enabled: block.move.unavailable == nil, detail: block.move.unavailable) { moving = row }
        return [info, move].compactMap { $0 }
    }

    /// What search found, in the list's place: the matching sessions in the list's own rows, kept together by project,
    /// the matched words lit; then what search covers.
    private func results(_ found: SessionList, context: MenuContext, selectable: [String]) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                sessionRows(found, context: context, selectable: selectable, highlight: layout.search)
                Text(RunListWords.searchCovers).font(Theme.ui(12)).foregroundStyle(Theme.text3).lineSpacing(Theme.size(2.5))
                    .padding(.leading, Theme.size(20))
                    .padding(.trailing, Theme.size(20.5))
                    .padding(.top, Theme.size(14))
                    .accessibilityIdentifier("fleet.search.covers")
            }
            .padding(.bottom, Theme.size(4))
        }
    }

    /// Search's field above the results: the words, how many sessions match, and Esc, which clears it and brings the
    /// list back as it was. ↑ and ↓ move the open session through what it found; Return opens the first.
    private func searchRow(_ found: SessionList?) -> some View {
        let results = (found?.groups ?? []).flatMap(\.entries).flatMap { entry in
            (entry.greyed ? [] : [entry.row]) + (entry.open ? entry.children : [])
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
        .padding(.top, Theme.size(6))
        .padding(.bottom, Theme.size(2))
    }

    private func openSearch() {
        if layout.search == nil { layout.search = "" }
        searchFocused = true
    }

    private func closeSearch() {
        layout.search = nil
        keepListFocus()
    }

    /// Reads each of `rows`' repositories afresh on its computer, then asks about those that can go, naming those that
    /// stay; when none can, says why each stays.
    private func prepareArchive(_ project: String?, _ rows: [FleetRow]) {
        Task {
            var gits: [String: RunGit] = [:]
            for row in rows {
                if let git = await machines.model(forSession: row.id)?.readRunGit(key: row.id) { gits[row.id] = git }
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
                guard let model = machines.model(forSession: going.key) else { continue }
                // Read just before its turn: one resumed since the card was read stays, and says so.
                guard machines.fleet.first(where: { $0.id == going.key })
                    .map({ $0.status == .ended && !SessionList.needsYou($0) && !$0.summary.archived }) == true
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

    /// The End card: the shipped one, or for a session in a sandbox the one that brings its work home first (C12).
    private func askEnd(_ row: FleetRow) {
        if row.summary.sandboxProvider != nil { endingInSandbox = row } else { ending = row }
    }

    private func endRun(_ row: FleetRow) {
        guard let model = machines.model(forSession: row.id) else { return }
        Task { endNote = await model.endRun(row.summary) }
    }

    private func remove(_ row: FleetRow) {
        guard let model = machines.model(forSession: row.id) else { return }
        Task { removeNote = FleetWords.removalRefused(await model.removeSession(row.summary)) }
    }

    /// Ended, on a computer that removes runs.
    private func removable(_ row: FleetRow) -> Bool {
        row.status == .ended && !row.summary.atLimit && row.summary.isRemovable
            && machines.model(forSession: row.id)?.daemonProfile.removesSessions == true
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

/// Archive N Ended Sessions's question: the project (none for the whole list's), the computers whose worktrees go,
/// and which go and stay.
private struct ArchiveAsk {
    let project: String?
    let computers: [String]
    let plan: ArchiveEnded
}

/// A pinned session dragged within Pinned: its id, as a type only Pinned takes, so a drop anywhere else does nothing.
private struct PinnedDrag: Codable, Transferable {
    let id: String

    static var transferRepresentation: some TransferRepresentation { CodableRepresentation(contentType: .pinnedSession) }
}

extension UTType {
    /// A pinned session being reordered (`PinnedDrag`), declared in the app's Info.plist.
    fileprivate static let pinnedSession = UTType(exportedAs: "com.codeconnect.mac.pinned-session")
}

/// Sessions' "…" (S14f): the list's own menu, opened over the window by the window's row menu (`RowMenu`), its leading
/// edge on the button, 6 pt below it, the button pressed while it is open (`SessionsMenuPanel`).
private struct SessionsMenu: View {
    @Binding var grouping: SessionList.Grouping
    @Binding var sort: SessionList.Sort
    /// The hidden projects, by key, with their names.
    @Binding var hidden: [String: String]
    /// How many of the list's ended sessions can be archived.
    let archive: Int
    let archiveEnded: () -> Void
    @Environment(RowMenu.self) private var menu
    @State private var frame: CGRect = .zero

    private static let id = "fleet.sessions.more"
    private var open: Bool { menu.shown?.owner == Self.id }

    var body: some View {
        Button(action: toggle) {
            Image(systemName: "ellipsis").font(.system(size: Theme.size(8.5), weight: .semibold))
                .foregroundStyle(open ? Theme.text : Theme.text3)
                .frame(width: Theme.size(24), height: Theme.size(24))
                .background(open ? Theme.selected : .clear, in: RoundedRectangle(cornerRadius: Theme.size(7)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.hover(radius: Theme.size(7), id: Self.id))
        .focusable(false)
        .help(RunListWords.sessions)
        .accessibilityLabel(RunListWords.sessions)
        .accessibilityIdentifier(Self.id)
        .accessibilityValue(open ? "open" : "closed")
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame = $0 }
        #if DEBUG
            .task {
                guard RenderWindow.opensSessionsMenu else { return }
                // After the render has sized and placed its window, as a click comes on a window at rest.
                try? await Task.sleep(for: .seconds(1))
                toggle()
            }
        #endif
    }

    private func toggle() {
        let menu = menu
        menu.toggle(frame, owner: Self.id, below: true) { [grouping = $grouping, sort = $sort, hidden = $hidden, archive, archiveEnded] _ in
            AnyView(SessionsMenuPanel(
                grouping: grouping, sort: sort, hidden: hidden, archive: archive, archiveEnded: archiveEnded,
                close: { menu.close() }))
        }
    }
}

/// Sessions' menu: Group by (Project, Computer, Status, None) and Sort by (Latest activity, Created), the choice ticked;
/// then Hidden Projects while any project is hidden, which shows them in the menu's place, a click on one bringing it
/// back; and Archive N Ended Sessions while the list has any.
struct SessionsMenuPanel: View {
    @Binding var grouping: SessionList.Grouping
    @Binding var sort: SessionList.Sort
    @Binding var hidden: [String: String]
    let archive: Int
    let archiveEnded: () -> Void
    let close: () -> Void
    @State private var showsHidden = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if showsHidden {
                MenuHeader(text: RunListWords.showHiddenProjects)
                ForEach(Array(hidden.sorted { ($0.value, $0.key) < ($1.value, $1.key) }.enumerated()), id: \.element.key) {
                    index, project in
                    let unhide = {
                        hidden[project.key] = nil
                        close()
                    }
                    Button(action: unhide) {
                        MenuRow(chosen: false) {
                            Image(systemName: "eye.slash").font(.system(size: Theme.size(11))).foregroundStyle(Theme.text2)
                            Text(project.value).font(Theme.ui(12.5)).foregroundStyle(Theme.text).fadingLine(start: true)
                        }
                    }
                    .buttonStyle(.panelRow)
                    .panelRow(index, id: "fleet.sessions.hidden.\(project.value)", choose: unhide)
                    .accessibilityIdentifier("fleet.sessions.hidden.\(project.value)")
                }
            } else {
                heading(RunListWords.groupBy)
                ForEach(Array(SessionList.Grouping.allCases.enumerated()), id: \.element) { index, choice in
                    item(
                        index, id: "fleet.sessions.group.\(choice.rawValue)", chosen: grouping == choice,
                        title: RunListWords.grouping(choice), note: choice == .none ? RunListWords.noneNote : nil
                    ) { grouping = choice }
                }
                divider
                heading(RunListWords.sortBy)
                ForEach(Array(SessionList.Sort.allCases.enumerated()), id: \.element) { index, choice in
                    item(
                        4 + index, id: "fleet.sessions.sort.\(choice.rawValue)", chosen: sort == choice,
                        title: RunListWords.sort(choice)
                    ) { sort = choice }
                }
                if !hidden.isEmpty || archive > 0 {
                    divider
                }
                if !hidden.isEmpty {
                    item(6, id: "fleet.sessions.hiddenProjects", chosen: nil, title: RunListWords.showHiddenProjects, closes: false) {
                        showsHidden = true
                    }
                }
                if archive > 0 {
                    item(7, id: "fleet.sessions.archiveEnded", chosen: nil, title: FleetWords.archiveEnded(archive), action: archiveEnded)
                }
            }
        }
        // The card supplies 5 pt of padding. Its 1 pt border also stands outside the rows.
        .padding(Theme.size(1))
        .frame(minWidth: Theme.size(222))
    }

    private func heading(_ title: String) -> some View {
        Text(title).font(Theme.ui(11, .medium)).foregroundStyle(Theme.text3)
            .frame(height: Theme.size(14))
            .padding(.leading, Theme.size(32))
            .padding(.top, Theme.size(6))
            .padding(.bottom, Theme.size(2))
    }

    private var divider: some View {
        MenuDivider(color: Theme.menuBorder.opacity(0.8)).padding(.vertical, Theme.size(5))
    }

    /// The menu's row `index`: ticked when `chosen`, in the ticks' column when not; a click acts and, unless it shows
    /// more in the menu's place, closes the menu.
    private func item(
        _ index: Int, id: String, chosen: Bool?, title: String, note: String? = nil, closes: Bool = true,
        action: @escaping () -> Void
    ) -> some View {
        let choose = {
            if closes { close() }
            action()
        }
        return Button(action: choose) {
            MenuRow(chosen: chosen ?? false, checkWidth: 14) {
                Text(title).font(Theme.ui(12.5)).foregroundStyle(Theme.text).fadingLine()
            } trailing: {
                if let note { Text(note).font(Theme.ui(12)).foregroundStyle(Theme.text3) }
            }
        }
        .buttonStyle(.panelRow)
        .panelRow(index, id: id, gap: 0, choose: choose)
        .accessibilityIdentifier(id)
        .accessibilityAddTraits(chosen == true ? .isSelected : [])
    }
}

/// The tools row's "All computers ▾": the computer the list is narrowed to, by its mark and name, or All computers; it
/// takes the selection's fill while open, and opens the computer
/// menu below itself, its leading edge on the button's, 6 pt down. The menu's rows: All computers, with every
/// computer's runs; each computer, its mark, its name over its runs (or, not reached, when it was last seen), and its
/// CPU, RAM and disk, read afresh while the menu is open; then Add Computer.
private struct ComputerFilter: View {
    @Environment(Machines.self) private var machines
    @Binding var filter: FleetFilter?
    let addComputer: () -> Void
    @State private var open = false
    @State private var height: CGFloat = 0

    private var chosen: AppModel? {
        guard case .computer(let id) = filter else { return nil }
        return machines.models.first { $0.machineID == id }
    }

    var body: some View {
        Button { open.toggle() } label: {
            HStack(spacing: Theme.size(5)) {
                // A mark only for the one computer the list is narrowed to (S14a).
                if let chosen {
                    Image(chosen.machineOS == "linux" ? .sidebarServer : .sidebarMac)
                        .resizable().frame(width: Theme.size(12), height: Theme.size(12))
                        .foregroundStyle(Theme.text2).accessibilityHidden(true)
                }
                // The name cut at its end.
                Text(chosen?.machineName ?? RunListWords.allTitle).font(Theme.ui(13))
                    .foregroundStyle(chosen == nil ? Theme.restingTitle() : Theme.text)
                    .fadingLine()
                Image(.sidebarChevron).resizable().frame(width: Theme.size(8), height: Theme.size(8))
                    .rotationEffect(.degrees(90)).foregroundStyle(Theme.chevron)
            }
            .padding(.horizontal, Theme.size(6))
            .frame(height: Theme.size(28))
            .background(open || chosen != nil ? Theme.selected : .clear, in: RoundedRectangle(cornerRadius: Theme.size(7)))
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
                    Text(RunListWords.allTitle).font(Theme.ui(12.5)).foregroundStyle(Theme.text).fadingLine()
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
                    Text("Add Computer").font(Theme.ui(12.5)).foregroundStyle(Theme.text).fadingLine()
                }
            }
            .buttonStyle(.panelRow)
            .panelRow(computers.count + 1, id: "fleet.computers.addComputer", choose: chooseAdd)
            .accessibilityIdentifier("fleet.computers.addComputer")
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
                // The second line under the name, past the mark.
                MenuRow(chosen: chosen) { name } second: { Text(second).padding(.leading, Theme.size(19)) } trailing: { trailing(load) }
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
            .foregroundStyle(live ? Theme.text : Theme.text3).fadingLine()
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
                        .fadingLine(start: true)
                        .help(status.footWords)
                        .accessibilityLabel(status.spokenFoot)
                        .accessibilityIdentifier("fleet.tailscale")
                }
                Spacer(minLength: Theme.size(4))
                Button { openSettings() } label: {
                    // Phosphor's nut, the iPhone's Settings tab; its art is drawn a quarter larger to read at 14 pt.
                    Image("nut").resizable().frame(width: Theme.size(14) * 1.25, height: Theme.size(14) * 1.25)
                        .foregroundStyle(Theme.text3)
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
struct FleetLine: View {
    let row: FleetRow
    /// Its project's name, on its second line.
    let project: String
    /// Grouped by computer: its second line leads with the computer, then the project (S14g).
    var computerFirst = false
    /// Open beside the list: the selected fill, its title in the brightest ink.
    let selected: Bool
    /// It, or a sub-session folded under it, needs the person: its title in the brightest ink.
    var bright = false
    /// The session whose state mark it shows: itself, or folded, its most urgent sub-session.
    let mark: FleetRow
    /// Folded, how many sub-sessions it has: its second line says so after its agent.
    var subSessions: Int? = nil
    /// The session's "…" stands in its age's place on hover.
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
    /// What a session in a sandbox waits on: paused, being woken, at the provider's cap (its reset date stands in its
    /// age's place), or its agent's sign-in refused.
    var standing: SandboxStanding? = nil
    /// Search's words, lit where the title has them.
    var highlight: String? = nil
    /// A sub-session, unfolded under its parent: on its guide line.
    var guide: Guide? = nil
    /// A parent shown only for a sub-session of it that search keeps.
    var greyed = false
    @State private var lastTick = Date()

    static var height: CGFloat { Theme.size(46) }
    /// How far in a session another one started sits.
    static var nestIndent: CGFloat { Theme.size(22) }
    /// The first line's middle, down from the row's top: where the guide's tick and the "…" stand.
    static var firstLineMiddle: CGFloat { Theme.size(13) }

    /// Where a sub-session sits on its parent's guide line: the first, whose line comes down from the parent's
    /// chevron, and whether the line goes on below it.
    struct Guide {
        let first: Bool
        let more: Bool
    }

    struct Branch: ViewModifier {
        let guide: Guide?

        func body(content: Content) -> some View {
            content
                .padding(.leading, guide == nil ? 0 : FleetLine.nestIndent)
                .background(alignment: .topLeading) {
                    if let guide {
                        Path { path in
                            let x = Theme.size(6.5)
                            let y = FleetLine.firstLineMiddle + Theme.size(0.5)
                            path.move(to: CGPoint(x: x, y: guide.first ? -FleetLine.height + FleetLine.firstLineMiddle + Theme.size(3) : 0))
                            path.addLine(to: CGPoint(x: x, y: guide.more ? FleetLine.height + Theme.size(2) : y))
                            path.move(to: CGPoint(x: x, y: y))
                            path.addLine(to: CGPoint(x: FleetLine.nestIndent, y: y))
                        }
                        .stroke(Theme.palette.guideLine, lineWidth: Theme.size(1))
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                    }
                }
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
                // The name fills the row up to its age: no spacer of its own, which would cost the row's gap twice. The
                // band sweeps the faded name, so it is never drawn inside the fade's canvas.
                Shimmer(on: moving) {
                    Fading(clearEnd: 0) { Text(lit).font(Theme.ui(13)) }
                } base: {
                    // Running, the middle ink, which its shimmer sweeps up to the brightest.
                    offline ? Theme.text3 : moving ? Theme.text2
                        : selected || bright ? Theme.text : Theme.restingTitle()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Text(time(now: AgeTick.renderTime(lastTick: lastTick)))
                    .font(Theme.ui(12))
                    .foregroundStyle(Theme.text3)
                    .monospacedDigit()
                    // The menu needs its full hit area only while it stands in for the age.
                    .frame(minWidth: roomForMore ? RunMore.width : nil, alignment: .trailing)
                    .opacity(roomForMore ? 0 : 1)
            }
            // Its project, then its computer by its everyday name (grouped by computer, the other way round): the
            // project gives way first, and the computer only once the project has none left to give. A sub-session is
            // always in its parent's project, so it names its computer alone.
            HStack(spacing: Theme.size(6)) {
                if let refusal {
                    Fading { Text(refusal).foregroundStyle(Theme.amber) }.layoutPriority(1)
                } else if guide != nil {
                    computer(dot: false)
                } else if computerFirst {
                    computer(dot: false)
                    Fading {
                        HStack(spacing: Theme.size(6)) {
                            separator
                            Text(project)
                        }
                    }
                    .layoutPriority(1)
                } else {
                    ProjectThenComputer {
                        Fading { Text(project) }
                        separator.padding(.horizontal, Theme.size(6))
                        computer(dot: false)
                    }
                    .layoutPriority(1)
                }
                Spacer(minLength: 0)
                // A row with no mark keeps it, with no width, for VoiceOver, which reads it as the session's state.
                let marked = RowMark.shows(mark)
                HStack(spacing: 0) {
                    Group {
                        if let chosen {
                            ChooseBox(on: chosen).accessibilityIdentifier("fleet.row.\(row.id).chosen")
                        } else {
                            AgentIcon(row.summary.agent, size: Theme.size(12)).help(row.summary.agent.productName)
                        }
                    }
                    .frame(height: Theme.size(16))
                    if let subSessions {
                        HStack(spacing: Theme.size(3)) {
                            Image(.sidebarSubSessions).resizable().frame(width: Theme.size(10), height: Theme.size(10))
                            Text("\(subSessions)").monospacedDigit()
                        }
                        .padding(.leading, Theme.size(6))
                        // How many sub-sessions are folded under it: a disclosure, quiet as the rest of an offline row.
                        .foregroundStyle(offline ? Theme.text3 : Theme.disclosure)
                    }
                    RowMark(status: mark.status, limited: mark.summary.atLimit || standing?.capped == true)
                        .frame(width: marked ? nil : 0)
                        .padding(.leading, marked ? Theme.size(6) : 0)
                        .accessibilityIdentifier("fleet.row.\(row.id).status")
                }
                // The icons at the right never shrink: the text before them gives way.
                .fixedSize()
            }
            .font(Theme.ui(12))
            .foregroundStyle(Theme.text3)
            .frame(height: Theme.size(16))
        }
        .opacity(greyed ? 0.45 : 1)
        .padding(.horizontal, Theme.size(12))
        .frame(height: Self.height)
        .background(selected ? Theme.selected : .clear, in: RoundedRectangle(cornerRadius: Theme.size(8)))
        .overlay(RoundedRectangle(cornerRadius: Theme.size(8)).strokeBorder(selected ? Theme.selectedBorder : .clear))
        .task(id: AgeClock(since: since, scale: .age)) {
            await AgeTick.follow(AgeClock(since: since, scale: .age)) { lastTick = $0 }
        }
    }

    /// The computer's mark and everyday name, or a sandbox session's cloud and provider (board C7), then its state past a
    /// · as the project's (a paused sandbox's "Paused", "Offline" when it is not reached), which never fades with a long
    /// name.
    private func computer(dot: Bool) -> some View {
        HStack(spacing: 0) {
            Fading {
                HStack(spacing: Theme.size(4)) {
                    if let provider = row.summary.sandboxProvider {
                        ComputerMark(os: "sandbox", size: 10).opacity(standing?.paused == true ? 0.5 : 1)
                        Text(provider)
                    } else {
                        Image(os == "linux" ? .sidebarServer : .sidebarMac)
                            .resizable().frame(width: Theme.size(10), height: Theme.size(10))
                            .accessibilityHidden(true)
                        Text(SessionList.everydayName(row.machineName ?? "Unknown computer"))
                    }
                }
            }
            if let state = standing?.state ?? (offline ? RunListWords.offline : nil) {
                separator.padding(.horizontal, Theme.size(6))
                Text(state).fixedSize()
            }
        }
        .layoutPriority(2)
    }

    /// The faint · between the project and the computer, which VoiceOver passes over.
    private var separator: some View { Text("·").foregroundStyle(Theme.faint).accessibilityHidden(true) }

    /// At a usage limit, when it resets ("6:00 PM", "Mon"); else how long since the session last did anything.
    private func time(now: Date) -> String {
        if standing?.capped == true { return SandboxStateWords.date(SandboxStateWords.monthEnd(after: now)) }
        if row.summary.atLimit, let resets { return Format.clock(resets, now: now) }
        let elapsed = now.timeIntervalSince(since)
        if elapsed < 1 { return "now" }
        let week: TimeInterval = 7 * 24 * 60 * 60
        if elapsed >= week { return "\(Int(elapsed / week))w" }
        return Format.age(elapsed)
    }
}

/// A second line's project, separator and computer, in that order: the computer takes what it needs first, then the
/// separator and the project what is left, the project fading where it is cut; with no room left for the project, no
/// separator either.
private struct ProjectThenComputer: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let height = subviews.map { $0.sizeThatFits(.unspecified).height }.max() ?? 0
        return CGSize(width: widths(proposal.width ?? .infinity, subviews).reduce(0, +), height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        for (view, width) in zip(subviews, widths(bounds.width, subviews)) {
            view.place(
                at: CGPoint(x: x, y: bounds.midY), anchor: .leading,
                proposal: ProposedViewSize(width: width, height: bounds.height))
            x += width
        }
    }

    /// The project's, the separator's and the computer's widths in `room`.
    private func widths(_ room: CGFloat, _ subviews: Subviews) -> [CGFloat] {
        let ideal = subviews.map { $0.sizeThatFits(.unspecified).width }
        let computer = min(ideal[2], room)
        let left = room - computer
        guard left > ideal[1] else { return [0, 0, computer] }
        return [min(ideal[0], left - ideal[1]), ideal[1], computer]
    }
}

/// A session's state in the list, in a 10 pt slot at its second line's end: an amber dot when it needs the person,
/// an amber ring when it is their turn, a red × when it failed, a red ring at its usage limit. A session that runs
/// (its title shimmers) or is done draws none, and its row gives it no room (`shows`). Read as the word it stands for.
struct RowMark: View {
    let status: FleetStatus
    var limited = false

    static func shows(_ row: FleetRow) -> Bool {
        shows(status: row.status, limited: row.summary.atLimit)
    }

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
/// the title wide, sweeps across the title from left to right every `period` (2.4 s), easing in and out, or `linear`.
/// A `bright` ink replaces the theme's, and the white middle, wherever the title is drawn in the brightest ink.
/// With Reduce Motion, or `on` false, the title stands still: in the brightest ink while running, else in `base`; while
/// the list is out of sight (`agentsShown`), it stands still too, so no animation runs unseen.
struct Shimmer<Label: View>: View {
    let on: Bool
    var period = 2.4
    var linear = false
    var bright: Color?
    @ViewBuilder let label: () -> Label
    let base: () -> Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The list is on screen: not under Settings, nor under search's results.
    @Environment(\.agentsShown) private var shown

    private var brightest: Color { bright ?? Theme.text }

    var body: some View {
        if on && !reduceMotion && shown {
            label().foregroundStyle(base())
                .overlay {
                    SweepBand(
                        // The board's stops: the title's own ink at both ends, so the band fades into it.
                        colors: [base(), brightest, bright ?? (Theme.palette.isDark ? .white : Theme.text), brightest, base()],
                        period: period, linear: linear, still: Self.drawnStill
                    )
                    .mask { label() }
                    .allowsHitTesting(false)
                }
        } else {
            label().foregroundStyle(on ? brightest : base())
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
/// redrawn for it. 44% of the title wide, from just off its leading edge to just past its trailing one every `period`,
/// easing in and out, or `linear`; `still`, it stands where the board draws it, mid-sweep.
private struct SweepBand: NSViewRepresentable {
    let colors: [Color]
    let period: Double
    let linear: Bool
    let still: Bool

    func makeNSView(context: Context) -> SweepView { SweepView() }

    func updateNSView(_ view: SweepView, context: Context) {
        view.set(colors: colors.map { NSColor($0).cgColor }, period: period, linear: linear, still: still)
    }

    final class SweepView: NSView {
        private let band = CAGradientLayer()
        private var still = false
        private var period = 2.4
        private var linear = false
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

        func set(colors: [CGColor], period: Double, linear: Bool, still: Bool) {
            band.colors = colors
            guard still != self.still || period != self.period || linear != self.linear else { return }
            self.still = still
            self.period = period
            self.linear = linear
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
            sweep.duration = period
            sweep.timingFunction = CAMediaTimingFunction(name: linear ? .linear : .easeInEaseOut)
            sweep.repeatCount = .infinity
            band.add(sweep, forKey: "sweep")
        }
    }
}

/// A session's "…", in its age's place on hover: it opens the window's row menu (`RowMenu`) below itself, holding the
/// session's menu (`FleetList.rowMenu`), whose End Session and Remove ask before anything is sent. A right-click on
/// the row opens the same menu at the pointer. `Action` names the act on the session itself.
struct RunMore: View {
    enum Action {
        case endRun, remove

        var title: String { self == .endRun ? "End Session" : "Remove" }
        var id: String { self == .endRun ? "endRun" : "remove" }
        var symbol: String { self == .endRun ? PanelSymbol.endRun : PanelSymbol.remove }
    }

    static var width: CGFloat { Theme.size(26) }
    let id: String
    /// The session's menu (`FleetList.rowMenu`).
    let items: [RowMenu.Item]
    #if DEBUG
        /// A render's `-CC_RUN_MENU <uid>` names this run's "…": once shown, it opens a moment later, as a click
        /// opens it.
        private var opensAtLaunch: Bool { RenderWindow.openRunMenu.map { id == "fleet.row.\($0).more" } == true }
    #endif
    @Environment(RowMenu.self) private var menu
    @State private var frame: CGRect = .zero

    private var open: Bool { menu.shown?.owner == id }

    var body: some View {
        Button { menu.toggle(frame, owner: id, items: items) } label: {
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
                menu.toggle(frame, owner: id, items: items)
            }
        #endif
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
    var iconSize: CGFloat = AgentIcon.markSize
    var diameter: CGFloat = 18

    var body: some View {
        AgentIcon(agent, size: Theme.size(iconSize * diameter / 18))
            .foregroundStyle(Theme.text2)
            .frame(width: Theme.size(diameter), height: Theme.size(diameter))
            .background(Circle().fill(Theme.buttonFill))
            .help(agent.productName)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(agent.productName)
    }

}
