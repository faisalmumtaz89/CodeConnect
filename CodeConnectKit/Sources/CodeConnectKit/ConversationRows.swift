import Foundation

/// The rows a conversation draws from its drawn items, with each run of tool calls folded under one row:
/// "Read 3 files and ran 2 commands", closed until the reader opens it. Display only: the items themselves are
/// unchanged, and every rule that reads the timeline (the fleet's status, the mail and turn filters) reads them as they
/// were.
///
/// A run is two or more tool calls in a row, in the order given, whatever each did and however it ended. Any other row
/// ends it, and every turn's end is one (the person's message, the agent's words, "Turn complete", "Stopped"), so a
/// run never crosses a turn. A row built from a result whose call was never seen (`ToolItem.callSeen`) stands alone
/// and ends one too, as does a call with an answered approval (`ToolItem.approval`), which is drawn on its own line
/// and still counts among the calls; so does a break the caller names (where its missed-events notice sits). A call
/// alone stays its own row, with the words that row has always had.
///
/// A run's row is placed by its first call (`fold.<place>`); open, it is followed by each listed call's own row at the
/// call's own place, so a reader's place in an open run is kept by the call they are reading, whichever calls the
/// window lists. A caller that names a window (`latest`) has an open run of more calls list only its last ones until
/// the reader asks for all; the row between the run's row and its calls (`Window`, placed `more.<run's place>`) says so
/// and is the reader's way to ask: "Show all 19 calls", then "Show fewer".
public enum ConversationRows {
    public enum Row: Equatable, Sendable {
        /// An item drawn as itself, at its place.
        case item(TimelineItem, place: String)
        /// A run's own row; its calls follow it as `.item` rows when it is open.
        case run(ToolRun)
        /// The row that widens or narrows an open run's list of calls, between the run's row and its calls.
        case window(Window)

        public var place: String {
            switch self {
            case .item(_, let place): return place
            case .run(let run): return run.place
            case .window(let window): return window.place
            }
        }
    }

    public struct ToolRun: Equatable, Sendable {
        public let place: String
        /// Its calls' own places, in order.
        public let memberPlaces: [String]
        public let tools: [ToolItem]
        /// Its last call's, so the run stands where it ended.
        public let date: Date
        public let isOpen: Bool
        /// The run is the last row of a turn still running: its words are in the present tense. An agent's words, or
        /// any other row, after it settle it.
        public let isLive: Bool
        public var words: String { SessionWords.run(tools, live: isLive) }
        /// When its first call began, for the live timer; nil where no start was seen.
        public var since: Date? { tools.first?.startedAt }
        /// How VoiceOver reads the row: its words, and "1 failed" after them when any call failed.
        public var spoken: String { [words, failedWords].compactMap { $0 }.joined(separator: ", ") }
        /// All its calls, those not drawn among them.
        public var calls: Int { tools.count }
        /// Calls that failed, a denied one among them (it never ran).
        public var failed: Int { tools.filter { $0.status == .failed || $0.status == .denied }.count }
        /// "1 failed", "2 failed": drawn after the words, apart from them; nil when none failed.
        public var failedWords: String? { failed > 0 ? "\(failed) failed" : nil }
        /// Every call finished well. One with no result (`.unresolved`) or still running did not.
        public var succeeded: Bool { tools.allSatisfy { $0.status == .succeeded } }
    }

    /// The row of an open run that holds more calls than its window.
    public struct Window: Equatable, Sendable {
        public let place: String
        /// The run it belongs to; `Folding.toggleAll` takes it.
        public let runPlace: String
        /// "Show all 19 calls" while the latest are listed, "Show fewer" while every call is.
        public let words: String
        /// Asking lists every call; otherwise it goes back to the latest.
        public let expands: Bool
    }

    public static func place(ofRunFrom first: String) -> String { "fold.\(first)" }
    public static func place(ofWindowOf runPlace: String) -> String { "more.\(runPlace)" }

    /// The runs among `items` (each two or more), as index ranges. `breaks`: indices a run may not pass beyond.
    public static func runs(_ items: [TimelineItem], breaks: Set<Int> = []) -> [Range<Int>] {
        var runs: [Range<Int>] = []
        var start: Int?
        func close(_ end: Int) {
            if let first = start, end - first >= 2 { runs.append(first..<end) }
            start = nil
        }
        for (index, item) in items.enumerated() {
            if case .tool(let tool) = item.content, tool.callSeen, tool.approval == nil {
                if start == nil { start = index }
            } else {
                close(index)
            }
            if breaks.contains(index) { close(index + 1) }
        }
        close(items.count)
        return runs
    }

    /// The rows to draw. `places`: the items' places (`TimelineItem.places`); `open`: the runs' places the reader
    /// opened; `turnRunning`: the session's turn is still running, so a run that is the last item is live. `latest`:
    /// how many of its last calls an open run lists, or nil for every call; `showAll`: the open runs that list every
    /// call anyway.
    public static func folded(
        _ items: [TimelineItem], places: [String], breaks: Set<Int> = [], open: Set<String> = [],
        turnRunning: Bool = false, latest: Int?, showAll: Set<String> = []
    ) -> [Row] {
        rows(
            items, places: places, runs: runs(items, breaks: breaks), open: open, turnRunning: turnRunning,
            latest: latest, showAll: showAll)
    }

    private static func rows(
        _ items: [TimelineItem], places: [String], runs: [Range<Int>], open: Set<String>, turnRunning: Bool,
        latest: Int?, showAll: Set<String>
    ) -> [Row] {
        var rows: [Row] = []
        var index = 0
        var runs = runs[...]
        while index < items.count {
            guard let run = runs.first, run.lowerBound == index else {
                rows.append(.item(items[index], place: places[index]))
                index += 1
                continue
            }
            runs = runs.dropFirst()
            let runPlace = place(ofRunFrom: places[run.lowerBound])
            let tools = items[run].compactMap { item -> ToolItem? in
                if case .tool(let tool) = item.content { return tool }
                return nil
            }
            let isOpen = open.contains(runPlace)
            rows.append(.run(ToolRun(
                place: runPlace, memberPlaces: Array(places[run]), tools: tools, date: items[run.upperBound - 1].date,
                isOpen: isOpen, isLive: turnRunning && run.upperBound == items.count)))
            if isOpen {
                var listed = run
                if let latest, tools.count > latest {
                    let expands = !showAll.contains(runPlace)
                    rows.append(.window(Window(
                        place: place(ofWindowOf: runPlace), runPlace: runPlace,
                        words: expands ? SessionWords.showAllCalls(tools.count) : SessionWords.showFewerCalls,
                        expands: expands)))
                    if expands { listed = (run.upperBound - latest)..<run.upperBound }
                }
                rows += listed.map { .item(items[$0], place: places[$0]) }
            }
            index = run.upperBound
        }
        return rows
    }

    /// **What a column keeps from one fold to the next**, so a run stays the same row to the reader while its calls
    /// change: which run each folded call was in, and which runs the reader has open. Both apps hold one per run.
    public struct Folding: Sendable {
        public private(set) var runOf: [String: String] = [:]
        public private(set) var open: Set<String> = []
        /// The open runs that list every call, not only their latest.
        public private(set) var showAll: Set<String> = []
        /// The runs whose reader went back to the latest calls, or closed the run, while a call they have open is not
        /// among them, so that call does not list every call again.
        private var chosenFewer: Set<String> = []

        public init() {}

        public struct Folded: Equatable, Sendable {
            public let rows: [Row]
            /// Rows that stand on as a row of another place, new place by old (`MacColumnLayout.Change.renamed`): a run
            /// whose first call changed or that took in another run, its window row with it, and each run's calls, which
            /// its row stands for while it is closed.
            public let renamed: [String: String]
            /// The index in `rows` the missed-events notice follows: the row that draws the item it follows, the
            /// item's own or its run's. Nil with no notice, or -1 for the top.
            public let gapAfter: Int?
        }

        /// Folds `items` (every drawn item, `places` theirs). `gapAfter`: the index of the item the missed-events
        /// notice follows, which a run may not pass. `hidden`: ids of items not drawn though they end a run (the
        /// requests a Mac column says once). `callOpen`: whether the reader opened a call's own row.
        ///
        /// A run is open when the reader opened it; when it took in a run that was open; and when it took in a call
        /// whose own row the reader had open while it stood alone, so what they were reading stays on screen.
        /// `turnRunning`: the session's turn is still running (`ToolRun.isLive`). `latest`: how many of its last calls
        /// an open run lists (nil: every call). A call's own row stays open in `callOpen` whichever calls the window
        /// lists. A run lists every call when the reader asked for them, when it took in a run that did, and when a
        /// call the window would hide is open, so what the reader is reading stays on screen as calls arrive; the
        /// reader's own "Show fewer" then stands while such a call is open, and so does closing the run: its next
        /// open lists the latest calls again, the call it had open outside them kept for "Show all".
        public mutating func fold(
            _ items: [TimelineItem], places: [String], gapAfter: Int? = nil, hidden: Set<String> = [],
            turnRunning: Bool = false, breaksAfter: Set<Int> = [], latest: Int?,
            callOpen: (String) -> Bool = { _ in false }
        ) -> Folded {
            let breaks = breaksAfter.union(gapAfter.map { [$0] } ?? [])
            let runs = ConversationRows.runs(items, breaks: breaks)
            var renamed: [String: String] = [:], nextRunOf: [String: String] = [:], nextOpen: Set<String> = []
            var nextShowAll: Set<String> = [], nextFewer: Set<String> = []
            for run in runs {
                let members = places[run]
                let place = ConversationRows.place(ofRunFrom: members[run.lowerBound])
                var isOpen = open.contains(place)
                var listsAll = showAll.contains(place)
                var fewer = chosenFewer.contains(place)
                var absorbed: [String] = []
                for was in Set(members.compactMap { runOf[$0] }) where was != place {
                    absorbed.append(was)
                    renamed[was] = place
                    if open.contains(was) { isOpen = true }
                    if showAll.contains(was) { listsAll = true }
                    if chosenFewer.contains(was) { fewer = true }
                }
                for member in members {
                    nextRunOf[member] = place
                    renamed[member] = place
                    if runOf[member] == nil, callOpen(member) { isOpen = true }
                }
                guard isOpen else {
                    if fewer { nextFewer.insert(place) }
                    continue
                }
                nextOpen.insert(place)
                guard let latest, members.count > latest else {
                    if listsAll { nextShowAll.insert(place) }
                    continue
                }
                for was in absorbed {
                    renamed[ConversationRows.place(ofWindowOf: was)] = ConversationRows.place(ofWindowOf: place)
                }
                let hiddenOpen = members.dropLast(latest).contains(where: callOpen)
                if listsAll || (hiddenOpen && !fewer) {
                    nextShowAll.insert(place)
                } else if hiddenOpen {
                    nextFewer.insert(place)
                }
            }
            runOf = nextRunOf
            open = nextOpen
            showAll = nextShowAll
            chosenFewer = nextFewer
            let rows = ConversationRows.rows(
                items, places: places, runs: runs, open: nextOpen, turnRunning: turnRunning, latest: latest,
                showAll: nextShowAll
            ).filter {
                if case .item(let item, _) = $0 { return !hidden.contains(item.id) }
                return true
            }
            let gapRow = gapAfter.map { after in
                (0...after).reversed().lazy.compactMap { index in
                    rows.lastIndex { $0.place == places[index] || $0.place == nextRunOf[places[index]] }
                }.first ?? -1
            }
            return Folded(rows: rows, renamed: renamed, gapAfter: gapRow)
        }

        /// The reader opened or closed the run at `place`: closing takes its window back to the latest calls.
        public mutating func toggle(_ place: String) {
            if open.remove(place) == nil {
                open.insert(place)
            } else {
                showAll.remove(place)
                chosenFewer.insert(place)
            }
        }

        /// The reader asked an open run at `place` for every call, or for its latest again.
        public mutating func toggleAll(_ place: String) {
            if showAll.remove(place) == nil {
                showAll.insert(place)
                chosenFewer.remove(place)
            } else {
                chosenFewer.insert(place)
            }
        }

        /// Whether `new` is `old` with earlier items in front: a page of history landed, whatever it folded. A window
        /// that drew no item yet takes its first as a page too, as the column's own rows read it.
        public static func paged(from old: [String], to new: [String]) -> Bool {
            new.count > old.count && Array(new.suffix(old.count)) == old
        }
    }
}
