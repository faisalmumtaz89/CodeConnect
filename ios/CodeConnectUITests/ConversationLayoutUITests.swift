import Vision
import XCTest

/// How a conversation reads on the session screen, on the running app: your
/// words and Claude's on one edge, a "Turn complete" line only where nothing
/// else ends the turn, and the project, its path and its computer in the bar.
///
/// `-CC_FIXTURE timeline`: `fx-6` is "hi" and Claude's one-line answer, `fx-7`
/// a longer exchange whose second turn ends on a tool call.
final class ConversationLayoutUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    private func open(_ session: String, size: String = "UICTContentSizeCategoryL") -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [
            "-CC_FIXTURE", "timeline", "-CC_DEEPLINK", "codeconnect://session/\(session)",
            "-UIPreferredContentSizeCategoryName", size,
        ]
        app.launch()
        XCTAssertTrue(app.buttons["session-more"].waitForExistence(timeout: 20), "the session screen")
        return app
    }

    /// The screen x, in points, where an element's bright text starts: the first
    /// pixel column of its own screenshot holding primary-coloured ink.
    private func inkStart(of element: XCUIElement) throws -> CGFloat? {
        let image = try XCTUnwrap(element.screenshot().image.cgImage)
        let width = image.width, height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let context = try XCTUnwrap(
            CGContext(
                data: &pixels, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let scale = CGFloat(width) / element.frame.width
        for x in 0..<width {
            for y in 0..<height {
                let i = (y * width + x) * 4
                // Primary text is #D8D8DC; the surfaces and tertiary labels stay
                // well under this.
                if Int(pixels[i]) + Int(pixels[i + 1]) + Int(pixels[i + 2]) > 3 * 200 {
                    return element.frame.minX + CGFloat(x) / scale
                }
            }
        }
        return nil
    }

    /// Your words start on the edge Claude's reply starts on, with nothing in
    /// the gutter: the reading lane, 28pt from the screen's edge.
    func testYourWordsAndClaudesStartOnOneEdge() throws {
        let app = open("fx-6")
        let yours = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", "You said: hi")).firstMatch
        let claudes = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH %@", "Agent said: Hi!")).firstMatch
        XCTAssertTrue(yours.waitForExistence(timeout: 10))
        XCTAssertTrue(claudes.exists)
        let you = try XCTUnwrap(try inkStart(of: yours), "no text drawn in your row")
        let claude = try XCTUnwrap(try inkStart(of: claudes), "no text drawn in Claude's row")
        XCTAssertEqual(you, claude, accuracy: 1.5, "your words at \(you)pt, Claude's at \(claude)pt")
    }

    /// A turn Claude's reply ends draws no "Turn complete"; one that ends on a
    /// tool call does.
    func testTurnCompleteIsDrawnOnlyWhereNothingElseEndsTheTurn() {
        let turnComplete = NSPredicate(format: "label CONTAINS 'Turn complete'")

        let short = open("fx-6")
        XCTAssertTrue(
            short.descendants(matching: .any)
                .matching(NSPredicate(format: "label BEGINSWITH %@", "Agent said: Hi!")).firstMatch
                .waitForExistence(timeout: 10),
            "the last row, Claude's reply")
        XCTAssertEqual(
            short.staticTexts.matching(turnComplete).count, 0,
            "a turn its reply ended still drew a Turn complete line")
        short.terminate()

        let long = open("fx-7")
        XCTAssertTrue(
            long.staticTexts["session.stopped.words.fx-stop-1"].waitForExistence(timeout: 10),
            "the strip holds the follow-up a Stop cancelled")
        XCTAssertEqual(
            long.staticTexts.matching(turnComplete).count, 1,
            "the turn that ended on `npm run lint` must keep its line")
    }

    /// The bar's title names the computer the session runs on, its changes are a button at the bar's end, and its
    /// "…" holds the link's health, under no heading: the computer is named once, in the title.
    func testTheTitleNamesTheComputerAndTheBarItsChanges() {
        let app = open("fx-6")
        let title = app.descendants(matching: .any)["session-title"].firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 10), "the bar's title")
        XCTAssertTrue(title.label.hasSuffix("on Jordan’s Mac Studio"), title.label)
        XCTAssertTrue(app.buttons["session-changes"].exists, "the changes, at the bar's end")
        app.buttons["session-more"].tap()
        let link = app.buttons["Link health"].firstMatch
        XCTAssertTrue(link.waitForExistence(timeout: 10), "the menu offers the link's health")
        XCTAssertFalse(app.staticTexts["On Jordan’s Mac Studio"].exists, "the computer is named in the title")
        link.tap()
        XCTAssertTrue(
            app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'your computer last answered'")).firstMatch
                .waitForExistence(timeout: 10),
            "the computer's item opens the link's details")
    }

    /// A long press on the bar's title copies the session's whole path, as one
    /// on the header's path line did: pasted into the composer, it is the path.
    func testALongPressOnTheTitleCopiesThePath() {
        let app = open("fx-6")
        let title = app.descendants(matching: .any)["session-title"].firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        title.press(forDuration: 1.0)
        let field = app.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.press(forDuration: 1.2)
        let paste = app.menuItems["Paste"].firstMatch
        XCTAssertTrue(paste.waitForExistence(timeout: 5), "the field offers Paste")
        paste.tap()
        let value = field.value as? String ?? ""
        XCTAssertEqual(value, "/Users/dev/app-6", "the pasted text is the session's whole path")
    }
}

extension ConversationLayoutUITests {
    func testSessionBarSpansTheScreenAndKeepsItsTitle() throws {
        let app = open("fx-6")
        let bar = app.navigationBars.firstMatch
        let title = bar.descendants(matching: .any)["session-title"].firstMatch
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "Session header"
        shot.lifetime = .keepAlways
        add(shot)
        XCTAssertTrue(title.exists, bar.debugDescription)
        XCTAssertTrue(title.label.contains("Jordan’s Mac Studio"))
        let message = app.descendants(matching: .any).matching(NSPredicate(format: "label == 'You said: hi'")).firstMatch
        XCTAssertTrue(message.exists)
        let margins = app.windows.firstMatch.frame.maxX - message.frame.maxX
        XCTAssertEqual(margins, message.frame.minX, accuracy: 2)
        let request = VNRecognizeTextRequest()
        let image = try XCTUnwrap(title.screenshot().image.cgImage)
        try VNImageRequestHandler(cgImage: image).perform([request])
        let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
        let subtitle = lines.joined(separator: " ").lowercased().filter(\.isLetter)
        if app.windows.firstMatch.frame.width >= 460 {
            // The fixture names both its title and project app-6.
            XCTAssertEqual(lines.filter { $0.contains("-6") }.count, 2, lines.description)
        }
        XCTAssertTrue(subtitle.contains("jordansmacstudio"), lines.description)
        app.buttons["nav-back"].tap()
        XCTAssertTrue(app.buttons["fleet-filter-menu"].waitForExistence(timeout: 10))
    }
}

extension ConversationLayoutUITests {
    func testLargestReplyLeavesRoomForLatest() {
        let app = XCUIApplication()
        app.launchArguments = [
            "-CC_FIXTURE", "hostedSettings", "-CC_FIXTURE_LONG_REPLY", "YES",
            "-CC_DEEPLINK", "codeconnect://session/fx-2",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL",
        ]
        app.launch()
        let more = app.buttons["Show more"].firstMatch
        XCTAssertTrue(more.waitForExistence(timeout: 15))
        more.tap()
        let latest = app.buttons["Jump to the latest event"]
        XCTAssertTrue(latest.waitForExistence(timeout: 5))
        let timeline = app.collectionViews.firstMatch
        XCTAssertTrue(timeline.exists)
        XCTAssertLessThanOrEqual(timeline.frame.maxY, latest.frame.minY + 1)
    }

    func testLinkHealthShowsTheComputersClockInLocalFormat() {
        let app = open("fx-6")
        app.buttons["session-more"].tap()
        app.buttons["Link health"].tap()
        let clock = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Computer’s clock")).firstMatch
        XCTAssertTrue(clock.waitForExistence(timeout: 10))
        let text = clock.label + (clock.value as? String ?? "")
        XCTAssertNil(text.range(of: #"[0-9]{4}-[0-9]{2}-[0-9]{2}T"#, options: .regularExpression), text)
    }
}

extension ConversationLayoutUITests {
    func testHeaderShowsTheProjectAtDefaultSize() throws {
        try assertProjectInSubtitle(size: "UICTContentSizeCategoryL")
    }

    func testHeaderShowsTheProjectAtLargestSize() throws {
        try assertProjectInSubtitle(size: "UICTContentSizeCategoryAccessibilityXXXL")
    }

    private func assertProjectInSubtitle(size: String) throws {
        let app = open("fx-7", size: size)
        let title = app.navigationBars.descendants(matching: .any)["session-title"].firstMatch
        let back = app.buttons["nav-back"]
        XCTAssertTrue(back.exists && title.exists)
        let gap = title.frame.minX - back.frame.maxX
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "Session header with \(gap) pt back-button gap"
        shot.lifetime = .keepAlways
        add(shot)
        XCTAssertGreaterThanOrEqual(gap, 8, "space between the back target and the title")
        let request = VNRecognizeTextRequest()
        request.recognitionLanguages = ["en-US"]
        request.usesLanguageCorrection = false
        request.customWords = ["app-7"]
        let image = try XCTUnwrap(title.screenshot().image.cgImage)
        try VNImageRequestHandler(cgImage: image).perform([request])
        let subtitle = (request.results ?? []).filter { $0.boundingBox.midY < 0.5 }
            .compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
        // Vision can return Cyrillic homoglyphs for the lowercase letters in this font.
        XCTAssertNotNil(subtitle.range(of: "[aа][pр][pр]-7", options: .regularExpression), subtitle)
    }
}
