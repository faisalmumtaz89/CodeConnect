import XCTest

@testable import CodeConnectKit

/// **A new worktree's name** (screen 34): the default, "session", and a name typed under "New Branch", each made the
/// next free one the repository doesn't already have.
final class StartWorktreeNameTests: XCTestCase {
    func testBranchProposalReportsTheRuleForTheGeneratedBranch() {
        for agent in StartAgent.allCases {
            let invalid = StartPlace.newBranchProposal("release.lock", for: agent, in: nil)
            XCTAssertNil(invalid.branch)
            XCTAssertEqual(invalid.problem, "A branch name part can’t end with .lock.")
            let valid = StartPlace.newBranchProposal("release-rc", for: agent, in: nil)
            XCTAssertEqual(valid.branch, agent == .claude ? "worktree-release-rc" : "release-rc")
            XCTAssertNil(valid.problem)
        }
        for name in ["HEAD", "-rc", ".hidden", "topic/.rc", "topic.lock/rc"] {
            XCTAssertNotNil(StartPlace.newBranchProposal(name, for: .codex, in: nil).problem, name)
            XCTAssertEqual(
                StartPlace.newBranchProposal(name, for: .claude, in: nil).branch,
                "worktree-" + name.replacingOccurrences(of: "/", with: "+"))
        }
        for name in ["v1..2", "release.", "a//b", "a/../b", "", String(repeating: "x", count: 65)] {
            for agent in [StartAgent.claude, .codex] {
                XCTAssertNotNil(StartPlace.newBranchProposal(name, for: agent, in: nil).problem, name)
            }
        }
        for name in ["v1.2", "topic./rc", "release.LOCK", "topic/-rc", "head"] {
            XCTAssertEqual(StartPlace.newBranchProposal(name, for: .codex, in: nil).branch, name)
        }
        let unselected = StartPlace.newBranchProposal("release-rc", for: nil, in: nil)
        XCTAssertNil(unselected.branch)
        XCTAssertNil(unselected.problem)
    }

    func testBranchProposalChecksTheNextFreeName() {
        let longest = String(repeating: "x", count: 64)
        let git = StartGit(
            worktrees: [
                StartWorktree(path: "/w", branch: "main", dirty: false, missing: false),
                StartWorktree(path: "/w/.claude/worktrees/release.lock", branch: "other", dirty: false, missing: false),
            ],
            branches: [longest], branchesTruncated: false)
        XCTAssertEqual(StartPlace.newBranchProposal("release.lock", for: .codex, in: git).branch, "release.lock-2")
        XCTAssertEqual(StartPlace.newBranchProposal("release.lock", for: .claude, in: git).branch, "worktree-release.lock-2")
        XCTAssertNotNil(StartPlace.newBranchProposal(longest, for: .codex, in: git).problem)
        XCTAssertEqual(StartPlace.newBranchProposal(longest, for: .codex, in: nil).branch, longest)
    }

    /// A name typed under "New Branch" that the repository has is shown as the computer will make it: the next free
    /// one, by the same rule (its folder writes each "/" as "+", as Claude Code's branch does).
    func testATypedNameThatIsTakenIsTheNextFreeOne() {
        let git = StartGit(
            worktrees: [
                StartWorktree(path: "/w/app", branch: "main", dirty: false, missing: false),
                StartWorktree(path: "/w/app/.claude/worktrees/fix+ui", branch: "other", dirty: false, missing: false),
            ],
            branches: ["worktree-fix+login", "fix/login"], branchesTruncated: false)
        XCTAssertEqual(StartPlace.free("fix/login", for: .claude, in: git), "fix/login-2")
        XCTAssertEqual(StartPlace.free("fix/login", for: .codex, in: git), "fix/login-2")
        XCTAssertEqual(StartPlace.free("fix/ui", for: .codex, in: git), "fix/ui-2")
        XCTAssertEqual(StartPlace.free("fix/new", for: .claude, in: git), "fix/new")
    }

    /// As the computer counts them: a branch whose path the name's branch would be a folder of (`fix` beside
    /// `fix/login`), and only the folders new worktrees go in (`.claude/worktrees/` under the main checkout), not the
    /// main checkout's own or a worktree made elsewhere.
    func testTheNameIsTakenAsTheComputerCountsIt() {
        let git = StartGit(
            worktrees: [
                StartWorktree(path: "/w/widget", branch: "main", dirty: false, missing: false),
                StartWorktree(path: "/w/fix", branch: "elsewhere", dirty: false, missing: false),
            ],
            branches: ["fix/login"], branchesTruncated: false)
        XCTAssertEqual(StartPlace.free("fix", for: .codex, in: git), "fix-2")
        XCTAssertEqual(StartPlace.free("widget", for: .codex, in: git), "widget")
        XCTAssertEqual(StartPlace.free("fix", for: .claude, in: git), "fix")
    }

    /// The default name, "session", that the repository has (a branch the new one would be, or a worktree's folder)
    /// gets "-2", then "-3".
    func testTheDefaultNameTakenGetsTheNextNumber() {
        let claude = StartGit(
            worktrees: [
                StartWorktree(path: "/w/app", branch: "main", dirty: false, missing: false),
                StartWorktree(
                    path: "/w/app/.claude/worktrees/session-2", branch: "elsewhere", dirty: false, missing: false),
            ],
            branches: ["worktree-session"], branchesTruncated: false)
        // Claude Code's branch is worktree-<name>: the first is taken as a branch, the second as a folder.
        XCTAssertEqual(StartPlace.free("session", for: .claude, in: claude), "session-3")
        // Codex's branch is the name itself, which no branch is here; the -2 folder doesn't stand in the way of -1.
        XCTAssertEqual(StartPlace.free("session", for: .codex, in: claude), "session")
        let codex = StartGit(
            worktrees: [StartWorktree(path: "/w/app", branch: "session", dirty: false, missing: false)],
            branches: ["session-2"], branchesTruncated: false)
        XCTAssertEqual(StartPlace.free("session", for: .codex, in: codex), "session-3")
        XCTAssertEqual(StartPlace.free("session", for: .antigravity, in: codex), "session-3")
        XCTAssertEqual(StartPlace.free("session", for: .claude, in: codex), "session")
        let empty = StartGit(worktrees: [], branches: [], branchesTruncated: false)
        XCTAssertEqual(StartPlace.free("session", for: .codex, in: empty), "session")
    }
}
