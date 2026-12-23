import CodeConnectKit
import SwiftUI
import UIKit

/// Identifies a diff sheet presentation. A wrapper rather than a bare `String`
/// so `sheet(item:)` can be used without making every string in the app
/// `Identifiable`.
struct DiffRoute: Identifiable, Hashable {
    /// The run's key, never its tmux name — see `SessionRoute`.
    let key: String
    var id: String { key }
}

/// Reading an agent's diff on a phone, well enough to decide.
///
/// Unified only — side-by-side on a 390-point screen is two columns of nothing.
/// The things that make it readable are all deliberate:
///
///   * **Folded context.** Three lines each side of a change stay; the rest of a
///     long unchanged run collapses to one 44pt row. Nothing is hidden that was
///     not unchanged.
///   * **Wrapping as VS Code does it.** Long lines soft-wrap and each
///     continuation hangs at the line's own indent, with no number of its own,
///     so a wrapped line is never mistaken for two lines. The wrap is computed
///     from the monospaced advance width, so it breaks where the column ends.
///   * **A two-part change signal**: a `+` / `−` marker and a 12% tint across
///     the whole row.
///   * **Word-level highlighting.** Within a deletion/addition pair the changed
///     runs take a 22% ground, so a line where one argument moved says *which*.
///   * **Pinch to scale.** Type size is a preference, not a constant, and it is
///     remembered.
///   * **Full-bleed in landscape.** Turning the phone is what you do when a line
///     is too long; the padding gets out of the way when you do.
struct DiffSheet: View {
    let key: String

    @Environment(AppModel.self) private var model
    @Environment(Machines.self) private var machines
    @Environment(\.dismiss) private var dismiss

    /// When this presentation asked. The elapsed counter every wait owes the
    /// reader is measured from here, not from when the view rendered.
    @State private var askedAt: Date?
    /// The reader took the escape hatch at 20s. Distinguished from `.idle` so
    /// the screen does not silently start asking again.
    @State private var cancelled = false

    private var state: DiffState { model.diffState(for: key) }

    var body: some View {
        // `CCSheetChrome`, not a `NavigationStack`. The platform's toolbar glass
        // is wrong over this palette, and where the platform cannot be quieted
        // per-item the bar is hidden entirely rather than half-tamed.
        // Measured on iOS 26 — a `.plain` toolbar button still renders inside a
        // Liquid Glass capsule, and a self-drawn 36pt circle inside it is two
        // circles. There is nothing on this sheet that pushes, so the
        // navigation stack was buying nothing but the chrome we do not want.
        CCSheetChrome(
            // The name, not the key: a ULID in a title tells nobody anything,
            // and the fleet row it was opened from already distinguishes two
            // runs that share a name.
            //
            // The project, not an identifier — so it is prose, and set as
            // prose. It is also arbitrary text from a filesystem: a directory
            // may legitimately contain backticks or asterisks, and a title
            // rendered as markup would eat them.
            "Changes · \(model.conversation.runLabel(for: key).project)",
            onClose: { dismiss() },
            closeLabel: "Done",
            trailing: { DiffRefreshButton(isLoading: state.isLoading) { start() } }
        ) {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        #if DEBUG
            // `-cc.debug.lastCopied YES`: the last string the app copied, as an
            // element a UI test can read. The test runner may not read the
            // pasteboard itself; the app that wrote it may.
            .overlay(alignment: .bottomLeading) {
                if UserDefaults.standard.bool(forKey: "cc.debug.lastCopied") {
                    DebugLastCopied()
                }
            }
        #endif
        .task(id: model.branchGeneration(for: key)) {
            if case .idle = state, !cancelled { start() }
        }
        // A deep link at cold launch beats the socket: the sheet's `.task` fires
        // while the connection is still being made, `loadDiff` refuses, and the
        // screen dead-ends on a link state that stopped being true a second
        // later. Asking again the moment the link comes up is the difference
        // between a link that lands on the diff and one that lands on an
        // apology. Only the app's own link failure is retried — a refusal the
        // daemon actually made is not re-asked behind the reader's back.
        .onChange(of: model.daemonProfile.isConnected) { _, isConnected in
            guard isConnected, !cancelled else { return }
            if case .idle = state {
                start()
            } else if state.failedOnTheLink {
                start()
            }
        }
    }

    // MARK: States

    @ViewBuilder
    private var content: some View {
        if let sample = DiffDesignState.sample {
            DiffDocumentView(
                key: key, raw: sample.raw, diff: sample.parsed, fetchedAt: Date(),
                refresh: { start() })
        } else if let paused {
            pausedContent(paused)
        } else {
            liveContent
        }
    }

    /// The session's sandbox, while it is paused.
    private var paused: SandboxStanding? { machines.standing(session: key).flatMap { $0.offersResume ? $0 : nil } }

    /// A paused sandbox's changes: where the session is, what to do and Resume, over the diff last read, with its age.
    @ViewBuilder
    private func pausedContent(_ standing: SandboxStanding) -> some View {
        let notice = CCEmptyState(
            glyph: "info", title: standing.place ?? "", message: SandboxStateWords.resumeForChanges
        ) {
            ResumeControl(session: key, standing: standing, alignment: .center)
        }
        if case .loaded(let raw, let parsed, let fetchedAt) = model.displayedDiff(for: key) {
            VStack(spacing: 0) {
                notice.fixedSize(horizontal: false, vertical: true)
                DiffDocumentView(key: key, raw: raw, diff: parsed, fetchedAt: fetchedAt, refresh: { start() })
            }
        } else {
            notice
        }
    }

    @ViewBuilder
    private var liveContent: some View {
        switch state {
        case .idle where cancelled:
            // "Stopped asking", not "stopped waiting": `waiting` is a decision
            // state elsewhere in the product — the Deck's, the fleet's — and one
            // word per state means this screen does not borrow it for a network
            // wait. It also matches the label the notice above it used.
            CCEmptyState(
                glyph: "stop-circle",
                title: "Stopped asking",
                message: "Your computer never answered, so nothing was rendered. Nothing was changed.",
                actionTitle: ChangesWords.checkAgain,
                action: { start() })
        case .idle, .loading:
            if model.daemonProfile.isConnected || state.isLoading {
                loading
            } else {
                notConnected
            }
        // Who said it decides which screen this is. A string the app wrote
        // about its own link is never shown under a caption promising the
        // daemon's words: the daemon's own words are quoted verbatim and
        // nothing else is ever passed off as them. The branch that rule needs
        // has existed all along.
        case .failed(.app(let reason)):
            if model.daemonProfile.isConnected {
                unanswered(reason)
            } else {
                notConnected
            }
        case .failed(.daemon(let reason)):
            failed(reason)
        case .loaded(let raw, let parsed, let fetchedAt):
            DiffDocumentView(
                key: key, raw: raw, diff: parsed, fetchedAt: fetchedAt,
                refresh: { start() })
        }
    }

    /// Not a bare `ProgressView`. A skeleton with the shape of the thing being
    /// waited for, a sentence, and a counter that ticks.
    private var loading: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: CC.space.md) {
                if let caveat = model.daemonProfile.diffCaveat {
                    // Verbatim. It is the daemon's own admission that it never
                    // advertised this, and paraphrasing it would soften a fact.
                    CCBanner("Asking anyway", message: caveat, tone: .info)
                }

                DiffSkeleton()

                CCWaitingNotice(
                    elapsed: elapsed,
                    label: ChangesWords.reading,
                    lateLabel: ChangesWords.stillReading,
                    lateAfter: 8,
                    actionTitle: "Cancel",
                    action: cancelAction)
            }
            .padding(CC.space.md)
        }
    }

    private var notConnected: some View {
        CCEmptyState(
            glyph: "plugs",
            title: "Not connected",
            message: "Not connected. Your computer can’t be asked for the changes.",
            tone: .warning,
            actionTitle: ChangesWords.checkAgain,
            action: { start() }
        ) {
            // The link's own account of itself, so the reader does not have to
            // leave the screen to learn why.
            //
            // `footnote`, not `monoSmall`: `LinkHealth.detail` is English —
            // "Connected, but your computer has gone quiet." — and prose is
            // never monospace.
            Text(model.linkHealth.detail)
                .ccType(CC.type.footnote)
                .foregroundStyle(CC.text.tertiary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// The daemon answered, and what it said was a refusal. **Only reachable
    /// from `.failed(.daemon)`** — the caption below is a promise about the
    /// provenance of the block under it, and the type system now keeps it.
    private func failed(_ reason: String) -> some View {
        ScrollView {
            CCEmptyState(
                glyph: "warning-octagon",
                title: ChangesWords.couldNotRead,
                message: ChangesWords.itsReason,
                tone: .danger,
                actionTitle: ChangesWords.checkAgain,
                action: { start() }
            ) {
                // Verbatim, monospace, selectable, never truncated, never
                // paraphrased.
                CCMonoBlock(reason, tone: .neutral, wraps: true)
                    .padding(.top, CC.space.xs)
            }
            .padding(.horizontal, CC.space.md)
        }
    }

    /// The link was up, but the app has no diff to show.
    ///
    /// Not `failed(_:)`: there is no daemon sentence to quote, so the screen
    /// says who is speaking and states what it actually observed. Not
    /// `notConnected` either, which would claim a link problem the app has no
    /// evidence for. `footnote` rather than `CCMonoBlock` for the same reason
    /// the `notConnected` branch uses it — this is the app's English, and prose
    /// is never monospace.
    private func unanswered(_ reason: String) -> some View {
        ScrollView {
            CCEmptyState(
                glyph: "question",
                title: "No answer from your computer",
                message:
                    "The link is up, but no diff came back. This is the app’s own account of what it saw.",
                tone: .warning,
                actionTitle: ChangesWords.checkAgain,
                action: { start() }
            ) {
                Text(reason)
                    .ccType(CC.type.footnote)
                    .foregroundStyle(CC.text.tertiary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, CC.space.xs)
            }
            .padding(.horizontal, CC.space.md)
        }
    }

    private var elapsed: TimeInterval {
        guard let askedAt else { return 0 }
        return max(0, model.now.timeIntervalSince(askedAt))
    }

    /// No spinner without an escape. The way out appears at 20s, not
    /// before — an escape hatch offered immediately reads as an expectation of
    /// failure.
    private var cancelAction: (() -> Void)? {
        guard elapsed >= 20 else { return nil }
        return {
            cancelled = true
            model.clearDiff(key: key)
        }
    }

    private func start() {
        cancelled = false
        askedAt = Date()
        model.loadDiff(key: key)
    }
}

// MARK: - Design inspection seam

#if DEBUG
    /// Reads the pasteboard on every change of it, for `-cc.debug.lastCopied`.
    private struct DebugLastCopied: View {
        @State private var copied = UIPasteboard.general.string ?? ""

        var body: some View {
            Text(verbatim: copied)
                .font(.caption2)
                .opacity(0.01)
                .accessibilityIdentifier("debug-last-copied")
                .accessibilityLabel(copied)
                .onReceive(NotificationCenter.default.publisher(for: UIPasteboard.changedNotification)) { _ in
                    copied = UIPasteboard.general.string ?? ""
                }
        }
    }
#endif

/// A diff, for looking at.
///
/// The grid is the craft centre of the app and it is the one surface that cannot
/// be put on screen on demand: it needs a daemon, a session, a readable
/// worktree and uncommitted changes, all at once. Without this, the markers,
/// the row tint, the word-level highlight, the fold row and the hanging wrap ship
/// having been read but never seen.
///
/// `#if DEBUG` and driven from the launch command line, exactly like the
/// `-CC_FIXTURE` seam the app already ships: none of it exists in a release
/// build.
///
///     xcrun simctl launch <udid> com.codeconnect.remote -cc.debug.diff sample
///     xcrun simctl launch <udid> com.codeconnect.remote -cc.debug.diff truncated
enum DiffDesignState {
    static var sample: (raw: SessionDiff, parsed: UnifiedDiff)? {
        #if DEBUG
            switch UserDefaults.standard.string(forKey: "cc.debug.diff") {
            case "sample":
                let raw = SessionDiff(
                    sessionID: "sample", unified: unified, truncated: false,
                    capturedAt: ISO8601DateFormatter().string(from: Date()), note: nil)
                return (raw, UnifiedDiff.parse(unified))
            case "truncated":
                let text = oversized
                let raw = SessionDiff(
                    sessionID: "sample", unified: text, truncated: true,
                    capturedAt: ISO8601DateFormatter().string(from: Date()), note: nil)
                return (raw, UnifiedDiff.parse(text))
            default:
                return nil
            }
        #else
            return nil
        #endif
    }

    #if DEBUG
        /// Deliberately shaped to exercise every part of the grid at once: a
        /// deletion/addition pair that differs by one token (word-level
        /// highlight), a run of context long enough to fold, a line wider than
        /// the column count (a hanging continuation), a second file so the chip
        /// row and the sticky file header have something to do, and a Makefile
        /// whose recipe lines are tab-indented.
        private static let unified = """
            diff --git a/ios/CodeConnect/Net/Sender.swift b/ios/CodeConnect/Net/Sender.swift
            --- a/ios/CodeConnect/Net/Sender.swift
            +++ b/ios/CodeConnect/Net/Sender.swift
            @@ -12,16 +12,18 @@ func send(_ text: String) async throws
                 let payload = encode(text)
                 var attempt = 0
            -    try await transport.write(payload)
            +    while attempt < maxAttempts {
            +        try await transport.write(payload, deadline: .now() + .seconds(5))
            +        attempt += 1
            +    }
                 return
                 // eight lines of context follow so the fold row has something to fold
                 let a = 1
                 let b = 2
                 let c = 3
                 let d = 4
                 let e = 5
                 let f = 6
                 let g = 7
            -    logger.debug("sent \\(payload.count) bytes to \\(transport.endpoint.description) after \\(attempt) attempts")
            +    logger.info("sent \\(payload.count) bytes to \\(transport.endpoint.description) after \\(attempt) attempts")
                 }
            diff --git a/ios/CodeConnect/Views/FleetView.swift b/ios/CodeConnect/Views/FleetView.swift
            --- a/ios/CodeConnect/Views/FleetView.swift
            +++ b/ios/CodeConnect/Views/FleetView.swift
            @@ -40,7 +40,7 @@ struct FleetView: View
                 var body: some View {
            -        List(rows) { row in
            +        ScrollView { LazyVStack(spacing: 0) { rows } }
                     }
            diff --git a/Makefile b/Makefile
            --- a/Makefile
            +++ b/Makefile
            @@ -3,3 +3,3 @@ build:
             test:
            -\tswift test
            +\tswift test --parallel
             \t@echo done
            """

        /// **The state that shipped as a blank black rectangle.**
        ///
        /// A capture the daemon cut at its 512KB cap, holding one hunk far
        /// longer than the grid draws in a pass — so it exercises the
        /// truncation banner, the per-hunk marker, the `Draw more` control and
        /// the terminal `Truncated at 512KB` gap in one launch, without a
        /// 1.5MB worktree and a live Mac. This state was reached exactly once
        /// by building a real one; a state that expensive to reach is a state
        /// nobody ever looks at.
        private static var oversized: String {
            let count = DiffDocumentView.hunkRowBudget * 2 + 100
            var lines = [
                "diff --git a/ios/CodeConnect/Model/Generated.swift"
                    + " b/ios/CodeConnect/Model/Generated.swift",
                "--- a/ios/CodeConnect/Model/Generated.swift",
                "+++ b/ios/CodeConnect/Model/Generated.swift",
                "@@ -1,\(count + 2) +1,\(count + 2) @@ func generated()",
                " import Foundation",
                " ",
            ]
            for index in 0..<(count / 2) {
                lines.append("-    let value_\(index) = compute(index: \(index), scale: \(index % 17))")
                lines.append(
                    "+    let value_\(index) = recompute(index: \(index), factor: \(index % 17))")
            }
            lines.append("Diff truncated by CodeConnect")
            return lines.joined(separator: "\n")
        }
    #endif
}

// MARK: - Skeleton

/// The shape of a diff that has not arrived: a stamp bar, three chip bars, then
/// mono-width bars with their `+` / `−` markers already drawn.
///
/// The markers are the point. A block of grey bars could be anything; a block of
/// grey bars with a column of `+` and `−` down the left is unmistakably a diff,
/// so the wait is spent looking at the right place.
private struct DiffSkeleton: View {
    /// Varied, not random: a skeleton that reshuffles on every render reads as
    /// content arriving and then leaving again.
    private static let widths: [CGFloat] = [220, 150, 260, 190, 120, 240, 170, 200, 130, 210]
    private static let markers = ["+", "+", " ", "−", "+", " ", " ", "−", "+", " "]

    var body: some View {
        VStack(alignment: .leading, spacing: CC.space.md) {
            CCSkeleton(width: 180, height: 20, relativeTo: .body)

            HStack(spacing: CC.space.xs) {
                CCSkeleton(width: 96, height: 32, radius: CC.radius.pill, relativeTo: .footnote)
                CCSkeleton(width: 110, height: 32, radius: CC.radius.pill, relativeTo: .footnote)
                CCSkeleton(width: 84, height: 32, radius: CC.radius.pill, relativeTo: .footnote)
            }

            VStack(alignment: .leading, spacing: CC.space.xs) {
                ForEach(Array(Self.widths.enumerated()), id: \.offset) { index, width in
                    HStack(spacing: CC.space.sm) {
                        Text(Self.markers[index])
                            .ccType(CC.type.mono)
                            .foregroundStyle(CC.text.disabled)
                            .frame(width: CC.space.sm, alignment: .center)
                        CCSkeleton(width: width, height: 12, radius: CC.radius.sm, relativeTo: .caption)
                    }
                }
            }
            .padding(CC.space.sm)
            .frame(maxWidth: .infinity, alignment: .leading)
            .ccSurface(.surface, radius: CC.radius.md)
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Document

/// **The refresh control, clocked by itself.**
///
/// The sheet's pill (`ccSheetButton`), drawn by us rather than by the
/// platform's toolbar: fixed at 36pt, with the glyph stopping at `xxxLarge` so
/// it never outgrows it.
///
/// **It is a view rather than a `@ViewBuilder` property because of where it is
/// evaluated.** `CCSheetChrome` holds `trailing` as an escaping closure and
/// calls it from *its* body, so a `model.linkHealth` read inside that closure
/// became `CCSheetChrome`'s dependency — and `CCSheetChrome` also calls
/// `content()`, which is the whole diff. One toolbar button asking whether the
/// link can carry a refresh therefore rebuilt every hunk on the sheet once a
/// second: measured on the fixture diff, sitting untouched, **1.09 document
/// bodies per second**. Constructing this view reads nothing; the read happens
/// in its own body, where it costs one glyph.
///
/// The control still disables itself the moment the link cannot carry the
/// request, and still states the reason. That is the point of it.
private struct DiffRefreshButton: View {
    let isLoading: Bool
    let refresh: () -> Void

    @Environment(AppModel.self) private var model

    var body: some View {
        Button(action: refresh) {
            CCIcon("arrow-clockwise", size: CC.size.icon, weight: .semibold, relativeTo: .footnote)
                .foregroundStyle(isLoading ? CC.text.disabled : CC.text.primary)
                .ccSheetButton()
        }
        .buttonStyle(.plain)
        .ccSheetButtonSizing()
        .disabled(isLoading || blockedReason != nil)
        .accessibilityLabel(ChangesWords.checkAgain)
        // The visible reason for this control lives in the content beneath it —
        // the ticking wait notice while it is loading, the link's own account of
        // itself when the link is what stopped it. A header row has nowhere to
        // draw a sentence, so the sentence is drawn where there is room for it.
        .accessibilityHint(blockedReason ?? "")
    }

    // `actionsBlockedReason`, not `linkHealth.disabledReason`: the sample
    // fleet preloads this very diff so its controls are not dead ends, and
    // the link's sentence beside a diff the sample itself served would be
    // two accounts of the same absence on one screen.
    private var blockedReason: String? { model.actionsBlockedReason }
}

/// **The capture's age, clocked by itself**: the `3s ago` that ends
/// `+6 −3 · 2 files · 3s ago`.
///
/// The age is the difference between reading a diff and reading a *capture
/// of* one, so it has to stay true, and it turns `danger` on a stale link,
/// which is `linkHealth`, which is derived from `AppModel.now`. Read from
/// `DiffDocumentView.body`, that put a one-second heartbeat under the whole
/// document: measured on the sample diff, sitting untouched, **1.11 document
/// bodies per second**, each of which re-walks every hunk the sheet is drawing.
///
/// One `Text` ticks now, and the diff behind it does not.
private struct DiffProvenanceLine: View {
    let capturedAt: Date

    @Environment(AppModel.self) private var model

    var body: some View {
        Text(ChangesWords.checked(since: capturedAt, now: model.now))
            // The age turns `danger` on a stale link: the capture is
            // still true, but nothing newer is coming.
            .foregroundStyle(
                model.linkHealth.level == .stale ? CC.color.danger : CC.text.tertiary)
            .accessibilityLabel(DiffDocumentView.ageLabel(captured: capturedAge))
    }

    private var capturedAge: String { Format.age(since: capturedAt, now: model.now) }
}

struct DiffDocumentView: View {
    let key: String
    let raw: SessionDiff
    let diff: UnifiedDiff
    let fetchedAt: Date
    var refresh: () -> Void = {}

    @Environment(AppModel.self) private var model
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.dynamicTypeSize) private var typeSize

    @State private var expanded: Set<String> = []
    @State private var pinchBase: Double?
    @State private var pinchBadgeUntil: Date?
    @State private var scrollTarget: String?
    @State private var comment: DiffCommentTarget?
    /// Word-level highlight ranges, keyed by line id. Computed once per document
    /// rather than per render: it is a character-level LCS per changed pair, and
    /// re-running it on every scroll tick is how a diff starts to stutter.
    @State private var wordRanges: [Int: [Range<Int>]] = [:]
    /// Rows a hunk has been granted beyond `hunkRowBudget`, because the reader
    /// asked for them. Keyed by hunk id; absent means the standing budget.
    @State private var hunkRows: [String: Int] = [:]

    /// **How many rows one hunk draws before it stops and says so.**
    ///
    /// A `LazyVStack` is lazy in its own elements and in nothing else, and this
    /// screen used to hand it *one element per file* whose body contained every
    /// hunk and every line. So on a real 512KB capture — 6,935 lines in a single
    /// hunk — SwiftUI had to build and lay out all 6,935 rows, inserting a
    /// `CALayer` for each, before it could present its first frame. Measured
    /// against a live daemon that answered `truncated=true` in 124ms: the sheet
    /// drew its chrome and then **99.8% pure `#000000` for 56 seconds and
    /// counting** — no stamp, no truncation banner, no chips, no rows. A CPU
    /// sample had the main thread 100% inside
    /// `CA::Layer::insert_sublayer` under `DiffDocumentView.hunkView`. The
    /// reader of a large change saw an empty surface and could only conclude
    /// there was nothing to review.
    ///
    /// Two things fix it and both are needed: the document now gives the lazy
    /// stack **one element per hunk**, and a hunk draws at most this many rows.
    /// 400 is well past a screenful at every type size, renders in one frame,
    /// and the rest is one tap away at the point it was cut — where the marker
    /// says exactly how many lines are waiting.
    ///
    /// `nonisolated` because it is a constant and belongs to no actor: the view
    /// is `@MainActor` by its `View` conformance, and the debug seam that builds
    /// a document large enough to trip it is not.
    ///
    /// `-cc.debug.diffRows <n>` lowers it in debug builds, and only there. A
    /// test that has to drag through 400 rows to reach the marker is a test
    /// nobody runs; with the seam the whole held-back path — banner, marker,
    /// `Draw more` — is three seconds and no daemon.
    nonisolated static let hunkRowBudget: Int = {
        #if DEBUG
            let override = UserDefaults.standard.integer(forKey: "cc.debug.diffRows")
            if override > 0 { return override }
        #endif
        return 400
    }()

    /// Landscape on a phone: give the text the whole width. Full-bleed is the
    /// point.
    private var isLandscape: Bool { verticalSizeClass == .compact }
    private var horizontalPadding: CGFloat { isLandscape ? CC.space.xxs : CC.space.md }

    var body: some View {
        // One measurement for the whole document. The wrap column count is
        // derived from it and handed down, so the text and its continuations
        // can never be computed from two different widths.
        GeometryReader { proxy in
            let metrics = CCDiffMetrics(
                fontSize: model.settings.diffFontSize * CCDiffMetrics.typeScale(for: typeSize),
                availableWidth: proxy.size.width - horizontalPadding * 2,
                gutter: CCDiffMetrics.gutter(for: typeSize))
            // Counted, not collected: one allocation-free walk of the document's
            // segments so the stamp can state what the grid is holding back
            // without building a plan for a hunk that is not on screen.
            let coverage = coverage()

            VStack(spacing: 0) {
                // No stamp on an empty diff: `+0 −0 0 files` is a row of
                // zeroes standing in for information, and the empty state
                // below already carries the capture time. Measured on a live
                // daemon — it rendered the age line twice.
                if !diff.isEmpty {
                    stampBand(coverage, within: proxy.size.height)
                    CCHairline()
                }
                if !diff.files.isEmpty, !isLandscape {
                    fileChips(maxWidth: proxy.size.width - 2 * CC.space.md)
                }
                document(metrics: metrics)
            }
            .overlay(alignment: .topTrailing) { pinchBadge }
        }
        .gesture(pinch)
        // Off the main actor, and only over the lines the grid is drawing.
        // A character-level LCS on every changed pair of a 512KB capture is
        // seconds of work; run where it used to run it froze the surface it was
        // decorating, and computed for rows nobody can see it is seconds spent
        // on nothing. Keyed on what can change the answer rather than on the
        // document itself, so a 500KB structure is not deep-compared once a
        // second by the age line ticking above it.
        .task(id: HighlightKey(fetchedAt: fetchedAt, rows: hunkRows, expanded: expanded)) {
            let document = diff
            let limits = highlightLimits()
            let computed = await Task.detached(priority: .userInitiated) {
                Self.highlights(for: document, limits: limits)
            }.value
            guard !Task.isCancelled else { return }
            wordRanges = computed
        }
        .sheet(item: $comment) { target in
            DiffCommentSheet(key: key, target: target)
                .environment(model.conversation)
        }
    }

    // MARK: What the grid draws

    /// What one hunk draws at its current budget, and what it is holding back.
    struct HunkPlan {
        /// The segments to render, the last of them possibly cut short.
        var segments: [UnifiedDiff.Segment] = []
        /// Lines represented on screen — a collapsed fold represents all of its
        /// own, because the fold row states its count and opens on a tap.
        var drawn = 0
        /// Lines in the hunk, drawn or not.
        var total = 0

        var heldBack: Int { max(0, total - drawn) }
        var isPartial: Bool { heldBack > 0 }
    }

    /// The document's totals, from the same rule the hunks draw by.
    struct Coverage {
        var drawn = 0
        var total = 0

        var heldBack: Int { max(0, total - drawn) }
        var isPartial: Bool { heldBack > 0 }
    }

    /// **The single rule for what a hunk draws**, in both of the forms the
    /// screen needs it.
    ///
    /// `collecting: false` runs the identical walk without building the segment
    /// array, which is what lets the stamp ask every hunk in the document what
    /// it is holding back on every pass while the plans themselves are built
    /// only for the hunks the lazy stack actually materialises.
    private func plan(
        file: UnifiedDiff.FileDiff, hunk: UnifiedDiff.Hunk, collecting: Bool = true
    ) -> HunkPlan {
        let budget = hunkRows[hunk.id] ?? Self.hunkRowBudget
        var plan = HunkPlan()
        var rows = 0
        for segment in hunk.segments {
            plan.total += segment.lines.count
            guard rows < budget else { continue }

            let isCollapsed =
                segment.isFolded && !expanded.contains(foldID(file: file, hunk: hunk, segment: segment))
            if isCollapsed {
                // One row, whatever it holds.
                if collecting { plan.segments.append(segment) }
                rows += 1
                plan.drawn += segment.lines.count
                continue
            }

            let room = budget - rows
            if segment.lines.count <= room {
                if collecting { plan.segments.append(segment) }
                rows += segment.lines.count
                plan.drawn += segment.lines.count
            } else {
                if collecting { plan.segments.append(Self.prefix(segment, room)) }
                rows += room
                plan.drawn += room
            }
        }
        return plan
    }

    private func coverage() -> Coverage {
        var coverage = Coverage()
        for file in diff.files {
            for hunk in file.hunks {
                let plan = plan(file: file, hunk: hunk, collecting: false)
                coverage.drawn += plan.drawn
                coverage.total += plan.total
            }
        }
        return coverage
    }

    /// How far into each hunk the word-level highlighter needs to look.
    private func highlightLimits() -> [String: Int] {
        var limits: [String: Int] = [:]
        for file in diff.files {
            for hunk in file.hunks {
                limits[hunk.id] = plan(file: file, hunk: hunk, collecting: false).drawn
            }
        }
        return limits
    }

    private func foldID(
        file: UnifiedDiff.FileDiff, hunk: UnifiedDiff.Hunk, segment: UnifiedDiff.Segment
    ) -> String {
        "\(file.id)#\(hunk.id)#\(segment.id)"
    }

    private static func prefix(_ segment: UnifiedDiff.Segment, _ count: Int)
        -> UnifiedDiff.Segment
    {
        switch segment {
        case .shown(let id, let lines): return .shown(id: id, lines: Array(lines.prefix(count)))
        case .folded(let id, let lines): return .folded(id: id, lines: Array(lines.prefix(count)))
        }
    }

    /// The reader asked for more of one hunk, so it gets another budget's worth.
    private func grow(_ hunk: UnifiedDiff.Hunk) {
        let current = hunkRows[hunk.id] ?? Self.hunkRowBudget
        withAnimation(CC.motion.small) {
            hunkRows[hunk.id] = current + Self.hunkRowBudget
        }
    }

    /// What can change the highlight answer. Not the document — deep-comparing
    /// half a megabyte of parsed diff once a second is what the age line above
    /// it would otherwise cost.
    private struct HighlightKey: Equatable {
        let fetchedAt: Date
        let rows: [String: Int]
        let expanded: Set<String>
    }

    // MARK: Stamp

    /// `+142 −38 · 4 files · 8s ago`, with the truncation banner and the
    /// daemon's note when there is one.
    ///
    /// The age is not decoration: it is the whole difference between reading a
    /// diff and reading *a capture of* a diff, and it ticks.
    /// The stamp is fixed above the document, so at accessibility sizes it is
    /// capable of taking the whole screen and leaving the diff nowhere to be.
    ///
    /// Found by rendering the live 512KB capture at AX5: stamp plus truncation
    /// banner filled the viewport, the document's scroll view was pushed
    /// entirely below the fold, and dragging did nothing because every drag
    /// landed in the fixed band. The reader could not reach a single line of the
    /// diff they had opened. Bounded to 45% with its own scroll — the same
    /// accommodation the compose bar and the Deck's action bar make at these
    /// sizes — the band keeps every word and the grid keeps a majority of the
    /// screen.
    /// **And the banner goes first inside it.** Bounding the band puts whatever
    /// is last below its fold, and what is last is the sentence saying this is
    /// not the whole diff — the one thing on the band that has to be loud. The
    /// counts it displaces are restated by the file chip and the file header a
    /// few points below; the truncation is stated nowhere else.
    /// **`ccScrollCap`, not `.frame(maxHeight:)`** — and the difference is 138pt
    /// of black.
    ///
    /// This shipped as a hand-rolled `ScrollView` with `maxHeight: height * 0.45`,
    /// which is precisely the mistake the kit's modifier exists to prevent: *a
    /// `ScrollView` takes every point it is offered*, so the band claimed 45% of
    /// the sheet whether or not it had anything to put there. Measured at AX5 on
    /// a two-file diff: **253.33pt of band around 115pt of content**, on a screen
    /// already carrying ~570pt of chrome before the first line of code.
    /// `ccScrollCap` measures the content and takes only what it needs;
    /// past the cap it gives the room back and scrolls, with the indicator that
    /// says so.
    @ViewBuilder
    private func stampBand(_ coverage: Coverage, within height: CGFloat) -> some View {
        if typeSize.isAccessibilitySize, height > 0 {
            stamp(coverage, bannerFirst: true)
                // **A third, not the 45% used elsewhere.** That figure is the
                // ceiling for a block where the *decision is made* — the Deck's
                // action bar argues its way down to a sixth on the same
                // reasoning. This band is provenance standing above the thing
                // the reader opened the sheet for, and on a truncated capture
                // its content genuinely exceeds any cap, so the number decides
                // how much code is left. A third still opens on `TRUNCATED` and
                // the first lines of the sentence, which is the part that has to
                // be loud; the rest scrolls.
                .ccScrollCap(1.0 / 3.0)
                // The sheet's own bounds, from the document's `GeometryReader`.
                // Measured outside the thing it bounds, which is the rule — see
                // `ccScrollCap`'s note.
                .ccViewport(height: height)
                .background(CC.color.surface)
        } else {
            stamp(coverage, bannerFirst: false)
        }
    }

    private func stamp(_ coverage: Coverage, bannerFirst: Bool) -> some View {
        VStack(alignment: .leading, spacing: CC.space.xxs) {
            if bannerFirst {
                CCBannerSlot([partialityBanner(coverage)])
                    .padding(.bottom, partialityBanner(coverage) == nil ? 0 : CC.space.xs)
            }

            counts

            // The daemon's own note, verbatim, when it had one and there is a
            // diff for it to qualify. With no files it *is* the content and the
            // empty state renders it instead.
            if let note = raw.note, !diff.files.isEmpty {
                Text(note)
                    .ccType(CC.type.footnote)
                    .foregroundStyle(CC.text.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // A partial diff shown without a loud statement is a lie about state.
            // One banner, ever — and when both things are true it carries both,
            // rather than letting a ladder drop one of them.
            if !bannerFirst {
                CCBannerSlot([partialityBanner(coverage)])
                    .padding(.top, partialityBanner(coverage) == nil ? 0 : CC.space.xs)
            }
        }
        .padding(.horizontal, CC.space.md)
        .padding(.vertical, CC.space.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(CC.color.surface)
        .accessibilityElement(children: .contain)
    }

    /// `+142 −38 · 4 files · 8s ago`: the size of the change and how old the
    /// capture is, on one line. The command is `git diff HEAD` on every diff
    /// this product draws, so the line does not restate it.
    ///
    /// Where that line does not fit (a large diff at `xxxLarge`, or any diff at
    /// accessibility sizes, in `monoSmall`) the age takes the next line and the
    /// counts **wrap** at the interpuncts rather than clipping: clipped, a
    /// stamp once drew `+2,… −2,… 1 fi…`, numbers the app has counted exactly
    /// shown as ellipses.
    private var counts: some View {
        let files = ChangesWords.files(diff.files.count)
        // Read as "+6 −3 · 2 files, Captured on the computer 3s ago": the
        // separator before the age is drawn, not spoken.
        let spokenSize = "+\(diff.additions) −\(diff.deletions) · \(files)"
        func size(endingInSeparator: Bool) -> some View {
            (Text("+\(diff.additions)").foregroundStyle(CC.color.success)
                + Text(" −\(diff.deletions)").foregroundStyle(CC.color.danger)
                + Text(" · \(files)\(endingInSeparator ? " ·" : "")")
                .foregroundStyle(CC.text.secondary))
                .accessibilityLabel(spokenSize)
        }
        let age = DiffProvenanceLine(capturedAt: raw.capturedDate ?? fetchedAt)
        let stacked = VStack(alignment: .leading, spacing: 0) {
            size(endingInSeparator: false)
            age
        }
        return Group {
            if typeSize.isAccessibilitySize {
                stacked.ccType(CC.type.monoSmall)
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: 0) {
                        size(endingInSeparator: true)
                        Text(verbatim: " ").accessibilityHidden(true)
                        age
                    }
                    .ccFade()
                    stacked
                }
                .ccType(CC.type.mono)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    /// The one sentence at the top that says the reader is not looking at all
    /// of it — for either of the two independent reasons that can be true, or
    /// both at once.
    ///
    /// **They are different facts and the banner never conflates them.** The
    /// daemon's cap means bytes that do not exist on this phone; the grid's
    /// budget means lines that arrived and are one tap from being drawn. The
    /// first is a warning, the second is not; both are stated, because a reader
    /// who scrolls no further than the stamp still has to know.
    /// **Short, because this banner is read at AX5 too.** Found by rendering:
    /// the first draft explained the mechanism — "a hunk holding lines back says
    /// so at its end and draws more when you ask" — which at AX5 is fifteen
    /// lines and the entire viewport, on a screen already measured at ~570pt of
    /// chrome before the first line of code. The marker states the
    /// mechanism where the mechanism is; up here, two facts and no lesson.
    private func partialityBanner(_ coverage: Coverage) -> CCBannerItem? {
        let cut = "Cut short by your computer. This is not the whole diff."
        let drawn = "\(coverage.drawn.formatted()) of \(coverage.total.formatted()) lines drawn."

        switch (raw.truncated, coverage.isPartial) {
        case (false, false):
            return nil
        case (true, false):
            return CCBannerItem(
                .truncated, title: "Truncated", message: cut, tone: .warning, icon: "scissors")
        case (true, true):
            return CCBannerItem(
                .truncated, title: "Truncated", message: "\(cut) \(drawn)",
                tone: .warning, icon: "scissors")
        case (false, true):
            return CCBannerItem(
                .truncated, title: "Not all of it is drawn",
                message: "\(drawn) Each hunk says what it is holding back.",
                tone: .info, icon: "arrows-in-line-vertical")
        }
    }

    static func ageLabel(captured age: String) -> String {
        "Captured on the computer \(age) ago"
    }

    /// The empty state's age: `Checked 3s ago`, centred under the message,
    /// never `danger`. It reads the clock directly and keeps ticking, which is
    /// correct here: there is no document behind it to pay for the second.
    private var ageLine: String {
        "Checked \(Format.ago(since: raw.capturedDate ?? fetchedAt, now: model.now))"
    }

    // MARK: File chips

    private func fileChips(maxWidth: CGFloat) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            // **Not `LazyHStack`.** Found by rendering: a lazy stack claims the
            // whole height it is offered rather than its content's, so the chip
            // row went from a 68pt band to ~190pt of `bg` with one pill floating
            // in the middle of it. The chips are cheap and bounded by the file
            // count of a 512KB capture; the height is not negotiable.
            HStack(spacing: CC.space.xs) {
                ForEach(diff.files) { file in
                    CCDiffFileChip(file: file, maxWidth: maxWidth) {
                        scrollTarget = file.id
                    }
                }
            }
            .padding(.horizontal, CC.space.md)
            .padding(.bottom, CC.space.sm)
            .padding(.top, CC.space.sm)
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        // The right edge fades rather than being guillotined, so a chip row that
        // runs off the screen says so.
        .mask {
            LinearGradient(
                stops: [
                    .init(color: .black, location: 0),
                    .init(color: .black, location: 0.94),
                    .init(color: .black.opacity(0), location: 1),
                ],
                startPoint: .leading, endPoint: .trailing)
        }
        .background(CC.color.surface)
        .overlay(alignment: .bottom) { CCHairline() }
    }

    // MARK: Document body

    @ViewBuilder
    private func document(metrics: CCDiffMetrics) -> some View {
        if diff.isEmpty {
            emptyTree
        } else {
            ScrollViewReader { scroller in
                ScrollView {
                    // The file headers pin. Only one level of a `LazyVStack`
                    // can, and this is the one worth having: on a four-file
                    // diff, "which file am I in" outlives "which hunk".
                    //
                    // **Each hunk is its own element of the stack.** The
                    // sections' contents used to be one `VStack` per file, which
                    // is one element — so the stack was lazy in the files and in
                    // nothing below them, and a single-file capture had to
                    // materialise every row before the sheet could draw a pixel.
                    // Handing the `ForEach`s straight to the `Section` is what
                    // makes the laziness reach the rows.
                    LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                        ForEach(diff.files) { file in
                            Section {
                                // Full-bleed headers, inset bodies: a header
                                // that shares the body's inset lets content
                                // slide past it in the margins. 12 under the
                                // header, 8 between, 16 before the next header —
                                // the rhythm the single `VStack` used to own.
                                ForEach(Array(file.notes.enumerated()), id: \.offset) {
                                    index, note in
                                    fileNote(note, metrics: metrics)
                                        .padding(.horizontal, horizontalPadding)
                                        .padding(.top, index == 0 ? CC.space.sm : CC.space.xs)
                                }
                                ForEach(Array(file.hunks.enumerated()), id: \.element.id) {
                                    index, hunk in
                                    hunkView(file: file, hunk: hunk, metrics: metrics)
                                        .padding(.horizontal, horizontalPadding)
                                        .padding(
                                            .top,
                                            index == 0 && file.notes.isEmpty
                                                ? CC.space.sm : CC.space.xs)
                                }
                                Color.clear.frame(height: CC.space.md)
                            } header: {
                                CCDiffFileHeader(file: file)
                                    .id(file.id)
                            }
                        }
                        extraLines(title: "Before the first file", lines: diff.preamble, metrics: metrics)
                        extraLines(title: "Also reported", lines: diff.trailing, metrics: metrics)
                        if raw.truncated {
                            // A reader who scrolls to the end learns it there
                            // too, not only from the banner they scrolled past.
                            CCGapMarker(label: "Cut short by your computer")
                                .padding(.horizontal, CC.space.md)
                        }
                        Color.clear.frame(height: CC.space.xl)
                    }
                }
                .onChange(of: scrollTarget) { _, target in
                    guard let target else { return }
                    withAnimation(CC.motion.medium) { scroller.scrollTo(target, anchor: .top) }
                    scrollTarget = nil
                }
            }
        }
    }

    /// An empty diff means a clean tree *or* a directory that was never a git
    /// repository *or* one the daemon could not read. Only the daemon's note
    /// tells those apart, so when there is one it is shown verbatim **and the
    /// title stops claiming anything**.
    ///
    /// Found by rendering: against a live daemon this screen read
    /// `No uncommitted changes` in `title` over the daemon's own
    /// `session directory "…" is not readable`. The headline asserted a clean
    /// tree the daemon had explicitly declined to vouch for — a lie about state
    /// produced by a hard-coded title, which is exactly the class of lie the
    /// note exists to prevent.
    /// **Neutral in both branches, and the glyph does the discriminating.**
    ///
    /// Amber is not a mood in this product. It is `MEDIUM` risk, a stale link
    /// and a disabled control's reason — *act on this* — and nothing on this
    /// screen qualifies. A clean worktree is a good outcome; a daemon note is a
    /// sentence the app has read no part of and cannot grade, so printing it in
    /// the colour of a warning is the app asserting a severity it never
    /// measured, which is the same class of lie the verbatim note exists to
    /// prevent. A real failure has its own state (`failed(_:)`), its own title
    /// and `danger`.
    ///
    /// The two states stay unmistakable on three signals that are not colour:
    /// `checkmark` against `questionmark.folder`, two different headlines, and
    /// the presence of the daemon's own words underneath.
    private var emptyTree: some View {
        ScrollView {
            CCEmptyState(
                glyph: raw.note == nil ? "check" : "folder-dashed",
                title: raw.note == nil ? ChangesWords.noUncommitted : ChangesWords.noDiff,
                message: raw.note == nil
                    ? ChangesWords.clean
                    : ChangesWords.computersReason,
                actionTitle: ChangesWords.checkAgain,
                action: refresh
            ) {
                VStack(spacing: CC.space.sm) {
                    // The daemon's note is a sentence with a *path* in it, and a
                    // path set in the message slot is set in proportional type:
                    // it rendered `"/private/tmp/ccsoak-` / `work.giePJZ"`
                    // hyphen-broken across two lines, where a reader cannot tell
                    // whether the hyphen belongs to the path. A path is never a
                    // word. Mono, wrapped, complete, selectable, and never
                    // paraphrased — the same treatment `failed(_:)` already
                    // gives the daemon's other verbatim string, so this screen
                    // has one rule for machine text instead of two.
                    if let note = raw.note {
                        CCMonoBlock(note, wraps: true, isSmall: true)
                    }

                    Text(ageLine)
                        .ccType(CC.type.monoSmall)
                        .foregroundStyle(CC.text.tertiary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                // The same 320 the message above it uses. A centred composition
                // has one column, and it is the width of its widest permitted
                // measure — not the container's, which put the block's edge 17pt
                // outside the sentence it belongs to.
                .frame(maxWidth: 320)
            }
        }
    }

    private func fileNote(_ note: String, metrics: CCDiffMetrics) -> some View {
        Text(note)
            .font(.custom(CCFace.code, fixedSize: metrics.fontSize - 1))
            .foregroundStyle(CC.text.secondary)
            .padding(.horizontal, CC.space.xs)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func hunkView(
        file: UnifiedDiff.FileDiff, hunk: UnifiedDiff.Hunk, metrics: CCDiffMetrics
    ) -> some View {
        let plan = plan(file: file, hunk: hunk)
        return VStack(alignment: .leading, spacing: 0) {
            // The hunk's actions as values. The kit draws the control, owns the
            // 44pt target and carries the long-press — which could never work
            // here, because `.contextMenu` on the hunk loses to the Copy line
            // menu every diff row carries. Moving the gesture onto the one band
            // that is not a row is what makes the conflict unconstructible
            // rather than merely lost.
            CCHunkHeader(
                header: hunk.header, fontSize: metrics.fontSize,
                actions: CCHunkActions(
                    comment: { comment = DiffCommentTarget(file: file, hunk: hunk) },
                    copyHunk: { CCPasteboard.copy(hunk.text) },
                    copyPath: { CCPasteboard.copy(file.displayPath) }))

            ForEach(plan.segments) { segment in
                let id = foldID(file: file, hunk: hunk, segment: segment)
                if segment.isFolded, !expanded.contains(id) {
                    CCFoldRow(count: segment.lines.count, metrics: metrics) {
                        withAnimation(CC.motion.small) { _ = expanded.insert(id) }
                    }
                } else {
                    ForEach(segment.lines) { line in
                        CCDiffRow(
                            line: line, metrics: metrics, wordRanges: wordRanges[line.id] ?? [])
                    }
                }
            }

            // Where the grid stopped, the way to see the rest. The totals are the
            // banner's, which the reader scrolled past.
            if plan.isPartial {
                CCGapMarker(
                    // The way on, in the timeline row's own idiom: the lines one
                    // tap draws, as the Mac's Changes says it. It stays the same
                    // tap after tap until the last, short one.
                    label: ChangesWords.showMoreLines(min(plan.heldBack, Self.hunkRowBudget)),
                    actionLabel:
                        "Draws the next \(min(plan.heldBack, Self.hunkRowBudget).formatted()) "
                        + "lines of this hunk",
                    action: { grow(hunk) })
            }
        }
        .ccSurface(.surface, radius: CC.radius.md)
        .accessibilityAction(named: "Comment to agent") {
            comment = DiffCommentTarget(file: file, hunk: hunk)
        }
    }

    @ViewBuilder
    private func extraLines(title: String, lines: [String], metrics: CCDiffMetrics) -> some View {
        let meaningful = lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let rows = UnifiedDiff.reported(meaningful)
        if !rows.isEmpty {
            // **The header goes in flush.** `CCSectionHeader` owns the content
            // column now and steps its own label out to 52 from whatever inset
            // it finds itself in; a leading padding added here would step it out
            // twice and land the label on 88. The lines it introduces stay on
            // the document's own 16, where every hunk container starts — they
            // are grid content, and the grid has its own columns.
            VStack(alignment: .leading, spacing: CC.space.xs) {
                CCSectionHeader(title, note: rows.count == 1 ? nil : "\(rows.count) lines")
                // As the Kit reads them: ccd's untracked header goes, and each
                // name under it is the path and the word for what it is, as the
                // Mac draws it.
                ForEach(Array(rows.enumerated()), id: \.offset) { _, reported in
                    HStack(alignment: .firstTextBaseline, spacing: CC.space.xs) {
                        Text(reported.text)
                            .font(.custom(CCFace.code, fixedSize: metrics.fontSize))
                            .foregroundStyle(CC.text.primary)
                            .textSelection(.enabled)
                        if let label = reported.label {
                            Text(label)
                                .ccType(CC.type.footnote)
                                .foregroundStyle(CC.text.tertiary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, CC.space.sm)
        }
    }

    // MARK: Pinch

    private var pinch: some Gesture {
        MagnifyGesture(minimumScaleDelta: 0.02)
            .onChanged { value in
                let base = pinchBase ?? model.settings.diffFontSize
                if pinchBase == nil { pinchBase = base }
                model.settings.diffFontSize = min(
                    AppSettings.diffFontRange.upperBound,
                    max(AppSettings.diffFontRange.lowerBound, base * value.magnification))
                pinchBadgeUntil = Date().addingTimeInterval(0.8)
            }
            .onEnded { _ in pinchBase = nil }
    }

    /// The size, while the fingers are on it. A pinch with no readout is a
    /// setting you cannot return to.
    @ViewBuilder
    private var pinchBadge: some View {
        if let until = pinchBadgeUntil, until > model.now {
            Text("\(Int(model.settings.diffFontSize.rounded()))pt")
                .ccType(CC.type.monoSmall)
                .foregroundStyle(CC.text.tertiary)
                .padding(.horizontal, CC.space.xs)
                .padding(.vertical, CC.space.xxs)
                .background(CC.color.surfaceOverlay, in: Capsule())
                .overlay { Capsule().strokeBorder(CC.color.border, lineWidth: CC.stroke.hairline) }
                .padding(CC.space.sm)
                .transition(.opacity)
                .accessibilityHidden(true)
        }
    }

    // MARK: Helpers

    /// Word-level ranges for the lines the grid is drawing.
    ///
    /// `nonisolated` and pure so it can run off the main actor: it is a
    /// character-level LCS per changed pair, which on a 512KB capture is
    /// seconds of arithmetic, and it used to run on the thread that had to draw
    /// the result. `limits` bounds it to what a hunk is actually showing, so the
    /// cost tracks the screen rather than the capture.
    nonisolated private static func highlights(
        for diff: UnifiedDiff, limits: [String: Int]
    ) -> [Int: [Range<Int>]] {
        var result: [Int: [Range<Int>]] = [:]
        for file in diff.files {
            for hunk in file.hunks {
                let limit = limits[hunk.id] ?? hunk.lines.count
                guard limit > 0 else { continue }
                let lines =
                    limit >= hunk.lines.count ? hunk.lines : Array(hunk.lines.prefix(limit))
                result.merge(CCDiffWordHighlight.map(for: lines)) { current, _ in current }
            }
        }
        return result
    }
}

// MARK: - Comment to agent

/// Which hunk the reader long-pressed. Identifiable so it can drive
/// `sheet(item:)`.
struct DiffCommentTarget: Identifiable {
    let file: UnifiedDiff.FileDiff
    let hunk: UnifiedDiff.Hunk

    var id: String { "\(file.id)#\(hunk.id)" }

    /// The anchor the agent needs: which file, which lines. Prefixed on the wire
    /// so a comment is never a sentence floating free of the code it is about.
    var anchor: String { ChangesWords.commentAnchor(file: file, hunk: hunk) }
}

/// Read → steer in one gesture. The thesis of the diff surface: the place you
/// notice the problem is the place you say so.
private struct DiffCommentSheet: View {
    let key: String
    let target: DiffCommentTarget

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var text = ""
    @State private var sending = false
    @State private var result: ComposeAttempt?
    /// Opens expanded and can be pulled back to `.medium`.
    ///
    /// Found by rendering: at `.medium` the primary sat on the screen's bottom
    /// edge and the reason `ccDisabled` draws underneath it — "Nothing typed
    /// yet." — was below the fold, so the sheet opened showing a dead button
    /// with no explanation. A disabled control's reason has to be *visible*,
    /// not merely present, and the detent is what decides that here.
    @State private var detent: PresentationDetent = CCSheetDetents.expanded

    var body: some View {
        CCSheetChrome(
            "Comment to \(model.runLabel(for: key).project)", subtitle: target.anchor,
            onClose: { dismiss() }
        ) {
            ScrollView {
                // The section headers go in flush: `CCSectionHeader` and
                // `CCField`'s label own the content column and step out to 52
                // from this 16 by themselves. Anything added here would be
                // counted twice.
                VStack(alignment: .leading, spacing: CC.space.md) {
                    CCSectionHeader("The hunk", note: "first \(excerptLineCount) lines")
                    // The grid wrap, not the prose wrap: these are source lines,
                    // where a break is a fact and wears a `↳`. The reader is
                    // being asked to confirm which code they are commenting on,
                    // so the ends of the long lines may not fade — which is what
                    // the shipped horizontal-scroll default did to every line
                    // wider than the sheet.
                    CCMonoBlock(excerpt, isSmall: true)

                    CCField(
                        label: "Your comment",
                        text: $text,
                        placeholder: ChangesWords.commentPrompt(
                            model.shownSummary(for: key)?.agent.displayName ?? "the agent"),
                        axis: .vertical,
                        lineLimit: 3...8)

                    if let result {
                        CCBanner(
                            resultTitle(result), message: resultMessage(result),
                            tone: resultTone(result))
                    }

                    // **The button says what it does, not where it goes.** The
                    // destination is on the sheet's own title, a few points
                    // above, and a project name is long enough to push the verb
                    // off the end of the button on a narrow phone.
                    CCButton(
                        "Send comment",
                        variant: .primary, size: .lg, fullWidth: true, isLoading: sending,
                        disabledReason: blockedReason
                    ) {
                        send()
                    }
                }
                .padding(CC.space.md)
            }
        }
        .ccResizableSheet(selection: $detent)
    }

    private var excerptLineCount: Int { min(8, target.hunk.lines.count) }

    private var excerpt: String {
        target.hunk.lines.prefix(8).map { line -> String in
            switch line.kind {
            case .addition: return "+\(line.text)"
            case .deletion: return "-\(line.text)"
            case .context: return " \(line.text)"
            case .note: return line.text
            }
        }.joined(separator: "\n")
    }

    /// Disabled with a stated reason on observe-only sessions and stale links.
    /// Never a dead button. Reads `actionsBlockedReason` so the sample fleet's
    /// controls stay live and answer in their own vocabulary at the send.
    private var blockedReason: CCDisabledReason? {
        if let reason = admissionReason { return CCDisabledReason(reason) }
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return CCDisabledReason("Nothing typed yet.")
        }
        return nil
    }

    /// Why this run cannot take a comment, or nil when it can. A Codex run uses the composer's own
    /// admission — `composeBlocked`, the same gate the send applies, no second condition — so the button
    /// disables for exactly what the send would refuse. A Claude run keeps the link/observe reason it
    /// answers with.
    private var admissionReason: String? {
        if model.shownSummary(for: key)?.isCodex == true {
            return model.composeBlocked(for: key)
        }
        if let reason = model.actionsBlockedReason { return reason }
        if let summary = model.shownSummary(for: key) {
            let capability = FleetStatusRule.capability(
                summary: summary, capabilities: model.connection.capabilities)
            if !capability.canAct, let reason = capability.reason { return reason }
        }
        return nil
    }

    private func send() {
        sending = true
        result = nil
        Task {
            let attempt = await model.send(
                text: ChangesWords.comment(text, file: target.file, hunk: target.hunk), to: key)
            sending = false
            result = attempt
            switch attempt {
            case .sent, .alreadyApplied:
                // Either way the comment is in the session — an earlier
                // attempt's landing is a landing.
                CCHaptic.success.fire()
                try? await Task.sleep(for: .seconds(0.6))
                dismiss()
            case .refused, .indeterminate:
                // Recoverable states get the warning signature; failure's
                // buzz is reserved for actual failure.
                CCHaptic.warning.fire()
            case .failed:
                CCHaptic.failure.fire()
            }
        }
    }

    private func resultTitle(_ attempt: ComposeAttempt) -> String {
        switch attempt {
        case .sent: return "Sent"
        case .refused: return "Refused"
        case .failed: return "Failed"
        case .alreadyApplied: return "Already sent"
        case .indeterminate: return "Not confirmed"
        }
    }

    private func resultMessage(_ attempt: ComposeAttempt) -> String {
        // A Codex run composes the comment as a message; a Claude run takes it as typed text.
        let isCodex = model.shownSummary(for: key)?.isCodex == true
        switch attempt {
        case .sent(let matched):
            return isCodex ? "Sent to \(matched)." : "Your computer typed it into \(matched)."
        case .refused(let reason), .failed(let reason):
            return reason
        case .indeterminate(let reason):
            return isCodex
                ? "Couldn’t confirm whether the comment was sent: \(reason) Retry is safe; it won’t be sent twice."
                : "Couldn’t confirm whether the comment was typed: \(reason) Retry is safe; it won’t be typed twice."
        case .alreadyApplied:
            return isCodex
                ? "This comment was sent earlier and wasn’t repeated."
                : "This comment was typed earlier and wasn’t repeated."
        }
    }

    private func resultTone(_ attempt: ComposeAttempt) -> CCTone {
        switch attempt {
        case .sent, .alreadyApplied: return .success
        case .refused, .indeterminate: return .warning
        case .failed: return .danger
        }
    }
}
