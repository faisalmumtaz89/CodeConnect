import XCTest

@testable import CodeConnectKit

/// A main's title cut short as ccd cuts it in the brief, against the table both sides test (`short-titles.json`,
/// `fixtures/wire/short-titles.json` copied here byte for byte).
final class ShortTitleTests: XCTestCase {

    func testEveryPairInTheSharedTable() throws {
        let url = try XCTUnwrap(Bundle(for: type(of: self)).url(forResource: "short-titles", withExtension: "json"))
        let pairs = try XCTUnwrap(try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url)).arrayValue)
        XCTAssertEqual(pairs.count, 7)
        for pair in pairs {
            let title = try XCTUnwrap(pair["title"]?.stringValue)
            XCTAssertEqual(StartAskWords.shortTitle(title), pair["short"]?.stringValue, title)
        }
    }
}
