import CodeConnectKit
import SwiftUI
import UIKit

/// The tail-following verdict, deliberately outside the screen's own state.
///
/// `following` flips as `TailObserver` reads the scroll offset, and as
/// `SessionDetailView` `@State` every flip re-evaluated the whole screen —
/// timeline included. With a taller-than-screen row expanded, that re-entry
/// re-windowed the `LazyVStack` the timeline then was and re-laid the giant
/// text: a measured limit cycle that pegged the main thread for 30s+
/// (AttributeGraph churn under `sample`; a build with no writes laid the same
/// content out in under a second). As `@Observable` state read only by `TailPill`, a flip repaints
/// one capsule and the timeline subtree is never re-entered — the cycle has
/// no fuel.
@MainActor
@Observable
final class TailWatch {
    /// Auto-scroll follows the tail until the reader scrolls away from it.
    var following = true
    /// Rows that arrived while the reader was away, for the pill's label.
    var newSinceLeaving = 0
    /// The reader deliberately moved away from the tail — a hand-scroll up,
    /// or opening a long message to read it. Set synchronously, cleared by
    /// `arrive`. `following` flips through a deliberate 400ms debounce so
    /// the pill cannot flicker; this flag exists precisely for that window,
    /// where an arriving event would otherwise yank the reader back to the
    /// tail and slip past the "N new" count. Ignored by Observation
    /// (nothing renders it) and raw on purpose — the debounce is for the
    /// pill; intent must not wait.
    @ObservationIgnored private(set) var handAway = false
    /// The reader opened a row to read it and its growth has not landed yet.
    /// See `open`. Cleared by `TailObserver` when the growth lands, when a
    /// hand scrolls, or when its probe attaches; and by `arrive`.
    @ObservationIgnored var opening = false

    /// Away for every purpose but the pill's own visibility: the follow
    /// suppresses on this, and the "N new" counter counts on it. `following`
    /// alone lags real departures by the debounce — events landing in that
    /// lag used to both yank the reader and go uncounted.
    var isAway: Bool { handAway || !following }
    /// The one pending verdict — arrivals replace departures and vice versa.
    /// Ignored by Observation: replacing a timer is bookkeeping, not a fact
    /// any view renders.
    @ObservationIgnored private var verdict: Task<Void, Never>?

    /// **Both verdicts defer their writes; only the cancel is synchronous.**
    /// `arrive`/`depart` fire from the scroll view's offset stream, many
    /// times per gesture and — via KVO's `.initial` — from inside layout
    /// when the probe attaches. A synchronous state write there re-enters
    /// layout, and an earlier mechanism that wrote synchronously from layout
    /// callbacks livelocked exactly that way: a single 30s+ update cycle of
    /// repeated full-content `sizeThatFits` (`sample`; with the writes
    /// removed the same content settled in under a second). Cancel-and-
    /// replace is inert to layout, so a burst just swaps tasks, and
    /// whichever verdict survives writes once, between transactions.
    func arrive() {
        handAway = false
        opening = false
        verdict?.cancel()
        verdict = Task {
            guard !Task.isCancelled else { return }
            if !following { following = true }
            if newSinceLeaving != 0 { newSinceLeaving = 0 }
        }
    }

    /// The reader deliberately left the tail — scrolled up, or opened
    /// something to read it. The pill still waits out the debounce; the
    /// follow-yank guard and the re-pin's veto take effect this instant.
    /// Only a reading that saw something move can undo it: a short expansion
    /// whose end still reaches the bottom arrives again once it has laid out.
    func leave() {
        handAway = true
        depart()
    }

    /// The reader opened a row to read it — "Show all", a tool's output, a
    /// message's "Show more". Leaving, and one thing more: when a row whose
    /// top is above the viewport grows, the collection view can keep what is
    /// below the row where it was, moving the offset down by all the row
    /// grew, and the reader then lands on the end of what they opened
    /// (measured: line 1 of a 180-line output went from -179pt to -3020pt,
    /// offset and content both +2841pt in one layout pass, at the tail and
    /// away from it alike).
    /// `TailObserver` gives that move back, so the top of what they opened
    /// stays where they saw it.
    func open() {
        opening = true
        leave()
    }

    /// Departure also outwaits one follow animation (0.22s): appending a row
    /// moves the content end away an instant before the follow-scroll
    /// catches up, and that transient must meet its `arrive()` before the
    /// verdict lands. A real departure meets the pill ~0.4s late.
    ///
    /// Called *without* `leave()` only when the tail slid away with no
    /// deliberate act this side can name. The acts that *are* nameable — a
    /// hand-scroll up, expanding a message, collapsing one — go through
    /// `leave()`, so no event in the debounce window can scroll a reader out
    /// of any of them.
    ///
    /// `repin` is for a reader who was following when the last row grew
    /// with no row added. Such a reader never left, so when the debounce runs
    /// out with the tail still off screen the verdict puts it back rather than
    /// declaring them away. The list does not keep its bottom through a change
    /// of size on its own — measured: a failed command expanding at the tail
    /// left the view 849pt short of it. A change of the viewport's own size is
    /// not waited out here: `PageAnchor.keepLatest` keeps the tail through it.
    func depart(repin: (@MainActor () -> Void)? = nil) {
        verdict?.cancel()
        verdict = Task {
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            if let repin {
                repin()
                return
            }
            // Guarded like `arrive`'s writes, and for the same reason:
            // Observation notifies on every set with no equality check, so an
            // unguarded `false` over `false` — one per row the reader scrolls
            // across while away — schedules a fresh pill animation
            // transaction each time. Measured as an app that never went
            // quiescent while scrolling the history: UI-test snapshots
            // starved at 30s apiece.
            if following { following = false }
        }
    }
}

private struct TailWatchKey: EnvironmentKey {
    static let defaultValue: TailWatch? = nil
}

extension EnvironmentValues {
    /// The timeline's tail watch, for a row that grows on the reader's tap:
    /// opening it is choosing to read, which must reach the watch before the
    /// growth does, or the re-pin takes the reader to the end of it.
    var tailWatch: TailWatch? {
        get { self[TailWatchKey.self] }
        set { self[TailWatchKey.self] = newValue }
    }
}

/// Reads "is the reader at the bottom" off the hosting `UIScrollView`'s own
/// content offset, and feeds `TailWatch`.
///
/// UIKit introspection is the *last* resort, and every native route was
/// measured broken on this OS before it was taken: scroll-offset preferences
/// never fire; the tail sentinel's `onAppear`/`onDisappear` report when a
/// row is built, not whether it is on screen — under the `LazyVStack` the
/// timeline once was, a window a screen past the viewport, so real
/// departures went unnoticed and window-edge flapping livelocked layout; and
/// `scrollPosition(id:)` over a taller-than-screen row froze the screen
/// outright — frames identical 175 seconds apart. KVO on `contentOffset` is
/// exact viewport truth, delivered outside SwiftUI's layout, and writes
/// nothing SwiftUI lays out — the verdicts go through `TailWatch`'s deferred
/// tasks and repaint one capsule. It moves the offset in two cases only, and
/// has it moved in a third. The re-pin to the tail after the last row grew is
/// a UIKit scroll that runs after the debounce, never inside a layout pass. A
/// viewport that changed size under a reader at the tail is handed to
/// `PageAnchor.keepLatest`, which puts the tail back from its own view's
/// layout. The give-back of the collection view's own move for
/// a row the reader opened (see `TailWatch.open`) runs from the probe's own
/// `layoutSubviews`, later in the same layout pass, never from inside the
/// collection view's call: made from there, the move was re-applied at once —
/// measured, 191 moves and 1.3s of main thread for one tap.
private struct TailObserver: UIViewRepresentable {
    let watch: TailWatch
    let anchor: PageAnchor

    func makeUIView(context: Context) -> Probe { Probe(watch: watch, anchor: anchor) }
    func updateUIView(_ probe: Probe, context: Context) { probe.watch = watch }

    final class Probe: UIView {
        var watch: TailWatch
        let anchor: PageAnchor
        private var watchers: [NSKeyValueObservation] = []
        /// The last geometry seen, for telling a scroll away from the tail
        /// apart from content or a viewport changing size under a still reader.
        private var lastOffsetY = CGFloat.zero
        private var lastContentSize = CGSize.zero
        private var lastBoundsSize = CGSize.zero
        private var lastInsets = UIEdgeInsets.zero
        /// The collection view's move of the offset for a row the reader
        /// opened, to be given back from `layoutSubviews`. See `read`.
        private var giveBack: (scrollView: UIScrollView, dy: CGFloat)?
        /// The opened row's growth has landed; the opening ends with this
        /// layout pass rather than at the growth, because the collection
        /// view's move can come before the growth (iOS 26) or after it
        /// (iOS 27), in the same pass.
        private var openingLanded = false
        /// The next reading is the first since this probe joined the window:
        /// its `.initial` reading compares against wherever the last one left.
        private var attaching = false

        override func layoutSubviews() {
            super.layoutSubviews()
            if openingLanded {
                openingLanded = false
                watch.opening = false
            }
            guard let giveBack else { return }
            self.giveBack = nil
            giveBack.scrollView.contentOffset.y -= giveBack.dy
        }

        init(watch: TailWatch, anchor: PageAnchor) {
            self.watch = watch
            self.anchor = anchor
            super.init(frame: .zero)
            isUserInteractionEnabled = false
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("not from a nib") }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else {
                watchers = []
                giveBack = nil
                return
            }
            var view = superview
            while view != nil, !(view is UIScrollView) { view = view?.superview }
            guard let scrollView = view as? UIScrollView else { return }
            anchor.attach(scrollView)
            attaching = true
            // A row opened while this probe was out of the window grew where
            // it could not see, and the first reading below is `.initial`: its
            // move from zero must not be taken for the collection view's.
            watch.opening = false
            // All three geometry inputs, not offset alone: expanding the
            // last message grows `contentSize` under an unchanged offset,
            // and a keyboard or rotation reshapes `bounds` — either moves
            // the tail out of view with no offset event at all.
            watchers = [
                scrollView.observe(\.contentOffset, options: [.initial, .new]) {
                    [weak self] scrollView, _ in
                    MainActor.assumeIsolated { self?.read(scrollView) }
                },
                scrollView.observe(\.contentSize) { [weak self] scrollView, _ in
                    MainActor.assumeIsolated { self?.read(scrollView) }
                },
                scrollView.observe(\.bounds) { [weak self] scrollView, _ in
                    MainActor.assumeIsolated { self?.read(scrollView) }
                },
            ]
        }

        private func read(_ scrollView: UIScrollView) {
            let dy = scrollView.contentOffset.y - lastOffsetY
            let grown = scrollView.contentSize.height - lastContentSize.height
            let resized = scrollView.bounds.size != lastBoundsSize
                || scrollView.adjustedContentInset != lastInsets
            lastOffsetY = scrollView.contentOffset.y
            lastContentSize = scrollView.contentSize
            lastBoundsSize = scrollView.bounds.size
            lastInsets = scrollView.adjustedContentInset
            let attached = !attaching
            attaching = false
            // KVO fires on every set, changed or not. A reading that saw
            // nothing move carries no news, and answering it with `arrive`
            // undid a `leave` made an instant earlier, before the expansion
            // it announced had laid out.
            guard abs(dy) > 0.5 || grown != 0 || resized else { return }
            // A row the reader opened is growing, and until it has grown no
            // reading is a verdict: what moves in between moved for the tap.
            // A move of the offset down is the collection view's (see
            // `TailWatch.open`), made from inside its own layout call, and is
            // given back from this view's layout, later in the same pass.
            // Given back from here, inside that call, it is made again at
            // once — measured: 191 moves and 1.3s of main thread. The landed
            // growth is judged as usual, or, when a move is being given back,
            // by the reading the give-back makes. A hand ends all of it.
            if watch.opening {
                if scrollView.isTracking || scrollView.isDecelerating {
                    watch.opening = false
                    giveBack = nil
                } else {
                    if grown > 0.5 {
                        openingLanded = true
                        setNeedsLayout()
                    }
                    if dy > 0.5 {
                        giveBack = (scrollView, (giveBack?.dy ?? 0) + dy)
                        setNeedsLayout()
                    }
                    if (watch.opening && !openingLanded) || giveBack != nil { return }
                }
            }
            // Content shorter than the viewport has no "away" to be.
            let span = scrollView.contentSize.height
                - (scrollView.bounds.height - scrollView.adjustedContentInset.bottom
                    - scrollView.adjustedContentInset.top)
            guard span > 0 else {
                watch.arrive()
                return
            }
            let bottomEdge = scrollView.contentOffset.y + scrollView.bounds.height
                - scrollView.adjustedContentInset.bottom
            let hand = scrollView.isTracking || scrollView.isDecelerating
            // **A reader at the tail stays there through a change of the
            // viewport's size** — the keyboard coming or going, the strip under
            // the bar appearing or going, the compose bar growing or
            // shrinking. The list keeps its top through such a change, so on
            // its own the newest rows slid under the bar (measured: 295pt as
            // the keyboard rose, 100pt as the header came back) until a re-pin
            // brought them back almost a second later. Exact, not within the
            // slack below: a 24pt note covered the last line for as long as it
            // stood.
            if resized, attached, !hand, !watch.isAway,
                abs(bottomEdge - scrollView.contentSize.height) > 0.5
            {
                anchor.keepLatest()
                return
            }
            // One row-spacing of slack absorbs sub-pixel rounding and
            // rubber-banding; without it the verdict flaps at rest.
            if bottomEdge >= scrollView.contentSize.height - 32 {
                watch.arrive()
            } else if hand {
                // A hand, or its deceleration: up is a departure the reader
                // chose. The offset alone cannot say this — a viewport that
                // grows upward (the strip under the bar going away)
                // moves it up by the same amount with nobody touching it.
                if dy < -0.5 { watch.leave() } else { watch.depart() }
            } else if dy < -0.5, !resized, abs(grown) < -dy - 0.5 {
                // Up by more than any change of size explains, with no hand:
                // a scroll the reader asked for another way — the status bar,
                // VoiceOver. As much their choice as a drag.
                watch.leave()
            } else if watch.isAway {
                watch.depart()
            } else {
                // Nobody scrolled, and a reader who was following is off the
                // tail: the last row grew underneath.
                watch.depart { [weak scrollView] in
                    guard let scrollView else { return }
                    let tail = scrollView.contentSize.height + scrollView.adjustedContentInset.bottom
                        - scrollView.bounds.height
                    guard tail > scrollView.contentOffset.y else { return }
                    scrollView.setContentOffset(
                        CGPoint(x: scrollView.contentOffset.x, y: tail), animated: true)
                }
            }
        }
    }
}

/// **Keeps the reader's place while the rows above them are replaced** — an
/// earlier page drawn above, or the window set afresh on a return to the app.
///
/// The list keeps its content offset when rows are inserted or removed above
/// the ones on screen, so on its own a page arriving moves everything the
/// reader was looking at down by the height of the page. Before the new
/// timeline is published this reads where the first row on screen that the
/// change leaves standing sits, and once the list has laid the new rows out it
/// puts that row back there. A reset that leaves nothing the reader was
/// looking at takes them to the latest, as opening the chat does.
///
/// The same UIKit path as `TailObserver`'s give-back, for the same measured
/// reason: the move is made from a view's own `layoutSubviews`, later in the
/// layout pass that drew the rows, never from inside the collection view's
/// call and never through `scrollTo`, which can only land a row's top on an
/// edge. That view is added to the collection view itself rather than riding a
/// row, because the change can land while no particular row is on screen.
@MainActor
final class PageAnchor {
    private enum Target {
        /// This row, its top this far below the viewport's.
        case row(id: String, top: CGFloat)
        /// The newest rows.
        case latest
    }

    private struct Hold {
        let target: Target
        /// Which hold this is, so letting go of one never lets go of the next.
        let number: Int
        /// The window was set afresh: nothing the reader was doing carries
        /// over, a hand's motion included.
        let isReset: Bool
        /// The row's top in the content once placed. Later passes give back only
        /// what the layout moved it by, so a hand or a deceleration under it
        /// keeps its own motion.
        var placedMinY: CGFloat?
        /// Where the row's top was put below the viewport's.
        var placedTop: CGFloat = 0
    }

    /// The list's rows before the timeline's: the banner and the head row, at
    /// most. After the timeline there is one, the tail anchor.
    private static let leadingRows = 0...2

    /// The chat's published timeline, which the list's rows are matched against.
    var timeline: () -> [TimelineItem] = { [] }
    /// Asks for the next page without the reader; see `continueIfAtTop`.
    var pageBackOnItsOwn: () -> Void = {}
    /// Told when a held row is let go: until then the offset moved with the
    /// list's update and the placement, so the top is read again from here.
    var letGo: () -> Void = {}
    /// Sets "N new" for a catch-up that landed: the rows below the reader's
    /// place, or nil for a reader now at the newest rows, who has nothing new.
    var settlePill: (Int?) -> Void = { _ in }
    /// Told by the screen when the chat becomes able to page with nothing on
    /// screen having moved. Not through the head row: SwiftUI holds back what
    /// it tells a row that is off screen, and a reader within a screen of the
    /// top can have that row off screen.
    var wake: () -> Void = {}
    private weak var scrollView: UICollectionView?
    private var hold: Hold? {
        didSet { if oldValue != nil, hold == nil { letGo() } }
    }
    private var holds = 0
    /// A catch-up landed: its tail follow does not animate, and its "N new" was
    /// set rather than added to. Each taken once, by the change it belongs to.
    private var quietFollow = false
    private var pillSet = false
    /// Once the list shows the published timeline, the next page is asked for
    /// if the reader is at the top or the chat is short: a page committed, or
    /// the chat became able to page.
    private var continuing = false
    private var sizeWatch: NSKeyValueObservation?
    private lazy var restorer = Restorer(anchor: self)

    /// A row is held while the rows above it change: until it is let go the
    /// list's update and its placement move the offset, not the reader.
    var isPlacing: Bool { hold != nil }

    /// Called by any probe that finds the timeline's scroll view.
    func attach(_ scrollView: UIScrollView) {
        guard let list = scrollView as? UICollectionView, list !== self.scrollView else { return }
        self.scrollView = list
        list.addSubview(restorer)
        sizeWatch = list.observe(\.contentSize) { [weak self] _, _ in
            MainActor.assumeIsolated {
                guard let self, self.hold != nil || self.continuing else { return }
                self.restorer.setNeedsLayout()
            }
        }
    }

    /// The viewport changed size under a reader at the newest rows: they are
    /// put back there from the restorer's layout, later in the pass that
    /// resized the list, never from the reading that saw it. A row held for
    /// a page or a reset keeps its place.
    func keepLatest() {
        guard hold == nil else { return }
        holds += 1
        hold = Hold(target: .latest, number: holds, isReset: false)
        restorer.setNeedsLayout()
    }

    /// The chat became able to page with nothing on screen having moved. The
    /// geometry is read once the list shows the timeline published now, which
    /// may have changed in this same turn.
    func recheck() {
        continuing = true
        restorer.setNeedsLayout()
    }

    /// A catch-up's one change is about to replace `shown` with `next`, after
    /// any `willChange` for it. A reader at the latest lands at the latest, with
    /// no scroll through what arrived; one whose place survives keeps it, with
    /// "N new" set to the rows below it; one whose rows are gone is at the
    /// newest rows, with none. `endMoves` says whether the change moves what
    /// "N new" counts from (`TimelineEnd`): only then does a count set here
    /// stand in for the one that change would make.
    func catchUpWillLand(shown: [TimelineItem], next: [TimelineItem], endMoves: Bool) {
        // Only a last row it changes has a follow to quieten.
        quietFollow = shown.last != next.last
        pillSet = false
        guard let list = scrollView, list.window != nil, list.numberOfSections == 1 else { return }
        switch hold?.target {
        case .row(let id, _)?:
            guard let index = next.firstIndex(where: { $0.id == id }) else { return }
            settlePill(next.count - 1 - index)
            pillSet = endMoves
        case .latest?:
            settlePill(nil)
            pillSet = endMoves
        case nil:
            guard Self.isAtLatest(list) else { return }
            holds += 1
            hold = Hold(target: .latest, number: holds, isReset: true)
            restorer.setNeedsLayout()
        }
    }

    /// Whether the tail follow for the change on screen is a catch-up's, which
    /// lands without animating. Taken once.
    func takeQuietFollow() -> Bool {
        defer { quietFollow = false }
        return quietFollow
    }

    /// Whether "N new" for the change on screen was already set by its
    /// catch-up. Taken once.
    func takePillSet() -> Bool {
        defer { pillSet = false }
        return pillSet
    }

    /// The rows above the reader are about to change from `shown` to `next`.
    func willChange(shown: [TimelineItem], next: [TimelineItem], change: SessionState.WindowChange) {
        hold = nil
        guard let list = scrollView, list.window != nil, list.numberOfSections == 1 else { return }
        guard shown.map(\.id) != next.map(\.id) else {
            // Nothing is drawn, so there is no layout to wait for.
            if change == .page { Task { [weak self] in self?.continueIfAtTop() } }
            return
        }
        if change == .page { continuing = true }
        restorer.setNeedsLayout()
        // A reader at the latest is the tail's to keep there; holding a row
        // would stop its scroll to the newest.
        if change == .reset, Self.isAtLatest(list) { return }
        // Each entry is one row, counted from the tail anchor, which is the last.
        let first = list.numberOfItems(inSection: 0) - 1 - shown.count
        guard Self.leadingRows.contains(first) else { return }
        let viewportTop = list.contentOffset.y + list.adjustedContentInset.top
        func top(_ index: Int) -> CGFloat? {
            list.layoutAttributesForItem(at: IndexPath(item: first + index, section: 0))
                .map { $0.frame.minY - viewportTop }
        }
        let visible = list.indexPathsForVisibleItems.map { $0.item - first }
            .filter { shown.indices.contains($0) }
            .compactMap { index -> (index: Int, top: CGFloat)? in
                guard let attributes = list.layoutAttributesForItem(
                    at: IndexPath(item: first + index, section: 0)),
                    attributes.frame.maxY > viewportTop
                else { return nil }
                return (index, attributes.frame.minY - viewportTop)
            }
            .sorted { $0.index < $1.index }
        holds += 1
        let below: ((Int) -> CGFloat?)? = change == .page ? { top($0) } : nil
        let isReset = change == .reset
        if let kept = Self.choose(visible: visible, shown: shown, next: next, below: below) {
            hold = Hold(target: .row(id: next[kept.index].id, top: kept.top), number: holds, isReset: isReset)
        } else if isReset {
            hold = Hold(target: .latest, number: holds, isReset: true)
        }
    }

    /// The row to keep, as its index in `next` and its top from the viewport's.
    ///
    /// The first row on screen that is still there after the change. Where none
    /// is, a row on screen that folded into one the page brought — a tool's
    /// result whose call was on the page — stands for the call that absorbed
    /// it. Failing both, and given `below`, the nearest surviving row below the
    /// screen.
    static func choose(
        visible: [(index: Int, top: CGFloat)], shown: [TimelineItem], next: [TimelineItem],
        below top: ((Int) -> CGFloat?)?
    ) -> (index: Int, top: CGFloat)? {
        var nextIndex: [String: Int] = [:]
        for (index, item) in next.enumerated() where nextIndex[item.id] == nil {
            nextIndex[item.id] = index
        }
        for row in visible {
            if let index = nextIndex[shown[row.index].id] { return (index, row.top) }
        }
        for row in visible {
            guard case .tool(let tool) = shown[row.index].content, let use = tool.toolUseID,
                let index = next.firstIndex(where: {
                    if case .tool(let call) = $0.content { return call.toolUseID == use }
                    return false
                })
            else { continue }
            return (index, row.top)
        }
        guard let top else { return nil }
        let below = visible.last.map { $0.index + 1 } ?? 0
        for index in shown.indices.dropFirst(below) {
            if let kept = nextIndex[shown[index].id], let rowTop = top(index) {
                return (kept, rowTop)
            }
        }
        return nil
    }

    /// Runs in each layout pass while there is something to do, and acts once
    /// the list holds the published timeline's rows — the banner or the head
    /// row may have come or gone with them — since their layout is the one the
    /// offset is read against.
    ///
    /// It places the row, then keeps it there while the rows just above it,
    /// laid out for the first time, settle from their estimated heights to
    /// their real ones: the list does not give back what they grow by, and at
    /// AX5 that moved the row 84pt. It lets go when the main actor next turns,
    /// before a row the reader opens could be pulled back.
    ///
    /// Never above the screen: a row that folded into a shorter one would
    /// otherwise put the reader past it, as would one measured shorter than
    /// first estimated while it is held.
    fileprivate func restore() {
        guard let list = scrollView, list.numberOfSections == 1 else { return }
        let timeline = timeline()
        let first = list.numberOfItems(inSection: 0) - 1 - timeline.count
        guard Self.leadingRows.contains(first) else { return }
        if var hold {
            let inset = list.adjustedContentInset
            let lowest = -inset.top
            let highest = max(lowest, list.contentSize.height + inset.bottom - list.bounds.height)
            switch hold.target {
            case .latest:
                Self.stop(list, at: highest)
                self.hold = nil
            case .row(let id, let top):
                guard let index = timeline.firstIndex(where: { $0.id == id }),
                    let frame = list.layoutAttributesForItem(
                        at: IndexPath(item: first + index, section: 0))?.frame
                else {
                    self.hold = nil
                    break
                }
                let rowTop = top + frame.height > 0 ? top : 0
                // A hand's drag or fling over a page keeps its own motion. Any
                // other — the list's animated correction of an offset a reset's
                // shorter content no longer reaches, a scroll to the top the
                // status bar started — is stopped where the row is put: left
                // running, it carries on from there to the new top.
                let keepsMotion = !hold.isReset && (list.isTracking || list.isDecelerating)
                if let placedMinY = hold.placedMinY {
                    let moved = frame.minY - placedMinY - (rowTop - hold.placedTop)
                    if !keepsMotion {
                        Self.stop(list, at: min(max(list.contentOffset.y + moved, lowest), highest))
                    } else if abs(moved) > 0.5 {
                        list.contentOffset.y += moved
                    }
                } else {
                    let target = min(max(frame.minY - rowTop - inset.top, lowest), highest)
                    if !keepsMotion {
                        Self.stop(list, at: target)
                    } else if abs(target - list.contentOffset.y) > 0.5 {
                        list.contentOffset.y = target
                    }
                    let number = hold.number
                    // Until the main actor next turns: the layout passes that
                    // draw the rows and size those it brings on screen run
                    // before then.
                    Task { [weak self] in
                        if self?.hold?.number == number { self?.hold = nil }
                    }
                }
                hold.placedMinY = frame.minY
                hold.placedTop = rowTop
                self.hold = hold
            }
        }
        if continuing {
            continuing = false
            Task { [weak self] in self?.continueIfAtTop() }
        }
    }

    /// Puts the offset at `y` and stops any animation of it: a set of the
    /// property alone is taken by a running one as a shift of its path.
    private static func stop(_ list: UIScrollView, at y: CGFloat) {
        list.setContentOffset(CGPoint(x: list.contentOffset.x, y: y), animated: false)
    }

    /// A page that left the reader at the top — it added nothing to read, or
    /// too little to fill a screen above them — or a chat still shorter than
    /// its screen gets the next page without the reader moving; so does a chat
    /// that became able to page with the reader at its top.
    private func continueIfAtTop() {
        guard let list = scrollView, list.window != nil, Self.isShort(list) || Self.isNearTop(list)
        else { return }
        pageBackOnItsOwn()
    }

    /// The content is shorter than the viewport.
    static func isShort(_ scrollView: UIScrollView) -> Bool {
        scrollView.contentSize.height
            < scrollView.bounds.height - scrollView.adjustedContentInset.top
            - scrollView.adjustedContentInset.bottom
    }

    /// At the bottom, with `TailObserver`'s slack.
    static func isAtLatest(_ scrollView: UIScrollView) -> Bool {
        scrollView.contentOffset.y + scrollView.bounds.height
            - scrollView.adjustedContentInset.bottom >= scrollView.contentSize.height - 32
    }

    /// Within a screen of the top: the page is asked for before the reader runs
    /// out of rows.
    static func isNearTop(_ scrollView: UIScrollView) -> Bool {
        scrollView.contentOffset.y + scrollView.adjustedContentInset.top
            <= scrollView.bounds.height
    }

    /// A zero-size view inside the collection view whose layout runs after the
    /// collection view's own, in the same pass.
    private final class Restorer: UIView {
        unowned let anchor: PageAnchor

        init(anchor: PageAnchor) {
            self.anchor = anchor
            super.init(frame: .zero)
            isUserInteractionEnabled = false
            isAccessibilityElement = false
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("not from a nib") }

        override func layoutSubviews() {
            super.layoutSubviews()
            anchor.restore()
        }
    }
}

/// Reads "has the reader reached the top" off the hosting scroll view, the way
/// `TailObserver` reads the bottom, from the head row, which is in the list only
/// near the top.
///
/// It asks for the page above when a hand is scrolling within a screen of the
/// top, or when the offset, moving up by more than any change of size explains,
/// arrives at the top — a scroll the reader asked for another way, the status
/// bar or VoiceOver. On its way there the move may be the list's own, as rows
/// above change; at the top it cannot be. Never on its first reading: opening a chat
/// lays it out at the top for an instant before it goes to the tail, and that is
/// not a reader arriving. A window whose content does not fill the screen asks
/// on its own, and a hand on it is the reader asking. When the chat becomes able
/// to page without the reader — the link is back, or the catch-up has ended —
/// with nothing on screen having moved, a reader whose ask went out and who has
/// not left the top since, or a chat still short, gets the page, judged by
/// `PageAnchor` once the list shows the rows published with it. Every ask is
/// deferred and re-checks the geometry when it runs, so nothing is written
/// during layout, and is dropped while `PageAnchor` holds a row in place: the
/// offset is moving with the list's update, not the reader. Once the row is let
/// go the probe reads again; after a page the anchor also judges the top.
struct HeadObserver: UIViewRepresentable {
    let anchor: PageAnchor
    let reachedTop: () -> Void
    let pageBackOnItsOwn: () -> Void

    func makeUIView(context: Context) -> Probe {
        Probe(anchor: anchor)
    }

    func updateUIView(_ probe: Probe, context: Context) {
        probe.reachedTop = reachedTop
        probe.pageBackOnItsOwn = pageBackOnItsOwn
    }

    final class Probe: UIView {
        let anchor: PageAnchor
        var reachedTop: () -> Void = {}
        var pageBackOnItsOwn: () -> Void = {}
        private weak var scrollView: UIScrollView?
        private var watchers: [NSKeyValueObservation] = []
        private var seen = false
        /// The reader's ask went out and they have not left the top since.
        private var arrived = false
        private var lastOffsetY = CGFloat.zero
        private var lastContentSize = CGSize.zero
        private var lastBoundsSize = CGSize.zero
        private var lastInsets = UIEdgeInsets.zero
        /// The one pending ask; a burst of readings replaces it.
        private var ask: Task<Void, Never>?

        init(anchor: PageAnchor) {
            self.anchor = anchor
            super.init(frame: .zero)
            isUserInteractionEnabled = false
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("not from a nib") }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            seen = false
            arrived = false
            ask?.cancel()
            guard window != nil else {
                watchers = []
                return
            }
            var view = superview
            while view != nil, !(view is UIScrollView) { view = view?.superview }
            guard let scrollView = view as? UIScrollView else { return }
            self.scrollView = scrollView
            anchor.attach(scrollView)
            anchor.letGo = { [weak self] in
                guard let self, self.window != nil, let scrollView = self.scrollView else { return }
                self.read(scrollView)
            }
            anchor.wake = { [weak self] in
                guard let self, self.window != nil else { return }
                self.wake()
            }
            watchers = [
                scrollView.observe(\.contentOffset, options: [.initial, .new]) {
                    [weak self] scrollView, _ in
                    MainActor.assumeIsolated { self?.read(scrollView) }
                },
                scrollView.observe(\.contentSize) { [weak self] scrollView, _ in
                    MainActor.assumeIsolated { self?.read(scrollView) }
                },
                scrollView.observe(\.bounds) { [weak self] scrollView, _ in
                    MainActor.assumeIsolated { self?.read(scrollView) }
                },
            ]
        }

        private func read(_ scrollView: UIScrollView) {
            let dy = scrollView.contentOffset.y - lastOffsetY
            let grown = scrollView.contentSize.height - lastContentSize.height
            let resized = scrollView.bounds.size != lastBoundsSize
                || scrollView.adjustedContentInset != lastInsets
            let wasAtTop = lastOffsetY + lastInsets.top <= 0.5
            lastOffsetY = scrollView.contentOffset.y
            lastContentSize = scrollView.contentSize
            lastBoundsSize = scrollView.bounds.size
            lastInsets = scrollView.adjustedContentInset
            let hand = scrollView.isTracking || scrollView.isDecelerating
            if PageAnchor.isShort(scrollView) {
                if hand {
                    readerAsks { PageAnchor.isShort($0) }
                } else {
                    later(pageBackOnItsOwn) { PageAnchor.isShort($0) }
                }
                return
            }
            guard seen else {
                seen = true
                return
            }
            guard PageAnchor.isNearTop(scrollView) else {
                arrived = false
                return
            }
            // The status bar's scroll eases in a pixel at a time, so the step
            // that arrives at the top can be a fraction of a point.
            let arrives = dy < 0 && !wasAtTop && Self.isAtTop(scrollView)
                && !resized && abs(grown) < -dy
            guard hand || arrives else { return }
            readerAsks { PageAnchor.isNearTop($0) }
        }

        private static func isAtTop(_ scrollView: UIScrollView) -> Bool {
            scrollView.contentOffset.y + scrollView.adjustedContentInset.top <= 0.5
        }

        /// The reader's own ask: once it goes out, they have come to the top.
        private func readerAsks(if still: @escaping (UIScrollView) -> Bool) {
            later({ [weak self] in
                self?.arrived = true
                self?.reachedTop()
            }, if: still)
        }

        /// A reader who came to the top, or a short chat. One opened at its
        /// latest with the top within a screen never went there.
        private func wake() {
            guard let scrollView, arrived || PageAnchor.isShort(scrollView) else { return }
            anchor.recheck()
        }

        private func later(_ action: @escaping () -> Void, if still: @escaping (UIScrollView) -> Bool) {
            ask?.cancel()
            ask = Task { [weak self] in
                guard !Task.isCancelled, let self, !self.anchor.isPlacing else { return }
                guard let scrollView = self.scrollView, still(scrollView) else { return }
                action()
            }
        }
    }
}

/// The row above the earliest event a chat holds: its own view, so the loading
/// flag repaints this row and never the list.
///
/// On a Mac that serves pages it is a spinner while a page is loading and
/// nothing otherwise, at one height either way: reaching it is how a reader
/// asks for earlier history, and its probe is what notices. Which kind of row
/// it is follows the chat's own window, set only by such a Mac — not the
/// daemon's profile, which is empty while the link reconnects. An older Mac's
/// chat keeps its "Load all".
private struct HistoryHead: View {
    let key: String
    let anchor: PageAnchor

    @Environment(AppModel.self) private var model

    var body: some View {
        if model.shown(for: key)?.windowStart != nil {
            let loading = model.shown(for: key)?.loadingPage == true
            ZStack {
                if loading { CCProgressRing(.md) }
            }
            .frame(maxWidth: .infinity)
            .frame(height: CC.size.controlMd)
            .background(
                HeadObserver(
                    anchor: anchor,
                    reachedTop: { model.reachedTop(key: key) },
                    pageBackOnItsOwn: { model.pageBackOnItsOwn(key: key) }))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(SessionWords.loadingEarlier)
            .accessibilityHidden(!loading)
        } else {
            CCGapMarker(
                label: model.isLoadingEarlier(key)
                    ? "Earlier history not loaded · Loading…"
                    : "Earlier history not loaded · Load all",
                actionLabel: "Load the earlier events",
                action: model.isLoadingEarlier(key) ? nil : { model.loadEarlier(key: key) })
        }
    }
}

/// The semantic timeline for one session, plus the two things you can do to it:
/// answer a card, or say something.
///
/// The bar is the header: its title is the project and the path, its one
/// trailing item the "…" menu with the changes and the link.
/// Handed the model of the machine the session is on, so everything done here
/// goes to that machine.
struct SessionDetailView: View {
    let route: SessionRoute
    /// A new session with another agent's model, from this one's settings sheet (`HostedSettingsSheet.onStartNew`).
    var onStartNew: (StartSeed) -> Void = { _ in }
    /// Opens another session by its key: a started session's main, from its strip.
    var onOpenSession: (String) -> Void = { _ in }

    @Environment(AppModel.self) private var model
    @Environment(Machines.self) private var machines
    @State private var openApproval: ApprovalItem?
    /// The note over the composer. **Never set inside `withAnimation`.** It
    /// changes the compose bar's height, and the bar is the timeline's bottom
    /// inset: changed inside an animation, the list animates its frame instead
    /// and, when that ends, puts its inset back without its offset — measured,
    /// a reader at the newest message thrown up by the whole inset (388pt over
    /// the keyboard) and scrolled back by the re-pin. Set plainly, the bar and
    /// the inset change together, in one step.
    @State private var composeResult: ComposeAttempt?
    /// The composer's last send whose answer never came (`.indeterminate`), asked
    /// once more when the link to the computer comes back: the same text under the
    /// same identity, so the computer says it was already typed (and the box clears)
    /// or types it the one time it never arrived. Only while the box holds exactly
    /// that text, within a minute of the send, and never for an ask-again's own
    /// answer. Editing or another send drops it. The run's (`RunDrafts.unanswered`), as the reply is.
    private var unansweredSend: UnansweredSend? {
        get { model.drafts(for: key)?.unanswered }
        nonmutating set { model.drafts(for: key)?.unanswered = newValue }
    }
    /// What is typed in the reply box and not sent: the run's (`RunDrafts.reply`), so it outlives this screen, as on
    /// the Mac.
    private var composeText: String {
        get { model.drafts(for: key)?.reply ?? "" }
        nonmutating set { model.drafts(for: key)?.reply = newValue }
    }
    @State private var askingAgain = false
    @State private var showHostedSettingsSheet = false
    @State private var showUsageSheet = false
    @State private var showCompactSheet = false
    @State private var compactSheetPrefill = ""
    @State private var showClearConfirm = false
    @State private var composeResultClearTask: Task<Void, Never>?
    @State private var sending = false
    /// The tail-following verdict — a box read only by `TailPill`, never by
    /// this body. See `TailWatch` for the measured limit cycle that scoping
    /// prevents.
    @State private var tailWatch = TailWatch()
    /// The decision a deep link or a route asked to land on, held until the
    /// card exists. `pendingApprovals` is filled by ingest after the frames
    /// arrive, so the id is routinely consumed before its card is there — on
    /// every launch, not only a slow one. Spent when the sheet opens, or when
    /// the screen goes; never on a miss.
    @State private var wantedRequestID: String?
    @State private var showDiff = false
    @State private var showLinkDetail = false
    @State private var confirmingEndRun = false
    /// Why End run did not go through, in the computer's words: said once.
    @State private var endRunNote: String?
    /// Prompt seq the reader asked to rewind back to; non-nil opens `RewindSessionSheet`.
    @State private var rewindTarget: RewindTarget?
    @State private var undoRevertError: String?
    @State private var appearedAt = Date()
    /// The composer's focus, owned here rather than inside the bar: the
    /// timeline gives the keyboard back on a tap of its own.
    @FocusState private var composerFocused: Bool
    /// Landscape: the bar's title is one line, the path beside the project.

    /// The run this screen is about. Everything on it — the timeline, the
    /// compose bar, the diff — is scoped to this one key, so a
    /// `cc-1` that exits while the screen is open cannot hand the screen to its
    /// successor.
    private var key: String { route.key }
    private var shown: SessionState.Shown? { model.shown(for: key) }
    private var summary: SessionSummary? { model.shownSummary(for: key) }
    /// What to call this run — see `RunLabel`. The same words the fleet row,
    /// the card and the lock screen use.
    private var label: RunLabel { model.runLabel(for: key) }

    /// The session's project as ccd names it (`project_label`): its repository's name inside one, so one project has
    /// one name.
    private var project: String { label.project }

    var body: some View {
        VStack(spacing: 0) {
            startedByStrip
            undoCodeRevertStrip
            // **The header is the bar.** The session's title and where it runs are the bar's title, its changes and
            // the rest one tap away at its end, so the conversation starts where the bar stops. What the header
            // carried only sometimes — a Codex turn's Stop, the permission note, an ended run's resume command —
            // still shows, under the bar, while it applies.
            sessionNotices

            if shown != nil {
                SessionTimeline(
                    key: key, tailWatch: tailWatch,
                    openApproval: $openApproval, showLinkDetail: $showLinkDetail,
                    composerFocused: $composerFocused,
                    onRewind: model.canRewind(sessionKey: key)
                        ? { seq in rewindTarget = RewindTarget(seq: seq) } : nil
                )
                .onAppear { openWantedApproval() }
            } else if model.resolveSessionKey(reference: key) == key {
                // The computer's list names the run; a catch-up still holds it off the screen.
                catchingUp
            } else {
                notInTheList
            }
        }
        .background(CC.color.bg)
        .environment(\.openSession, OpenSessionAction(open: onOpenSession))
        .ccNavigationChrome()
        // Empty: the title is the bar's principal item, the project over its
        // path, which a title string cannot draw.
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) { barTitle }
            ToolbarItem(placement: .topBarTrailing) { changesButton }
                .ccPlainToolbarItem()
            ToolbarItem(placement: .topBarTrailing) { moreMenu }
                .ccPlainToolbarItem()
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                // A session that takes no reply has no reply box, as on the Mac: one quiet line in its place says it
                // has ended, and on what model, which the Mac names in its pane heading.
                if summary?.takesNoReply == true {
                    EndedLine(model: model, key: key)
                } else {
                    if let palette = paletteContent {
                        CommandPalette(content: palette, onAction: route)
                    }
                    // The box writes into the run's drafts, so it is drawn while the screen lists the run, as on
                    // the Mac.
                    if let drafts = model.drafts(for: key) {
                        SessionComposeBar(
                            key: key,
                            text: Bindable(drafts).reply,
                            result: composeResult,
                            sending: sending,
                            runLabel: label.spoken,
                            summary: summary,
                            onWhy: { showLinkDetail = true },
                            onSend: send,
                            onSettings: { showHostedSettingsSheet = true },
                            onUsage: { showUsageSheet = true },
                            focused: $composerFocused)
                    }
                }
            }
            // One ground under the whole block, so the conversation ends at its top edge and never shows through.
            .background { BottomBlockGround() }
            .onChange(of: composeText) { old, new in
                // If the draft has moved off the words it held — the same
                // normalisation the send's mutation key uses, so a whitespace-only
                // edit is not a move — the send kept under those words is no longer
                // this draft's retry: drop its identity, so the same words typed
                // later are a new send.
                model.abandonHeldSend(whenDraftChangesFrom: old, to: new, in: key)
                unansweredSend = nil
                // Editing is the user's next act; a standing failure
                // note has been read. A landed outcome's note retires itself.
                if composeResult?.clearsOnEdit == true { composeResult = nil }
            }
            .onChange(of: model.composerRestore[key]) { _, restore in
                // A send a live Stop cancelled hands its text back here — but only into an EMPTY
                // composer, so a draft the person is typing now is never overwritten. Consumed
                // either way, so the words are offered once; the dropped identity (C2) makes the
                // resend fresh. The row keeps reading "Not sent: stopped" regardless.
                guard let restore else { return }
                if composeText.isEmpty { composeText = restore }
                model.consumeComposerRestore(for: key)
            }
        }
        // A new handshake is the link back: the unanswered send is asked again.
        .onChange(of: model.connection.generation) { _, _ in askUnansweredAgain() }
        .sheet(isPresented: $showHostedSettingsSheet) {
            HostedSettingsSheet(sessionKey: key, onLanded: consumeDraft, onStartNew: onStartNew)
                .environment(model)
                .ccConfirmationHost()
                .ccTallSheet()
        }
        .sheet(isPresented: $showUsageSheet) {
            UsageSheet(sessionKey: key)
                .environment(model)
                .ccResizableSheet()
        }
        .sheet(isPresented: $showCompactSheet) {
            CompactSheet(sessionKey: key, prefill: compactSheetPrefill, onLanded: consumeDraft)
                .environment(model)
                .ccFittedSheet()
        }
        .sheet(item: $rewindTarget) { target in
            RewindSessionSheet(sessionKey: key, promptSeq: target.seq)
                .environment(model)
                .ccTallSheet()
        }
        .ccConfirmation(isPresented: $showClearConfirm) {
            CCConfirmation(
                title: ClearConfirmation.ask.title, message: ClearConfirmation.ask.message,
                answers: [
                    .init(title: ClearConfirmation.ask.cancel, kind: .cancel, id: "session.clear.cancel"),
                    .init(title: ClearConfirmation.ask.confirm, kind: .destructive, id: "session.clear.confirm") {
                        performClear()
                    },
                ])
        }
        .ccConfirmation(isPresented: $confirmingEndRun) {
            let ask = FleetWords.endAsk(label.inline, agent: summary?.agent.displayName ?? "The agent")
            return CCConfirmation(
                title: ask.title, message: ask.message,
                answers: [
                    .init(title: ask.cancel, kind: .cancel, id: "endRun.cancel"),
                    .init(title: ask.confirm, kind: .destructive, id: "endRun.confirm") { endRun() },
                ])
        }
        .ccConfirmation($endRunNote) { note in
            CCConfirmation(
                title: FleetWords.endFailedTitle, message: note,
                answers: [.init(title: "OK", kind: .ok, id: "endRun.ok")])
        }
        .ccConfirmation($undoRevertError) { note in
            CCConfirmation(
                title: "Couldn’t undo code revert", message: note,
                answers: [.init(title: "OK", kind: .ok, id: "undoCodeRevert.ok")])
        }
        .sheet(item: $openApproval) { approval in
            // `openApproval` is only the sheet's IDENTITY (and a last-known
            // display). `DecisionCardView` re-derives the authoritative, live
            // card from `AppModel.shownApproval(...)` on every render, so a
            // crash-recovery rebuild, a resolution, or the session leaving the
            // fleet all reach the open sheet: the outcome wins the banner and the
            // action bar disables, or — with no live backing at all — the card
            // shows a non-actionable "no longer available" state. It can never
            // present a frozen actionable snapshot.
            DecisionCardSheet(approval: approval)
                .environment(model)
        }
        .sheet(isPresented: $showDiff) {
            DiffSheet(key: key)
                .environment(model)
        }
        .sheet(isPresented: $showLinkDetail) { LinkHealthSheet() }
        .onAppear {
            appearedAt = Date()
            model.markReviewed(key)
            if let requestID = route.openRequestID { wantedRequestID = requestID }
            consumeDeepLink()
            openWantedApproval()
            // A session this phone just started with nothing to say yet opens
            // ready to type into.
            if route.focusComposer { composerFocused = true }
            #if DEBUG
                model.seedFixtureFiles(key)
            #endif
        }
        .onDisappear {
            model.markReviewed(key)
            composeResultClearTask?.cancel()
            wantedRequestID = nil
        }
        .onChange(of: machines.pendingDeepLink) { _, _ in consumeDeepLink() }
        // A name that waited out a catch-up is resolved at its release.
        .onChange(of: model.isCatchingUp) { _, _ in consumeDeepLink() }
        // The card the link named arriving is the moment to open it.
        .onChange(of: shown?.pendingApprovals.map(\.card.requestID) ?? []) { _, _ in
            openWantedApproval()
        }
    }

    // MARK: Bar

    /// **Who this is, as the bar's title**: the session's title (its first message, else its folder), and under it,
    /// on one line, where it runs: the folder › the branch · the computer, by the Mac's or Linux's mark. Each part stays
    /// on one line; short of room the branch (in its middle) and the computer (at its end) give way together, the folder
    /// last. It stops growing where iOS's own bar titles do, since a bar has one height. A long press copies the whole
    /// path.
    private var barTitle: some View {
        let branch = summary?.gitBranch?.displaySafe
        let computer = model.machineName
        return VStack(alignment: .leading, spacing: 1) {
            Text(verbatim: summary?.title ?? label.project)
                .ccType(CC.type.rowTitle)
                .foregroundStyle(CC.text.primary)
                .lineLimit(1)
                .truncationMode(.tail)
            HStack(spacing: 4) {
                Text(verbatim: project).lineLimit(1).truncationMode(.tail).layoutPriority(2)
                if let branch {
                    Text(verbatim: "›").foregroundStyle(CC.text.tertiary)
                    Text(verbatim: branch).font(.system(size: 11.5, design: .monospaced))
                        .lineLimit(1).truncationMode(.middle).layoutPriority(1)
                }
                if let computer {
                    Text(verbatim: "·").foregroundStyle(CC.text.tertiary)
                    Image(systemName: model.machineOS == "linux" ? "server.rack" : "desktopcomputer")
                        .font(.system(size: 10)).accessibilityHidden(true)
                    Text(verbatim: computer).lineLimit(1).truncationMode(.tail).layoutPriority(1)
                }
            }
            .ccType(CC.type.footnote)
            .foregroundStyle(CC.text.secondary)
        }
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        // From the back button, however short: the bar centres its title item.
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onLongPressGesture {
            if let summary { CCPasteboard.copy(summary.cwd) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            [summary?.title ?? project, project, branch.map { "branch \($0)" }, computer.map { "on \($0)" }]
                .compactMap { $0 }.joined(separator: ", "))
        .accessibilityIdentifier("session-title")
    }

    /// **The session's changes, at the bar's end**: the Mac's changes mark (a right sidebar) and +N −M uncommitted, its
    /// sheet a tap away. Never cut, on every session; with no count read yet, the mark alone.
    private var changesButton: some View {
        Button {
            showDiff = true
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "sidebar.right").font(.system(size: 13)).accessibilityHidden(true)
                if let diff = summary?.diffStat {
                    Text(verbatim: "+\(diff.added)").foregroundStyle(CC.color.success)
                    Text(verbatim: "−\(diff.removed)").foregroundStyle(CC.color.danger)
                }
            }
            .ccType(CC.type.monoSmall)
            .foregroundStyle(CC.text.secondary)
            .fixedSize()
            .ccHitTarget()
        }
        .buttonStyle(.plain)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .accessibilityLabel("Changes")
        .accessibilityValue(summary?.diffStat.map { "\($0.added) lines added, \($0.removed) removed" } ?? "")
        .accessibilityIdentifier("session-changes")
    }

    /// The run as it was when End run was confirmed; the row reads Stopping once ccd takes it.
    private func endRun() {
        guard let summary else { return }
        Task { endRunNote = await model.endRun(summary) }
    }

    /// **Everything the bar does not show, one tap away**: Compact and Clear where the agent has them, the link's
    /// health (the computer is named in the title), and last, on a live run CodeConnect started, End run.
    private var moreMenu: some View {
        return Menu {
            // A Claude or Antigravity run started from the app takes its agent's
            // own Compact, and Claude's its Clear, as the Mac's reply box offers
            // them: agy has no clear.
            if case .hostedLive = model.runSettings(for: key), let agent = summary?.agent,
                agent == .claude || agent == .antigravity
            {
                Button {
                    compactSheetPrefill = ""
                    showCompactSheet = true
                } label: {
                    Label("Compact…", image: "arrows-in")
                }
                if agent == .claude {
                    Button {
                        showClearConfirm = true
                    } label: {
                        Label("Clear…", image: "eraser")
                    }
                }
            }
            if !model.sampleFleetActive {
                Button {
                    showLinkDetail = true
                } label: {
                    Label("Link health", image: "desktop")
                }
            }
            // Ending a run cannot be undone, so it is last, and asks first.
            if let summary, model.canEndRun(summary) {
                // iOS draws a menu's destructive item in its own red and draws
                // a coloured label in plain white, so this red is the system's.
                Button(role: .destructive) {
                    confirmingEndRun = true
                } label: {
                    Label("End session", image: "power")
                }
            }
        } label: {
            CCIcon("dots-three", size: CC.size.icon, weight: .semibold)
                .foregroundStyle(CC.text.primary)
                .frame(width: CC.size.controlSm, height: CC.size.controlSm)
                .background(CC.color.surfaceRaised, in: Capsule())
                .overlay { Capsule().strokeBorder(CC.color.border, lineWidth: CC.stroke.hairline) }
                .ccHitTarget()
        }
        // Plain: a bar otherwise sets a menu's label in a 56x36 button of its
        // own, under the 44pt target.
        .menuStyle(.button)
        .buttonStyle(.plain)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .accessibilityLabel("More")
        .accessibilityIdentifier("session-more")
        .accessibilityShowsLargeContentViewer()
    }

    /// A started session's main, on its own strip under the bar (pick 2 B, board fix-p-started): "Started by “…”" with
    /// the main's short title (`StartAskWords.shortTitle`), a chevron; a tap opens it. VoiceOver reads the whole title. Nothing when the session wasn't started by one, or its main isn't
    /// listed.
    @ViewBuilder
    private var startedByStrip: some View {
        if let main = summary?.startedBy?.sessionUID,
            let row = machines.fleet.first(where: { $0.summary.sessionUID == main })
        {
            let title = row.title
            Button {
                onOpenSession(row.summary.sessionKey)
            } label: {
                HStack(spacing: CC.space.sm) {
                    CCIcon("arrow-elbow-down-right", size: 13)
                        .foregroundStyle(CC.text.tertiary)
                        .accessibilityHidden(true)
                    Text(verbatim: StartAskWords.startedByHeader(StartAskWords.shortTitle(title)))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: CC.space.xs)
                    CCIcon("caret-right", size: 12, weight: .semibold)
                        .foregroundStyle(CC.text.tertiary)
                        .accessibilityHidden(true)
                }
                .ccType(CC.type.footnote)
                .foregroundStyle(CC.text.secondary)
                .padding(.horizontal, CC.space.md)
                .padding(.vertical, CC.space.sm)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .background(CC.color.surface)
            .overlay(alignment: .bottom) { CCHairline() }
            .accessibilityLabel(StartAskWords.startedByHeader(title))
            .accessibilityHint("Opens that session")
            .accessibilityIdentifier("session-started-by")
        }
    }

    /// Persistent 1-click Undo Code Revert strip whenever a pre-revert backup snapshot is available.
    @ViewBuilder
    private var undoCodeRevertStrip: some View {
        if let undo = model.undoCodeRevertState(for: key) {
            HStack(spacing: CC.space.sm) {
                CCIcon("clock-counter-clockwise", size: 14, weight: .semibold)
                    .foregroundStyle(CC.color.warning)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: CC.space.xxs) {
                    Text(RewindWords.undoBannerTitle)
                        .ccType(CC.type.footnote.weight(.semibold))
                        .foregroundStyle(CC.text.primary)
                    Text(RewindWords.undoBannerSubtitle)
                        .ccType(CC.type.footnote)
                        .foregroundStyle(CC.text.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: CC.space.xs)
                CCButton(
                    RewindWords.undoButtonTitle,
                    variant: .secondary,
                    size: .sm,
                    isLoading: model.isUndoingCodeRevert(for: key)
                ) {
                    performUndoCodeRevert(undo)
                }
                .accessibilityIdentifier("session-undo-code-revert")
            }
            .padding(.horizontal, CC.space.md)
            .padding(.vertical, CC.space.sm)
            .background(CC.color.surface)
            .overlay(alignment: .bottom) { CCHairline() }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("session-undo-code-revert-banner")
        }
    }

    private func performUndoCodeRevert(_ undo: UndoCodeRevertState) {
        guard !model.isUndoingCodeRevert(for: key) else { return }
        Task {
            do {
                switch try await model.undoCodeRevert(sessionKey: key, opID: undo.opID) {
                case .applied, .duplicate:
                    break
                case .refused(let reason), .failed(let reason):
                    undoRevertError = reason
                case .unknown(let status):
                    undoRevertError = "Unrecognised response status: \(status)"
                }
            } catch {
                undoRevertError = error.localizedDescription
            }
        }
    }

    /// **What the header carried only sometimes**, under the bar and only while
    /// it applies: an ended run's resume command, the permission note, and a
    /// Codex turn's Stop.
    @ViewBuilder
    private var sessionNotices: some View {
        let notice = SessionState.silentNotice(permissionMode: model.permissionMode(for: key))
        let resumeCommand = summary?.resumeCommand
        if notice != nil || resumeCommand != nil || model.stopUnavailable(for: key) == nil {
            VStack(alignment: .leading, spacing: 0) {
                // **An ended run is not a dead end.** Claude Code keeps its own
                // transcript under `~/.claude/projects`, so the conversation
                // outlives our record of it and can be picked up at the computer.
                // Shown only when the daemon recorded the id, which it learns
                // from the agent host's first message — a run that died before
                // that may not have one, and a command with a blank id would be
                // worse than none.
                //
                // Only for an ended run the next message does not relaunch: a
                // relaunchable one opens its composer instead, so this manual
                // command would be a second, worse path.
                if let resumeCommand {
                    VStack(alignment: .leading, spacing: CC.rhythm.text) {
                        Text(SessionWords.pickUpAtComputer)
                            .ccType(CC.type.footnote)
                            .foregroundStyle(CC.text.secondary)
                        CCMonoBlock(resumeCommand)
                    }
                }
                // Stated here rather than left to be inferred from an empty
                // screen. `textTertiary`, not a banner and not a warning:
                // deciding for itself is a thing the operator chose, and a
                // product that shouts about a deliberate setting teaches
                // people to ignore the places it shouts.
                if let notice {
                    Text(notice)
                        .ccType(CC.type.footnote)
                        .foregroundStyle(CC.text.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, CC.space.xxs)
                        .accessibilityIdentifier("session-permission-notice")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, CC.space.md)
            .padding(.vertical, CC.space.sm)
            .background(CC.color.surface)
            .overlay(alignment: .bottom) { CCHairline() }
        }
    }

    /// A deep link aimed at *this* session opens what it asked for.
    private func consumeDeepLink() {
        switch machines.pendingDeepLink {
        case .diff(let reference) where addresses(reference):
            _ = machines.consumeDeepLink()
            showDiff = true
        case .session(let reference, let requestID) where addresses(reference):
            _ = machines.consumeDeepLink()
            if let requestID { wantedRequestID = requestID }
            openWantedApproval()
        default:
            break
        }
    }

    /// Open the decision a link or a route asked for, if its card is here.
    /// A miss keeps the request standing; `pendingApprovals` changing is what
    /// asks again.
    private func openWantedApproval() {
        guard let requestID = wantedRequestID, let shown,
            let approval = shown.pendingApprovals.first(where: { $0.card.requestID == requestID })
        else { return }
        wantedRequestID = nil
        openApproval = approval
    }

    /// Does this link mean *this* run? A link carries a reference — a uid or a
    /// tmux name — and the model resolves a name the way the daemon does.
    private func addresses(_ reference: String) -> Bool {
        (model.resolveSessionKey(reference: reference) ?? reference) == key
    }

    private var catchingUp: some View {
        VStack {
            CCEmptyState(
                glyph: "clock",
                title: SessionWords.catchingUp(with: model.machineName),
                message: SessionWords.catchingUpMessage)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .padding(.top, CC.space.xxl)
        .background(CC.color.bg)
    }

    private var notInTheList: some View {
        VStack {
            CCEmptyState(
                glyph: "folder-dashed",
                title: "Not on your computer’s list",
                message:
                    "This session may have exited, or CodeConnect on your computer restarted since the link was made.",
                tone: .warning)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .padding(.top, CC.space.xxl)
        .background(CC.color.bg)
    }

    // MARK: Compose

    /// The palette's own visibility rule, gated on the keyboard being up.
    /// Catalog fetching keys off any leading `/` (broader than visibility on
    /// purpose — send-time classification needs the catalog even when the
    /// palette shows nothing).
    private var paletteContent: SlashPalette.Content? {
        guard composerFocused else { return nil }
        // **Claude Code's slash vocabulary, on a Claude session only.**
        //
        // `/model`, `/effort`, `/compact`, `/clear`, `/cost` are that binary's
        // built-ins. Offered on a Codex session they are wrong in both
        // directions: the palette would open a Claude sheet for a command that
        // session has never heard of, and the injection behind it is a
        // `send_text` the Mac refuses by name. A leading `/` on a Codex session
        // is just a message that happens to start with a slash, and it goes
        // through `compose` like any other.
        guard summary?.isCodex != true else { return nil }
        return SlashPalette.content(for: composeText, agent: summary?.agent ?? .claude)
    }

    /// One place to show a compose outcome that did not go through `send()` —
    /// the same note strip, the same persistence rule: a landed outcome's note
    /// (only a recovered composer has one) retires itself after four seconds,
    /// while a refusal stands until the text
    /// changes or another attempt begins. A blocked command's explanation
    /// vanishing mid-read was a shipped defect, not a style choice.
    private func noteComposeResult(_ result: ComposeAttempt) {
        composeResult = result
        composeResultClearTask?.cancel()
        if result.landed {
            composeResultClearTask = Task {
                try? await Task.sleep(for: .seconds(4))
                guard !Task.isCancelled else { return }
                composeResult = nil
            }
        }
    }

    /// One router for both doors: a palette tap hands over the same
    /// `CommandAction` a typed send resolves to, so the tap and the text can
    /// never behave differently. The composer draft survives every route —
    /// the sheets consume it via `onLanded` only once keystrokes actually
    /// land on the Mac; a cancelled sheet leaves the draft exactly as typed.
    private func route(_ action: CommandAction) {
        switch action {
        case .nativeModel, .nativeEffort:
            // One sheet for model, effort and mode, its menus validated by the daemon; a run it cannot
            // set says so there.
            showHostedSettingsSheet = true
        case .nativeDiff:
            // The app renders the working tree itself; typing the Mac's own
            // `/diff` would open a view of something already on this screen.
            composeText = ""
            showDiff = true
        case .nativeCompact(let prefillInstructions):
            compactSheetPrefill = prefillInstructions
            showCompactSheet = true
        case .nativeClear:
            showClearConfirm = true
        case .blocked(_, let reason):
            noteComposeResult(.refused(reason))
        case .passThrough:
            break
        }
    }

    /// A landed native operation consumes the draft that opened it — a
    /// stale `/model` left behind a successful sheet was a shipped defect.
    private func consumeDraft() {
        composeText = ""
    }

    // MARK: - Codex

    /// **Say something to a Codex session.**
    ///
    /// The draft is consumed on `started`, `steered` and `duplicate` — every arm
    /// where the words are known to have landed once — and kept on a refusal and
    /// on `indeterminate`. Kept on `indeterminate` deliberately: the write may
    /// have landed, so the reader is shown the daemon's sentence and left
    /// holding their own text, rather than having it silently thrown away by a
    /// phone that could not say whether it arrived.
    private func sendToCodex(_ text: String) {
        sending = true
        composeResult = nil
        composeResultClearTask?.cancel()
        Task {
            let result = await model.composeToCodex(sessionKey: key, text: text, files: true)
            sending = false
            // Otherwise the draft is kept. On a refusal it can be retried as-is;
            // on an outcome nobody can account for the send path now refuses an
            // unchanged retry outright, so keeping the words is what lets the
            // reader edit them into a different message rather than losing what
            // they wrote.
            if result?.landed == true {
                if Self.landedSendConsumesDraft(current: composeText, submitted: text) {
                    composeText = ""
                }
                tailWatch.arrive()
            }
        }
    }

    /// `/clear`, past its confirmation. A landed send says nothing;
    /// "Conversation cleared." appears in the timeline when the
    /// rotated transcript's own `/clear` entry arrives — the observable
    /// fact, in the place records live.
    private func performClear() {
        sending = true
        composeResult = nil
        composeResultClearTask?.cancel()
        Task {
            let result = await model.sendClearCommand(to: key)
            sending = false
            if result.landed {
                consumeDraft()
                tailWatch.arrive()
            }
            noteComposeResult(result)
        }
    }

    /// What a landed send does to the composer: it empties the box only when the
    /// box still holds exactly the words that were sent. Anything typed while the
    /// send was out is the next message, not this one, and stays. The Mac does
    /// the same (Composer.swift, `kept.reply == draft`).
    static func landedSendConsumesDraft(current: String, submitted: String) -> Bool {
        current == submitted
    }

    private func send() {
        let text = composeText
        let again = askingAgain
        askingAgain = false
        // A Codex session's message, a native command's own control (measured:
        // the Mac-side picker forms lock the composer), or typed text. Claude
        // Code's slash vocabulary is never applied to a Codex session: the app
        // would open a Claude sheet for a command that session has never heard
        // of, and the Mac would refuse the injection anyway.
        switch model.submission(of: text, to: key) {
        case .codex:
            sendToCodex(text)
            return
        case .command(let action):
            route(action)
            return
        case .claude:
            break
        }
        sending = true
        composeResult = nil
        composeResultClearTask?.cancel()
        unansweredSend = nil
        let generation = model.connection.generation
        let sentAt = Date()
        Task {
            let result = await model.send(text: text, to: key, files: true)
            sending = false
            composeResult = result
            if case .indeterminate = result, !again {
                unansweredSend = UnansweredSend(text: text, sentAt: sentAt)
                // The link may have come back while this send waited.
                if model.connection.generation != generation { askUnansweredAgain() }
            }
            // Otherwise the text stays — and so does the note. Four seconds is
            // too short for actionable failure information; it clears when the
            // text changes or another attempt begins. For `.indeterminate`, the
            // model kept the identity, so pressing send again is a recognisable
            // retry, not a second typing.
            if result.landed {
                // Never optimistic: the field clears only on a landed
                // mutation — and an earlier attempt's landing is a landing.
                // Speaking is following: the reply lands at the tail.
                if Self.landedSendConsumesDraft(current: composeText, submitted: text) {
                    composeText = ""
                }
                tailWatch.arrive()
                // A landed outcome's note retires itself.
                composeResultClearTask = Task {
                    try? await Task.sleep(for: .seconds(4))
                    guard !Task.isCancelled else { return }
                    composeResult = nil
                }
            }
        }
    }

    /// Ask the unanswered send once more (see `unansweredSend`), through `send`.
    private func askUnansweredAgain() {
        guard let unanswered = unansweredSend,
            model.asksAgain(unanswered, to: key, draft: composeText, sending: sending)
        else { return }
        unansweredSend = nil
        askingAgain = true
        send()
    }
}

/// The session's timeline: its own view, so what the rest of the screen holds
/// — the draft being typed, the sheets, composer focus — does not re-run it.
///
/// Typing changes `SessionDetailView`'s state, and while this was a function
/// of that view every such change re-ran the list: measured, 5 typed
/// characters re-evaluated it 3 times, at ~22ms of main thread each on a
/// 3000-row timeline. Its inputs are the session, the tail watch and bindings
/// to the few things it sets, none of which typing touches.
private struct SessionTimeline: View {
    let key: String
    let tailWatch: TailWatch
    @Binding var openApproval: ApprovalItem?
    @Binding var showLinkDetail: Bool
    var composerFocused: FocusState<Bool>.Binding
    var onRewind: ((UInt64) -> Void)? = nil

    @Environment(AppModel.self) private var model
    /// Every tool label's width in this timeline, so every command beside one
    /// starts on the same edge. See `CCToolColumn`.
    @State private var toolLabelWidths: Set<CGFloat> = []
    @State private var pageAnchor = PageAnchor()

    /// What is on screen for this run, read here so a publication re-runs this
    /// body and not the screen around it.
    private var state: SessionState.Shown { model.shown(for: key) ?? .empty }

    var body: some View {
        ScrollViewReader { proxy in
            // The pill rides an overlay, never a stack: an overlay is
            // positioned after its base and cannot feed back into the base's
            // layout, while a ZStack sizes itself from all children — and
            // that coupling, with an animated sibling over this scroll view,
            // was measured as a permanent layout loop (identical frames 175s
            // apart, ages frozen, `explicitAlignment` pegged in `sample`).
            scrollBody(proxy: proxy)
                .overlay(alignment: .bottomTrailing) { jumpToLatest(proxy) }
        }
    }

    private func scrollBody(proxy: ScrollViewProxy) -> some View {
            // A `List`, drawn to look like a plain stack, **not** a
            // `ScrollView` over a `LazyVStack`. The lazy stack estimated its
            // content height from the rows it had realized, and a row taller
            // than about half the screen — an expanded message, a failed
            // tool's output — threw the estimate: scrolling back down over
            // one, the reported height swung between 1439 and ~1870pt on every
            // 9pt of offset, and the main thread then did not come back in the
            // 400s a UI test waited (`sample`: one `GraphHost.flushTransactions`
            // spinning in `LazySubviewPlacements` and the lazy cache's prefetch
            // transactions). A collection view measures the rows it shows and
            // was measured not to freeze on either kind of row. Measured in the
            // app (-O build, simulator, main thread busy time, 3 runs each),
            // opening a 3000-entry session costs what the lazy stack did —
            // 0.57–0.61s against 0.53–0.62s — and a new event 77–82ms against
            // 85–105ms; that holds only with one list row per entry, below. An
            // eager `VStack` also cured the freeze but took ~3s to open 3000.
            List {
                Group {
                    SessionBanner(key: key) { showLinkDetail = true }

                    if state.headTruncated {
                        // At its position in time — the very top — rather than
                        // as a banner floated above the list.
                        HistoryHead(key: key, anchor: pageAnchor)
                    }

                    if state.timeline.isEmpty {
                        emptyTimeline
                    }

                    // **One entry, one list row**, the gap marker folded into
                    // the row it follows. A closure that yields one view or two
                    // is a variable number of rows, and `List` then has to
                    // evaluate every entry to count them: measured at 3000
                    // entries, opening took 1.04–1.15s with the marker as a row
                    // of its own and 0.57–0.61s with it folded in.
                    // Drawn rows, not items: a reply already ends its turn, so
                    // its "Turn complete" row is left out (`TimelineBuilder.drawn`).
                    let rows = PhoneRows.drawn(state.timeline, agent: model.shownSummary(for: key)?.agent)
                    ForEach(Array(rows.enumerated()), id: \.element.id) { index, item in
                        VStack(alignment: .leading, spacing: 0) {
                            TimelineRow(
                                item: item, profile: model.daemonProfile,
                                summary: model.shownSummary(for: key),
                                linkReason: model.actionsBlockedReason,
                                // Fired *before* the collapse — see
                                // `AgentMessageRow` — so the target is the row in
                                // its expanded geometry, which is always reachable.
                                // Anchored `.top`: the message the reader was
                                // inside comes back under their eyes, and the
                                // height that vanishes goes from below it.
                                //
                                // Collapsing is choosing where to read, too: the
                                // guard goes up first, or the re-pin that brings a
                                // following reader back to the tail would undo the
                                // anchor.
                                onCollapse: { id in
                                    tailWatch.leave()
                                    proxy.scrollTo(id, anchor: .top)
                                },
                                // Expanding is choosing to read history: raise
                                // the away guard this instant, or an event
                                // landing in the next 400ms scrolls the reader
                                // through the whole message they just opened.
                                onExpand: { tailWatch.open() },
                                onRewind: onRewind
                            ) { approval in
                                openApproval = approval
                            }
                            // 8pt inside a turn, 20pt between turns. One rule, and it
                            // does more for readability than any amount of styling.
                            .padding(.top, topSpacing(at: index, in: rows))

                            if let gap = state.gap, index == gap.index(in: rows) {
                                CCGapMarker(
                                    label: gap.message,
                                    actionLabel: "Dismiss this notice",
                                    action: { model.dismissGap(key) })
                            }
                        }
                        .id(item.id)
                    }

                    // The scroll target for "go to the latest" — nothing but
                    // an identity; the at-the-tail verdict lives in
                    // `TailObserver`, off the real scroll offset. No breathing
                    // room under it: the reply box's own top padding is the
                    // space between the last line and its rim.
                    //
                    // The probe rides this row because it must sit inside the
                    // collection view to walk up to it. A row exists only near
                    // the viewport, and this is the row that has to: every
                    // arrival at the tail and every departure from it happens
                    // with the tail on screen — a hand scrolling away, and
                    // equally the tail sliding off under a still reader when
                    // the last row grows or the keyboard shrinks the view,
                    // which is the moment `TailObserver` re-pins it.
                    Color.clear
                        .frame(height: 1)
                        .background(TailObserver(watch: tailWatch, anchor: pageAnchor))
                        .id(Self.tailAnchor)
                }
                // No list chrome at all: the page margin the stack's padding
                // gave, no separators, the screen's own ground, and rows as
                // short as their content.
                .listRowInsets(
                    EdgeInsets(top: 0, leading: CC.space.md, bottom: 0, trailing: CC.space.md))
                .listRowSeparator(.hidden)
                .listRowBackground(CC.color.bg)
            }
            .listStyle(.plain)
            .environment(\.defaultMinListRowHeight, 0)
            .scrollContentBackground(.hidden)
            .scrollIndicators(.hidden)
            // The Apple-standard dismissal pair. The drag tracks the keyboard
            // interactively; the tap fires only where nothing more specific
            // claims it — rows' buttons, links and text selection all win the
            // gesture arbitration, so this is precisely "tapping the empty
            // background" and never a stolen control tap.
            .scrollDismissesKeyboard(.interactively)
            // Simultaneous, not exclusive: with the keyboard up the visible
            // timeline is mostly selectable text, which consumes an exclusive
            // tap — measured, the "background" tap never fired. Simultaneous
            // lets a tap on prose or true background dismiss while buttons
            // keep winning their own taps; the keyboard-owning field itself is
            // outside this subtree, so typing never self-dismisses.
            .simultaneousGesture(TapGesture().onEnded { composerFocused.wrappedValue = false })
            // Named so a UI test can tell this scroll view from the keyboard's
            // own input-assistant bar, which is also a scroll view and wins
            // `firstMatch` while the keyboard is up — measured, and exactly the
            // kind of impostor a coordinate tap then presses keys on.
            .accessibilityIdentifier("session-timeline")
            // Rows that open more of themselves on a tap say so first, as a
            // message's "Show more" does through `onExpand`.
            .environment(\.tailWatch, tailWatch)
            .ccCollectsToolColumn(into: $toolLabelWidths)
            .background(CC.color.bg)
            .onChange(of: TimelineEnd(state.timeline, drawnThrough: state.drawnThrough)) { old, new in
                // A catch-up that landed has set the count once already.
                guard !pageAnchor.takePillSet() else { return }
                // `isAway`, not `!following`: events landing inside the
                // departure debounce belong to "while you were away" too —
                // gated on the settled flag alone they went uncounted and
                // the pill said "Latest" over rows never seen.
                guard tailWatch.isAway else { return }
                tailWatch.newSinceLeaving += TimelineEnd.rowsAfter(
                    old, in: PhoneRows.drawn(state.timeline, agent: model.shownSummary(for: key)?.agent))
            }
            .onChange(of: model.isReadyToPage(key)) { _, ready in
                if ready { pageAnchor.wake() }
            }
            // The follow trigger is the tail *item*, not the count: the
            // builder merges some events into the row they belong to, so the
            // last row can grow with no append — count would sit still while
            // the anchor is pushed out of view, until `TailObserver`'s re-pin
            // a debounce later. Any change to the last item — new row or
            // grown row — is exactly "the tail moved".
            .onChange(of: state.timeline.last) { _, _ in
                let quiet = pageAnchor.takeQuietFollow()
                // `isAway`, not `following`: the settled flag lags a real
                // departure by the debounce, and an event landing in that
                // lag must not yank a reader who just scrolled up or just
                // expanded a message back to the tail.
                guard !tailWatch.isAway else { return }
                // A catch-up lands in one step: animated, the follow would
                // scroll through every row it brought.
                if quiet {
                    proxy.scrollTo(Self.tailAnchor, anchor: .bottom)
                } else {
                    withAnimation(CC.motion.medium) {
                        proxy.scrollTo(Self.tailAnchor, anchor: .bottom)
                    }
                }
            }
            .onAppear {
                proxy.scrollTo(Self.tailAnchor, anchor: .bottom)
                // The anchor maps list rows to items, so it is handed the rows the
                // list draws (`TimelineBuilder.drawn`), never the items behind them.
                // A session's agent never changes, so the rows below are drawn for the one it has now.
                let agent = model.shownSummary(for: key)?.agent
                pageAnchor.timeline = { [weak model, key] in
                    PhoneRows.drawn(model?.shown(for: key)?.timeline ?? [], agent: agent)
                }
                pageAnchor.pageBackOnItsOwn = { [weak model, key] in
                    model?.pageBackOnItsOwn(key: key)
                }
                model.onWindowChange(of: key) { [weak anchor = pageAnchor] shown, next, change in
                    anchor?.willChange(
                        shown: PhoneRows.drawn(shown, agent: agent), next: PhoneRows.drawn(next, agent: agent),
                        change: change)
                }
                model.onCatchUpLanding(of: key) { [weak anchor = pageAnchor] shown, next in
                    anchor?.catchUpWillLand(
                        shown: PhoneRows.drawn(shown.timeline, agent: agent),
                        next: PhoneRows.drawn(next.timeline, agent: agent),
                        endMoves: TimelineEnd(shown.timeline, drawnThrough: shown.drawnThrough)
                            != TimelineEnd(next.timeline, drawnThrough: next.drawnThrough))
                }
                pageAnchor.settlePill = { [weak tailWatch] below in
                    guard let tailWatch else { return }
                    if let below {
                        if tailWatch.isAway { tailWatch.newSinceLeaving = below }
                    } else {
                        tailWatch.arrive()
                    }
                }
            }
            .onDisappear {
                model.onWindowChange(of: key, nil)
                model.onCatchUpLanding(of: key, nil)
            }
    }

    static let tailAnchor = "codeconnect.tail"

    /// A turn boundary is a user message, a `turnComplete`, an interrupt or a
    /// `sessionEnded`.
    private func topSpacing(at index: Int, in items: [TimelineItem]) -> CGFloat {
        guard index > 0 else { return CC.space.xs }
        if case .userMessage = items[index].content { return CC.space.lg }
        if case .notice(let notice) = items[index - 1].content {
            switch notice.kind {
            case .turnComplete, .turnInterrupted, .sessionEnded: return CC.space.lg
            default: break
            }
        }
        // Consecutive tool calls sit flush, so a run of them reads as one block
        // of lines; each row keeps its own tap height.
        if case .tool = items[index].content, case .tool = items[index - 1].content { return 0 }
        return CC.space.xs
    }

    private var emptyTimeline: some View {
        // Anchored rather than centred, so the compose bar stays reachable —
        // you can always talk to an agent.
        // A run that has ended will record nothing more, so it says only that
        // nothing was recorded.
        let ended = model.shownSummary(for: key)?.takesNoReply == true
        return CCEmptyState(
            glyph: "clock",
            title: SessionWords.nothingRecorded(endedRun: ended),
            message: ended ? nil : SessionWords.eventsAppearHere)
            // 96pt from the top of the list, counting the empty state's own
            // 32pt of vertical padding.
            .padding(.top, CC.space.xxxl + CC.space.md)
    }

    private func jumpToLatest(_ proxy: ScrollViewProxy) -> some View {
        TailPill(watch: tailWatch) {
            CCHaptic.light.fire()
            tailWatch.arrive()
            withAnimation(CC.motion.medium) {
                proxy.scrollTo(Self.tailAnchor, anchor: .bottom)
            }
        }
    }
}

/// The "Latest / N new" capsule — the only view that reads `TailWatch`.
///
/// A separate struct on purpose: Observation scopes invalidation to the body
/// that did the reading, so a `following` flip repaints this capsule alone.
/// Read from `SessionDetailView.body` instead, the same flip re-evaluates the
/// whole screen — the measured limit cycle documented on `TailWatch`.
///
/// **Hidden by opacity, never by structure.** As an `if` in the overlay, the
/// pill's arrival is a structural change the scroll view re-lays; as a
/// permanent node its visibility is paint-only. A transparent button must be
/// as absent to fingers and to VoiceOver as it is to the eye — hence the hit-
/// testing and accessibility gates beside the opacity.
private struct TailPill: View {
    let watch: TailWatch
    let jump: () -> Void

    var body: some View {
        Button(action: jump) {
            HStack(alignment: .firstTextBaseline, spacing: CC.space.xxs + 1) {
                CCIcon("arrow-down", size: 12, weight: .semibold, relativeTo: .caption)
                    .ccMark(beside: CC.type.footnote)
                Text(SessionWords.latest(new: watch.newSinceLeaving))
                    .ccType(CC.type.footnote)
            }
            .foregroundStyle(CC.text.primary)
            .padding(.horizontal, CC.space.sm)
            .frame(minHeight: CC.size.controlSm)
            .background(CC.color.surfaceOverlay, in: Capsule())
            .overlay { Capsule().strokeBorder(CC.color.border, lineWidth: CC.stroke.hairline) }
            .ccHitTarget(minWidth: 0)
        }
        .buttonStyle(.plain)
        .padding(CC.space.md)
        // A cut, not a fade, deliberately: an in-flight opacity animation
        // over this screen re-enters layout per frame, and with the timeline
        // deep enough each frame overruns its budget — the pill's own fade
        // was fuel for the layout loop documented at `timeline`.
        .opacity(watch.following ? 0 : 1)
        .allowsHitTesting(!watch.following)
        .accessibilityHidden(watch.following)
        .accessibilityLabel(SessionWords.jumpToLatest)
        .accessibilityValue(SessionWords.latest(new: watch.newSinceLeaving))
    }
}

// MARK: - The two views that are allowed to read the clock

/// **The banner, clocked by itself.**
///
/// One banner, chosen by the ladder. The sequence gap and the truncated head are
/// **not** candidates: both have a position in time and are drawn there as
/// `CCGapMarker`s instead.
///
/// It reads `linkHealth`, which is derived from `now`, and it has to: a link
/// that goes stale must say so without being touched. That is a hairline and two
/// lines of text ticking, rather than the whole timeline behind it.
private struct SessionBanner: View {
    @Environment(AppModel.self) private var model
    let key: String
    let onSettings: () -> Void

    var body: some View {
        // The sample fleet says so on every screen it reaches, not only on the
        // one it was entered from: a reader who pushed into a session is the
        // reader furthest from the sentence that explains it.
        let candidates: [CCBannerItem?] =
            model.sampleFleetActive
            ? [.sampleFleet(onLeave: { model.stopSampleFleet() })]
            : [
                model.linkHealth.ccBannerItem(
                    onRetry: { model.connection.retryNow() },
                    onSettings: onSettings,
                    onTailscale: { TailscaleAssist.open() }),
                cachedBanner,
            ]
        if candidates.contains(where: { $0 != nil }) {
            CCBannerSlot(candidates)
                .padding(.top, CC.space.sm)
                .padding(.bottom, CC.space.xs)
        }
    }

    private var cachedBanner: CCBannerItem? {
        guard let state = model.shown(for: key), let cachedAt = state.loadedFromCacheAt,
            !state.hasLiveData
        else { return nil }
        // The same earned rule as the fleet's cached banner, for the same flash:
        // a cold deep link paints this screen from the cache and the live replay
        // lands half a second later. Amber in that half-second is noise.
        guard
            FleetFreshness.cachedBannerEarned(
                restoredAt: state.cacheRestoredAt,
                connectingSince: model.connection.connectingSince,
                now: model.now)
        else { return nil }
        return CCBannerItem(
            .cached,
            title: "From the cache, \(Format.age(since: cachedAt, now: model.now)) old",
            message: SessionWords.nothingLiveYet,
            tone: .warning,
            icon: "clock-counter-clockwise")
    }
}

/// The ground under the screen's bottom block (the reply box and the notes over it): the page's own ground,
/// faded in over the block's top padding, so a row scrolled under it ends softly instead of at a slab's edge and
/// every line of the block reads on solid ground.
private struct BottomBlockGround: View {
    var body: some View {
        VStack(spacing: 0) {
            LinearGradient(
                colors: [CC.color.bg.opacity(0), CC.color.bg],
                startPoint: .top, endPoint: .bottom
            )
            .frame(height: CC.space.xs)
            CC.color.bg
        }
        .ignoresSafeArea(.container, edges: .bottom)
    }
}

/// **The compose bar, clocked by itself.**
///
/// A pill floating on the conversation, on the page's own ground — no slab, no
/// rule, and never `.bar`, whose material over `#000` resolves to a flat
/// mid-grey smear belonging to no palette.
///
/// It owns the `linkHealth` read for the same reason the banner does, and this
/// one is a safety property rather than a cosmetic one: **a link that has gone
/// stale must disable `Send` and say why, on its own, with nobody touching the
/// screen.** So this view genuinely ticks. What changed is that it ticks alone —
/// the timeline above it used to be rebuilt to keep this sentence true.
private struct SessionComposeBar: View {
    let key: String
    @Binding var text: String
    let result: ComposeAttempt?
    let sending: Bool
    /// What to call the run out loud — see `RunLabel.spoken`.
    let runLabel: String
    let summary: SessionSummary?
    let onWhy: () -> Void
    let onSend: () -> Void
    /// Open the run's settings sheet (the bar's chip) and its usage (the bar's figures).
    let onSettings: () -> Void
    let onUsage: () -> Void

    @Environment(AppModel.self) private var model
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.openURL) private var openURL

    @State private var dictation = DictationController()
    /// The screen's, not the bar's: `SessionDetailView` collapses its chrome
    /// around the keyboard, and focus mirrored through a second flag is focus
    /// that drifts. One owner, one binding, passed in.
    let focused: FocusState<Bool>.Binding
    /// When Stop handed text back. The send face ignores taps for 300ms after,
    /// so the finger that just ended a recording cannot also fire the send.
    @State private var stoppedAt: Date?

    /// What goes with the next reply, in order (Kit's tray).
    private var files: [Attachment] { model.files(for: key) }

    var body: some View {
        VStack(alignment: .leading, spacing: CC.space.xs) {
            // The reason goes *above* the composer and is visible text, not
            // an accessibility hint — that rule made concrete in the app's
            // highest-traffic control.
            standingNote
            byteCounter
            // At a usage limit, the Mac's band over the box: which limit, when it resets, the windows. Only then: drawn
            // empty it would still take this stack's spacing above the box.
            if model.limitFoot(for: key, now: .now) != nil {
                LimitBand(model: model, key: key)
            }
            composer
        }
        // 12 pt in from the screen's edges; 30 pt from the conversation's last line to the box's rim, which stands 4 pt
        // outside the box; 8 pt above the home indicator, and above the keyboard.
        .padding(.horizontal, 12)
        .padding(.top, 34)
        .padding(.bottom, 8)
        // Typing is the user's next act as much as retrying the mic is; a
        // stale mic-failure note must not stand over a hand-typed message.
        .onChange(of: text) { _, _ in dictation.clearFailure() }
        // A hot mic must not outlive the composer that started it.
        .onDisappear { dictation.cancel() }
    }

    // MARK: The box

    /// **The box**: the field over one 48 pt bar (`ReplyBoxBar`): `+` where the computer takes files, the model chip,
    /// the figures, and one circle — mic when there is neither text nor a file, Send otherwise, Stop while a turn runs —
    /// so the box never grows a second button for a thumb to arbitrate at 2am. The box wears no focus ring: the caret and
    /// the keyboard say it has focus, and the rim stays as it rests.
    private var composer: some View {
        VStack(spacing: 0) {
            // The files that go with the message, inside the box over its field.
            if !files.isEmpty {
                AttachmentTray(
                    files: files, reason: model.filesBlockedReason(for: key),
                    onRemove: { model.removeFile($0, from: key) },
                    onRetry: { model.retryFile($0, in: key) })
                .padding(.top, 4)
                .padding(.horizontal, 14)
            }
            Group {
                if dictation.isRecording {
                    transcript
                } else {
                    field
                }
            }
            .padding(.top, 12)
            .padding(.horizontal, 14)
            .padding(.bottom, 2)
            .frame(maxWidth: .infinity, alignment: .leading)
            if dictation.isRecording {
                // While the mic is hot the bar is × and Stop, nothing else: no meters or clocks, as the live
                // transcript is proof the mic hears you, and the button's stop face is the recording state.
                HStack(spacing: 0) {
                    cancelButton
                    Spacer(minLength: 0)
                    circle
                }
                .frame(height: 48)
                .padding(.horizontal, 2)
            } else {
                ReplyBoxBar(
                    model: model, key: key, agent: summary?.agent, onSettings: onSettings, onUsage: onUsage
                ) {
                    if model.canUpload(key) {
                        AttachMenu(room: Attachment.maxCount - files.count) { name, size, read in
                            model.attach(name: name, size: size, to: key, read: read)
                        }
                    }
                } trailing: {
                    circle
                }
            }
        }
        .background { CCBoxSurface() }
        .accessibilityElement(children: .contain)
        .ccAnimation(CC.motion.small, value: dictation.isRecording)
    }

    /// The one circle: mic, Send, Stop, drawn 34 in a 44-pt target.
    private var circle: some View {
        CCVoiceButton(phase: phase, blockedReason: blockedReason, disc: 34, quietMic: true) { act() }
            .accessibilityIdentifier(phase == .stopTurn ? "stop-\(key)" : "session.composer.send")
    }

    private var field: some View {
        // At a usage limit the box says when a message goes through.
        // While its computer is offline the box says so, and when a reply can go.
        let prompt = model.limitFoot(for: key, now: .now)?.prompt
            ?? model.offlineReply(for: key, draft: "")
            ?? SessionWords.replyPrompt(summary?.agent.displayName ?? "the agent")
        let lines = typeSize.isAccessibilitySize ? 3 : 5
        return ZStack(alignment: .topLeading) {
            // iOS draws a field's prompt on one line, cut; drawn here it wraps to the field's lines while the field is
            // empty. The field's own prompt, clear, is still what VoiceOver reads.
            if text.isEmpty {
                Text(prompt)
                    .ccType(CC.type.callout)
                    .foregroundStyle(CC.text.placeholder)
                    .lineLimit(lines)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            TextField(
                "", text: $text,
                prompt: Text(prompt).foregroundStyle(.clear),
                // `.vertical` keeps the system keyboard's dictation key available
                // too — the mic in the circle is the first-class door, not the
                // only one.
                axis: .vertical
            )
            .lineLimit(1...lines)
            .ccType(CC.type.callout)
            .foregroundStyle(CC.text.primary)
            .focused(focused)
            .accessibilityLabel("Message for \(runLabel)")
        }
    }

    /// What the recognizer heard, streaming. Committed words at full strength;
    /// the current hypothesis in `textTertiary`, solidifying as the engine
    /// commits — uncertainty rendered as state, never hidden.
    @ViewBuilder
    private var transcript: some View {
        if dictation.transcript.isEmpty {
            Text("Listening…")
                .ccType(CC.type.callout)
                .foregroundStyle(CC.text.tertiary)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .accessibilityLabel("Listening")
        } else {
            (Text(dictation.finalizedText)
                + Text(
                    dictation.finalizedText.isEmpty || dictation.volatileText.isEmpty
                        ? "" : " ")
                + Text(dictation.volatileText).foregroundStyle(CC.text.tertiary))
                .ccType(CC.type.callout)
                .foregroundStyle(CC.text.primary)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .accessibilityLabel("Transcript: \(dictation.transcript)")
        }
    }

    // MARK: The circle's state

    private var phase: CCVoiceButtonPhase {
        // Starting reads as stop on purpose: during a first-use model
        // download the tap must have a visible consequence, and the honest
        // one is "this cancels what you started".
        if dictation.isRecording || dictation.isStarting { return .stop }
        if sending { return .sending }
        // While a turn runs the circle stops it, by Kit's one rule (`stopUnavailable`), unless a typed message can be
        // sent now, since the field's Return is a new line; a message that must wait (the note says why) keeps Stop.
        let canStop = model.stopUnavailable(for: key) == nil
        // Files alone are a whole message.
        let hasMessage = !text.isEmpty || !files.isEmpty
        if hasMessage, !canStop || model.sendBlockedReason(for: key, draft: text) == nil { return .send }
        return canStop ? .stopTurn : .dictate
    }

    /// Why the circle cannot act: Stop's own (on its way, or a moment after a turn changes, as Kit rules), else the
    /// send path's.
    private var blockedReason: String? {
        guard phase == .stopTurn else { return model.sendBlockedReason(for: key, draft: text) }
        if model.codexStop(for: key) == .inFlight { return SessionWords.stopping }
        return model.codexControls(for: key).isStopGreyed(now: model.now) ? SessionWords.tryAgainInAMoment : nil
    }

    private func act() {
        switch phase {
        case .dictate:
            // `.light`, the mode-change weight — starting a recording is not a
            // keystroke and not a decision.
            CCHaptic.light.fire()
            Task { await dictation.start() }
        case .stop:
            CCHaptic.light.fire()
            let heard = dictation.stop()
            if !heard.isEmpty {
                // Staged, never sent: the transcript lands in the editable
                // field and takes the same deliberate tap as typed text.
                text = heard
                focused.wrappedValue = true
            }
            stoppedAt = .now
        case .send:
            if let stoppedAt, Date.now.timeIntervalSince(stoppedAt) < 0.3 { return }
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !files.isEmpty else {
                return
            }
            // Deliberately silent: Send fires dozens of times a day, and the
            // haptic that matters is the daemon's own confirm.
            onSend()
        case .sending:
            break
        case .stopTurn:
            Task { await model.stopCodexTurn(sessionKey: key) }
        }
    }

    /// Discards the recording *and* the transcript. A bare ×, at the bar's leading edge — the circle at its other end
    /// keeps the decision.
    private var cancelButton: some View {
        Button {
            // Silent, like every dismissal: buzzing on a discard trains the
            // user to ignore the haptic that matters.
            dictation.cancel()
        } label: {
            // Capped at half the circle, like the voice button's glyphs: a
            // fixed circle cannot grow with Dynamic Type.
            CCIcon(
                "x", size: CC.size.iconSm, weight: .semibold, relativeTo: .body,
                maxSize: CC.size.controlSm / 2
            )
            .foregroundStyle(CC.text.secondary)
            .frame(width: CC.size.hitTarget, height: CC.size.hitTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Cancel dictation")
        .accessibilityHint("Discards the transcript")
    }

    // MARK: The line above

    /// The outcome of the last thing sent, then the microphone's own failure
    /// (dictation is the iPhone's), then why sending cannot work or "observe
    /// only". **One outcome slot, both Codex mutations:** a stop's result used
    /// to live under the header's Stop button, and at AX5 that made the header
    /// tall enough to push the pending card's own controls off screen.
    @ViewBuilder
    private var standingNote: some View {
        // A reason that sending cannot work wins over a stale outcome note: the
        // reader cannot send now (e.g. a card waits on this Codex run), so the standing reason —
        // "answer the card first" — is what they need, not a stale send's verdict (R2T3-F1). But a
        // just-taken outcome (a Stop they tapped) wins over the block. Computed in `composeOutcomeOrBlock`
        // so the precedence has a test; the neutral "observe only" note stays below, as before.
        // The files' own reason is said once, under the tray.
        let filesReason = model.filesBlockedReason(for: key)
        if let note = model.composeOutcomeOrBlock(for: key, draft: text, lastSend: result), note.text != filesReason {
            composeNote(note)
        } else if case .failed(let reason, let needsSettings) = dictation.phase {
            micFailureNote(reason: reason, needsSettings: needsSettings)
        } else if let note = model.standingNote(for: key, draft: text), note.text != filesReason,
            !(text.isEmpty && note.text == model.offlineReply(for: key, draft: text))
        {
            // An offline computer is said once: in the empty box's placeholder, else here over the draft.
            composeNote(note)
        }
    }

    /// Built outside the `@ViewBuilder`, like `micFailureNote`, so the optional
    /// action tuple is typed here once.
    private func composeNote(_ note: ComposeProse.Note) -> ComposeNote {
        ComposeNote(
            text: note.text, tone: note.tone.ccTone, glyph: note.icon,
            action: note.offersWhy ? (title: "Why?", perform: onWhy) : nil)
    }

    /// **The byte counter**, appearing only as the 8192-byte ceiling comes into
    /// view. Bytes, not characters: the Mac measures `text.len()`, and a
    /// message of accented characters is twice the length it looks.
    ///
    /// Its own line above the pill, trailing, so the field keeps the pill's
    /// width however wide the count sets at large type sizes.
    @ViewBuilder
    private var byteCounter: some View {
        let draft = ComposeDraft(text: text)
        if summary?.isCodex == true, let counter = draft.counterText {
            Text(counter)
                .ccType(CC.type.monoSmall)
                .foregroundStyle(draft.isOverCeiling ? CC.color.danger : CC.text.tertiary)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .trailing)
                // As a note's line: 16 pt to the box, whose rim stands 4 pt outside it.
                .padding(.bottom, CC.space.xs)
                .accessibilityLabel(
                    draft.isOverCeiling
                        ? "Too long. \(counter)." : "\(counter).")
        }
    }

    /// Built outside the `@ViewBuilder` so the optional action tuple is typed
    /// here, once — inline, the builder's type inference chokes on it.
    private func micFailureNote(reason: String, needsSettings: Bool) -> ComposeNote {
        guard needsSettings else {
            return ComposeNote(
                text: reason, tone: .warning, glyph: "warning-circle-fill")
        }
        return ComposeNote(
            text: reason, tone: .warning, glyph: "warning-circle-fill",
            action: (title: "Settings", perform: { openSettings() }))
    }

    private func openSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        openURL(url)
    }
}

// MARK: - Compose note

/// The one-line statement above the compose field: a blocked reason, a send
/// result, or the observe-only standing notice.
///
/// Every note above the composer is drawn here, driven by `CCTone` — the kit's
/// own semantic axis — so a refusal and a failure can never end up as two
/// different oranges.
private struct ComposeNote: View {
    let text: String
    var tone: CCTone = .warning
    var glyph: String?
    var action: (title: String, perform: () -> Void)?

    var body: some View {
        CCAdaptiveStack(horizontalSpacing: CC.space.xs, verticalSpacing: CC.space.xxs) {
            HStack(alignment: .firstTextBaseline, spacing: CC.space.xxs + 1) {
                if let glyph {
                    CCIcon(glyph, size: 11, weight: .semibold, relativeTo: .caption)
                        .foregroundStyle(tone == .neutral ? CC.text.tertiary : tone.color)
                        .ccMark(beside: CC.type.footnote)
                }
                Text(text)
                    .ccType(CC.type.footnote)
                    .foregroundStyle(tone == .neutral ? CC.text.tertiary : tone.color)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let action {
                CCButton(action.title, variant: .ghost, size: .sm, action: action.perform)
            }
            CCAdaptiveSpacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // The box's rim stands 4 pt outside it, inside the stack's 8 pt: a line above the box keeps 16 pt to the box.
        .padding(.bottom, CC.space.xs)
        .accessibilityElement(children: .combine)
    }
}

extension ComposeProse.Tone {
    var ccTone: CCTone {
        switch self {
        case .neutral: return .neutral
        case .info: return .info
        case .success: return .success
        case .warning: return .warning
        case .danger: return .danger
        }
    }
}

/// In an ended session's reply box's place: a hairline, then one line: the agent's mark, the session's end said
/// quietly (`SessionWords.runEnded`), and the model it ran on with its effort.
private struct EndedLine: View {
    let model: AppModel
    let key: String

    /// The model it ran on and its effort, as the chip named them: "Sonnet 5.5 · High".
    private var ranOn: String? {
        let name: String? = switch model.runSettings(for: key) {
        case .hostedReadOnly(let fact): fact.flatMap { $0.text.isEmpty ? nil : $0.text }
        case .hostedLive(let settings): settings.modelDisplay.isEmpty ? nil : settings.modelDisplay
        case .deferToOtherPath: nil
        }
        let effort = model.shownSummary(for: key).flatMap(RunSettings.effortName)
        return name.map { name in effort.map { "\(name) · \($0)" } ?? name }
    }

    var body: some View {
        VStack(spacing: 0) {
            CCHairline()
            HStack(alignment: .firstTextBaseline, spacing: CC.space.xs) {
                if let agent = model.shownSummary(for: key)?.agent {
                    CCAgentMark(agent: agent).alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
                }
                Text(SessionWords.runEnded)
                    .ccType(CC.type.footnote)
                    .foregroundStyle(CC.text.secondary)
                    .lineLimit(1)
                    .layoutPriority(1)
                if let ranOn {
                    Text(verbatim: "· \(ranOn)")
                        .ccType(CC.type.footnote)
                        .foregroundStyle(CC.text.tertiary)
                        .lineLimit(1).truncationMode(.tail)
                        .accessibilityLabel(ranOn)
                        .accessibilityIdentifier("session.composer.model")
                }
            }
            .padding(.horizontal, CC.space.md)
            .padding(.vertical, CC.space.sm)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.top, CC.space.xs)
        .background(CC.color.bg)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("session-ended-line")
    }
}

private struct RewindTarget: Identifiable {
    let seq: UInt64
    var id: UInt64 { seq }
}

/// Dry-run preview and confirmation sheet for rewinding a session back to `promptSeq` (minor 75).
///
/// Always fetches `preview_rewind` first, shows an explicit honest banner whenever fidelity is
/// `.replaySeed` ("Starts a new session with prior context."), disables `Code & conversation` with
/// the daemon's verbatim reason when unavailable, and lets the reader edit or clear the prompt to
/// re-send after rewinding.
private struct RewindSessionSheet: View {
    let sessionKey: String
    let promptSeq: UInt64

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    private enum PreviewPhase {
        case loading
        case loaded(RewindPreview)
        case refused(String)
        case rewoundPromptNotSent(String)
    }

    @State private var phase: PreviewPhase = .loading
    @State private var mode: RewindMode = .conversationOnly
    @State private var editedPrompt = ""
    @State private var previewEpoch: UInt64?
    @State private var requestID = "rw-" + UUID().uuidString
    @State private var submitting = false
    @State private var submitError: String?

    private var promptByteCount: Int { editedPrompt.utf8.count }

    private var isPreviewStale: Bool {
        guard let previewEpoch else { return false }
        return model.currentRewindEpoch(for: sessionKey) > previewEpoch
    }

    private var promptTooLongReason: String? {
        guard promptByteCount > Wire.maxComposeBytes else { return nil }
        return "Prompt is too long (\(promptByteCount) bytes; limit \(Wire.maxComposeBytes))."
    }

    private func confirmDisabledReason(for preview: RewindPreview) -> CCDisabledReason? {
        if isPreviewStale {
            return CCDisabledReason("This session was rewound elsewhere. Refresh the preview first.")
        }
        if let tooLong = promptTooLongReason { return CCDisabledReason(tooLong) }
        if mode == .codeAndConversation, let reason = preview.codeRevert.unavailableReason {
            return CCDisabledReason(reason)
        }
        return nil
    }

    var body: some View {
        CCSheetChrome(
            RewindWords.sheetTitle,
            onClose: submitting ? nil : { dismiss() }
        ) {
            VStack(spacing: 0) {
                switch phase {
                case .loading:
                    VStack(spacing: CC.space.sm) {
                        ProgressView()
                            .tint(CC.text.secondary)
                        Text("Checking rewind impact…")
                            .ccType(CC.type.footnote)
                            .foregroundStyle(CC.text.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(CC.space.xl)
                case .refused(let reason):
                    VStack(alignment: .leading, spacing: CC.space.md) {
                        HStack(alignment: .firstTextBaseline, spacing: CC.space.sm) {
                            CCIcon("warning", size: 14, weight: .semibold)
                                .foregroundStyle(CC.color.warning)
                                .accessibilityHidden(true)
                            Text(reason)
                                .ccType(CC.type.reading)
                                .foregroundStyle(CC.text.primary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(CC.space.md)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(CC.color.surface, in: RoundedRectangle(cornerRadius: CC.radius.md))
                        .overlay(RoundedRectangle(cornerRadius: CC.radius.md).strokeBorder(CC.color.border))
                        Spacer(minLength: 0)
                        HStack(spacing: CC.space.sm) {
                            CCButton("Refresh", variant: .secondary, fullWidth: true) {
                                Task { await loadPreview() }
                            }
                            CCButton("Close", variant: .secondary, fullWidth: true) { dismiss() }
                        }
                    }
                    .padding(CC.space.md)
                case .rewoundPromptNotSent(let unsent):
                    VStack(alignment: .leading, spacing: CC.space.md) {
                        HStack(alignment: .firstTextBaseline, spacing: CC.space.sm) {
                            CCIcon("warning", size: 14, weight: .semibold)
                                .foregroundStyle(CC.color.warning)
                                .accessibilityHidden(true)
                            Text(
                                "The session rewound, but your edited prompt couldn’t be sent. It has been restored to an empty composer — you can also copy it below."
                            )
                            .ccType(CC.type.footnote)
                            .foregroundStyle(CC.text.primary)
                            .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(CC.space.sm)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(CC.color.muted(.warning), in: RoundedRectangle(cornerRadius: CC.radius.md))
                        .overlay(
                            RoundedRectangle(cornerRadius: CC.radius.md)
                                .strokeBorder(CC.color.warning.opacity(0.4))
                        )

                        ScrollView {
                            Text(verbatim: unsent)
                                .ccType(CC.type.reading)
                                .foregroundStyle(CC.text.primary)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(CC.space.sm)
                        .background(CC.color.surfaceRaised, in: RoundedRectangle(cornerRadius: CC.radius.md))
                        .overlay(RoundedRectangle(cornerRadius: CC.radius.md).strokeBorder(CC.color.border))

                        CCButton("Done", variant: .primary, fullWidth: true) { dismiss() }
                            .accessibilityIdentifier("rewind-done-unsent")
                    }
                    .padding(CC.space.md)
                case .loaded(let preview):
                    loadedContent(preview)
                }
            }
            .interactiveDismissDisabled(submitting)
            .task(id: promptSeq) {
                await loadPreview()
            }
            .onChange(of: mode) { _, _ in
                requestID = "rw-" + UUID().uuidString
                submitError = nil
            }
            .onChange(of: editedPrompt) { _, _ in
                requestID = "rw-" + UUID().uuidString
                submitError = nil
            }
        }
    }

    @ViewBuilder
    private func loadedContent(_ preview: RewindPreview) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: CC.space.md) {
                if isPreviewStale {
                    HStack(spacing: CC.space.sm) {
                        CCIcon("warning", size: 14, weight: .semibold)
                            .foregroundStyle(CC.color.warning)
                            .accessibilityHidden(true)
                        Text("This session was rewound elsewhere.")
                            .ccType(CC.type.footnote)
                            .foregroundStyle(CC.text.primary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: CC.space.xs)
                        CCButton("Refresh", variant: .secondary, size: .sm) {
                            Task { await loadPreview() }
                        }
                        .disabled(submitting)
                    }
                    .padding(CC.space.sm)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(CC.color.muted(.warning), in: RoundedRectangle(cornerRadius: CC.radius.md))
                    .overlay(
                        RoundedRectangle(cornerRadius: CC.radius.md)
                            .strokeBorder(CC.color.warning.opacity(0.4))
                    )
                }

                if let banner = preview.replaySeedBanner {
                    HStack(alignment: .firstTextBaseline, spacing: CC.space.sm) {
                        CCIcon("warning", size: 14, weight: .semibold)
                            .foregroundStyle(CC.color.warning)
                            .accessibilityHidden(true)
                        Text(banner)
                            .ccType(CC.type.footnote)
                            .foregroundStyle(CC.text.primary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(CC.space.sm)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(CC.color.muted(.warning), in: RoundedRectangle(cornerRadius: CC.radius.md))
                    .overlay(
                        RoundedRectangle(cornerRadius: CC.radius.md)
                            .strokeBorder(CC.color.warning.opacity(0.4))
                    )
                    .accessibilityIdentifier("rewind-replay-seed-notice")
                }

                CCSectionHeader("What to revert")
                VStack(spacing: 0) {
                    modeOption(
                        title: RewindWords.conversationOnlyTitle,
                        detail: RewindWords.conversationOnlyDetail,
                        selected: mode == .conversationOnly,
                        unavailableReason: nil,
                        id: "rewind-mode-conversation"
                    ) {
                        mode = .conversationOnly
                    }
                    CCHairline()
                    modeOption(
                        title: RewindWords.codeAndConversationTitle,
                        detail: RewindWords.codeAndConversationDetail,
                        selected: mode == .codeAndConversation,
                        unavailableReason: preview.codeRevert.unavailableReason,
                        id: "rewind-mode-code"
                    ) {
                        if preview.codeRevert.isAvailable {
                            mode = .codeAndConversation
                        }
                    }
                }
                .background(CC.color.surface, in: RoundedRectangle(cornerRadius: CC.radius.md))
                .overlay(RoundedRectangle(cornerRadius: CC.radius.md).strokeBorder(CC.color.border))

                CCSectionHeader("Impact")
                VStack(alignment: .leading, spacing: CC.space.xs) {
                    Text(RewindWords.hiddenEventsSummary(preview.affectedEvents))
                        .ccType(CC.type.footnote)
                        .foregroundStyle(CC.text.secondary)
                    if mode == .codeAndConversation {
                        if preview.affectedFiles.isEmpty {
                            Text("No files changed since this prompt.")
                                .ccType(CC.type.footnote)
                                .foregroundStyle(CC.text.tertiary)
                        } else {
                            let displayed = Array(preview.affectedFiles.prefix(20))
                            VStack(alignment: .leading, spacing: CC.space.xxs) {
                                ForEach(displayed, id: \.self) { path in
                                    Text(verbatim: path)
                                        .ccType(CC.type.monoSmall)
                                        .foregroundStyle(CC.text.primary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                if preview.affectedFiles.count > displayed.count {
                                    Text("+\(preview.affectedFiles.count - displayed.count) more files")
                                        .ccType(CC.type.footnote)
                                        .foregroundStyle(CC.text.tertiary)
                                }
                            }
                            .padding(.top, CC.space.xxs)
                        }
                    }
                }
                .padding(CC.space.sm)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(CC.color.surface, in: RoundedRectangle(cornerRadius: CC.radius.md))
                .overlay(RoundedRectangle(cornerRadius: CC.radius.md).strokeBorder(CC.color.border))

                HStack {
                    CCSectionHeader(RewindWords.promptSectionTitle)
                    Spacer(minLength: CC.space.xs)
                    if !editedPrompt.isEmpty {
                        Button("Clear") { editedPrompt = "" }
                            .ccType(CC.type.footnote)
                            .foregroundStyle(CC.text.secondary)
                            .buttonStyle(.plain)
                            .disabled(submitting)
                    }
                }
                VStack(alignment: .leading, spacing: CC.space.xs) {
                    TextField(
                        "Leave empty to stop before this prompt",
                        text: $editedPrompt,
                        axis: .vertical
                    )
                    .lineLimit(3...8)
                    .ccType(CC.type.reading)
                    .foregroundStyle(CC.text.primary)
                    .disabled(submitting)
                    .padding(CC.space.sm)
                    .background(CC.color.surfaceRaised, in: RoundedRectangle(cornerRadius: CC.radius.md))
                    .overlay(RoundedRectangle(cornerRadius: CC.radius.md).strokeBorder(CC.color.border))
                    .accessibilityIdentifier("rewind-prompt-editor")

                    Text(RewindWords.promptHint)
                        .ccType(CC.type.footnote)
                        .foregroundStyle(CC.text.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let submitError {
                    HStack(alignment: .top, spacing: CC.space.sm) {
                        Text(submitError)
                            .ccType(CC.type.footnote)
                            .foregroundStyle(CC.color.danger)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: CC.space.xs)
                        CCButton("Refresh", variant: .secondary, size: .sm) {
                            Task { await loadPreview() }
                        }
                        .disabled(submitting)
                    }
                    .padding(CC.space.sm)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(CC.color.muted(.danger), in: RoundedRectangle(cornerRadius: CC.radius.md))
                    .accessibilityIdentifier("rewind-submit-error")
                }
            }
            .padding(CC.space.md)
        }
        .scrollBounceBehavior(.basedOnSize)

        VStack(spacing: 0) {
            CCHairline()
            HStack(alignment: .top, spacing: CC.space.sm) {
                CCButton("Cancel", variant: .secondary, fullWidth: true) {
                    dismiss()
                }
                .disabled(submitting)
                .accessibilityIdentifier("rewind-cancel")

                CCButton(
                    "Rewind",
                    variant: mode == .codeAndConversation ? .destructive : .primary,
                    fullWidth: true,
                    isLoading: submitting,
                    disabledReason: confirmDisabledReason(for: preview)
                ) {
                    confirmRewind()
                }
                .accessibilityIdentifier("rewind-confirm")
            }
            .padding(CC.space.md)
        }
        .background(CC.color.bg)
    }

    private func modeOption(
        title: String,
        detail: String,
        selected: Bool,
        unavailableReason: String?,
        id: String,
        action: @escaping () -> Void
    ) -> some View {
        let disabled = unavailableReason != nil || submitting
        return Button(action: action) {
            HStack(alignment: .top, spacing: CC.space.sm) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 16))
                    .foregroundStyle(
                        disabled ? CC.text.disabled : selected ? CC.color.accent : CC.text.tertiary)
                    .padding(.top, 2)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: CC.space.xxs) {
                    Text(title)
                        .ccType(CC.type.callout.weight(.semibold))
                        .foregroundStyle(disabled ? CC.text.disabled : CC.text.primary)
                    Text(unavailableReason ?? detail)
                        .ccType(CC.type.footnote)
                        .foregroundStyle(unavailableReason != nil ? CC.color.warning : CC.text.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(CC.space.sm)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
        .accessibilityIdentifier(id)
    }

    private func loadPreview() async {
        phase = .loading
        submitError = nil
        requestID = "rw-" + UUID().uuidString
        previewEpoch = model.currentRewindEpoch(for: sessionKey)
        do {
            switch try await model.previewRewind(sessionKey: sessionKey, promptSeq: promptSeq) {
            case .ok(let preview):
                editedPrompt = preview.promptText
                mode = .conversationOnly
                phase = .loaded(preview)
            case .refused(let reason):
                phase = .refused(reason)
            case .unknown(let status):
                phase = .refused("Unrecognised rewind preview status: \(status)")
            }
        } catch {
            phase = .refused(error.localizedDescription)
        }
    }

    private func confirmRewind() {
        guard !submitting else { return }
        submitting = true
        submitError = nil
        let activeRequestID = requestID
        let submittedPrompt = editedPrompt
        let hasPromptToSend = !submittedPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        Task {
            defer { submitting = false }
            do {
                switch try await model.executeRewind(
                    sessionKey: sessionKey,
                    promptSeq: promptSeq,
                    mode: mode,
                    editedPrompt: submittedPrompt,
                    expectedEpoch: previewEpoch,
                    requestID: activeRequestID
                ) {
                case .applied(_, _, _, _, _, _, _, let editedPromptSent):
                    if hasPromptToSend, !editedPromptSent {
                        phase = .rewoundPromptNotSent(submittedPrompt)
                    } else {
                        dismiss()
                    }
                case .duplicate:
                    dismiss()
                case .refused(let reason):
                    submitError = reason
                    requestID = "rw-" + UUID().uuidString
                case .failed(let reason):
                    submitError = reason
                    requestID = "rw-" + UUID().uuidString
                case .unknown(let status):
                    submitError = "Unrecognised rewind status: \(status)"
                }
            } catch {
                // Keep `requestID` unchanged on transport/timeout errors so a retry stays idempotent.
                submitError = error.localizedDescription
            }
        }
    }
}
