import SwiftUI
import XCTest

@testable import CodeConnect
@testable import CodeConnectKit

@MainActor
final class HomeAppearanceTests: XCTestCase {
    func testQuietSessionTitlesAreDimmerThanHeadings() {
        let expected = Color(.sRGB, red: 196.0 / 255, green: 196.0 / 255, blue: 201.0 / 255)
        let environment = EnvironmentValues()
        XCTAssertEqual(CC.text.quietSessionTitle.resolve(in: environment), expected.resolve(in: environment))
        XCTAssertNotEqual(CC.text.quietSessionTitle.resolve(in: environment), CC.text.primary.resolve(in: environment))
    }

    func testComputerMarksReserveTheirDesignWidthsAndScaleWithType() {
        for (os, size) in [("macos", CGFloat(12)), ("linux", CGFloat(18))] {
            func width(at type: DynamicTypeSize) -> CGFloat {
                let mark = ComputerKindMark(os: os, size: size).environment(\.dynamicTypeSize, type)
                return UIHostingController(rootView: mark).sizeThatFits(in: CGSize(width: 100, height: 100)).width
            }
            XCTAssertEqual(width(at: .large), size, accuracy: 0.5)
            XCTAssertGreaterThan(width(at: .accessibility3), size)
        }
    }
}
