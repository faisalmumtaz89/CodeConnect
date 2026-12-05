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
    public let prompts: [UInt64]?

    public init(available: Bool) {
        self.available = available
        self.prompts = nil
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        prompts = try c.decodeIfPresent([UInt64].self, forKey: .prompts)
        available = try c.decodeIfPresent(Bool.self, forKey: .available) ?? false
    }
}

public struct RewindFiles: Codable, Hashable, Sendable {
    /// Echoed to the daemon when confirming this preview. Older daemons omit it.
    private let fingerprints: [String]?
    public let paths: [String]
    public let insertions: UInt64
    public let deletions: UInt64

    public func displayPath(_ path: String, in cwd: String) -> String {
        let folder = cwd.hasSuffix("/") ? cwd : cwd + "/"
        return !cwd.isEmpty && path.hasPrefix(folder) ? String(path.dropFirst(folder.count)) : path
    }

    public var scopeLabel: String { paths.count == 1 ? "1 file goes back" : "\(paths.count) files go back" }
    public var showMore: String { "Show \(paths.count - 4) more " + (paths.count == 5 ? "file" : "files") }
}

/// The answer to a rewind (minor 77). `applied` carries whether the edited words went as the next turn; `duplicate`
/// answers a retried request whose first answer was lost, and does not say (the timeline does: `AppModel.rewind`).
public enum RewindResult: Decodable, Sendable, Hashable {
    case preview(RewindFiles)
    case applied(opID: String, sessionUID: String, rewindEpoch: UInt64, cut: RewindCut, editedPromptSent: Bool, restoredFiles: Int = 0)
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
        case files
        case restoredFiles = "restored_files"
        case editedPromptSent = "edited_prompt_sent"
        case reason
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let status = try c.decode(String.self, forKey: .status)
        switch status {
        case "preview": self = .preview(try c.decode(RewindFiles.self, forKey: .files))
        case "applied":
            self = .applied(
                opID: try c.decode(String.self, forKey: .opID),
                sessionUID: try c.decode(String.self, forKey: .sessionUID),
                rewindEpoch: try c.decode(UInt64.self, forKey: .rewindEpoch),
                cut: try c.decode(RewindCut.self, forKey: .cut),
                editedPromptSent: try c.decode(Bool.self, forKey: .editedPromptSent),
                restoredFiles: try c.decodeIfPresent(Int.self, forKey: .restoredFiles) ?? 0)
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
    /// The conversation went back; `sent` is whether the edited words went as the next turn.
    case applied(sent: Bool)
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
    public static let codeScope = "Code and conversation"
    public static let chatScope = "Conversation only"
    public static let filesStay = "Files stay as they are"
    public static func notice(restored: Int) -> String {
        restored > 0 ? "\(notice) · \(restored) \(restored == 1 ? "file" : "files") restored" : notice
    }
    public static func failed(_ reason: String) -> String { "Couldn’t edit the message: " + reason }
    /// The conversation was cut but the edited words did not go: the panel keeps them, and Send sends them as a message.
    public static let notSent = "The conversation was rewound, but this message wasn't sent. Send tries again."
    /// No answer came back, so nobody knows whether it went back: Send asks again under the same request.
    public static let noAnswer = "The computer didn't answer. Send tries again."

    /// What the panel says will happen. The chosen message goes too: the cut starts at it, and the agent resumes from
    /// the message before it.
    public static func goesBack(agent: AgentKind) -> String {
        "\(agent.productName) goes back to before this message. The conversation after it is removed."
    }
}

/// The scope shown by an open editor, fenced at the epoch of the preview.
@Observable @MainActor public final class RewindSelection {
    public private(set) var files: RewindFiles?
    public private(set) var epoch: UInt64?
    public private(set) var ready = false
    public private(set) var error: String?
    public var restore = true
    public var expanded = false

    public init() {}

    public var selectedFiles: RewindFiles? { restore ? files : nil }

    public func load(model: AppModel, key: String, seq: UInt64) async {
        let epoch = model.currentRewindEpoch(for: key)
        self.epoch = epoch
        do {
            files = try await model.rewindPreview(sessionKey: key, promptSeq: seq, epoch: epoch)
            ready = true
        } catch {
            self.error = RewindWords.failed(error.localizedDescription)
        }
    }

    public func explanation(agent: AgentKind) -> String {
        let line = RewindWords.goesBack(agent: agent)
        return ready && files == nil ? line + " " + RewindWords.filesStay + "." : line
    }
}
