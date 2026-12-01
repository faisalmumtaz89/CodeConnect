import Foundation

/// Swift mirror of `mac/protocol/src/rewind.rs` (minor 75): pure interval-folding cut algebra and
/// typed wire models for previewing, executing, and undoing session rewinds.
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
public enum RewindMode: String, Codable, Sendable, Hashable, CaseIterable {
    /// Revert only the agent's conversation state and timeline visibility; leave working tree untouched.
    case conversationOnly = "conversation_only"
    /// Revert both the conversation state AND the git working tree to the prompt's pre-turn checkpoint
    /// (saving a persistent 1-click Undo Code Revert backup snapshot first).
    case codeAndConversation = "code_and_conversation"
}

/// Honest provider-level rollback fidelity.
///
/// CodeConnect never pretends a fresh seeded session is an exact provider-native rollback.
public enum RewindFidelity: Sendable, Hashable {
    /// Native provider rollback (Claude `--resume-session-at --fork-session`, Codex live
    /// `thread/revert`, or ACP Turn #1 fresh `session/new`).
    case exact
    /// ACP Turn 2+ fallback: starts a fresh provider session seeded with bounded prior visible turns.
    /// Clients MUST display an explicit honest notice (`RewindFidelity.replaySeedNote`).
    case replaySeed
    /// Forward-compatible unknown wire value from a newer daemon.
    case unknown(String)

    /// Standard honest client-facing note for `.replaySeed`.
    public static let replaySeedNote = "Starts a new session with prior context."

    public var isReplaySeed: Bool {
        if case .replaySeed = self { return true }
        return false
    }

    public var rawValue: String {
        switch self {
        case .exact: return "exact"
        case .replaySeed: return "replay_seed"
        case .unknown(let raw): return raw
        }
    }

    public init(wire raw: String) {
        switch raw {
        case "exact": self = .exact
        case "replay_seed": self = .replaySeed
        default: self = .unknown(raw)
        }
    }
}

extension RewindFidelity: Codable {
    public init(from decoder: Decoder) throws {
        self.init(wire: try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// Whether code rollback is available for a specific prompt checkpoint.
public enum CodeRevertCapability: Decodable, Sendable, Hashable {
    case available
    case unavailable(reason: String)
    case unknown(status: String)

    private enum CodingKeys: String, CodingKey {
        case status, reason
    }

    public var isAvailable: Bool {
        if case .available = self { return true }
        return false
    }

    public var unavailableReason: String? {
        switch self {
        case .available: return nil
        case .unavailable(let reason): return reason
        case .unknown(let status): return "Code revert status “\(status)” is not recognised by this app."
        }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let status = try c.decode(String.self, forKey: .status)
        switch status {
        case "available":
            self = .available
        case "unavailable":
            self = .unavailable(reason: try c.decode(String.self, forKey: .reason))
        default:
            self = .unknown(status: status)
        }
    }
}

/// Durable 1-click Undo Code Revert state advertised on `SessionRewindState`.
public struct UndoCodeRevertState: Codable, Sendable, Hashable {
    public let opID: String
    public let targetPromptSeq: UInt64
    public let createdAt: String
    public let backupAvailable: Bool

    enum CodingKeys: String, CodingKey {
        case opID = "op_id"
        case targetPromptSeq = "target_prompt_seq"
        case createdAt = "created_at"
        case backupAvailable = "backup_available"
    }

    public init(opID: String, targetPromptSeq: UInt64, createdAt: String, backupAvailable: Bool) {
        self.opID = opID
        self.targetPromptSeq = targetPromptSeq
        self.createdAt = createdAt
        self.backupAvailable = backupAvailable
    }

    public var createdDate: Date? { ISO8601.parse(createdAt) }
}

/// Rewind state advertised on `SessionSummary.rewind` (minor 75).
public struct SessionRewindState: Codable, Sendable, Hashable {
    public let available: Bool
    public let fidelity: RewindFidelity
    public let fidelityNote: String?
    public let undoCodeRevert: UndoCodeRevertState?

    enum CodingKeys: String, CodingKey {
        case available
        case fidelity
        case fidelityNote = "fidelity_note"
        case undoCodeRevert = "undo_code_revert"
    }

    public init(
        available: Bool,
        fidelity: RewindFidelity,
        fidelityNote: String? = nil,
        undoCodeRevert: UndoCodeRevertState? = nil
    ) {
        self.available = available
        self.fidelity = fidelity
        self.fidelityNote = fidelityNote
        self.undoCodeRevert = undoCodeRevert
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        available = try c.decode(Bool.self, forKey: .available)
        fidelity = try c.decode(RewindFidelity.self, forKey: .fidelity)
        fidelityNote = try c.decodeIfPresent(String.self, forKey: .fidelityNote)
        undoCodeRevert = try c.decodeIfPresent(UndoCodeRevertState.self, forKey: .undoCodeRevert)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(available, forKey: .available)
        try c.encode(fidelity, forKey: .fidelity)
        try c.encodeIfPresent(fidelityNote, forKey: .fidelityNote)
        try c.encodeIfPresent(undoCodeRevert, forKey: .undoCodeRevert)
    }
}

/// Dry-run preview for rewinding a session to `promptSeq`.
public struct RewindPreview: Decodable, Sendable, Hashable {
    public let sessionUID: String
    public let promptSeq: UInt64
    public let promptText: String
    public let fidelity: RewindFidelity
    public let fidelityNote: String?
    public let codeRevert: CodeRevertCapability
    /// Relative paths that `codeAndConversation` revert will modify, add, or remove.
    public let affectedFiles: [String]
    /// Number of visible timeline events that will be excised by this rewind.
    public let affectedEvents: UInt64
    public let requiresConfirm: Bool

    private enum CodingKeys: String, CodingKey {
        case sessionUID = "session_uid"
        case promptSeq = "prompt_seq"
        case promptText = "prompt_text"
        case fidelity
        case fidelityNote = "fidelity_note"
        case codeRevert = "code_revert"
        case affectedFiles = "affected_files"
        case affectedEvents = "affected_events"
        case requiresConfirm = "requires_confirm"
    }

    public init(
        sessionUID: String,
        promptSeq: UInt64,
        promptText: String,
        fidelity: RewindFidelity,
        fidelityNote: String? = nil,
        codeRevert: CodeRevertCapability,
        affectedFiles: [String] = [],
        affectedEvents: UInt64,
        requiresConfirm: Bool = true
    ) {
        self.sessionUID = sessionUID
        self.promptSeq = promptSeq
        self.promptText = promptText
        self.fidelity = fidelity
        self.fidelityNote = fidelityNote
        self.codeRevert = codeRevert
        self.affectedFiles = affectedFiles
        self.affectedEvents = affectedEvents
        self.requiresConfirm = requiresConfirm
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sessionUID = try c.decode(String.self, forKey: .sessionUID)
        promptSeq = try c.decode(UInt64.self, forKey: .promptSeq)
        promptText = try c.decode(String.self, forKey: .promptText)
        fidelity = try c.decode(RewindFidelity.self, forKey: .fidelity)
        fidelityNote = try c.decodeIfPresent(String.self, forKey: .fidelityNote)
        codeRevert = try c.decode(CodeRevertCapability.self, forKey: .codeRevert)
        affectedFiles = try c.decodeIfPresent([String].self, forKey: .affectedFiles) ?? []
        affectedEvents = try c.decode(UInt64.self, forKey: .affectedEvents)
        requiresConfirm = try c.decodeIfPresent(Bool.self, forKey: .requiresConfirm) ?? true
    }

    /// Honest notice string to surface in the confirmation sheet whenever fidelity is `.replaySeed`.
    public var replaySeedBanner: String? {
        guard fidelity.isReplaySeed else { return nil }
        if let note = fidelityNote, !note.isEmpty { return note }
        return RewindFidelity.replaySeedNote
    }
}

/// Outcome of `ClientMessage.previewRewind`.
public enum PreviewRewindResult: Decodable, Sendable, Hashable {
    case ok(preview: RewindPreview)
    case refused(reason: String)
    case unknown(status: String)

    private enum CodingKeys: String, CodingKey {
        case status, preview, reason
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let status = try c.decode(String.self, forKey: .status)
        switch status {
        case "ok":
            self = .ok(preview: try c.decode(RewindPreview.self, forKey: .preview))
        case "refused":
            self = .refused(reason: try c.decode(String.self, forKey: .reason))
        default:
            self = .unknown(status: status)
        }
    }
}

/// Outcome of `ClientMessage.rewind`.
public enum RewindResult: Decodable, Sendable, Hashable {
    case applied(
        opID: String,
        sessionUID: String,
        rewindEpoch: UInt64,
        cut: RewindCut,
        fidelity: RewindFidelity,
        codeReverted: Bool,
        undoAvailable: Bool,
        editedPromptSent: Bool
    )
    case duplicate(
        opID: String,
        rewindEpoch: UInt64,
        cut: RewindCut,
        codeReverted: Bool,
        undoAvailable: Bool
    )
    case refused(reason: String)
    case failed(reason: String)
    case unknown(status: String)

    private enum CodingKeys: String, CodingKey {
        case status
        case opID = "op_id"
        case sessionUID = "session_uid"
        case rewindEpoch = "rewind_epoch"
        case cut
        case fidelity
        case codeReverted = "code_reverted"
        case undoAvailable = "undo_available"
        case editedPromptSent = "edited_prompt_sent"
        case reason
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let status = try c.decode(String.self, forKey: .status)
        switch status {
        case "applied":
            self = .applied(
                opID: try c.decode(String.self, forKey: .opID),
                sessionUID: try c.decode(String.self, forKey: .sessionUID),
                rewindEpoch: try c.decode(UInt64.self, forKey: .rewindEpoch),
                cut: try c.decode(RewindCut.self, forKey: .cut),
                fidelity: try c.decode(RewindFidelity.self, forKey: .fidelity),
                codeReverted: try c.decode(Bool.self, forKey: .codeReverted),
                undoAvailable: try c.decode(Bool.self, forKey: .undoAvailable),
                editedPromptSent: try c.decode(Bool.self, forKey: .editedPromptSent))
        case "duplicate":
            self = .duplicate(
                opID: try c.decode(String.self, forKey: .opID),
                rewindEpoch: try c.decode(UInt64.self, forKey: .rewindEpoch),
                cut: try c.decode(RewindCut.self, forKey: .cut),
                codeReverted: try c.decode(Bool.self, forKey: .codeReverted),
                undoAvailable: try c.decode(Bool.self, forKey: .undoAvailable))
        case "refused":
            self = .refused(reason: try c.decode(String.self, forKey: .reason))
        case "failed":
            self = .failed(reason: try c.decode(String.self, forKey: .reason))
        default:
            self = .unknown(status: status)
        }
    }
}

/// Outcome of `ClientMessage.undoCodeRevert`.
public enum UndoCodeRevertResult: Decodable, Sendable, Hashable {
    case applied(opID: String, restoredFiles: Int)
    case duplicate(opID: String)
    case refused(reason: String)
    case failed(reason: String)
    case unknown(status: String)

    private enum CodingKeys: String, CodingKey {
        case status
        case opID = "op_id"
        case restoredFiles = "restored_files"
        case reason
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let status = try c.decode(String.self, forKey: .status)
        switch status {
        case "applied":
            self = .applied(
                opID: try c.decode(String.self, forKey: .opID),
                restoredFiles: try c.decode(Int.self, forKey: .restoredFiles))
        case "duplicate":
            self = .duplicate(opID: try c.decode(String.self, forKey: .opID))
        case "refused":
            self = .refused(reason: try c.decode(String.self, forKey: .reason))
        case "failed":
            self = .failed(reason: try c.decode(String.self, forKey: .reason))
        default:
            self = .unknown(status: status)
        }
    }
}

/// Shared copy for rewind controls, confirmation sheets, timeline notices, and 1-click Undo banner.
public enum RewindWords {
    public static let actionTitle = "Rewind to here"
    public static let sheetTitle = "Rewind session"
    public static let conversationOnlyTitle = "Conversation only"
    public static let conversationOnlyDetail = "Reverts the conversation; leaves files untouched."
    public static let codeAndConversationTitle = "Code & conversation"
    public static let codeAndConversationDetail =
        "Reverts both the conversation and working tree files. A 1-click Undo backup is saved first."
    public static let promptSectionTitle = "Prompt to send after rewinding"
    public static let promptHint = "Edit to re-send after rewinding, or clear to stop before this prompt."
    public static let undoBannerTitle = "Code was reverted"
    public static let undoBannerSubtitle = "Restore files to their state right before the rewind."
    public static let undoButtonTitle = "Undo code revert"

    public static func hiddenEventsSummary(_ count: UInt64) -> String {
        count == 1 ? "Hides 1 timeline event" : "Hides \(count) timeline events"
    }

    public static func restoredFilesDetail(_ count: Int) -> String {
        if count == 0 { return "Working tree already matched backup." }
        return count == 1 ? "1 file restored" : "\(count) files restored"
    }

    public static func rewoundNoticeTitle(codeReverted: Bool) -> String {
        codeReverted ? "Rewound code and conversation" : "Rewound conversation"
    }
}
