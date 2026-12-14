import Foundation
import Observation

/// **What the reader has typed on one run and not sent**: the reply and the send whose answer never came, a send on its
/// way and what became of the last one, the command typed last and where it stands, and for each request still waiting, by `ApprovalItem.id`, the reason a Deny
/// would carry and a question's answers.
///
/// Held for the run by the app's `RunDraftsBook`, and by the run's `SessionState`, not by the views that show it, so the
/// words outlive the pane being closed, another run being opened, a trip to another tab and the run moving between its
/// home and a sandbox, for as long as the app is open and the run is listed. The reply is also kept on this device as
/// text (`KeptReplies`), so a restart finds it; nothing else is written to disk. What was typed for a request goes
/// once the screen no longer shows it waiting.
@MainActor
@Observable
public final class RunDrafts {
    /// Where the reply is kept, and under which run; nil for drafts that are not kept.
    private let kept: (key: String, store: KeptReplies)?

    public var reply = "" {
        didSet {
            if let kept, reply != oldValue { kept.store.keep(reply, for: kept.key) }
        }
    }
    /// The send whose answer never came, asked again once the link is back if Kit's rule (`AppModel.asksAgain`)
    /// still allows it.
    public var unanswered: UnansweredSend?
    /// A send of the reply, or a command typed in it, is on its way: whichever box shows the run, mounted again since
    /// or not, waits for it.
    public var sending = false
    /// What became of the last send or refused command, worded by Kit (`AppModel.outcomeNote`): the run's, so a box
    /// mounted again shows the outcome of a send an earlier one made.
    public var lastSend: ComposeAttempt?
    /// The command typed last (a compact) and where it stands, watched until its receipt: the run's, so a box mounted
    /// again still waits for it and shows its verdict.
    public var command: CommandWatch?
    /// The reason a Deny carries, by request.
    public var reasons: [String: String] = [:]
    /// A question's picks and words, by request.
    public var answers: [String: QuestionDraft] = [:]
    /// An ask's sessions as edited, by request.
    public var starts: [String: StartAsk] = [:]
    /// The files going with the next message, in order (`AppModel.attach`).
    public internal(set) var files: [Attachment] = []

    /// Drafts that are not kept.
    public init() { kept = nil }

    /// The drafts of the run `sessionKey`, starting from the reply this device kept for it.
    init(keptAs sessionKey: String, in store: KeptReplies = KeptReplies()) {
        kept = (sessionKey, store)
        reply = store.text(for: sessionKey)
    }

    /// Keeps each of `replies`, by `SessionSummary.sessionKey`, as its run's reply where this device keeps none.
    public static func keepReplies(_ replies: [String: String], defaults: UserDefaults = .standard) {
        let store = KeptReplies(defaults: defaults)
        for (sessionKey, text) in replies where store.text(for: sessionKey).isEmpty {
            store.keep(text, for: sessionKey)
        }
    }

    /// Drops what was typed for requests no longer waiting. Each dictionary is assigned only when something goes:
    /// `@Observable` fires on the assignment.
    func keep(waiting: Set<String>) {
        if reasons.keys.contains(where: { !waiting.contains($0) }) {
            reasons = reasons.filter { waiting.contains($0.key) }
        }
        if answers.keys.contains(where: { !waiting.contains($0) }) {
            answers = answers.filter { waiting.contains($0.key) }
        }
        if starts.keys.contains(where: { !waiting.contains($0) }) {
            starts = starts.filter { waiting.contains($0.key) }
        }
    }
}

/// **Every run's drafts on this device, one per run**, which every machine's model, a sandbox's too, takes a run's
/// drafts from: what was typed on a run and the files going with it stay with the run whichever daemon writes it. A run
/// that is gone takes its drafts with it (`forget`).
@MainActor
final class RunDraftsBook {
    private var drafts: [String: RunDrafts] = [:]

    /// The drafts of the run `sessionKey`, made the first time from the reply this device kept for it.
    func drafts(for sessionKey: String) -> RunDrafts {
        if let held = drafts[sessionKey] { return held }
        let made = RunDrafts(keptAs: sessionKey)
        drafts[sessionKey] = made
        return made
    }

    func forget(_ sessionKey: String) { drafts[sessionKey] = nil }
}

/// A command typed in a run's reply box (`NativeCommand`), where it stands, and how far the run's events had got when it
/// was sent: only a receipt above that answers it.
public struct CommandWatch: Equatable, Sendable {
    public let command: NativeCommand
    public var phase: CommandPhase
    public let baseline: UInt64

    public init(command: NativeCommand, phase: CommandPhase, baseline: UInt64) {
        self.command = command
        self.phase = phase
        self.baseline = baseline
    }
}

/// What was typed in each run's reply box and not sent, on this device: words only, by `SessionSummary.sessionKey`, never
/// synced. An empty reply is kept as nothing, and a run that is gone takes its words (`forget`). Like the review marks it
/// is bounded, keeping the newest runs, and `UserDefaults` is the right amount of machinery for it.
struct KeptReplies {
    static let maxEntries = 200
    private static let key = "codeconnect.keptReplies"

    var defaults: UserDefaults = .standard

    func text(for sessionKey: String) -> String {
        (defaults.dictionary(forKey: Self.key) as? [String: String])?[sessionKey] ?? ""
    }

    func keep(_ text: String, for sessionKey: String) {
        var map = defaults.dictionary(forKey: Self.key) as? [String: String] ?? [:]
        map[sessionKey] = text.isEmpty ? nil : text
        if map.count > Self.maxEntries {
            let newest = Set(map.keys.sorted().suffix(Self.maxEntries))
            map = map.filter { newest.contains($0.key) }
        }
        defaults.set(map, forKey: Self.key)
    }

    func forget(sessionKey: String) { keep("", for: sessionKey) }
}
