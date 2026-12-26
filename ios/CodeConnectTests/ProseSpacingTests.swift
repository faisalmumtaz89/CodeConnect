import SwiftUI
import XCTest

@testable import CodeConnect
@testable import CodeConnectKit

/// The space between the blocks of an agent's reply (`Prose`), measured from the heights it takes.
@MainActor
final class ProseSpacingTests: XCTestCase {
    private func height(_ text: String) -> CGFloat {
        UIHostingController(rootView: Prose(text: text)).sizeThatFits(in: CGSize(width: 366, height: 10_000)).height
    }

    func testBlankLinesBetweenBlocksAddNoSpace() {
        let blocks = ["Words", "### Title", "Words", "- Item", "Words", "```\ncode\n```", "Words"]
        XCTAssertEqual(height(blocks.joined(separator: "\n\n")), height(blocks.joined(separator: "\n")), accuracy: 0.5)
    }

    func testTheSameSpaceStandsUnderAHeadingBeforeWordsAndBeforeAList() {
        for below in ["Words", "- Item"] {
            let gap = height("### Title\n\n" + below) - height("### Title") - height(below)
            XCTAssertEqual(gap, CC.space.sm, accuracy: 0.5, below)
        }
    }
}
