import Foundation

/// The line at the foot of a run's conversation while its agent works: "Working… 0:45", for every agent, so a long
/// think that draws no row still shows the run is busy. Drawn exactly while the fleet reads the run as running
/// (`FleetStatusRule`), so it is gone once the turn ends, while a card waits on the person, and while the run stops or
/// has ended; also while a Stop the person pressed is on its way.
///
/// Its clock counts from what started the turn: the first of the person's messages since the last turn ended (one sent
/// while the turn works joins it, and does not set the clock back), or, while the run is still starting, the run's own
/// start. With neither, with the run's link down, or with this app offline, the line reads "Working…" alone: no clock
/// is better than a wrong one.
public struct WorkingLine: Equatable, Sendable {
    /// When the clock started; nil draws no clock.
    public let since: Date?

    /// `connected`: whether this app reaches the computer now; offline, what it last heard may be over.
    @MainActor
    public static func of(
        summary: SessionSummary, shown: SessionState.Shown?, stopping: Bool, connected: Bool
    ) -> WorkingLine? {
        guard !stopping, FleetStatusRule.status(summary: summary, shown: shown, reviewedSeq: 0) == .running else {
            return nil
        }
        guard connected, summary.link == .attached else { return WorkingLine(since: nil) }
        if summary.lifecycle == .starting { return WorkingLine(since: ISO8601.parse(summary.createdAt)) }
        return WorkingLine(since: turnStart(shown?.timeline ?? []))
    }

    /// The date of the first of the person's messages since the last turn ended; nil with none.
    static func turnStart(_ timeline: [TimelineItem]) -> Date? {
        var start: Date?
        for item in timeline.reversed() {
            switch item.content {
            case .userMessage(_, isCommand: false): start = item.date
            case .notice(let notice) where [.turnComplete, .turnInterrupted, .sessionEnded].contains(notice.kind):
                return start
            default: continue
            }
        }
        return start
    }
}
