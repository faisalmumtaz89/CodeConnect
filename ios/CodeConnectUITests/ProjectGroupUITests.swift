import XCTest

/// A project is a repository (the owner's ruling, 29 Nov): every session inside one, its worktrees and subfolders
/// too, sits in its one card, as the Mac's list groups them (`ProjectList.keys`). `started` is a main and the two
/// sessions it started, each in a worktree of the repository `p-claude-3-keep`.
final class ProjectGroupUITests: XCTestCase {

    func testAStartedSessionsWorktreeIsInItsRepositorysCard() {
        let app = XCUIApplication()
        app.launchArguments = ["-CC_FIXTURE", "started", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryL"]
        app.launch()
        XCTAssertTrue(app.buttons["session-01M8HNA4KC4YBV951C1Q2CWV81"].waitForExistence(timeout: 25), "alpha's row")
        // One card's path line, its repository's: not one per worktree.
        let paths = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH '~/p-claude-3-keep'"))
        XCTAssertEqual(paths.count, 1, paths.debugDescription)
        XCTAssertTrue(app.staticTexts["~/p-claude-3-keep"].exists, "the repository's own folder")
    }
}
