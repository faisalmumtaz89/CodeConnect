import SwiftUI
import XCTest

@testable import CodeConnect
@testable import CodeConnectKit

/// The phone's run row (`RunRow`) draws a check once every call of a settled run finished well, as the Mac's does;
/// none while one has no result.
@MainActor
final class RunRowTests: XCTestCase {
    private func run(_ second: ToolStatus) throws -> ConversationRows.ToolRun {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        var items: [TimelineItem] = []
        for index in 0..<2 {
            let status: ToolStatus = index == 0 ? .succeeded : second
            let tool = ToolItem(
                toolUseID: "t\(index)", name: "Read", argument: "/w/f\(index)", status: status, durationMS: nil,
                input: nil, output: "x", isTruncated: false, category: .read)
            let date = t0.addingTimeInterval(Double(index))
            items.append(TimelineItem(id: "e\(index)", seq: UInt64(index + 1), date: date, content: .tool(tool)))
        }
        let rows = ConversationRows.folded(items, places: TimelineItem.places(items))
        guard case .run(let run)? = rows.first else { throw XCTSkip("no run") }
        return run
    }

    private func picture(_ run: ConversationRows.ToolRun) throws -> Data {
        let renderer = ImageRenderer(content: RunRow(run: run) {}.frame(width: 402).environment(\.dynamicTypeSize, .large))
        renderer.scale = 1
        return try XCTUnwrap(UIImage(cgImage: XCTUnwrap(renderer.cgImage)).pngData())
    }

    func testASettledRunThatWentWellDrawsItsCheck() throws {
        let well = try run(.succeeded), unanswered = try run(.unresolved)
        XCTAssertEqual(well.words, unanswered.words, "the same words, so only the check can differ")
        XCTAssertTrue(well.succeeded)
        XCTAssertFalse(unanswered.succeeded)
        XCTAssertNotEqual(try picture(well), try picture(unanswered), "the run that went well draws its check")
    }
}
