import XCTest

@testable import CodeConnectKit

/// Which tools' arguments are command lines, which fade at their end, and which
/// are paths or queries, which fade at their start so the file stays in view.
final class CommandToolTests: XCTestCase {

    func testOnlyShellToolsAreCommands() {
        for tool in ["Bash", "BashOutput", "command"] {
            XCTAssertTrue(isCommandTool(tool), tool)
        }
        for tool in ["Read", "Edit", "Write", "Grep", "Glob", "file change", "mcp__server__tool", "bash", ""] {
            XCTAssertFalse(isCommandTool(tool), tool)
        }
    }
}
