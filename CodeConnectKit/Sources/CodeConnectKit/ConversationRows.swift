import Foundation

/// The rows a conversation draws from its drawn items, with each run of calls that only looked folded under one row:
/// "Read 16 files", closed until the reader opens it. Display only: the items themselves are unchanged, and every
/// rule that reads the timeline (the fleet's status, the mail and turn filters) reads them as they were.
///
/// A run is two or more items in a row, in the order given, each a tool call that only looked (`ToolItem.looked`) and
/// finished well. Any other row ends it, and so does a call still running or one that failed, was denied, was
/// interrupted or has no result: that one stays its own row, as it is today. A break the caller names (where its
/// missed-events notice sits) ends one too.
///
/// A run's row is placed by its first call (`fold.<place>`); open, it is followed by each call's own row at the
/// call's own place, so a reader's place in an open run is kept by the call they are reading.
public enum ConversationRows {
    public enum Row: Equatable, Sendable {
        /// An item drawn as itself, at its place.
        case item(TimelineItem, place: String)
        /// A run's own row; its calls follow it as `.item` rows when it is open.
        case looked(LookedRun)

        public var place: String {
            switch self {
            case .item(_, let place): return place
            case .looked(let run): return run.place
            }
        }
    }

    public struct LookedRun: Equatable, Sendable {
        public let place: String
        /// Its calls' own places, in order.
        public let memberPlaces: [String]
        public let tools: [ToolItem]
        /// Its last call's, so the run stands where it ended.
        public let date: Date
        public let isOpen: Bool
        public var words: String { SessionWords.looked(tools) }
    }

    public static func place(ofRunFrom first: String) -> String { "fold.\(first)" }

    /// The runs among `items` (each two or more), as index ranges. `breaks`: indices a run may not pass beyond.
    public static func runs(_ items: [TimelineItem], breaks: Set<Int> = []) -> [Range<Int>] {
        var runs: [Range<Int>] = []
        var start: Int?
        func close(_ end: Int) {
            if let first = start, end - first >= 2 { runs.append(first..<end) }
            start = nil
        }
        for (index, item) in items.enumerated() {
            if case .tool(let tool) = item.content, tool.looked != nil, tool.status == .succeeded {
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
    /// opened.
    public static func folded(
        _ items: [TimelineItem], places: [String], breaks: Set<Int> = [], open: Set<String> = []
    ) -> [Row] {
        var rows: [Row] = []
        var index = 0
        var runs = runs(items, breaks: breaks)[...]
        while index < items.count {
            if let run = runs.first, run.lowerBound == index {
                runs = runs.dropFirst()
                let memberPlaces = Array(places[run])
                let place = place(ofRunFrom: memberPlaces[0])
                let tools = items[run].compactMap { item -> ToolItem? in
                    if case .tool(let tool) = item.content { return tool }
                    return nil
                }
                let isOpen = open.contains(place)
                rows.append(.looked(LookedRun(
                    place: place, memberPlaces: memberPlaces, tools: tools, date: items[run.upperBound - 1].date,
                    isOpen: isOpen)))
                if isOpen { rows += run.map { .item(items[$0], place: places[$0]) } }
                index = run.upperBound
            } else {
                rows.append(.item(items[index], place: places[index]))
                index += 1
            }
        }
        return rows
    }
}
