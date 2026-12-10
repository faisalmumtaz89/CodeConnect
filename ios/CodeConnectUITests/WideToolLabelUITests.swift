import Vision
import XCTest

/// A tool name wider than its row leaves the commands beside it on screen.
///
/// An MCP tool is named `mcp__<server>__<tool>`, and one of them set the shared
/// tool column wider than a phone row: on the fleet, `Bash`, `Edit` and `Read`
/// drew no command at all and the MCP row's card ran off the screen's right
/// edge; in a chat, every tool row and the approval row lost theirs.
///
/// **Read off the pixels.** Every command here is spoken in full whatever is
/// drawn, so its accessibility label proves nothing about what is visible. Each
/// row's own screenshot is read back with text recognition, and the command has
/// to be there whole or cut the way its preview cuts it — `.head` keeps the
/// tail, `.middle` keeps both ends, a fade keeps the end of a path and the start
/// of a command — with enough of it left to recognise: an ellipsis alone is not
/// a command.
final class WideToolLabelUITests: XCTestCase {

    /// How a line too long for its room is cut: by an ellipsis at its head or
    /// in its middle, or by a fade at its start (a path, whose end shows) or at
    /// its end (a command, whose start shows), which draws no mark at all.
    private enum Cut { case head, middle, fadedStart, fadedEnd }

    /// Characters of a command that must survive its cut, counted after
    /// `comparable` drops what recognition reads unreliably.
    private let recognisable = 10

    override func setUpWithError() throws {
        continueAfterFailure = true
    }

    private func launch(_ fixture: String, deeplink: String? = nil) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [
            "-CC_FIXTURE", fixture,
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryM",
        ]
        if let deeplink { app.launchArguments += ["-CC_DEEPLINK", deeplink] }
        app.launch()
        return app
    }

    /// The lines of text drawn inside `element`, as recognised in its screenshot.
    /// Runs recognised on one line are joined left to right: monospace spacing
    /// splits `--pass 8` into two.
    private func drawnLines(_ element: XCUIElement, textMaxX: CGFloat?) -> [String] {
        guard let image = element.screenshot().image.cgImage else { return [] }
        let request = VNRecognizeTextRequest()
        if let textMaxX {
            let frame = element.frame
            let width = min(frame.maxX, textMaxX) - frame.minX
            guard width > 0 else { return [] }
            request.regionOfInterest = CGRect(x: 0, y: 0, width: width / frame.width, height: 1)
        }
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        try? VNImageRequestHandler(cgImage: image).perform([request])
        var lines: [(midY: CGFloat, runs: [(x: CGFloat, text: String)])] = []
        for observation in request.results ?? [] {
            guard let text = observation.topCandidates(1).first?.string else { continue }
            let box = observation.boundingBox
            if let index = lines.firstIndex(where: { abs($0.midY - box.midY) < box.height / 2 }) {
                lines[index].runs.append((box.minX, text))
            } else {
                lines.append((box.midY, [(box.minX, text)]))
            }
        }
        return lines.map { $0.runs.sorted { $0.x < $1.x }.map(\.text).joined(separator: " ") }
    }

    /// Letters, digits and slashes: the dots, dashes, quotes and spaces of a
    /// monospace run are where recognition is least reliable (`./` has been
    /// read as `•/`, `…` as `.`).
    private func comparable(_ text: Substring) -> String {
        String(text.filter { $0.isLetter || $0.isNumber || $0 == "/" })
    }

    /// Whether `line` draws `command`, whole or cut by `cut`, with at least
    /// `recognisable` of its characters. Whatever precedes the command on the
    /// line — the tool's own name, itself possibly cut — is ignored, which is
    /// why the command's ellipsis is the line's last.
    private func draws(_ line: String, _ command: String, _ cut: Cut) -> Bool {
        let whole = comparable(command[...])
        let drawn = comparable(line[...])
        if drawn.hasSuffix(whole) { return true }
        switch cut {
        case .fadedStart:
            let shown = (0...min(drawn.count, whole.count)).last { drawn.hasSuffix(whole.suffix($0)) } ?? 0
            return shown >= recognisable
        case .fadedEnd:
            return drawn.contains(whole.prefix(recognisable))
        case .head, .middle:
            break
        }
        // Recognition reads an ellipsis as `…`, as two or three dots, or as one
        // dot opening a word or a path's segment (Menlo's `…` is three tight
        // dots in one cell, read as `/.es`) — never a path's own `./`.
        let line = line.replacingOccurrences(
            of: #"\.{2,3}|(?<=[\s/])\.(?=[^./\s])"#, with: "…", options: .regularExpression)
        guard let ellipsis = line.lastIndex(of: "…") else { return false }
        let tail = comparable(line[line.index(after: ellipsis)...])
        // An empty tail is a suffix of everything: `./soak/run.sh …` would pass
        // for `--pass 8` and `--pass 9` alike. The command's end must show.
        guard !tail.isEmpty, whole.hasSuffix(tail) else { return false }
        switch cut {
        case .head:
            return tail.count >= recognisable
        case .middle:
            let before = comparable(line[..<ellipsis])
            let head = (0...min(before.count, whole.count)).last {
                before.hasSuffix(whole.prefix($0))
            } ?? 0
            return head > 0 && head + tail.count >= recognisable
        case .fadedStart, .fadedEnd:
            return false
        }
    }

    private func assertDraws(
        _ element: XCUIElement, _ command: String, _ cut: Cut, _ what: String, textMaxX: CGFloat? = nil,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let lines = drawnLines(element, textMaxX: textMaxX)
        XCTAssertTrue(
            lines.contains { draws($0, command, cut) },
            "\(what): \"\(command)\" is not drawn, whole or cut at the \(cut); recognised \(lines)",
            file: file, line: line)
    }

    private func assertInside(
        _ element: XCUIElement, _ screen: CGRect, _ what: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let frame = element.frame
        XCTAssertTrue(
            frame.minX >= screen.minX - 0.5 && frame.maxX <= screen.maxX + 0.5,
            "\(what) runs off the screen: \(frame) in \(screen)", file: file, line: line)
    }

    /// On the home every row says what its session asks in one line that fades at its end: beside an MCP tool's
    /// name wider than a phone row, every row stays on the screen and draws the start of its ask.
    func testHomeRowsKeepTheirAsksBesideAWideTool() {
        let app = launch("wideTool")
        let mcp = app.descendants(matching: .any)["session-fx-5"]
        XCTAssertTrue(mcp.waitForExistence(timeout: 25), "the MCP tool's row")
        sleep(2)
        let screen = app.windows.firstMatch.frame

        for (key, ask) in [
            ("fx-1", "Asks to run git push --force origin main"),
            ("fx-2", "Asks to use Edit · /Users/dev/app/Sources/Router.swift"),
            ("fx-3", "Asks to use Read · /Users/dev/app/README.md"),
        ] {
            let row = app.descendants(matching: .any)["session-\(key)"]
            XCTAssertTrue(row.exists, "the \(key) row")
            assertInside(row, screen, "the \(key) row")
            assertDraws(row, ask, .fadedEnd, "the \(key) row")
        }

        mcp.scrollClearOfTheBar(in: app)
        let name = "mcp__filesystem__list_directory_with_sizes"
        assertInside(mcp, screen, "the MCP row")
        XCTAssertTrue(mcp.label.contains(name), "the MCP tool's name is spoken in full: \(mcp.label)")
        // Waiting or running, its line starts with the tool, whose start shows.
        assertDraws(mcp, name, .fadedEnd, "the MCP row")
    }

    func testAChatKeepsItsCommandsBesideAWideApproval() {
        let app = launch("mcpApproval", deeplink: "codeconnect://session/fx-5")
        let list = app.collectionViews["session-timeline"]
        XCTAssertTrue(list.waitForExistence(timeout: 25), "the session's timeline")
        sleep(2)
        let screen = app.windows.firstMatch.frame

        // The tail the timeline opens on: the approval the turn is held on, a
        // path, under the last soak pass, a command.
        let approval = app.descendants(matching: .any).matching(
            NSPredicate(format: "label BEGINSWITH 'Pending approval' AND label CONTAINS 'mcp__'")
        ).firstMatch
        XCTAssertTrue(approval.waitForExistence(timeout: 10), "the MCP approval row")
        assertInside(approval, screen, "the MCP approval row")
        XCTAssertTrue(
            app.descendants(matching: .any)["approval-dock"].exists,
            "the request is answered in the reply box's place, whose heading wraps the wide name")

        // Up the turn to the tool rows above it: the first three are the three
        // name widths the fixture carries.
        for (tool, argument) in [
            ("Bash", "./soak/run.sh --pass 8"),
            ("MultiEdit", "/Users/dev/app/Sources/Router.swift"),
            ("Read", "/Users/dev/app/README.md"),
            ("Bash", "echo soak"),
        ] {
            let row = app.descendants(matching: .any).matching(
                NSPredicate(format: "label BEGINSWITH %@", "\(tool) tool call, \(argument)")
            ).firstMatch
            var swipes = 0
            // On show means below the bar: the list runs on under it.
            // and ends above the reply box, which the list also runs on under.
            let below = list.frame.divided(
                atDistance: max(0, app.navigationBars.firstMatch.frame.maxY - list.frame.minY), from: .minYEdge
            ).remainder
            let shown = below.divided(
                atDistance: max(0, below.maxY - (app.descendants(matching: .any)["approval-dock"].frame.minY - 16)),
                from: .maxYEdge
            ).remainder
            // Its calls fold into runs, opened as they come on screen; an opened run lengthens the list, so the row
            // is looked for both ways.
            app.openToolRuns()
            // Drags a list cannot take for a tap: a 0.3 s hold, then 300 pt, toward the row, from the run's own row when
            // it is on screen (not a call's).
            func drag(_ dy: CGFloat) {
                let header = app.descendants(matching: .any)
                    .matching(NSPredicate(format: "identifier BEGINSWITH 'session.run.'")).firstMatch
                let start = header.exists && shown.contains(header.frame)
                    ? header.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                    : list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                start.press(forDuration: 0.3, thenDragTo: start.withOffset(CGVector(dx: 0, dy: dy)))
            }
            while !(row.exists && shown.contains(row.frame)), swipes < 12 {
                if row.exists && row.frame.minY > shown.maxY {
                    drag(-300)
                } else {
                    drag(300)
                    app.openToolRuns()
                }
                swipes += 1
            }
            XCTAssertTrue(
                row.exists && shown.contains(row.frame),
                "the \(tool) row reached the open list: row \(row.frame), shown \(shown), list \(list.frame)")
            XCTAssertTrue(row.exists, "the \(tool) row")
            assertInside(row, screen, "the \(tool) row")
            // A command fades at its end and a path at its start, so the file shows.
            // The 12 pt running glyph sits inside the list’s 16 pt page margin. Vision can read its dashed
            // circle as an O. End the text region halfway through the 8 pt gap before the glyph.
            let textMaxX = screen.maxX - 16 - 12 - 4
            assertDraws(row, argument, tool == "Bash" ? .fadedEnd : .fadedStart, "the \(tool) row", textMaxX: textMaxX)
        }
    }
}
