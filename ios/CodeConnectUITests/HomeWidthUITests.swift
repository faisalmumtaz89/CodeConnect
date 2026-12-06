import Vision
import XCTest

final class HomeWidthUITests: SwipeToRemoveUITestsBase {
    func testClosedArchiveRowFillsTheHome() {
        let app = XCUIApplication()
        app.launchArguments = ["-CC_FIXTURE", "single", "-CC_FIXTURE_ARCHIVE", "live"]
        app.launch()
        let cell = row(app, "session-fx-4")
        XCTAssertTrue(cell.waitForExistence(timeout: 20))
        let shot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = "Home before swiping"
        attachment.lifetime = .keepAlways
        add(attachment)

        let window = app.windows.firstMatch.frame
        let sessions = app.buttons["tab-sessions"].frame
        let settings = app.buttons["tab-settings"].frame
        // Archive is hidden from accessibility even when revealed. Sample its red fill.
        let edge = CGPoint(x: window.maxX - 3, y: cell.frame.midY)
        let (red, green, _) = pixel(shot.image, at: edge)
        XCTAssertLessThanOrEqual(red, green, "Archive is painted before a swipe")
        XCTAssertEqual(cell.frame.minX, window.minX, accuracy: 1)
        XCTAssertEqual(cell.frame.maxX, window.maxX, accuracy: 1)
        XCTAssertEqual(window.maxX - settings.maxX, sessions.minX - window.minX, accuracy: 1)

        cell.swipeLeft()
        let (openRed, openGreen, _) = pixel(XCUIScreen.main.screenshot().image, at: edge)
        XCTAssertGreaterThan(openRed, openGreen, "the swipe reveals Archive at the row’s edge")
    }
}

extension HomeWidthUITests {
    func testLargeHomeRowKeepsTheFlagTogetherAndScalesTheAgentMark() throws {
        continueAfterFailure = true
        let app = XCUIApplication()
        app.launchArguments = ["-CC_FIXTURE", "stacked", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()
        let cell = row(app, "session-fx-1")
        XCTAssertTrue(cell.waitForExistence(timeout: 20))
        let image = cell.screenshot().image
        let request = VNRecognizeTextRequest()
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: try XCTUnwrap(image.cgImage)).perform([request])
        let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
        XCTAssertFalse(lines.contains { $0.hasSuffix("--") }, lines.description)

        // At the trailing edge, measure the agent's grey ink on the same lines as the amber dot.
        let w = Int(image.size.width), h = Int(image.size.height)
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: w, height: h), format: {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            return format
        }())
        let sample = renderer.image { _ in image.draw(in: CGRect(x: 0, y: 0, width: w, height: h)) }
        let rgba = pixels(sample, in: CGRect(x: 0, y: 0, width: w, height: h))
        var dot = Set<Int>(), mark = Set<Int>()
        for y in 0..<h {
            let dotColumns = (w-52..<w-12).filter { x in
                let i = (y*w+x)*4
                return rgba[i] > 190 && rgba[i+1] > 90 && rgba[i+2] < 100
            }
            guard let left = dotColumns.min() else { continue }
            dot.formUnion(dotColumns)
            for x in w-120..<left-4 {
                let i = (y*w+x)*4
                if rgba[i] > 55 && abs(Int(rgba[i]) - Int(rgba[i+2])) < 15 { mark.insert(x) }
            }
        }
        XCTAssertGreaterThan(dot.count, 16)
        XCTAssertGreaterThanOrEqual(mark.count, dot.count, "agent ink spans \(mark.count)pt beside a \(dot.count)pt dot")
    }
}
