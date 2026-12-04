import Foundation

/// Swift mirror of `mac/protocol/src/rewind.rs` (minor 77): the cut algebra and the wire of a conversation rewind,
/// the owner's edit-and-resend (boards 61–64), which moves only the conversation.
///
/// CodeConnect's daemon event log is strictly append-only: rewinding never deletes rows or
/// renumbers `seq`. Instead, each committed rewind appends one inclusive [`RewindCut`] interval
/// `[fromSeq, throughSeq]`, carried canonically on `SessionSummary.activeCuts` alongside the
/// monotonic `SessionSummary.rewindEpoch`.
public struct RewindCut: Codable, Sendable, Hashable {
    public let fromSeq: UInt64
    public let throughSeq: UInt64

    enum CodingKeys: String, CodingKey {
        case fromSeq = "from_seq"
        case throughSeq = "through_seq"
    }

    /// Construct a validated cut, returning `nil` for empty or zero-based ranges.
    public init?(fromSeq: UInt64, throughSeq: UInt64) {
        guard fromSeq > 0, fromSeq <= throughSeq else { return nil }
        self.fromSeq = fromSeq
        self.throughSeq = throughSeq
    }

    /// Raw initializer used when decoding wire frames so an unexpected/future range never drops an
    /// entire `sessions` frame; `normalize(_:)` filters invalid intervals before use.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        fromSeq = try c.decode(UInt64.self, forKey: .fromSeq)
        throughSeq = try c.decode(UInt64.self, forKey: .throughSeq)
    }

    /// True when `seq` falls inside this inclusive cut.
    public func contains(_ seq: UInt64) -> Bool {
        seq >= fromSeq && seq <= throughSeq
    }

    /// Normalize an arbitrary list of cuts into a canonical, sorted, strictly disjoint,
    /// non-adjacent array of valid intervals (`fromSeq >= 1`, `fromSeq <= throughSeq`, and for
    /// consecutive intervals `prev.throughSeq + 1 < next.fromSeq`).
    public static func normalize(_ cuts: [RewindCut]) -> [RewindCut] {
        var valid = cuts.filter { $0.fromSeq > 0 && $0.fromSeq <= $0.throughSeq }
        guard !valid.isEmpty else { return [] }
        valid.sort { lhs, rhs in
            lhs.fromSeq != rhs.fromSeq ? lhs.fromSeq < rhs.fromSeq : lhs.throughSeq < rhs.throughSeq
        }
        var merged: [RewindCut] = []
        merged.reserveCapacity(valid.count)
        for cut in valid {
            if let last = merged.last, cut.fromSeq <= saturatingAdd(last.throughSeq, 1) {
                merged[merged.count - 1] = RewindCut(
                    uncheckedFrom: last.fromSeq,
                    through: max(last.throughSeq, cut.throughSeq))
            } else {
                merged.append(cut)
            }
        }
        return merged
    }

    /// Fold one new cut into an existing cut set, returning the canonical merged array.
    public static func adding(_ cut: RewindCut, to existing: [RewindCut]) -> [RewindCut] {
        var all = existing
        all.append(cut)
        return normalize(all)
    }

    /// True when `seq` falls inside any interval of a **normalized** cut list (`O(log k)`).
    public static func isCut(_ normalizedCuts: [RewindCut], seq: UInt64) -> Bool {
        guard !normalizedCuts.isEmpty, seq > 0 else { return false }
        let idx = normalizedCuts.partitionPoint { $0.throughSeq < seq }
        guard idx < normalizedCuts.count else { return false }
        return normalizedCuts[idx].contains(seq)
    }

    /// Smallest sequence `> afterSeq` that is NOT cut (or `UInt64.max` on overflow).
    public static func firstVisibleAfter(_ normalizedCuts: [RewindCut], afterSeq: UInt64) -> UInt64 {
        let candidate = saturatingAdd(afterSeq, 1)
        let idx = normalizedCuts.partitionPoint { $0.throughSeq < candidate }
        if idx < normalizedCuts.count, normalizedCuts[idx].contains(candidate) {
            return saturatingAdd(normalizedCuts[idx].throughSeq, 1)
        }
        return candidate
    }

    /// Advance `afterSeq` across any normalized cut that immediately covers `afterSeq + 1`.
    ///
    /// Returns `cut.throughSeq` when `afterSeq + 1` falls inside a cut, or `afterSeq` unchanged
    /// otherwise (including when `afterSeq == UInt64.max`).
    public static func trailingCutThrough(_ normalizedCuts: [RewindCut], afterSeq: UInt64) -> UInt64 {
        let (candidate, overflow) = afterSeq.addingReportingOverflow(1)
        guard !overflow else { return afterSeq }
        let idx = normalizedCuts.partitionPoint { $0.throughSeq < candidate }
        if idx < normalizedCuts.count, normalizedCuts[idx].contains(candidate) {
            return normalizedCuts[idx].throughSeq
        }
        return afterSeq
    }

    /// Largest sequence `< beforeSeq` that is NOT cut, or `nil` when every sequence `< beforeSeq`
    /// is cut or `beforeSeq <= 1`.
    public static func lastVisibleBefore(_ normalizedCuts: [RewindCut], beforeSeq: UInt64) -> UInt64? {
        guard beforeSeq > 1 else { return nil }
        let candidate = beforeSeq - 1
        let idx = normalizedCuts.partitionPoint { $0.throughSeq < candidate }
        if idx < normalizedCuts.count, normalizedCuts[idx].contains(candidate) {
            let beforeCut = normalizedCuts[idx].fromSeq > 1 ? normalizedCuts[idx].fromSeq - 1 : 0
            return beforeCut > 0 ? beforeCut : nil
        }
        return candidate
    }

    /// Count how many sequence numbers in the inclusive range `[startSeq, endSeq]` are visible
    /// (not cut), assuming `normalizedCuts` is normalized.
    public static func countVisible(
        in normalizedCuts: [RewindCut], from startSeq: UInt64, through endSeq: UInt64
    ) -> UInt64 {
        guard startSeq > 0, startSeq <= endSeq else { return 0 }
        let total = saturatingAdd(endSeq - startSeq, 1)
        var cutCount: UInt64 = 0
        let startIdx = normalizedCuts.partitionPoint { $0.throughSeq < startSeq }
        for cut in normalizedCuts[startIdx...] {
            if cut.fromSeq > endSeq { break }
            let lo = max(cut.fromSeq, startSeq)
            let hi = min(cut.throughSeq, endSeq)
            if lo <= hi {
                cutCount = saturatingAdd(cutCount, saturatingAdd(hi - lo, 1))
            }
        }
        return total > cutCount ? total - cutCount : 0
    }

    private init(uncheckedFrom fromSeq: UInt64, through throughSeq: UInt64) {
        self.fromSeq = fromSeq
        self.throughSeq = throughSeq
    }

    private static func saturatingAdd(_ lhs: UInt64, _ rhs: UInt64) -> UInt64 {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? .max : sum
    }
}

/// What a rewind operation restores.
/// A run's rewind as its summary says it (minor 77): whether it can be rewound now. ccd says false for an agent other
/// than Claude or Codex, a Codex run no longer live, and while a turn runs or a card is open.
public struct SessionRewindState: Codable, Sendable, Hashable {
    public let available: Bool

    public init(available: Bool) {
        self.available = available
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        available = try c.decodeIfPresent(Bool.self, forKey: .available) ?? false
    }
}

public enum EditDelivery: String, Sendable {
    case sent, notSent = "not_sent", unknown
}

/// A committed cut and its replacement delivery. Minor 77 cannot distinguish non-delivery from a lost reply.
public enum RewindResult: Decodable, Sendable, Hashable {
    case applied(opID: String, sessionUID: String, rewindEpoch: UInt64, cut: RewindCut, delivery: EditDelivery)
    case duplicate(opID: String, rewindEpoch: UInt64, cut: RewindCut)
    case refused(reason: String)
    case failed(reason: String)
    case unknown(status: String)

    private enum CodingKeys: String, CodingKey {
        case status
        case opID = "op_id"
        case sessionUID = "session_uid"
        case rewindEpoch = "rewind_epoch"
        case cut
        case editedPromptSent = "edited_prompt_sent"
        case editedPromptDelivery = "edited_prompt_delivery"
        case reason
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let status = try c.decode(String.self, forKey: .status)
        switch status {
        case "committed":
            let delivery = EditDelivery(rawValue: try c.decode(String.self, forKey: .editedPromptDelivery)) ?? .unknown
            let op = try c.decode(String.self, forKey: .opID)
            let epoch = try c.decode(UInt64.self, forKey: .rewindEpoch)
            let cut = try c.decode(RewindCut.self, forKey: .cut)
            self = .applied(opID: op, sessionUID: try c.decode(String.self, forKey: .sessionUID),
                rewindEpoch: epoch, cut: cut, delivery: delivery)
        case "applied":
            self = .applied(
                opID: try c.decode(String.self, forKey: .opID),
                sessionUID: try c.decode(String.self, forKey: .sessionUID),
                rewindEpoch: try c.decode(UInt64.self, forKey: .rewindEpoch),
                cut: try c.decode(RewindCut.self, forKey: .cut),
                delivery: try c.decode(Bool.self, forKey: .editedPromptSent) ? .sent : .unknown)
        case "duplicate":
            self = .duplicate(
                opID: try c.decode(String.self, forKey: .opID),
                rewindEpoch: try c.decode(UInt64.self, forKey: .rewindEpoch),
                cut: try c.decode(RewindCut.self, forKey: .cut))
        case "refused":
            self = .refused(reason: try c.decode(String.self, forKey: .reason))
        case "failed":
            self = .failed(reason: try c.decode(String.self, forKey: .reason))
        default:
            self = .unknown(status: status)
        }
    }
}

/// How an edit-and-resend ended, as the edit shows it.
public enum RewindOutcome: Equatable, Sendable {
    /// The conversation went back. Only a confirmed refusal permits resending the edited words.
    case applied(EditDelivery)
    /// The computer said why not: rewound elsewhere, a turn running or a card open, or an agent that can't.
    case refused(String)
    case failed(String)
}

public enum RewindWords {
    /// A sent message's menu, on both apps (the owner's boards 61–64; the Mac's menu adds "…").
    public static let editAction = "Edit Message"
    public static let copyAction = "Copy Message"
    /// The panel that edits the message and sends it again from where it was.
    public static let editTitle = "Edit message"
    public static let send = "Send"
    public static let cancel = "Cancel"
    /// The line a rewind leaves where the conversation was cut, on every device.
    public static let notice = "Conversation rewound"
    public static let unconfirmed = "The conversation was rewound. We couldn’t confirm whether your edited message was sent."
    public static let notSent = "The conversation was rewound, but this message wasn't sent. Send tries again."
    /// No answer came back, so nobody knows whether it went back: Send asks again under the same request.
    public static let noAnswer = "The computer didn't answer. Send tries again."

    /// What the panel says will happen. The chosen message goes too: the cut starts at it, and the agent resumes from
    /// the message before it.
    public static func goesBack(agent: AgentKind) -> String {
        "\(agent.productName) goes back to before this message. The conversation after it is removed."
    }
}
