import SwiftUI
import XCTest

@testable import CodeConnect

/// A path cut at its start fades only as much as is cut, from the cut edge itself: one character past its room costs
/// that character's width of fade, not the 28pt a long path gets, and no band at the edge is cleared first. A band
/// cleared there hides `/U` of a path one character wider than a phone's card and dims `sers`, so the line begins
/// `Jsers/dev/…`.
final class FadeMaskTests: XCTestCase {

    private func opaqueUntil(_ stops: [Gradient.Stop]) -> CGFloat {
        stops.last { $0.color == .black }?.location ?? -1
    }

    private func clearFrom(_ stops: [Gradient.Stop]) -> CGFloat {
        stops.first { $0.color == .clear }?.location ?? -1
    }

    func testAStartFadeCutByOneCharacterRampsOverThatCharacterFromTheEdge() {
        let stops = CCFadeMask.stops(edge: .start, width: 275, cut: true, overflow: 5.8)
        XCTAssertEqual(opaqueUntil(stops), 1 - 5.8 / 275, accuracy: 1e-9)
        XCTAssertEqual(clearFrom(stops), 1, accuracy: 1e-9)
    }

    func testAStartFadeCutByMoreThanItsRampRampsOverTwentyFourPoints() {
        let stops = CCFadeMask.stops(edge: .start, width: 275, cut: true, overflow: 150)
        XCTAssertEqual(opaqueUntil(stops), 1 - 24 / 275, accuracy: 1e-9)
        XCTAssertEqual(clearFrom(stops), 1, accuracy: 1e-9)
    }

    func testAnEndFadeKeepsItsClearBandAndItsRamp() {
        let stops = CCFadeMask.stops(edge: .end, width: 275, cut: true, overflow: 5.8)
        XCTAssertEqual(opaqueUntil(stops), 1 - 28 / 275, accuracy: 1e-9)
        XCTAssertEqual(clearFrom(stops), 1 - 4 / 275, accuracy: 1e-9)
    }
}
