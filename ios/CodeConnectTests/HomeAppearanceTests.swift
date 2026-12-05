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
}
