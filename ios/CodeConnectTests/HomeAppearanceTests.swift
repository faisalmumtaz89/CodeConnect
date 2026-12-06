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

extension HomeAppearanceTests {
    func testFailureCrossIsSmallerThanTheWaitingDot() throws {
        func inkWidth(_ status: FleetStatus) throws -> Int {
            let renderer = ImageRenderer(content: HomeStateMark(status: status, limited: false, question: false)
                .frame(width: 9, height: 9).padding(2))
            renderer.scale = 3
            let image = try XCTUnwrap(renderer.cgImage)
            var alpha = [UInt8](repeating: 0, count: image.width * image.height)
            let context = try XCTUnwrap(CGContext(data: &alpha, width: image.width, height: image.height,
                bitsPerComponent: 8, bytesPerRow: image.width, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return (0..<image.width).filter { x in (0..<image.height).contains { alpha[$0 * image.width + x] > 100 } }.count
        }
        let dot = try inkWidth(.blocked)
        XCTAssertGreaterThan(dot, 20)
        // Board B1: the cross spans 14 pixels beside an 18-pixel dot.
        XCTAssertEqual(Double(try inkWidth(.failed)) / Double(dot), 14.0 / 18.0, accuracy: 0.06)
    }
}
