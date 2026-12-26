import SwiftUI
import XCTest

@testable import CodeConnectKit

/// The start screen's background: its clock, and the rings the pointer sends across it.
final class NumericFieldTests: XCTestCase {
    /// The box as it stands on the panel.
    private let box = CGRect(x: 222, y: 350, width: 720, height: 146)
    private let date = Date(timeIntervalSinceReferenceDate: 800_000_000)

    func testTheDriftRedrawsAtMostThirtyTimesASecond() {
        let entries = Array(NumericField.schedule(still: false, active: true).entries(from: date, mode: .normal).prefix(60))
        XCTAssertEqual(entries.count, 60, "the drift runs while the window is active")
        for (a, b) in zip(entries, entries.dropFirst()) {
            // Dates this far from the reference date round to about 3e-8 s.
            XCTAssertGreaterThanOrEqual(b.timeIntervalSince(a), 1.0 / 30 - 1e-6)
        }
    }

    func testTheDriftPausesWhileTheWindowIsNotActive() {
        let entries = NumericField.schedule(still: false, active: false).entries(from: date, mode: .normal)
        XCTAssertEqual(Array(entries.prefix(1)), [])
    }

    /// Reduce Motion: no clock, one fixed frame at any time, and no lens or rings.
    func testReduceMotionIsOneStillFrameWithNoLensAndNoRings() {
        XCTAssertEqual(Array(NumericField.schedule(still: true, active: true).entries(from: date, mode: .normal).prefix(1)), [])
        let ring = NumericField.Ripple(point: CGPoint(x: 60, y: 60), birth: date.timeIntervalSinceReferenceDate)
        let first = NumericField.moment(at: date, still: true, hover: CGPoint(x: 80, y: 80), ripples: [ring])
        let later = NumericField.moment(at: date.addingTimeInterval(7.3), still: true, hover: nil, ripples: [])
        XCTAssertEqual(first, later)
        XCTAssertNil(first.hover)
        XCTAssertEqual(first.ripples, [])
        XCTAssertEqual(
            NumericField.ring(at: CGPoint(x: 40, y: 40), time: 1, adding: [], clear: box, still: true), [],
            "a click sends no ring")
    }

    func testAClickSendsOneRingAndAtMostFourStay() {
        var rings: [NumericField.Ripple] = []
        for i in 0..<6 {
            rings = NumericField.ring(
                at: CGPoint(x: 40, y: 40 + Double(i)), time: 100 + 0.1 * Double(i), adding: rings, clear: box, still: false)
        }
        XCTAssertEqual(rings.count, 4)
        XCTAssertEqual(rings.map(\.birth), (2..<6).map { 100 + 0.1 * Double($0) }, "the newest four")
        // A ring that has faded is gone at the next click.
        let after = NumericField.ring(at: CGPoint(x: 40, y: 40), time: 103, adding: rings, clear: box, still: false)
        XCTAssertEqual(after.map(\.birth), [103])
    }

    /// Clicks within 28pt of the box, inside it included, send nothing; from 28pt out they do.
    func testNoRingStartsWithin28ptOfTheBox() {
        for (point, sends) in [
            (CGPoint(x: box.midX, y: box.midY), false),
            (CGPoint(x: box.midX, y: box.minY - 27), false),
            (CGPoint(x: box.maxX + 27.9, y: box.midY), false),
            (CGPoint(x: box.midX, y: box.maxY + 28), true),
            (CGPoint(x: box.minX - 28, y: box.midY), true),
        ] {
            let rings = NumericField.ring(at: point, time: 1, adding: [], clear: box, still: false)
            XCTAssertEqual(rings.count, sends ? 1 : 0, "\(point)")
        }
    }
}
