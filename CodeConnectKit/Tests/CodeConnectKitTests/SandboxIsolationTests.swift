import XCTest
@testable import CodeConnectKit

final class SandboxIsolationTests: XCTestCase {
    func testProviderFilesAreIndependent() throws {
        let directory = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/CodeConnectKit/Sandboxes")
        let files = ["E2B", "Daytona", "VercelSandbox"]
        for file in files {
            let source = try String(contentsOf: directory.appendingPathComponent(file + ".swift"), encoding: .utf8)
            for other in files where other != file {
                let name = other == "VercelSandbox" ? "Vercel" : other
                XCTAssertNil(source.range(of: name, options: .caseInsensitive), "\(file).swift mentions \(name)")
            }
        }
    }
}

final class SandboxPolicyTests: XCTestCase {
    func testTokenMustHaveOneTeamScope() throws {
        let first = ["type": "team", "teamId": "one"]
        let second = ["type": "team", "teamId": "two"]
        XCTAssertThrowsError(try VercelSandbox.team([first, second]))
        XCTAssertThrowsError(try VercelSandbox.team([["type": "user"]]))
        XCTAssertThrowsError(try VercelSandbox.team([]))
        XCTAssertEqual(try VercelSandbox.team([first]), "one")
    }

    func testExtensionIsOnlyTheMissingDuration() {
        let hour = 3_600_000
        for plan in ["pro", "enterprise"] {
            let limit = VercelSandbox.limit(plan)
            XCTAssertEqual(limit, 24 * hour)
            XCTAssertEqual(VercelSandbox.extensionMS(age: hour, timeout: 4 * hour, limit: limit), hour)
            XCTAssertEqual(VercelSandbox.extensionMS(age: 22 * hour, timeout: 23 * hour, limit: limit), hour)
            XCTAssertEqual(VercelSandbox.extensionMS(age: 23 * hour, timeout: limit, limit: limit), 0)
        }
        for plan in ["hobby", "unknown", nil] {
            let limit = VercelSandbox.limit(plan)
            XCTAssertEqual(limit, 2_700_000)
            XCTAssertEqual(VercelSandbox.extensionMS(age: hour / 2, timeout: limit, limit: limit), 0)
        }
    }
}

final class SandboxTimerTests: XCTestCase {
    func testCapAndReconnect() {
        XCTAssertEqual(SandboxBudget(cap: 0.05, used: 0).seconds(cpus: 2), 90)
        XCTAssertEqual(SandboxBudget(cap: 1, used: 2).seconds(cpus: 2), 0)
        XCTAssertTrue(SandboxProvider.daytona.paused("stopped"))
        XCTAssertTrue(SandboxProvider.e2b.paused("paused"))
        XCTAssertTrue(SandboxProvider.vercel.paused("stopped"))
    }
}
