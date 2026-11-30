import XCTest

/// The tail-following contract, proven on the running app.
///
/// Two behaviours only a runtime can settle — both shipped and were reported
/// from a device:
/// - Scrolling back to the bottom by hand must clear the "Latest" pill without
///   tapping it. The pill is a statement about where the reader is, not a mode
///   only its own tap can leave.
/// - "Show less" on a message taller than the screen must bring the collapsed
///   row back under the eyes, not leave the viewport stranded in the blank the
///   collapse just made.
///
/// **Scrolling here is coordinate drags on a cached point, never element
/// swipes, and queries wait for the motion to settle.** Every `swipeUp` and
/// every `exists` poll takes an accessibility snapshot, and a snapshot needs a
/// quiescent main thread — over a screen holding an expanded, selectable,
/// multi-segment message, snapshotting *during* scroll deceleration starves:
/// measured as "main thread busy for 30.0s" on every polling variant of this
/// file, in builds with all follow logic removed. Cached coordinates take no
/// snapshots at all.
final class SessionFollowUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    private func launchSession() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [
            "-CC_FIXTURE", "stacked",
            "-CC_DEEPLINK", "codeconnect://session/fx-5",
        ]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 30))
        return app
    }

    /// A drag between two cached points in the timeline's own frame, with a
    /// hold before release so the scroll lands dead rather than decelerating
    /// into the next query.
    ///
    /// **In the trailing margin, above the compose bar.** Three claimed
    /// regions bracket the safe surface, and the probe caught each one
    /// freezing the scroll: a press on the expanded message starts a
    /// text-*selection* drag; the left ~13pt belong to the navigation
    /// stack's edge-pop gesture; and the scroll view's frame runs on behind
    /// the compose bar, so a press in its bottom fifth lands on the text
    /// field. The trailing padding above dy 0.65 is scrollable surface that
    /// nothing else wants.
    ///
    /// Fractions of the part on show: the list runs on under the navigation
    /// bar, where a press lands on the bar.
    private func drag(_ timeline: XCUIElement, fromY: CGFloat, toY: CGFloat) {
        let frame = timeline.frame
        let top = max(frame.minY, XCUIApplication().navigationBars.firstMatch.frame.maxY) - frame.minY
        let origin = timeline.coordinate(withNormalizedOffset: .zero)
        func point(_ y: CGFloat) -> XCUICoordinate {
            origin.withOffset(CGVector(dx: frame.width * 0.97, dy: top + (frame.height - top) * y))
        }
        let start = point(fromY)
        let end = point(toY)
        start.press(
            forDuration: 0.05, thenDragTo: end,
            withVelocity: .default, thenHoldForDuration: 0.25)
    }

    /// Bring "Show more" on screen and tap it — really on screen. The
    /// timeline opens at its tail with the long message a screen and a half
    /// above, and a `List` exposes only the rows it has on screen, so the
    /// button does not exist to a query until the drags have brought it up.
    private func expandTheLongMessage(_ app: XCUIApplication, _ timeline: XCUIElement) {
        let showMore = app.buttons["Show more"]
        let window = app.windows.firstMatch.frame
        var attempts = 0
        while attempts < 8 {
            if showMore.exists && showMore.isHittable && showMore.frame.minY >= window.minY
                && showMore.frame.maxY <= window.maxY
            {
                break
            }
            drag(timeline, fromY: 0.25, toY: 0.7)
            attempts += 1
        }
        XCTAssertTrue(showMore.isHittable, "the collapsed message must be reachable")
        showMore.tap()
    }

    /// Expanding under an open keyboard. The tap that expands also clears
    /// composer focus through the timeline's simultaneous gesture, and the
    /// screen's chrome animation is keyed on that focus — so this is the one
    /// path where the height change could ride an ancestor easing instead of
    /// landing as a cut. The stall's signature was every query timing out
    /// after the first fling on the expanded row; a fling and a settled read
    /// prove the main thread came back.
    func testShowMoreUnderTheKeyboardExpandsInOneStep() {
        let app = launchSession()
        let timeline = app.collectionViews["session-timeline"]
        XCTAssertTrue(timeline.waitForExistence(timeout: 20))

        // Position first, focus second: the keyboard halves the window, the
        // lazy list realizes rows for the viewport it has, and a drag that
        // crosses into the keyboard presses keys. So the control is brought
        // on screen before the keyboard exists, and nudged only through the
        // upper half after it is up.
        let showMore = app.buttons["Show more"]
        let window = app.windows.firstMatch.frame
        var attempts = 0
        while attempts < 8 {
            if showMore.exists && showMore.isHittable && showMore.frame.minY >= window.minY
                && showMore.frame.maxY <= window.maxY
            {
                break
            }
            drag(timeline, fromY: 0.25, toY: 0.7)
            attempts += 1
        }
        XCTAssertTrue(showMore.isHittable, "the collapsed message must be reachable")

        let field = app.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
        // The timeline keeps its tail as the keyboard rises, which carries the
        // control up by the keyboard's height: nudged back down while it is
        // above the bar (or no longer realized, which here means above), up
        // while it is under the keyboard.
        let barBottom = app.navigationBars.firstMatch.frame.maxY
        attempts = 0
        while attempts < 6 {
            if showMore.exists && showMore.isHittable
                && showMore.frame.minY >= barBottom && showMore.frame.maxY < keyboard.frame.minY
            {
                break
            }
            if showMore.exists && showMore.frame.minY >= barBottom {
                drag(timeline, fromY: 0.35, toY: 0.15)
            } else {
                drag(timeline, fromY: 0.15, toY: 0.35)
            }
            attempts += 1
        }
        XCTAssertTrue(
            showMore.isHittable && showMore.frame.maxY < keyboard.frame.minY,
            "the expander must sit clear of the keyboard")

        showMore.tap()

        // The fence body only renders expanded, and it sits near the
        // message's top — on screen, where "Show less" is not.
        XCTAssertTrue(app.staticTexts["let seed = 0x5eed"].waitForExistence(timeout: 5))

        drag(timeline, fromY: 0.35, toY: 0.15)
        XCTAssertTrue(timeline.exists)
    }

    func testScrollingBackToTheBottomClearsTheLatestPillWithoutATap() {
        let app = launchSession()
        let timeline = app.collectionViews["session-timeline"]
        XCTAssertTrue(timeline.waitForExistence(timeout: 20))
        // Expand the long message so the timeline is decisively taller than
        // the screen — the only geometry in which the tail can be left.
        expandTheLongMessage(app, timeline)

        let pill = app.buttons["Jump to the latest event"]

        // Leave the tail: a dead-stop drag upward through the history. (The
        // expansion already put the tail well below the viewport.)
        drag(timeline, fromY: 0.3, toY: 0.8)
        XCTAssertTrue(
            waitUntil(timeout: 5) { pill.exists && pill.isHittable },
            "leaving the tail must offer the way back")

        // Return by hand — never tapping the pill. All the drags first, then
        // one settled assertion: a snapshot query between drags asks for
        // main-thread quiescence while the scroll machinery is still warm
        // over a deep timeline, and that starved at 30s a query. Eight drags
        // out-travel the whole scrollable range, and extras rubber-band
        // harmlessly at the bottom.
        for _ in 0..<8 {
            drag(timeline, fromY: 0.65, toY: 0.15)
        }
        XCTAssertTrue(
            waitUntil(timeout: 6) { !(pill.exists && pill.isHittable) },
            "reaching the bottom by hand must clear the pill; a pill only its "
                + "own tap can dismiss is a mode, not a statement of place")
    }

    func testShowLessBringsTheCollapsedMessageBackUnderTheEyes() {
        let app = launchSession()
        let timeline = app.collectionViews["session-timeline"]
        XCTAssertTrue(timeline.waitForExistence(timeout: 20))
        expandTheLongMessage(app, timeline)

        // Read down to the control the way a person does: dead-stop drags,
        // stopping when a settled frame shows "Show less" hittable — mid-
        // content, the position where a collapse strands the viewport.
        //
        // **`isHittable` alone is not trusted.** Straight after the expansion
        // relayout, the accessibility snapshot can report a below-the-fold
        // element hittable at a content-space frame — measured: the "tap" on
        // that frame landed on nothing and the message never collapsed. A
        // frame is believed only when it also lies inside the window.
        let showLess = app.buttons["Show less"]
        let window = app.windows.firstMatch.frame
        // In the list's open part, above the reply box: one under the box is inside the window, and a tap on it lands
        // on the box.
        let replyTop = app.textFields.firstMatch.frame.minY - 16
        func settledOnScreen(_ element: XCUIElement) -> Bool {
            element.exists && element.isHittable
                && element.frame.minY >= window.minY
                && element.frame.maxY <= replyTop
        }
        var attempts = 0
        while attempts < 16 {
            if settledOnScreen(showLess) { break }
            drag(timeline, fromY: 0.65, toY: 0.1)
            attempts += 1
        }
        XCTAssertTrue(
            settledOnScreen(showLess),
            "the fixture's expanded message must be reachable by scrolling")
        showLess.tap()

        // The collapsed row — recognisable by its own "Show more" — must come
        // back **under the reader's eyes**: hittable, and in the upper half
        // of the screen. Position is the contract, not mere visibility — when
        // the scroll view clamps a shrunken timeline on its own, the row ends
        // up pinned at the screen's foot, which is exactly the disorientation
        // the re-anchor exists to prevent.
        let showMore = app.buttons["Show more"]
        XCTAssertTrue(
            waitUntil(timeout: 4) {
                showMore.exists && showMore.isHittable
                    && showMore.frame.midY < timeline.frame.midY
            },
            "collapse must bring the message's opening back under the eyes, "
                + "not leave it wherever the clamp dropped it")
    }

    /// The expander is outlined, so its outline is the edge the eye lines up:
    /// it starts on the message's left edge, like every other row's content.
    func testShowMoreStartsOnTheMessagesLeftEdge() {
        let app = launchSession()
        let timeline = app.collectionViews["session-timeline"]
        XCTAssertTrue(timeline.waitForExistence(timeout: 20))
        let showMore = app.buttons["Show more"]
        let window = app.windows.firstMatch.frame
        var attempts = 0
        while attempts < 8 {
            if showMore.exists && showMore.isHittable && showMore.frame.minY >= window.minY
                && showMore.frame.maxY <= window.maxY
            {
                break
            }
            drag(timeline, fromY: 0.25, toY: 0.7)
            attempts += 1
        }
        XCTAssertTrue(showMore.isHittable)
        let preview = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "Soak status")
        ).firstMatch
        XCTAssertTrue(preview.exists, "the collapsed preview must be queryable")
        XCTAssertEqual(showMore.frame.minX, preview.frame.minX, accuracy: 1,
            "Show more must start where the message's text starts")
    }

    /// Measures the gap above the expander in both states and prints both.
    /// Not an assertion about a number nobody has measured — an instrument.
    func testMeasureTheGapAboveTheExpanderInBothStates() {
        let app = launchSession()
        let timeline = app.collectionViews["session-timeline"]
        XCTAssertTrue(timeline.waitForExistence(timeout: 20))

        let showMore = app.buttons["Show more"]
        let window = app.windows.firstMatch.frame
        var attempts = 0
        while attempts < 8 {
            if showMore.exists && showMore.isHittable && showMore.frame.minY >= window.minY
                && showMore.frame.maxY <= window.maxY
            {
                break
            }
            drag(timeline, fromY: 0.25, toY: 0.7)
            attempts += 1
        }
        XCTAssertTrue(showMore.isHittable)

        // The preview text immediately above the collapsed control.
        let preview = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "Soak status")
        ).firstMatch
        XCTAssertTrue(preview.exists, "the collapsed preview must be queryable")
        let collapsedGap = showMore.frame.minY - preview.frame.maxY
        print("MEASURED collapsed: text.maxY=\(preview.frame.maxY) "
            + "button.minY=\(showMore.frame.minY) gap=\(collapsedGap)")

        showMore.tap()
        let showLess = app.buttons["Show less"]
        attempts = 0
        while attempts < 16 {
            if showLess.exists && showLess.isHittable && showLess.frame.minY >= window.minY
                && showLess.frame.maxY <= window.maxY
            {
                break
            }
            drag(timeline, fromY: 0.65, toY: 0.1)
            attempts += 1
        }
        // The last prose segment sits immediately above the expanded control.
        let tail = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "Still watching")
        ).firstMatch
        XCTAssertTrue(tail.exists, "the expanded tail must be queryable")
        let expandedGap = showLess.frame.minY - tail.frame.maxY
        print("MEASURED expanded: text.maxY=\(tail.frame.maxY) "
            + "button.minY=\(showLess.frame.minY) gap=\(expandedGap)")
        print("MEASURED delta=\(collapsedGap - expandedGap)")
    }

    /// The composer clear, typed on the **keyboard itself**.
    ///
    /// `typeText` hands a string to the text view and never opens an
    /// autocorrection session, so it cannot reach the state a device report
    /// was taken in: a misspelling, live corrections offered, and a send
    /// landing on top of that. Tapping the keys does.
    ///
    /// **This is the only test here that types the way a person does**, and
    /// it is also a recorded negative result. A composer that kept showing
    /// the message it had just sent was blamed on the keyboard restoring its
    /// pending text over the clear; the field empties here anyway, with the
    /// blamed mechanism removed. That is not a disproof — a visible keyboard
    /// is not evidence that autocorrection was engaged, and this simulator's
    /// keyboard settings are not the reporter's device — but it is enough
    /// that the guess was deleted rather than shipped on.
    func testTheComposerIsEmptyAfterASendTypedOnTheKeyboard() throws {
        let app = XCUIApplication()
        app.launchArguments = [
            "-CC_FIXTURE", "stacked",
            "-cc.debug.sendText", "sent",
            "-CC_DEEPLINK", "codeconnect://session/fx-5",
        ]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 30))

        let field = app.textViews.firstMatch.exists
            ? app.textViews.firstMatch : app.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 20))
        field.tap()
        try XCTSkipUnless(
            app.keyboards.firstMatch.waitForExistence(timeout: 10),
            "no software keyboard — the simulator is in hardware-keyboard mode, "
                + "and the state this test exists for cannot be reached without it")

        // A misspelling, key by key, so the keyboard runs its correction
        // machinery exactly as it did on the device.
        let keyboard = app.keyboards.firstMatch
        // Keys carry a label and no identifier, and the label's case follows
        // the shift state, so each one is matched case-insensitively.
        for letter in ["a", "b", "p", "u", "t"] {
            let cap = keyboard.keys.matching(
                NSPredicate(format: "label LIKE[c] %@", letter)
            ).firstMatch
            XCTAssertTrue(cap.waitForExistence(timeout: 5), "no \(letter) key")
            cap.tap()
        }
        print("TYPED value=\((field.value as? String) ?? "nil")")
        XCTAssertTrue(
            app.keyboards.firstMatch.exists, "the keyboard must still be up to correct")

        let send = app.buttons["Send"]
        XCTAssertTrue(send.waitForExistence(timeout: 5))
        // An assertion, not a skip: this fixture's link and capabilities are
        // deterministic, so a disabled send here is a regression that would
        // otherwise delete this coverage in silence.
        XCTAssertTrue(send.isEnabled, "the fixture's send must be enabled")
        send.tap()

        // An empty text view reports its placeholder as `value`, so both
        // readings mean the same thing: nothing of the message is left.
        XCTAssertTrue(
            waitUntil(timeout: 8) {
                let shown = (field.value as? String) ?? ""
                return shown.isEmpty || shown.hasPrefix("Reply to ")
            },
            "the composer still shows what it sent: \((field.value as? String) ?? "nil")")
    }

    private func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        }
        return condition()
    }
}
