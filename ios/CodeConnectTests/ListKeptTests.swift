import XCTest

@testable import CodeConnectKit

/// What the Mac's session list keeps across launches: each value, kept, comes back as it was on the next launch's read;
/// nothing kept reads as a new list.
final class ListKeptTests: XCTestCase {
    private var suite = ""
    private var defaults: UserDefaults!

    override func setUp() {
        suite = "ListKeptTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
    }

    /// `kept`, kept, as the next launch reads it.
    private func relaunched(_ kept: ListKept) -> ListKept {
        kept.keep(in: defaults)
        return ListKept(UserDefaults(suiteName: suite)!)
    }

    func testPinOrderOutlastsALaunch() {
        XCTAssertEqual(relaunched(ListKept(pinned: ["c", "a", "b"])).pinned, ["c", "a", "b"])
    }

    func testHiddenProjectsOutlastALaunch() {
        let hidden = ["\u{1F}git@github.com:acme/web.git": "web", "m1\u{1F}/work/api": "api"]
        XCTAssertEqual(relaunched(ListKept(hidden: hidden)).hidden, hidden)
    }

    func testUnfoldedParentsOutlastALaunch() {
        XCTAssertEqual(relaunched(ListKept(opened: ["p1", "p2"])).opened, ["p1", "p2"])
    }

    func testGroupByOutlastsALaunch() {
        for grouping in SessionList.Grouping.allCases {
            XCTAssertEqual(relaunched(ListKept(grouping: grouping)).grouping, grouping)
        }
    }

    func testSortByOutlastsALaunch() {
        for sort in SessionList.Sort.allCases {
            XCTAssertEqual(relaunched(ListKept(sort: sort)).sort, sort)
        }
    }

    func testNothingKeptReadsAsANewList() {
        XCTAssertEqual(ListKept(defaults), ListKept())
    }
}
