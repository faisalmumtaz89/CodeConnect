import Foundation

/// The fixed fleet ordering. Not user-sortable on purpose: at 2am the list must
/// be in the same order it was last time.
public enum FleetStatus: Int, Sendable, Comparable, CaseIterable {
    case blocked = 0
    case failed = 1
    case doneUnreviewed = 2
    /// A finished turn already seen: still Done, marked more quietly.
    case done = 3
    case running = 4
    /// Asked to end (End run): still Active until it has exited.
    case stopping = 5
    /// A live run with no turn yet.
    case idle = 6
    case ended = 7

    public static func < (lhs: FleetStatus, rhs: FleetStatus) -> Bool { lhs.rawValue < rhs.rawValue }

    public var label: String {
        switch self {
        case .blocked: return "Waiting for you"
        case .failed: return "Failed"
        case .doneUnreviewed, .done: return "Done"
        case .running: return "Running"
        case .stopping: return "Stopping"
        case .idle: return "Idle"
        case .ended: return "Ended"
        }
    }

    var symbol: String {
        switch self {
        case .blocked: return "hand-palm-fill"
        case .failed: return "warning-octagon-fill"
        case .doneUnreviewed: return "seal-check-fill"
        case .done: return "seal-check"
        case .running, .stopping: return "circle-dashed"
        case .idle: return "moon"
        case .ended: return "power"
        }
    }
}

/// Whether an answer typed here can actually reach the agent — reported, never
/// assumed. For a Claude run the distinction that matters is whether its agent
/// host is attached to take the answer.
public enum CapabilityBadge: Sendable, Hashable {
    case control
    case observe(reason: String)
    /// The handshake has not answered yet. **Neither claim is made**: unknown
    /// is not control (nothing may act) and it is not observe (the fleet says
    /// nothing) — it resolves the moment the ack lands. This is what stopped
    /// "Observe only" flashing over every band for the half-second between the
    /// cached fleet painting and the first `hello_ack`: an in-flight handshake
    /// is not a capability verdict.
    case unknown(reason: String)

    public var label: String {
        switch self {
        case .control: return "control"
        case .observe: return "observe"
        // Rendered nowhere; named for completeness and logs.
        case .unknown: return "unknown"
        }
    }

    var symbol: String {
        switch self {
        case .control: return "circle-fill"
        case .observe, .unknown: return "circle-half"
        }
    }

    /// The reason actions stay disabled. Carried by `unknown` too: the fleet
    /// stays silent about an unanswered handshake, but a button someone taps
    /// still owes them the sentence.
    public var reason: String? {
        switch self {
        case .observe(let reason), .unknown(let reason): return reason
        case .control: return nil
        }
    }

    public var canAct: Bool {
        if case .control = self { return true }
        return false
    }

    /// Whether the fleet may say anything about this at all. `unknown` gates
    /// exactly like observe (`canAct == false`) but renders as nothing —
    /// asserting a limitation the daemon never stated is the flash this case
    /// exists to kill.
    public var isSettled: Bool {
        if case .unknown = self { return false }
        return true
    }

    /// What a uniformly-limited band's header prints. On the model rather than
    /// in the view so the rule is pinned by a test: only a **settled** observe
    /// earns the words — control is the promise and says nothing, and unknown
    /// is a handshake still in flight, which printing "Observe only" over
    /// every band at launch briefly and falsely announced.
    public var bandNote: String? {
        if case .observe = self { return "Observe only" }
        return nil
    }
}

/// **What an agent is doing, split at the seam between prose and code.**
///
/// `Bash` is a name and `echo soak` is a command, and the rule that
/// identifiers, commands, diffs and durations are monospace **always** makes
/// that a type distinction rather than a stylistic one.
/// Blocked rows have carried the split since the fleet was rebuilt. Running and
/// Idle rows carried a single flat `String`, so on one screen a `git push
/// --force origin main` two rows up was monospace and `echo soak` was not.
///
/// It is measurable and it was measured, by ink metrics rather than by eye: on a
/// blocked row the tool and its argument have different ink-tops and different
/// ink-heights (304.00 / 9.00 against 305.00 / 9.67) because they are two faces;
/// on a running row they measured identically (301.67 / 11.00 for both), which
/// is one. The advance says the same thing — the blocked rows' arguments run at
/// a constant 7.42pt per character and `echo soak`'s nine characters took
/// 64.00pt where mono predicts 53.
///
/// Nil where the row's last item is not a tool call: a user message, an agent
/// sentence and a notice are prose all the way through, and forcing a split on
/// them would be the same error pointing the other way.
public struct FleetActivity: Sendable, Hashable {
    /// The tool's name. Prose.
    public let tool: String
    /// The argument that identifies the call. Code, and set as code.
    public let argument: String?
    /// Whether the call is still going: a tool call without its result, or a card still waiting for its answer.
    public let running: Bool

    public init(tool: String, argument: String?, running: Bool = true) {
        self.tool = tool
        self.argument = argument
        self.running = running
    }
}

/// Whether a tool's argument is a command line, which reads from its start, rather than a path or a query, whose end
/// identifies it. Claude Code's `Bash` and `BashOutput`, and Codex's `command`.
public func isCommandTool(_ tool: String) -> Bool {
    ["Bash", "BashOutput", "command"].contains(tool)
}

public struct FleetRow: Sendable, Identifiable, Hashable {
    public var summary: SessionSummary
    public var status: FleetStatus
    /// The daemon's own sentence, for a row whose last item is not a tool call —
    /// and what a screen reader hears either way. Empty when the run has said
    /// nothing yet: a row that repeats its own title in place of a sentence
    /// spends a line saying nothing.
    public var subtitle: String
    /// The tool call this row is on, when it is on one.
    public var activity: FleetActivity?
    /// What this run is called — see `RunLabel`. The same words the card, the
    /// session header and the lock screen use.
    public var label: RunLabel
    public var capability: CapabilityBadge
    public var blockedCount: Int
    /// The run's newest event that is not a link fact (`SessionState.Shown.lastActivityAt`); nil before it has done
    /// anything this app has seen.
    public var lastActivityAt: Date?
    /// Non-nil when nothing live has arrived for this session this launch.
    public var cachedAt: Date?
    /// The machine the run is on (`PairedMachine.id`; nil in the sample fleet
    /// and a fixture run), and what that machine is called. Its link is not
    /// the row's: a row is held as it was while a catch-up runs, and the link
    /// is live — `Machines.model(for: machineID)?.linkHealth`.
    public var machineID: String?
    public var machineName: String?
    /// The person stopped this run's last turn (`FleetStatusRule.wasStopped`): its row says "Stopped" where a finished
    /// one says done. Its status is unchanged.
    public var wasStopped = false
    /// The row's status as VoiceOver says it: "Stopped" for a run the person stopped, its status's word otherwise.
    /// The person stopped the run's last turn and nothing has run since: its done state reads "Stopped". A turn that
    /// started since (a scheduled prompt, before its row is drawn) is not stopped, whatever the last row says.
    public var showsStopped: Bool { wasStopped && (status == .done || status == .doneUnreviewed) }
    public var statusWord: String { showsStopped ? SessionWords.stopped : status.label }
    /// The row's line where no tool names what the run is doing: "Stopped" in place of its last sentence for a run the
    /// person stopped.
    public var line: String { showsStopped ? SessionWords.stopped : subtitle }

    /// What the run is called on its row and in its header: its title, the first line of the first message the person
    /// sent it (`SessionSummary.title`), else its label.
    public var title: String { summary.title.map(\.displaySafe) ?? label.inline }

    /// The run, not the name: two rows can share `cc-1` and a `ForEach` that
    /// cannot tell them apart renders one of them. A run's uid is minted once,
    /// for it alone, so two machines' runs never share one either.
    public var id: String { summary.sessionKey }

    /// When the run last did anything: its newest real event, else the daemon's own stamp for it, which a run that
    /// has done nothing yet has from its launch and a daemon restart leaves alone. The fleet's order and every age
    /// shown for a run read this.
    public var lastActive: Date { lastActivityAt ?? summary.updatedDate }
}

// MARK: - The one number, and the one sentence that carries it

/// **How many decisions the fleet is holding, and how the product says it.**
///
/// The fleet's display line and the accessory bar 631pt below it were computing
/// this independently and counting different things: the headline counted
/// *sessions* in the Blocked band, the bar counted *cards* in the Deck. Two
/// agents holding three approvals rendered `2 need you` in the largest type on
/// the screen and `3 need you` in the second largest, word for word identical,
/// on one viewport. Invisible in a fixture where every agent holds exactly one
/// card, which is why it shipped.
///
/// Both numbers were true. Neither string said which question it was answering,
/// so the reader had no way to reconcile them and no reason to trust either.
/// Both now count what the Deck behind the bar is a queue of — each thing you
/// have to answer — in one sentence, and the arithmetic lives here, once, so
/// the two call sites cannot drift apart again.
public enum FleetCount {
    /// Every decision the fleet is waiting on a human for.
    ///
    /// Counted from the rows rather than from the Deck on purpose. `blocked_on`
    /// is the daemon's authoritative statement that a request is open, and it
    /// arrives before the card that carries the request's *contents* reaches the
    /// event stream — so a Deck-derived count reads zero for the beat between a
    /// row turning amber and its card landing, and no count would stand under
    /// the fleet's title over a visibly blocked run.
    public static func decisions(in rows: [FleetRow]) -> Int {
        rows.filter { $0.status == .blocked }
            // A blocked row is holding at least one, by the definition of
            // blocked; `max` says so rather than trusting the two sources to
            // agree on a row whose card has not arrived.
            .reduce(0) { $0 + max(1, $1.blockedCount) }
    }

    /// The sentence, in the canonical words. One string, every surface: the
    /// fleet's display line, the accessory bar's aggregate, and what a screen
    /// reader hears from either. It names no noun, because what waits is
    /// sometimes a command, sometimes a file, sometimes a question.
    public static func waitingForYou(_ count: Int) -> String {
        "\(count) waiting for you"
    }
}

// MARK: - How old the fleet on screen is

/// **A fleet read off the disk has to say so, whatever else is wrong.**
///
/// The one-banner ladder is `rejected > offline > stale > cached`, and it is
/// right: those are ranked by how much of the product is unavailable. But a
/// cold launch with no daemon is *two* facts, not one — the link is down **and**
/// every number on the screen came out of a file — and the ladder dropped the
/// second one. Measured, a cached fleet rendered `OFFLINE / Could not connect to
/// the server. — trying ws:// next. — retrying in 7s.` with **no cache age
/// anywhere on the screen**, not in the banner, not in the pill, not on a row,
/// while two wait clocks read `2m10s` and `5m40s` in `warning` and kept
/// incrementing. A reader at 2am sees an amber `5m40s` and cannot tell it from a
/// live one.
///
/// The two facts are merged into one candidate rather than stacked as two
/// banners: "one banner, ever" is the rule the slot exists to enforce and a
/// compound state is still one state. Kept here, out of the view, so the
/// property that matters — *if the fleet is cached, its age is in the banner, no
/// matter which level won* — is a function that can be asserted.
public enum FleetFreshness {
    /// How long a launch may quietly work before the screen says anything
    /// about it. One constant for both banners: the link banner has held this
    /// grace while `connecting` since it was written — "a banner that flashes
    /// on every ordinary reconnect is noise" — and the cached banner flashing
    /// amber for the half-second before the first live frame was the same
    /// noise through a gap in the same rule.
    public static let launchGrace: TimeInterval = 2

    /// Whether a standalone cached banner has earned its place.
    ///
    /// `restoredAt` is when this launch put the cached content on screen — not
    /// the cache's own age, which says how old the *data* is, not how long the
    /// launch has had to replace it. Until the grace passes, "nothing live has
    /// arrived" is a complaint about a launch that has not had a fair chance.
    ///
    /// `connectingSince` is the second clock, and it is not redundant: on a
    /// *reconnect* the restore grace is long spent, and without this term the
    /// amber banner would fill the fresh dial's own grace window — the launch
    /// flash reappearing at every reconnect. While a dial is running, its
    /// grace must pass too; the banner waits out whichever clock ends later.
    public static func cachedBannerEarned(
        restoredAt: Date?, connectingSince: Date?, now: Date
    ) -> Bool {
        guard let restoredAt else { return false }
        guard now.timeIntervalSince(restoredAt) >= launchGrace else { return false }
        if let connectingSince, now.timeIntervalSince(connectingSince) < launchGrace {
            return false
        }
        return true
    }

    /// Which banner the fleet's slot shows, decided as a value so the rule is
    /// testable apart from the view that renders it.
    public enum BannerChoice: Equatable {
        /// The link banner alone (no cached content behind it).
        case link
        /// One banner carrying both facts: the link's classification, led by
        /// the cache's age.
        case compound
        /// The cached notice alone — only once earned.
        case cachedOnly
        case none
    }

    /// The composition rule `FleetBanner` renders. The link and the cache are
    /// not alternatives: when both have something to say they merge into one
    /// banner ("one banner, ever"), and the standalone cached notice exists
    /// only for the case where the link has nothing to say and the cache has
    /// earned the right to speak.
    public static func bannerChoice(hasLink: Bool, hasStamp: Bool, earned: Bool) -> BannerChoice {
        switch (hasLink, hasStamp) {
        case (true, true): return .compound
        case (true, false): return .link
        case (false, _): return earned && hasStamp ? .cachedOnly : .none
        }
    }

    /// How old the fleet on screen is, or `nil` when it came off the wire.
    public static func stamp(cachedAt: Date?, hasLiveFleet: Bool, now: Date) -> String? {
        guard let cachedAt, !hasLiveFleet else { return nil }
        return "Showing the last known state, \(Format.age(since: cachedAt, now: now)) old."
    }

    /// The compound message: the age first, because it is what decides how much
    /// of the screen to believe, then whatever the link had to say for itself.
    ///
    /// The clocks are deliberately left alone. The age of the *card* is still
    /// true; it was the age of the *observation* that was missing.
    public static func message(stamp: String?, linkDetail: String?) -> String? {
        let parts = [stamp, linkDetail].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }
}

enum FleetOrdering {
    /// Within a status band, the most recently active session comes first: the
    /// thing that just changed is the thing you are looking for. A finished
    /// turn stands in one band whether or not it has been seen (`place`), so
    /// opening a run never moves its row: being seen changes its mark only.
    static func sort(_ rows: [FleetRow]) -> [FleetRow] {
        rows.sorted { lhs, rhs in
            if place(lhs.status) != place(rhs.status) { return place(lhs.status) < place(rhs.status) }
            if lhs.lastActive != rhs.lastActive { return lhs.lastActive > rhs.lastActive }
            // The key, not the name: two runs called `cc-1` need a total order
            // or they can swap places between renders.
            return lhs.summary.sessionKey < rhs.summary.sessionKey
        }
    }

    /// A status's band in the list: its own, but a seen finished turn stands
    /// with the unseen ones.
    static func place(_ status: FleetStatus) -> Int {
        status == .done ? FleetStatus.doneUnreviewed.rawValue : status.rawValue
    }
}

// MARK: - Status derivation

@MainActor
public enum FleetStatusRule {
    /// `blockedOn` from the daemon is authoritative for "needs you"; the local
    /// timeline is consulted too so a card that arrived on the stream counts
    /// even before the next `sessions` refresh.
    public static func status(
        summary: SessionSummary, shown: SessionState.Shown?, reviewedSeq: UInt64
    ) -> FleetStatus {
        // Ending, whatever it was doing: its cards close with it.
        if summary.lifecycle == .stopping { return .stopping }
        let pending = shown?.pendingApprovals.count ?? 0
        if !summary.blockedOn.isEmpty || pending > 0 { return .blocked }
        if summary.lifecycle == .exited {
            return endedAbnormally(shown) ? .failed : .ended
        }
        // Its start failed before its agent existed: the daemon says so, and it waits on the person, never "ended".
        if summary.lifecycle == .failed { return .failed }
        // A prompt can start a turn and draw nothing — a scheduled prompt,
        // another session's message — so the last row alone would still say
        // the previous turn was the latest thing that happened.
        let prompt = shown?.lastPromptSeq ?? 0
        guard let shown, let last = lastSubstantiveItem(in: shown.timeline) else {
            // Still starting is working, whether or not its first message is filed yet.
            if summary.lifecycle == .starting { return .running }
            guard summary.lifecycle == .live else { return .ended }
            return prompt > 0 ? .running : .idle
        }
        if isTurnBoundary(last), prompt < last.seq {
            // Its last turn failed (run state 04): it waits on the person, seen or not, until a prompt starts another.
            if case .notice(let notice) = last.content, notice.kind == .turnComplete, notice.severity == .failure {
                return .failed
            }
            // **The boundary's own seq, not the tail of the stream.** `lastSeq` is
            // the highest seq of any raw event, including `usage`, `reasoning` and
            // link chatter that produce no timeline item at all. Compared against
            // it, one link flap after you reviewed a turn flipped the row back to
            // Done-unreviewed and re-sorted it up the fleet. What was reviewed is
            // a turn, so the question is whether *that turn* is newer than the
            // mark.
            return last.seq > reviewedSeq ? .doneUnreviewed : .done
        }
        return .running
    }

    /// Link and lifecycle chatter says nothing about whether the agent is
    /// working, so a `link_state` arriving after a finished turn must not make
    /// the session look busy again. Also what a chat's window must hold before
    /// it stops paging back (`SessionState.needsEarlierPage`).
    ///
    /// A built-in slash command's row sits with them. `/model` runs in Claude
    /// Code itself: after a finished turn the Mac shows its one-line answer and
    /// an empty prompt, and Claude never replies (2.1.308, recorded). Counted
    /// as activity, the row made the session read Running until the next
    /// prompt — 210 times in 17 of the owner's transcripts, after `/login`
    /// and `/model` above all, and no reply followed any of them. A command
    /// that does ask the model starts its turn by `Event.startsTurn`, not by
    /// its row.
    static func lastSubstantiveItem(in timeline: [TimelineItem]) -> TimelineItem? {
        timeline.last { item in
            if case .userMessage(_, isCommand: true) = item.content { return false }
            guard case .notice(let notice) = item.content else { return true }
            switch notice.kind {
            // `.failure` sits with `.link` rather than with the agent's own events:
            // it is the daemon reporting that it could not read a transcript line,
            // which is a fact about our observation, not about the agent. Counted
            // as activity it made a finished session look busy for ever.
            case .link, .sessionStart, .other, .failure: return false
            case .turnComplete, .turnInterrupted, .sessionEnded, .taskReport:
                return true
            }
        }
    }

    /// Whether the run's last turn was stopped by the person: its last substantive item is the "Stopped" row
    /// (`NoticeKind.turnInterrupted`), so the next turn that ends on its own clears it.
    public static func wasStopped(_ shown: SessionState.Shown?) -> Bool {
        guard let shown, let last = lastSubstantiveItem(in: shown.timeline),
            case .notice(let notice) = last.content
        else { return false }
        return notice.kind == .turnInterrupted
    }

    private static func isTurnBoundary(_ item: TimelineItem) -> Bool {
        guard case .notice(let notice) = item.content else { return false }
        switch notice.kind {
        case .turnComplete, .turnInterrupted, .sessionEnded: return true
        default: return false
        }
    }

    /// Whether this run's own exit says it ended badly.
    ///
    /// **Only the control plane may decide this.** `docs/ARCHITECTURE.md` splits the
    /// system in two and says of the observation plane — transcripts and pane
    /// snapshots — "never used to decide anything". The predicate this replaces
    /// broke that rule: it scanned the turn for any tool whose `is_error` was set
    /// and called the *session* failed. A tool exiting non-zero is what agent work
    /// looks like — a grep that matches nothing, a failing test, `git diff
    /// --exit-code` — and Claude reads the output and carries on. Measured: a
    /// `git log | head` exited 1 and a healthy session showed Failed, sorted above
    /// genuinely running ones, and stayed there. On an *ended* session it was worse
    /// still: there is no next user message, so the verdict was permanent.
    ///
    /// The honest signal is the session's own exit, which `Timeline` already
    /// renders as `Run ended (exit N)` and marks `.failure` **iff** a code
    /// arrived and was non-zero. So this reads a fact the daemon reported rather
    /// than inferring one from what the agent printed.
    ///
    /// **Only a Claude run started from the app reaches this.** Its agent host
    /// reports claude's own exit and the daemon files that code, so a non-zero
    /// exit reads `Failed`. Every other `session_end` carries `exit_code: null` —
    /// the daemon's own when a run's agent host is gone. Those runs are `Ended`,
    /// which is what is known.
    /// Inventing a failure from weaker evidence is the defect this replaced.
    private static func endedAbnormally(_ shown: SessionState.Shown?) -> Bool {
        guard let shown else { return false }
        return shown.timeline.reversed().contains { item in
            guard case .notice(let notice) = item.content else { return false }
            return notice.kind == .sessionEnded && notice.severity == .failure
        }
    }

    public static func capability(summary: SessionSummary, capabilities: Capabilities?) -> CapabilityBadge {
        guard let capabilities else {
            return .unknown(
                reason: "Not connected. \(HostDevice.current.computer("Your computer")) hasn’t said what it can do yet.")
        }
        // Before any link reason: an ended run has no agent host because it has
        // ended, and nothing can answer it anywhere, the Mac included. A failed
        // run never started, which ccd counts as ended too.
        if summary.lifecycle == .exited || summary.lifecycle == .failed {
            // A run whose agent's process died, not one anyone stopped, continues on
            // the next message (decision 210): the daemon says so, so its composer
            // opens and the "Observe only" verdict falls away. An End-run exit and a
            // failed start stay ended.
            if summary.relaunchesOnMessage { return .control }
            return .observe(reason: "This session has ended.")
        }
        guard capabilities.canApproveReliably else {
            return .observe(
                reason: "\(HostDevice.current.computer("The computer")) can’t promise an answer will reach the agent.")
        }
        // A run moved to another account is answered from its reply box: its next message starts it there. Until
        // then its link is let go on purpose, so a detached link says nothing about whether it can be answered.
        if summary.switching == .moved { return .control }
        switch summary.link {
        case .attached:
            return .control
        case .detached:
            return .observe(
                reason: "\(HostDevice.current.computer("The computer")) has lost its link to this session. It can be answered again once the link is back."
            )
        }
    }
}

// MARK: - Freshness

/// Link health, expressed so that no number is ever shown without its age and
/// no button is ever enabled on a link that cannot carry it.
public struct LinkHealth: Sendable, Equatable {
    public enum Level: Sendable, Equatable {
        case live
        case lagging
        case stale
        case connecting
        case offline
        case rejected
        /// The computer has blocked this device. The pairing is still held, so this is
        /// not "pair again": the app waits and reconnects when it is allowed again.
        case blocked
    }

    /// What broke, when the level alone cannot pick the right words or the
    /// right action. `tailnetHostUnresolvable` is the `*.ts.net` DNS failure —
    /// recovery guidance points at Tailscale, though the measured fact is only
    /// that DNS did not answer. Any other unresolvable name gets the generic
    /// case and a pointer at Settings.
    public enum Cause: Sendable, Equatable {
        case tailnetHostUnresolvable(host: String)
        case hostUnresolvable(host: String)
        /// The computer refused this device, and why.
        case refused(ConnectionRefusal)
    }

    public var level: Level
    public var age: TimeInterval?
    public var detail: String
    public var cause: Cause?

    /// Beyond this, a "connected" socket is not evidence of anything.
    private static let lagAfter: TimeInterval = 15
    /// Quiet for as long as a link is given before it is cut: from here the
    /// link reads stale, before the cut and through the redial after it.
    private static let staleAfter = DaemonConnection.silenceDeadline

    public var actionsEnabled: Bool { level == .live || level == .lagging }

    /// Pairing again cures this link: it was refused, and not for a different version, which only updating
    /// CodeConnect cures.
    public var pairingCures: Bool { level == .rejected && cause != .refused(.differentVersion) }

    public var disabledReason: String? {
        guard !actionsEnabled else { return nil }
        switch level {
        case .stale:
            return "Link stale - \(ageText) since \(HostDevice.current.computer("your computer")) last answered. \(detail)"
        case .connecting: return "Connecting to \(HostDevice.current.computer("your computer"))"
        case .offline: return detail
        case .rejected: return detail
        case .blocked: return detail
        case .live, .lagging: return nil
        }
    }

    public var ageText: String { age.map(Format.age) ?? "-" }

    /// A refusal that pairing again cures: its word, and the Mac's action for it.
    public static let pairAgain = "Pair again"

    /// A computer on another version: the Mac's word says both are moving to the same one, which they do by
    /// themselves; the iPhone, which updates from the App Store, says what it is.
    #if os(macOS)
        public static let differentVersion = "Updating"
    #else
        public static let differentVersion = "Different version"
    #endif

    /// The level in words, as the link's spoken value, each computer's row in
    /// Settings and its own screen say it.
    public var word: String {
        switch level {
        case .live: return "Live"
        case .lagging: return "Lagging"
        case .stale: return "Stale"
        case .connecting: return "Connecting"
        case .offline: return "Offline"
        case .rejected: return cause == .refused(.differentVersion) ? Self.differentVersion : Self.pairAgain
        case .blocked: return "Blocked"
        }
    }

    /// The word said beside a computer's name: none while the link is live or merely lagging; a refusal's own word
    /// ("Different version" or "Pair again"); the level's word otherwise.
    public var machineWord: String? {
        switch level {
        case .live, .lagging: return nil
        default: return word
        }
    }

    /// What a screen says about a link that is not working, or nil when it is: a short title, the whole sentence,
    /// and the one thing to do. The iPhone's banner and the Mac's Settings › Computers say it in these words.
    public var notice: LinkNotice? {
        let device = HostDevice.current.name
        switch level {
        case .live, .lagging:
            return nil
        case .rejected:
            // A different version is cured by updating CodeConnect, then asking again (a refusal does not dial again
            // by itself); every other refusal by changing the pairing.
            return LinkNotice(
                title: word, sentence: detail, action: cause == .refused(.differentVersion) ? .retry : .settings)
        case .blocked:
            // The pairing is still held, so this is not "Pair again": the app reconnects when the computer allows
            // it again, and Try again only asks now.
            return LinkNotice(title: word, sentence: detail, action: .retry)
        case .offline:
            switch cause {
            case .tailnetHostUnresolvable(let host):
                // Recovery guidance, not a claim: DNS said only that the name did not answer. On a tailnet name
                // that is almost always Tailscale being off on this device, which is why the title is an
                // instruction rather than a diagnosis.
                return LinkNotice(
                    title: LinkNotice.connectTailscale,
                    sentence:
                        "Can’t find your computer at `\(host)`. Turn on Tailscale on this \(device), signed in to the same account as your computer. CodeConnect reconnects on its own.",
                    action: .tailscale)
            case .hostUnresolvable(let host):
                return LinkNotice(
                    title: "Host not found",
                    sentence:
                        "`\(host)` isn’t resolving. Check the paired address and this \(device)’s network. CodeConnect reconnects on its own.",
                    action: .settings)
            case nil, .refused:
                return LinkNotice(title: "Offline", sentence: detail, action: .retry)
            }
        case .stale:
            // No action: a quiet link is cut and dialled again on its own after half a second at most.
            return LinkNotice(
                title: "Link stale",
                sentence: "\(ageText) since your computer last answered. Actions are disabled until it answers.",
                action: nil)
        case .connecting:
            return LinkNotice(title: "Connecting", sentence: "Connecting to your computer", action: nil)
        }
    }

    var symbol: String {
        switch level {
        case .live: return "circle-fill"
        case .lagging: return "circle-half"
        case .stale: return "warning-fill"
        case .connecting: return "arrows-clockwise"
        case .offline: return "plugs"
        case .rejected: return "lock-open"
        case .blocked: return "lock"
        }
    }

    /// The suffix rule for "this name lives on a tailnet": case-insensitive,
    /// tolerant of a trailing DNS dot, and anchored at a label boundary so
    /// `evilts.net` never qualifies.
    static func isTailnetHost(_ host: String) -> Bool {
        var name = host.lowercased()
        if name.hasSuffix(".") { name.removeLast() }
        return name.hasSuffix(".ts.net")
    }

    private static func cause(of failure: DaemonConnection.DialFailure?) -> Cause? {
        guard case .hostUnresolvable(let host) = failure else { return nil }
        return isTailnetHost(host)
            ? .tailnetHostUnresolvable(host: host) : .hostUnresolvable(host: host)
    }

    /// The link while it redials after `failure`, in the app's own stable
    /// sentence. **No countdown**: a per-second number re-renders the banner
    /// sixty times a minute and informs no decision — the deadline still
    /// schedules the retry, it just doesn't narrate it. A computer that only
    /// went quiet reads stale, its age still counting, until a dial fails.
    private static func redialing(
        after failure: DaemonConnection.DialFailure, lastContactAt: Date?, now: Date, computer: String?
    ) -> LinkHealth {
        let age = lastContactAt.map { now.timeIntervalSince($0) }
        switch failure {
        case .quiet:
            return LinkHealth(
                level: .stale, age: age,
                detail: "\(HostDevice.current.computer("Your computer")) has gone quiet. Retrying automatically.")
        case .hostUnresolvable(let host):
            return LinkHealth(
                level: .offline, age: age, detail: "`\(host)` is not resolving. Retrying automatically.",
                cause: cause(of: failure))
        case .unreachable:
            return LinkHealth(
                level: .offline, age: age,
                detail: "Can’t reach \(HostDevice.current.computer("your computer")). Retrying automatically.")
        case .blocked:
            return LinkHealth(
                level: .blocked, age: age,
                detail: "\(HostDevice.current.computer("Your computer")) has blocked this device. It reconnects when the computer allows it again.")
        case .differentVersion:
            return LinkHealth(
                level: .rejected, age: age, detail: DaemonConnection.differentVersion(named: computer),
                cause: .refused(.differentVersion))
        }
    }

    static func evaluate(
        phase: DaemonConnection.Phase,
        lastContactAt: Date?,
        dialFailure: DaemonConnection.DialFailure? = nil,
        refusal: ConnectionRefusal? = nil,
        isRedial: Bool = false,
        now: Date = Date(),
        computer: String? = nil
    ) -> LinkHealth {
        switch phase {
        case .idle:
            return LinkHealth(level: .offline, age: nil, detail: "Not paired with a computer.")
        case .connecting:
            // A redial is a retry of a failure the screen is already showing,
            // and blanking the banner for the second the dial takes was the
            // flicker: every attempt flashed the screen. The failure stays on
            // display until the handshake disproves it; only the launch dial —
            // no failure yet — reads as "connecting".
            if isRedial, let dialFailure {
                return redialing(after: dialFailure, lastContactAt: lastContactAt, now: now, computer: computer)
            }
            return LinkHealth(level: .connecting, age: nil, detail: "Opening the connection.")
        case .failed(let reason):
            return LinkHealth(level: .rejected, age: nil, detail: reason, cause: refusal.map { .refused($0) })
        case .waiting:
            // `supervise` records a failure before every wait.
            return redialing(
                after: dialFailure ?? .unreachable, lastContactAt: lastContactAt, now: now, computer: computer)
        case .connected:
            guard let lastContactAt else {
                return LinkHealth(
                    level: .connecting, age: nil, detail: "Connected; waiting for the first frame.")
            }
            let age = now.timeIntervalSince(lastContactAt)
            if age >= staleAfter {
                return LinkHealth(
                    level: .stale, age: age,
                    detail: "Connected, but \(HostDevice.current.computer("your computer")) has gone quiet.")
            }
            if age >= lagAfter {
                return LinkHealth(level: .lagging, age: age, detail: "Link lagging.")
            }
            return LinkHealth(level: .live, age: age, detail: "Live.")
        }
    }
}

/// What a screen says about a link that is not working: a short title a list can show whole, the whole sentence,
/// and the one thing to do, if any.
public struct LinkNotice: Sendable, Equatable {
    /// What a not-connected computer's row says beside its one action: its words, or none when they say what the
    /// action says ("Pair again" beside Pair Again, "Connect Tailscale" beside Open Tailscale), so the same instruction
    /// is never shown twice.
    public static func words(_ words: String, beside action: String?) -> String? {
        guard let action else { return words }
        let same =
            action.caseInsensitiveCompare(words) == .orderedSame
            || (words == connectTailscale && action == openTailscale)
        return same ? nil : words
    }

    /// The title of a link that is out of reach for want of Tailscale on this device.
    public static let connectTailscale = "Connect Tailscale"

    public enum Action: Sendable, Equatable {
        /// Ask now; the link is retried on its own as well.
        case retry
        /// Turn Tailscale on on this device.
        case tailscale
        /// Change the pairing: pair again, or correct the paired address.
        case settings
    }

    public let title: String
    public let sentence: String
    public let action: Action?

    /// The word of the action that opens the Tailscale app, in both apps.
    public static let openTailscale = "Open Tailscale"

    /// What the Mac does about a notice's action.
    public enum MacAction: Sendable, Equatable {
        case tryAgain, openTailscale, pairAgain
    }

    /// The Mac's one action for a notice: Tailscale is opened where this Mac has its app; without it, asking again is
    /// what is left.
    public static func macAction(_ action: Action?, tailscaleFound: Bool) -> MacAction? {
        switch action {
        case .retry: .tryAgain
        case .tailscale: tailscaleFound ? .openTailscale : .tryAgain
        case .settings: .pairAgain
        case nil: nil
        }
    }
}

// MARK: - Formatting

public enum Format {
    /// Compact ages, because every fact on screen carries one.
    ///
    /// A sub-second age is `0s`, never `0.0s`. The decimal was false precision
    /// on the one surface whose whole job is honest freshness — nothing in this
    /// app measures tenths, and a reader who sees `0.4s` is entitled to believe
    /// something did. `CCWaitClock` has always truncated to whole seconds; this
    /// is the same rule, applied at the source so every consumer inherits it.
    public static func age(_ interval: TimeInterval) -> String {
        let seconds = max(0, interval)
        if seconds < 1 { return "0s" }
        if seconds < 60 { return "\(Int(seconds))s" }
        if seconds < 3600 { return "\(Int(seconds / 60))m" }
        if seconds < 86400 { return "\(Int(seconds / 3600))h" }
        return "\(Int(seconds / 86400))d"
    }

    /// A time as a list gives it: its clock time on `now`'s day ("9:40 PM"), else its weekday ("Mon").
    public static func clock(_ date: Date, now: Date, calendar: Calendar = .current) -> String {
        let format = DateFormatter()
        format.calendar = calendar
        format.timeZone = calendar.timeZone
        format.locale = calendar.locale ?? Locale(identifier: "en_US")
        format.setLocalizedDateFormatFromTemplate(calendar.isDate(date, inSameDayAs: now) ? "h:mm a" : "EEE")
        return format.string(from: date)
    }

    public static func age(since date: Date?, now: Date = Date()) -> String {
        guard let date else { return "never" }
        return age(now.timeIntervalSince(date))
    }

    /// When something happened, as a sentence ends it: "4m ago", or "never" for
    /// what has not happened, which takes no "ago".
    public static func ago(since date: Date?, now: Date = Date()) -> String {
        guard let date else { return "never" }
        return "\(age(now.timeIntervalSince(date))) ago"
    }

    public static func duration(ms: Int) -> String {
        if ms < 1000 { return "\(ms)ms" }
        if ms < 60000 { return String(format: "%.1fs", Double(ms) / 1000) }
        return "\(ms / 60000)m \((ms % 60000) / 1000)s"
    }

    /// When something happened, out loud: "1 minute ago".
    public static func spokenAge(_ interval: TimeInterval) -> String {
        "\(spokenDuration(interval)) ago"
    }

    /// How long something has lasted, out loud: "1 minute". For a wait, which
    /// is still going — "waiting 1 minute ago" is not a sentence.
    ///
    /// VoiceOver reads "14s" as "fourteen ess"; spell it out for the label.
    public static func spokenDuration(_ interval: TimeInterval) -> String {
        let seconds = Int(max(0, interval))
        if seconds < 60 { return "\(seconds) second\(seconds == 1 ? "" : "s")" }
        if seconds < 3600 {
            let minutes = seconds / 60
            return "\(minutes) minute\(minutes == 1 ? "" : "s")"
        }
        let hours = seconds / 3600
        return "\(hours) hour\(hours == 1 ? "" : "s")"
    }
}
