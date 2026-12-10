import XCTest

/// The dock answered by real taps against a **real** `ccd` holding a real agent's two waiting approvals, one after the
/// other: the first is Allowed, the second Denied. Needs a run on the computer whose folder is named by
/// `CC_SESSION_LABEL`, asking to run `CC_ALLOW_MARK` and then `CC_DENY_MARK`; it skips without them.
///
///   xcodebuild test -project CodeConnect.xcodeproj -scheme CodeConnect \
///     -destination 'platform=iOS Simulator,name=iPhone 18 Pro Max' \
///     -only-testing:CodeConnectUITests/ApprovalDockLiveUITests \
///     TEST_RUNNER_CC_HOST=127.0.0.1:8787 TEST_RUNNER_CC_TOKEN="$(codeconnect token)" \
///     TEST_RUNNER_CC_SESSION_LABEL=cards3-run TEST_RUNNER_CC_ALLOW_MARK=cards3-allow \
///     TEST_RUNNER_CC_DENY_MARK=cards3-deny TEST_RUNNER_CC_SHOTS=/path/to/folder
final class ApprovalDockLiveUITests: XCTestCase {
    private var env: [String: String] { ProcessInfo.processInfo.environment }

    override func setUp() { continueAfterFailure = false }

    private func shot(_ app: XCUIApplication, _ name: String) throws {
        guard let dir = env["CC_SHOTS"], !dir.isEmpty else { return }
        try app.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: dir + "/" + name + ".png"))
    }

    /// The dock holds the request that names `mark`; anything else waiting is never answered by this test.
    private func dock(_ app: XCUIApplication, holding mark: String, timeout: TimeInterval) -> XCUIElement {
        let dock = app.descendants(matching: .any)["approval-dock"]
        let holds = dock.descendants(matching: .any).matching(
            NSPredicate(format: "label CONTAINS %@", mark)
        ).firstMatch
        XCTAssertTrue(holds.waitForExistence(timeout: timeout), "the dock holds the request naming \(mark)")
        return dock
    }

    func testAllowThenDenyFromTheDockReachTheAgent() throws {
        let host = env["CC_HOST"] ?? ""
        let token = env["CC_TOKEN"] ?? ""
        let label = env["CC_SESSION_LABEL"] ?? ""
        let allowMark = env["CC_ALLOW_MARK"] ?? ""
        let denyMark = env["CC_DENY_MARK"] ?? ""
        try XCTSkipIf(
            host.isEmpty || token.isEmpty || label.isEmpty || allowMark.isEmpty || denyMark.isEmpty,
            "CC_HOST, CC_TOKEN, CC_SESSION_LABEL, CC_ALLOW_MARK and CC_DENY_MARK are not all provided")
        let app = XCUIApplication()
        app.launchArguments = [
            "-CC_HOST", host, "-CC_TOKEN", token, "-CC_RESET_CACHE", "YES",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryL",
        ]
        app.launch()

        let row = app.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH 'session-' AND label CONTAINS %@", label)
        ).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 60), "the run in \(label) is on the fleet")
        row.tap()

        let first = dock(app, holding: allowMark, timeout: 120)
        try shot(app, "1-dock-before-allow")
        first.buttons["Allow"].tap()
        XCTAssertTrue(
            app.descendants(matching: .any).matching(
                NSPredicate(format: "label CONTAINS 'Allowed'")
            ).firstMatch.waitForExistence(timeout: 60),
            "the answered line says Allowed")
        try shot(app, "2-after-allow")

        let second = dock(app, holding: denyMark, timeout: 240)
        try shot(app, "3-dock-before-deny")
        second.buttons["Deny"].tap()
        XCTAssertTrue(
            app.descendants(matching: .any).matching(
                NSPredicate(format: "label CONTAINS 'Denied'")
            ).firstMatch.waitForExistence(timeout: 60),
            "the answered line says Denied")
        try shot(app, "4-after-deny")
    }
}
