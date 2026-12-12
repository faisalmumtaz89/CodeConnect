import Foundation

/// An answered approval as its call's own line carries it: "Ran … · Allowed", "Wanted to run … · Denied". The call is
/// drawn on its own line, so its approval ends a run (`ConversationRows.runs`) whether or not CodeConnect holds the
/// decision (`verdict`).
public struct ToolApproval: Sendable, Hashable {
    public enum Verdict: Sendable, Hashable { case allowed, denied }

    /// The decision CodeConnect recorded; nil for an answer it holds no decision of: one given at the computer, a
    /// timeout, one the computer could not confirm, or a decision this build does not know.
    public var verdict: Verdict?
    /// When the card was filed, and when it was answered: the wait that is not the call's own time (`ToolItem.measuredMS`).
    public var requestedAt: Date
    public var answeredAt: Date?

    /// The person's wait, when both ends of it lie inside the call; nothing otherwise.
    func wait(from start: Date, to end: Date) -> TimeInterval {
        guard let answeredAt, requestedAt >= start, answeredAt >= requestedAt, answeredAt <= end else { return 0 }
        return answeredAt.timeIntervalSince(requestedAt)
    }

    /// What a resolved card justifies saying. Claude's: a decision the phone sent and the computer confirmed, by the
    /// rules that decide a call's status (`TimelineBuilder.statusFromApproval`): an indeterminate answer or a timeout
    /// says nothing. Codex's: an answer from the phone that names its decision, as the option the card offered.
    static func verdict(outcome: AnswerOutcome?, resolution: CodexResolution?) -> Verdict? {
        if let outcome {
            guard outcome.resolvedBy == .phone, !outcome.indeterminate else { return nil }
            switch outcome.decision {
            case .allow, .optionId("acceptForSession"): return .allowed
            case .deny, .decline: return .denied
            default: return nil
            }
        }
        guard case .answered(by: .phone, let decision?, _)? = resolution else { return nil }
        switch decision {
        case .allow, .optionId("accept"), .optionId("acceptForSession"), .optionId("acceptWithExecpolicyAmendment"):
            return .allowed
        case .deny, .decline, .optionId("cancel"), .optionId("decline"):
            return .denied
        default:
            return nil
        }
    }
}

/// Which call an answered card is the approval of. A card belongs to exactly one call of its own session, and of its
/// own turn where both name one, found by the id the agent gave the call: Claude's card names it as its request id;
/// Codex's and ACP's name it on the event (`item_id`). A card's own id is never tried against those agents' calls, and
/// a card naming none, or naming no call or more than one, belongs to none and stays a card.
enum ApprovalJoin {
    struct Card {
        let item: String
        let sessionKey: String
        let requestID: String
        let itemID: String?
        let turnID: String?
    }

    struct Call {
        let item: String
        let sessionKey: String
        let id: String
        let turnID: String?
        let source: EventSource
    }

    /// The id of each card's call's item, by the id of the card's item.
    static func calls(of cards: [Card], among calls: [Call]) -> [String: String] {
        var byID: [String: [Call]] = [:]
        for call in calls { byID[call.id, default: []].append(call) }
        var joined: [String: String] = [:]
        for card in cards {
            let named = (byID[card.requestID] ?? []).filter { !namesItsOwnItem($0.source) }
                + (card.itemID.flatMap { byID[$0] } ?? []).filter { namesItsOwnItem($0.source) }
            let ofItsSession = named.filter { $0.sessionKey == card.sessionKey }
            guard ofItsSession.count == 1, let call = ofItsSession.first,
                card.turnID == nil || call.turnID == nil || card.turnID == call.turnID
            else { continue }
            joined[card.item] = call.item
        }
        return joined
    }

    /// A question, a plan, an ask to start sessions and a CodeConnect message tool's card are each drawn as their own
    /// card whatever became of them; they are not an approval of a call.
    static func approvesACall(_ card: ApprovalCard) -> Bool {
        let own = [QuestionCard.toolName, QuestionCard.codexToolName, "ExitPlanMode", StartAsk.toolName]
        return !own.contains(card.toolName) && !card.toolName.contains(MessageCard.server)
            && card.toolInput["server"]?.stringValue != MessageCard.server
    }

    /// Codex and ACP calls are named by the item their approval request carries, not by the card's request id.
    private static func namesItsOwnItem(_ source: EventSource) -> Bool { source == .codex || source == .acp }
}
