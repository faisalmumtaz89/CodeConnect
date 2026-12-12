import AppKit
import CodeConnectKit
import SwiftUI

/// The conversation column on an `NSTableView` the app drives. The rows (the Earlier row, one per timeline item by its
/// place, the tail), every row's height and where the pane stands are the app's, in `MacColumnLayout`; the table draws
/// what that holds and decides nothing. Every change of rows, heights or pane is one `apply`: the layout keeps the
/// reader's place, the table is told in the same call with no animation, and the origin is set. Nothing else moves the
/// origin but the reader. Each row is the existing SwiftUI row view in a hosting view, made when the table draws the row
/// and let go when the table does; what a reader opened in a row is kept by the row's place (`RowOpenings`), so a row
/// made again opens as it was. A row far from the screen gets no view: an accessibility client walking the table finds
/// it empty, as a SwiftUI list gives nothing for a row it has not loaded, and nothing is built for it.
struct ConversationTable: NSViewRepresentable {
    let model: AppModel
    let key: String
    let items: [TimelineItem]
    /// The last event `items` were drawn from, from which "N new" counts (`TimelineEnd`).
    let drawnThrough: UInt64
    /// The run's missed-events notice, drawn among the items where `GapNotice.index(in:)` places it.
    let gap: GapNotice?
    /// "Working 0:45" in the column's tail while the run works, or nil.
    let working: WorkingLine?
    let tail: Tail
    let latest: Latest
    /// What a row reads beyond its run, which a row's own hosting view does not inherit: the fleet (a started session's
    /// rows), the window's open-session action and its row menu (a start ask's menus).
    let machines: Machines
    /// The session's folder when it runs on this Mac (`replyFolder`).
    let folder: String?
    let openSession: OpenSession
    let rowMenu: RowMenu
    var edit: MessageEdit? = nil
    let metricsVersion: UInt64
    let agentsShown: Bool
    let isDark: Bool
    let increasedContrast: Bool

    func makeCoordinator() -> ConversationColumn {
        ConversationColumn(
            model: model, key: key, tail: tail, latest: latest,
            metricsVersion: metricsVersion, agentsShown: agentsShown,
            isDark: isDark, increasedContrast: increasedContrast)
    }

    func makeNSView(context: Context) -> NSScrollView { context.coordinator.scroll }

    func updateNSView(_ view: NSScrollView, context: Context) {
        noteFollow("UPDATE")
        context.coordinator.syncAppearance(isDark: isDark, increasedContrast: increasedContrast)
        context.coordinator.syncTypography(metricsVersion: metricsVersion, agentsShown: agentsShown)
        context.coordinator.show(
            items, drawnThrough: drawnThrough, gap: gap, working: working, model: model, machines: machines,
            folder: folder, openSession: openSession, rowMenu: rowMenu, edit: edit)
    }

    static func dismantleNSView(_ view: NSScrollView, coordinator: ConversationColumn) { coordinator.detach() }
}

@MainActor
final class ConversationColumn: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    private struct Entry: Equatable {
        let place: String
        let item: TimelineItem?
        /// A folded run's row, and the row of an open run that widens or narrows its list of calls.
        var run: ConversationRows.ToolRun? = nil
        var window: ConversationRows.Window? = nil
        /// The missed-events notice, on its own entry.
        var notice: GapNotice? = nil
        /// The tail's "Working" line. Its clock ticks in its own view, so a tick changes no entry.
        var working: WorkingLine? = nil
        /// Where it stands in an open run: the window and the listed calls are indented along the run's guide, and
        /// touch the row above and the row below that belong to the run.
        var inRun = false
        var touchesAbove = false
        var touchesBelow = false

        var isTimeline: Bool { item != nil || run != nil || window != nil }
    }

    private static let earlier = "column.earlier", gap = "column.gap", end = "column.tail"
    /// A row's margins: the column's sides and half the gap between rows above and below it.
    private static func insets(of entry: Entry = Entry(place: "", item: nil)) -> EdgeInsets {
        EdgeInsets(
            top: entry.touchesAbove ? 0 : Theme.size(7), leading: Theme.size(28),
            bottom: entry.touchesBelow ? 0 : Theme.size(7), trailing: Theme.size(28))
    }

    let scroll = NSScrollView()
    private let table = ColumnTableView()
    private var model: AppModel
    private var machines: Machines?
    private var folder: String?
    private var openSession = OpenSession { _ in }
    private var rowMenu = RowMenu()
    private var edit: MessageEdit?
    private let key: String
    private let tail: Tail
    /// The way back to the end: assigned from `away` and `arrived` when they change, never read here, so nothing this
    /// column does during a view update depends on what it writes.
    private let latest: Latest
    private var away = false
    /// Rows that arrived while the reader was away from the end.
    private var arrived = 0
    /// What `latest.count` was last given.
    private var shownArrived = 0
    /// Where the timeline ended at the last `show`.
    private var end: TimelineEnd?
    private var itemPlaces: [String] = []
    private var entries: [Entry] = []
    /// What the reader opened: runs, and the calls listed (`ConversationRows.Folding`), kept as the timeline changes.
    private var folding = ConversationRows.Folding()
    /// The last timeline shown, which a run opening or closing folds again.
    private var shown: (items: [TimelineItem], drawnThrough: UInt64, gap: GapNotice?, working: WorkingLine?)?
    /// The most calls an open run lists before "Show all".
    private static let latest = 5
    private var layout = MacColumnLayout(rows: [], origin: 0, pane: 0)
    /// Rows whose height was measured at the present width; the rest hold an estimate until they come near the screen.
    private var measured: Set<String> = []
    /// The rows the table holds, by place.
    private var cells: [String: RowCell] = [:]
    private var openings: [String: RowOpenings] = [:]
    private var width: CGFloat = 0
    private var applying = false
    /// Heights the rows near the screen reported for themselves, applied together on the next turn.
    private var reports: [String: CGFloat] = [:]
    private var observers: [NSObjectProtocol] = []
    private let sizer = NSHostingController(rootView: AnyView(EmptyView()))
    private var appliedMetricsVersion: UInt64
    private var pendingTypographyRemeasure = false
    private var appliedAppearance: (isDark: Bool, increasedContrast: Bool)?

    init(
        model: AppModel, key: String, tail: Tail, latest: Latest,
        metricsVersion: UInt64, agentsShown: Bool, isDark: Bool, increasedContrast: Bool
    ) {
        self.model = model
        self.key = key
        self.tail = tail
        self.latest = latest
        self.appliedMetricsVersion = metricsVersion
        super.init()
        // First: the scroll view's background setting lives on its clip view, so a clip swapped in later drew its own.
        scroll.contentView = PageClip()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsetsZero
        syncAppearance(isDark: isDark, increasedContrast: increasedContrast)
        let column = NSTableColumn(identifier: .init("row"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.usesAutomaticRowHeights = false
        table.intercellSpacing = .zero
        table.style = .plain
        table.selectionHighlightStyle = .none
        table.focusRingType = .none
        table.backgroundColor = .clear
        table.dataSource = self
        table.delegate = self
        scroll.documentView = table
        // One stop for the keyboard: the column itself, which scrolls by its keys (`ColumnTableView`); its scroll bar
        // is never a stop.
        scroll.verticalScroller?.refusesFirstResponder = true
        tail.attach(scroll)
        tail.readerLeaves = { [weak self] in self?.left() }
        tail.isFollowing = { [weak self] in self?.layout.following ?? true }
        latest.jump = { [weak self] in self?.jumpToEnd() }
        let clip = scroll.contentView
        clip.postsBoundsChangedNotifications = true
        clip.postsFrameChangedNotifications = true
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.scrolled() }
            },
            center.addObserver(forName: NSView.frameDidChangeNotification, object: clip, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.resized() }
            },
        ]
    }

    func detach() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        tail.detach()
    }

    func syncAppearance(isDark: Bool, increasedContrast: Bool) {
        if let applied = appliedAppearance, applied.isDark == isDark, applied.increasedContrast == increasedContrast {
            return
        }
        appliedAppearance = (isDark, increasedContrast)
        scroll.appearance = NSAppearance(named: Theme.appearanceName(isDark: isDark, increasedContrast: increasedContrast))
        scroll.scrollerKnobStyle = isDark ? .light : .dark
    }

    /// Re-measures visible rows once on typography changes, deferred while Settings covers the conversation.
    /// Color-only theme switches never increment `metricsVersion`, so they incur zero row measurement.
    func syncTypography(metricsVersion: UInt64, agentsShown: Bool) {
        if metricsVersion != appliedMetricsVersion {
            appliedMetricsVersion = metricsVersion
            pendingTypographyRemeasure = true
        }
        guard pendingTypographyRemeasure, agentsShown else { return }
        pendingTypographyRemeasure = false
        measured = []
        reports = [:]
        guard width > 10, !entries.isEmpty else { return }
        var heights: [String: CGFloat] = [:]
        for index in nearScreen() { heights[entries[index].place] = measure(entries[index]) }
        apply("typography", .init(heights: heights))
        measureNearScreen()
    }

    // MARK: The rows

    /// Several requests waiting: the conversation says so once, by the first; the card in the reply box's place counts
    /// the rest ("1 more waiting"). The others are not drawn, though each still ends a run.
    private static func extraWaiting(_ items: [TimelineItem]) -> Set<String> {
        var said = false
        var extra: Set<String> = []
        for item in items {
            guard case .approval(let approval) = item.content, approval.isPending else { continue }
            if said { extra.insert(item.id) }
            said = true
        }
        return extra
    }

    /// The published timeline folded (each run of calls under its row, the rows its open runs list), and its
    /// missed-events notice after the row the Kit places it by. New rows and rows whose item or notice changed are
    /// measured (once the column has a width), the rest keep their heights; then one `apply`: a page above, rows
    /// below, rows opened or closed in the middle, rows changed in place, or the rows set afresh.
    func show(
        _ items: [TimelineItem], drawnThrough: UInt64, gap: GapNotice?, working: WorkingLine?, model: AppModel,
        machines: Machines, folder: String?,
        openSession: OpenSession, rowMenu: RowMenu, edit: MessageEdit?
    ) {
        self.edit = edit
        self.model = model
        self.machines = machines
        self.folder = folder
        self.openSession = openSession
        self.rowMenu = rowMenu
        shown = (items, drawnThrough, gap, working)
        let hidden = Self.extraWaiting(items)
        let drawn = items.filter { !hidden.contains($0.id) }
        if let end, !layout.following { arrived += TimelineEnd.rowsAfter(end, in: drawn) }
        end = TimelineEnd(drawn, drawnThrough: drawnThrough)
        let places = TimelineItem.places(items)
        let folded = folding.fold(
            items, places: places, gapAfter: gap.flatMap { items.isEmpty ? nil : $0.index(in: items) }, hidden: hidden,
            turnRunning: working != nil, latest: Self.latest, callOpen: { [openings] in openings[$0]?.tool == true })
        var timeline = Self.rowEntries(of: folded.rows, runOf: folding.runOf)
        if let gap, !items.isEmpty, let after = folded.gapAfter {
            timeline.insert(Entry(place: Self.gap, item: nil, notice: gap), at: after + 1)
        }
        let paged = !entries.isEmpty && ConversationRows.Folding.paged(from: itemPlaces, to: places)
        var endRow = Entry(place: Self.end, item: nil, working: working)
        if case .tool(let tool) = drawn.last?.content, tool.status == .running {
            endRow.working = nil
        } else if case .run(let run)? = folded.rows.last, run.isLive {
            endRow.working = nil
        }
        let next =
            [Entry(place: Self.earlier, item: nil)] + timeline + [endRow]
        var was: [String: Entry] = [:], heights: [String: CGFloat] = [:]
        for (entry, row) in zip(entries, layout.rows) {
            was[entry.place] = entry
            heights[entry.place] = row.height
        }
        var changed: [String] = []
        let rows = next.map { entry -> MacColumnLayout.Row in
            if let kept = was[entry.place], let height = heights[entry.place], kept == entry {
                return .init(place: entry.place, height: height, isTimeline: entry.isTimeline)
            }
            if was[entry.place] != nil { changed.append(entry.place) }
            return .init(place: entry.place, height: height(of: entry, fresh: !entries.isEmpty), isTimeline: entry.isTimeline)
        }
        itemPlaces = places
        // What the reader opened in a call's own row is kept by its place.
        let held = Set(places)
        openings = openings.filter { held.contains($0.key) }
        guard rows != layout.rows || changed.count > 0 || entries.isEmpty else { return }
        let byPlace = Dictionary(next.map { ($0.place, $0) }, uniquingKeysWith: { first, _ in first })
        for place in changed { if let entry = byPlace[place] { cells[place]?.show(view(entry)) } }
        let kept = Set(next.map(\.place))
        cells = cells.filter { kept.contains($0.key) }
        measured.formIntersection(kept)
        let old = entries.map(\.place), new = next.map(\.place)
        let change = MacColumnLayout.Change(rows: rows, renamed: folded.renamed)
        defer {
            if paged, Tail.isNearTop(scroll) || Tail.isShort(scroll) { Task { [tail] in tail.pageBackOnItsOwn() } }
        }
        if old.isEmpty {
            apply("open", .init(rows: rows), entries: next) { $0.reloadData() }
            #if DEBUG
                // A render's `-CC_CONVERSATION_UP <points>`: a moment after opening, the reader scrolls up that far.
                if let up = RenderWindow.conversationUp {
                    Task { [weak self] in
                        try? await Task.sleep(for: .seconds(1))
                        guard let self else { return }
                        let clip = self.scroll.contentView
                        clip.scroll(to: NSPoint(
                            x: clip.bounds.origin.x, y: max(0, self.table.frame.height - clip.bounds.height - up)))
                        self.scroll.reflectScrolledClipView(clip)
                    }
                }
            #endif
        } else if let edit = MacColumnLayout.replacement(from: old, to: new) {
            apply("rows \(edit.removed.count) -> \(edit.inserted.count)", change, entries: next) {
                $0.beginUpdates()
                $0.removeRows(at: IndexSet(integersIn: edit.removed), withAnimation: [])
                $0.insertRows(at: IndexSet(integersIn: edit.inserted), withAnimation: [])
                $0.endUpdates()
            }
        } else {
            apply("content \(changed.count)", change, entries: next) { _ in }
        }
        measureNearScreen()
    }

    /// The table's entries for the folded rows, each told where it stands in an open run.
    private static func rowEntries(of rows: [ConversationRows.Row], runOf: [String: String]) -> [Entry] {
        /// The run a row belongs to while its calls are listed: an open run's own row, its window row and its calls.
        func owner(_ row: ConversationRows.Row?) -> String? {
            switch row {
            case .run(let run)?: run.isOpen ? run.place : nil
            case .window(let window)?: window.runPlace
            case .item(_, let place)?: runOf[place]
            case nil: nil
            }
        }
        return rows.enumerated().map { index, row in
            let mine = owner(row)
            var entry: Entry
            switch row {
            case .item(let item, let place): entry = Entry(place: place, item: item)
            case .run(let run): entry = Entry(place: run.place, item: nil, run: run)
            case .window(let window): entry = Entry(place: window.place, item: nil, window: window)
            }
            if case .run = row {} else { entry.inRun = mine != nil }
            entry.touchesAbove = mine != nil && index > 0 && owner(rows[index - 1]) == mine
            entry.touchesBelow = mine != nil && index + 1 < rows.count && owner(rows[index + 1]) == mine
            return entry
        }
    }

    /// The reader opened or closed the run at `place`: the rows fold again, the reader's place kept.
    private func toggleRun(_ place: String) {
        folding.toggle(place)
        refold()
    }

    /// The reader asked the open run at `place` for every call, or for its latest again.
    private func toggleWindow(of place: String) {
        folding.toggleAll(place)
        refold()
    }

    private func refold() {
        guard let shown, let machines else { return }
        left()
        show(
            shown.items, drawnThrough: shown.drawnThrough, gap: shown.gap, working: shown.working, model: model,
            machines: machines, folder: folder, openSession: openSession, rowMenu: rowMenu, edit: edit)
    }

    // MARK: Heights, the app's own

    /// The row's view, on the conversation's column (`Theme.conversationColumn`): the table spans the pane, its scroller at the
    /// pane's edge, and the row is measured as it is drawn.
    private func view(_ entry: Entry) -> AnyView {
        AnyView(content(entry).onConversationColumn())
    }

    private func content(_ entry: Entry) -> AnyView {
        if let run = entry.run {
            return AnyView(GroupLine(group: run) { [weak self] in self?.toggleRun(run.place) }.padding(Self.insets(of: entry)))
        }
        if let window = entry.window {
            return AnyView(
                WindowLine(window: window) { [weak self] in self?.toggleWindow(of: window.runPlace) }
                    .modifier(GroupGuide()).padding(Self.insets(of: entry)))
        }
        guard let item = entry.item else {
            if entry.place == Self.earlier { return AnyView(Earlier(model: model, key: key).padding(Self.insets())) }
            if let notice = entry.notice {
                return AnyView(
                    NoticeLine(gap: notice) { [model, key] in model.dismissGap(key) }
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("conversation.gap")
                        .padding(Self.insets()))
            }
            if let working = entry.working { return AnyView(WorkingFoot(line: working).padding(Self.insets())) }
            return AnyView(Color.clear.frame(height: 1))
        }
        let opened = openings[entry.place] ?? RowOpenings()
        openings[entry.place] = opened
        let row = ConversationRow(item: item, model: model, key: key)
        return AnyView(
            (entry.inRun ? AnyView(row.modifier(GroupGuide())) : AnyView(row)).padding(Self.insets(of: entry))
                .environment(\.conversationTail, tail)
                .environment(opened).environment(machines).environment(\.openSession, openSession)
                .environment(\.replyFolder, folder).environment(\.messageEdit, edit)
                .environment(rowMenu))
    }

    /// The row's height at the column's width: measured when the column has one and `fresh` (a row the published
    /// timeline brought or changed), else an estimate by kind until it comes near the screen.
    private func height(of entry: Entry, fresh: Bool) -> CGFloat {
        if fresh, width > 10 { return measure(entry) }
        if entry.run != nil { return 38 }
        if entry.window != nil { return 22 }
        guard let item = entry.item else { return entry.place == Self.end ? 1 : 30 }
        switch item.content {
        case .tool, .notice: return 43
        default: return 60
        }
    }

    private func measure(_ entry: Entry) -> CGFloat {
        sizer.rootView = AnyView(ThemeRoot(content: view(entry)))
        measured.insert(entry.place)
        return sizer.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude)).height
    }

    /// Rows still on estimates within a pane of the screen are measured, then one `apply`.
    private func measureNearScreen() {
        guard width > 10 else { return }
        let near = nearScreen().filter { !measured.contains(layout.rows[$0].place) }
        guard !near.isEmpty else { return }
        var heights: [String: CGFloat] = [:]
        for index in near { heights[entries[index].place] = measure(entries[index]) }
        apply("measure \(near.count)", .init(heights: heights))
    }

    /// The rows within a pane above or below the screen, in one pass down the column.
    private func nearScreen() -> [Int] {
        let low = layout.origin - layout.pane, high = layout.origin + 2 * layout.pane
        var near: [Int] = [], top = layout.heldSpace
        for (index, row) in layout.rows.enumerated() {
            if top >= high { break }
            if top + row.height > low { near.append(index) }
            top += row.height
        }
        return near
    }

    /// A row near the screen reports its own height (its content, an expansion, a banner's age); one the table prepared
    /// further out is measured when it comes near. Applied on the next turn, outside any table call; a row the reader
    /// opened to read (the column stopped following: `left()`) grows below its top.
    private func reported(_ place: String, _ height: CGFloat) {
        guard let index = entries.firstIndex(where: { $0.place == place }), nearScreen().contains(index),
            abs(layout.rows[index].height - height) > 0.5
        else { return }
        let first = reports.isEmpty
        reports[place] = height
        measured.insert(place)
        guard first else { return }
        RunLoop.main.perform { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let heights = self.reports
                self.reports = [:]
                self.apply("report \(heights.count)", .init(heights: heights))
            }
        }
    }

    // MARK: The one path that changes geometry

    /// The layout decides (the reader's place kept), then the table is told in the same call, with no animation, and
    /// the origin set. Never re-entered; what it moved is handed to `Tail`.
    private func apply(
        _ why: String, _ change: MacColumnLayout.Change, entries next: [Entry]? = nil,
        table update: (NSTableView) -> Void = { _ in }
    ) {
        guard !applying else { return }
        applying = true
        defer { applying = false }
        let before = (origin: layout.origin, height: layout.height, following: layout.following)
        let moved = layout.apply(change)
        if layout.following != before.following { noteFollow("FOLLOW \(layout.following ? 1 : 0) \(why)") }
        if let next { entries = next }
        NSAnimationContext.beginGrouping()
        NSAnimationContext.current.duration = 0
        update(table)
        table.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<entries.count))
        NSAnimationContext.endGrouping()
        // The table keeps its rows' positions in a cache it rebuilds lazily: right after an update the frame it tiles
        // from its last row can be a few points short until the rows are read in order. They are read now, so the frame
        // is this change's.
        for row in 0..<table.numberOfRows { _ = table.rect(ofRow: row) }
        table.tile()
        let clip = scroll.contentView
        if abs(clip.bounds.origin.y - layout.origin) > 0.25 {
            clip.setBoundsOrigin(NSPoint(x: clip.bounds.origin.x, y: layout.origin))
            scroll.reflectScrolledClipView(clip)
        }
        tail.applied(moved)
        noteLatest()
        noteFollow(String(format: "APPLY %@ y %.3f -> %.3f h %.3f -> %.3f frame %.3f", why, before.origin,
            layout.origin, before.height, layout.height, table.frame.height))
    }

    /// The reader moved the column; rows coming near the screen are measured.
    private func scrolled() {
        guard !applying else { return }
        let was = layout.following
        layout.scrolled(to: scroll.contentView.bounds.origin.y)
        if layout.following != was {
            noteFollow(String(format: "FOLLOW %d scroll y %.3f", layout.following ? 1 : 0, layout.origin))
        }
        if layout.following && layout.heldSpace > 0 { apply("follow", .init()) }
        noteLatest()
        measureNearScreen()
    }

    /// The reader opened a row to read it: the column stops following before the row grows.
    func left() {
        if layout.following { noteFollow("FOLLOW 0 opened a row") }
        layout.left()
        noteLatest()
    }

    /// The way back to the end shows while the reader is away from it and not already there; back at the end, nothing
    /// is new.
    private func noteLatest() {
        let nowAway = !layout.following && !layout.isAtEnd
        if layout.following { arrived = 0 }
        if nowAway != away {
            away = nowAway
            latest.away = nowAway
        }
        if arrived != shownArrived {
            shownArrived = arrived
            latest.count = arrived
        }
    }

    /// To the end, as End takes the reader there: the column follows again from there.
    private func jumpToEnd() {
        let clip = scroll.contentView
        clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: max(0, table.frame.height - clip.bounds.height)))
        scroll.reflectScrolledClipView(clip)
    }

    /// The pane changed size. A new width measures the rows near the screen at it (the rest are measured as they
    /// come near); either way one `apply`, which keeps a following reader at the end.
    private func resized() {
        guard !applying else { return }
        let bounds = scroll.contentView.bounds
        guard abs(bounds.width - width) > 0.5 else {
            if abs(bounds.height - layout.pane) > 0.25 { apply("pane", .init(pane: bounds.height)) }
            return
        }
        width = bounds.width
        measured = []
        var heights: [String: CGFloat] = [:]
        for index in nearScreen() { heights[entries[index].place] = measure(entries[index]) }
        apply("width", .init(heights: heights, pane: bounds.height))
        measureNearScreen()
    }

    // MARK: The table

    func numberOfRows(in tableView: NSTableView) -> Int { entries.count }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        guard row < layout.rows.count else { return 1 }
        // A conversation shorter than the pane sits at its foot, just above the reply box: the first row (the place
        // earlier events load into) takes the room above it, so the column fits the pane exactly and nothing scrolls.
        return layout.rows[row].height + (row == 0 ? layout.heldSpace + max(0, layout.pane - layout.height) : 0)
    }

    /// A row the table draws or prepares to, or one within a pane of the screen, gets its view; a row asked for anywhere
    /// else is an accessibility client walking the table, and gets none.
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let entry = entries[row]
        if let cell = cells[entry.place] { return cell }
        guard isNear(row) else { return nil }
        let cell = RowCell(place: entry.place) { [weak self] height in self?.reported(entry.place, height) }
        cell.show(view(entry))
        cells[entry.place] = cell
        return cell
    }

    /// The table let a row go: its view goes with it.
    func tableView(_ tableView: NSTableView, didRemove rowView: NSTableRowView, forRow row: Int) {
        guard let cell = rowView.view(atColumn: 0) as? RowCell, cells[cell.place] === cell else { return }
        cells[cell.place] = nil
    }

    /// A row the table took to draw without a view (it asked before the place it draws was known) is asked for again on
    /// the next turn. Never the ordinary path: the follow log counts each.
    func tableView(_ tableView: NSTableView, didAdd rowView: NSTableRowView, forRow row: Int) {
        guard rowView.view(atColumn: 0) == nil else { return }
        RunLoop.main.perform { [weak self] in
            MainActor.assumeIsolated {
                guard let self, row < self.table.numberOfRows, self.isNear(row) else { return }
                noteFollow("BACKSTOP row \(row)")
                self.table.reloadData(forRowIndexes: [row], columnIndexes: [0])
            }
        }
    }

    private func isNear(_ row: Int) -> Bool {
        var low = layout.origin - layout.pane, high = layout.origin + 2 * layout.pane
        for drawn in [table.visibleRect, table.preparedContentRect] where !drawn.isEmpty {
            low = min(low, drawn.minY)
            high = max(high, drawn.maxY)
        }
        let rect = table.rect(ofRow: row)
        return rect.maxY > low && rect.minY < high
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }
}

/// What a reader opened in one row of the column (a tool's output, a card's full input or all its files), kept by the
/// row's place for as long as the conversation is open: a row's view is made again when it comes back near the
/// screen, and the place survives a page that folds a tool's result into its call. A row at the pane's foot has none
/// and keeps its own.
@MainActor @Observable
final class RowOpenings {
    var tool = false
    /// An opened call's detail shows its raw input in place of its lines.
    var raw = false
    /// An opened call's detail shows every line, not the first 40.
    var allLines = false
    /// The opened call's detail and the call it was built from.
    @ObservationIgnored private var built: (tool: ToolItem, detail: ToolDetail)?
    /// A received message folded at its 40 lines, opened.
    var message = false
    var input = false
    var allChanges = false
    /// An answered card's line, opened to what was asked.
    var record = false

    /// The detail of the opened call `tool`: built when it is first asked for, and again only if the call changed
    /// (its result arrived), never for a call that is closed.
    func detail(for tool: ToolItem, build: (ToolItem) -> ToolDetail = ToolDetail.init) -> ToolDetail {
        if let built, built.tool == tool { return built.detail }
        let detail = build(tool)
        built = (tool, detail)
        return detail
    }

    /// The call closed: its detail, its raw input and its extra lines are let go.
    func closeTool() {
        tool = false
        raw = false
        allLines = false
        built = nil
    }
}

/// One row's SwiftUI view, sized by the table (never by its content), its content at the top; it tells the column the
/// height its content wants.
private final class RowCell: NSView {
    let place: String
    private let host = NSHostingView(rootView: AnyView(EmptyView()))
    private let report: (CGFloat) -> Void

    init(place: String, report: @escaping (CGFloat) -> Void) {
        self.place = place
        self.report = report
        super.init(frame: .zero)
        host.sizingOptions = []
        host.translatesAutoresizingMaskIntoConstraints = true
        host.autoresizingMask = [.width, .height]
        host.frame = bounds
        addSubview(host)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not from a nib") }

    func show(_ content: AnyView) {
        let report = self.report
        host.rootView = AnyView(
            ThemeRoot(content: content)
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { report($0) }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading))
    }
}

/// The column's table: Page Up and Page Down, the arrows and Home and End scroll it, as they do the pane; there is no
/// selection to move.
private final class ColumnTableView: NSTableView {
    override func keyDown(with event: NSEvent) {
        guard let scroll = enclosingScrollView else { return super.keyDown(with: event) }
        let clip = scroll.contentView, page = max(clip.bounds.height - scroll.verticalPageScroll, scroll.verticalLineScroll)
        let highest = max(0, frame.height - clip.bounds.height)
        let y: CGFloat
        switch event.specialKey {
        case .pageUp: y = clip.bounds.origin.y - page
        case .pageDown: y = clip.bounds.origin.y + page
        case .upArrow: y = clip.bounds.origin.y - scroll.verticalLineScroll
        case .downArrow: y = clip.bounds.origin.y + scroll.verticalLineScroll
        case .home: y = 0
        case .end: y = highest
        default: return super.keyDown(with: event)
        }
        clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: min(max(y, 0), highest)))
        scroll.reflectScrolledClipView(clip)
    }
}

/// The column's clip view. A move the reader makes by the scroller's page part or track, or by an accessibility page
/// press, lands at once, as the keys do, rather than gliding: AppKit's glide moves the bounds by a path of its own,
/// aimed where the column ended when it began, and a landing that pins the column to its end meanwhile is undone by the
/// glide's next frame. A scroll wheel's and a trackpad's moves (the current event a scroll wheel) stay AppKit's own.
private final class PageClip: NSClipView {
    override func scroll(to newOrigin: NSPoint) {
        guard NSApp.currentEvent?.type != .scrollWheel else { return super.scroll(to: newOrigin) }
        setBoundsOrigin(newOrigin)
        enclosingScrollView?.reflectScrolledClipView(self)
    }
}
