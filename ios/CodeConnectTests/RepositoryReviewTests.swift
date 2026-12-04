import XCTest

@testable import CodeConnectKit

@MainActor
final class RepositoryReviewTests: XCTestCase {
    @MainActor private final class Peer {
        let model: AppModel
        var gitReads = 0
        var diffReads = 0
        var onDiff: (() throws -> Void)?

        init() {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            model = AppModel(cache: EventCache(root: root))
            model.connection.simulateConnectedForTesting()
            model.connection.simulateCapabilitiesForTesting(
                Capabilities(canApproveReliably: true, sendText: true, extra: ["changes": .bool(true)]), minor: 78)
            model.connection.sendStub = { [weak self] frame in
                guard let self else { return }
                switch frame {
                case .getRunGit: gitReads += 1
                case .getDiff:
                    diffReads += 1
                    try onDiff?()
                default: break
                }
            }
        }

        func list(_ branch: String) throws {
            let summary = try JSONDecoder().decode(SessionSummary.self, from: Data("""
                {"session_id":"run","session_uid":"run","cwd":"/test","lifecycle":"live","link":"attached","last_seq":0,
                 "created_at":"2026-12-01T00:00:00Z","updated_at":"2026-12-01T00:00:00Z","git_branch":"\(branch)"}
                """.utf8))
            model.connection.injectForTesting(.sessions([summary]))
        }

        func git(_ branch: String, head: String, mergeBase: String? = nil) throws {
            let base = mergeBase.map { """
                ,"base":{"name":"main","remote":"origin","ref":"refs/remotes/origin/main"},
                 "from_base":{"merge_base":"\($0)","changed":{"files":1,"added":1,"removed":0,"complete":true}}
                """ } ?? ""
            let git = try JSONDecoder().decode(RunGit.self, from: Data("""
                {"branch":"\(branch)","head_oid":"\(head)","changed":{"files":1,"added":1,"removed":0,"complete":true},
                 "pushed":false,"unmerged":false,"read_at":"2026-12-01T00:00:0\(gitReads)Z"\(base)}
                """.utf8))
            model.connection.injectForTesting(.runGit(RunGitReply(sessionID: "run", git: git, note: nil)))
        }

        func patch(_ text: String) {
            model.connection.injectForTesting(.diff(SessionDiff(
                sessionID: "run", unified: text, truncated: false, capturedAt: "2026-12-01T00:00:00Z", note: nil)))
        }

        var displayed: String? {
            guard case .loaded(let raw, _, _) = model.displayedDiff(for: "run") else { return nil }
            return raw.unified
        }
    }

    private func until(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Expected review or wire state was not reached", file: file, line: line)
                throw CancellationError()
            }
            await Task.yield()
        }
    }

    func testSwitchBeforeAndAfterTheFirstPatchAndBackToTheSameName() async throws {
        for (initial, deliverFirst, branches) in [
            ("A", true, ["B"]), ("A", false, ["B"]), ("A", false, ["B", "A"]),
            ("caf\u{e9}", true, ["cafe\u{301}"]),
        ] {
            let peer = Peer()
            try peer.list(initial)
            peer.model.loadChanges(key: "run")
            try await until { peer.gitReads == 1 }
            try peer.git(initial, head: "first")
            try await until { peer.diffReads == 1 }
            if deliverFirst {
                peer.patch("first A")
                try await until { peer.displayed == "first A" }
            }
            for (index, branch) in branches.enumerated() {
                try peer.list(branch)
                XCTAssertNil(peer.displayed)
                XCTAssertNil(peer.model.runGit(for: "run"))
                peer.model.loadChanges(key: "run")
                try await until { peer.gitReads == index + 2 }
                try peer.git(branch, head: "head-\(index)")
                try await until { peer.model.runGit(for: "run")?.git?.headOID == "head-\(index)" }
            }
            if !deliverFirst { peer.patch("first A") }
            try await until { peer.diffReads == 2 }
            XCTAssertNil(peer.displayed)
            peer.patch("latest")
            try await until { peer.displayed == "latest" }
            XCTAssertEqual(peer.model.runGit(for: "run")?.git?.branch, branches.last)
            XCTAssertEqual(peer.diffReads, 2)
        }
    }

    func testLateGitAndRevisionChangeDoNotResurrectTheOldReview() async throws {
        let peer = Peer()
        try peer.list("A")
        peer.model.loadChanges(key: "run")
        try await until { peer.gitReads == 1 }
        try peer.list("B")
        peer.model.loadChanges(key: "run")
        try peer.git("A", head: "old")
        try await until { peer.gitReads == 2 }
        XCTAssertNil(peer.model.runGit(for: "run"))
        XCTAssertEqual(peer.diffReads, 1)
        try peer.git("B", head: "b1")
        peer.patch("late A")
        try await until { peer.diffReads == 2 }
        XCTAssertNil(peer.displayed)
        peer.patch("B1")
        try await until { peer.displayed == "B1" }

        peer.model.loadChanges(key: "run")
        try await until { peer.gitReads == 3 }
        try peer.git("B", head: "b1")
        try await until { peer.diffReads == 3 && peer.model.runGit(for: "run")?.git?.readAt == "2026-12-01T00:00:03Z" }
        XCTAssertEqual(peer.displayed, "B1")
        peer.model.loadChanges(key: "run")
        try await until { peer.gitReads == 4 }
        try peer.git("B", head: "b2")
        try await until { peer.model.runGit(for: "run")?.git?.headOID == "b2" }
        XCTAssertNil(peer.displayed)
        peer.onDiff = { throw ConnectionError.transport("diff unavailable") }
        peer.patch("obsolete B1 refresh")
        try await until { peer.model.diffState(for: "run").failedOnTheLink }
        XCTAssertNil(peer.displayed)
        peer.onDiff = nil
        peer.model.loadDiff(key: "run", force: true)
        try await until { peer.diffReads == 5 }
        peer.patch("B2")
        try await until { peer.displayed == "B2" }
    }

    func testDiffWithoutRepositoryMetadataCanRecoverFromASupersededFailureAndCancel() async throws {
        let peer = Peer()
        try peer.list("A")
        peer.onDiff = {
            peer.onDiff = nil
            try peer.list("B")
            peer.model.loadDiff(key: "run")
            throw ConnectionError.transport("could not send the first read")
        }
        peer.model.loadDiff(key: "run")
        try await until { peer.diffReads == 2 }
        XCTAssertNil(peer.displayed)
        peer.model.clearDiff(key: "run")
        peer.model.loadDiff(key: "run", force: true)
        peer.patch("cancelled")
        try await until { peer.diffReads == 3 }
        XCTAssertNil(peer.displayed)
        peer.patch("retried")
        try await until { peer.displayed == "retried" }
        XCTAssertEqual(peer.gitReads, 0)
    }

    func testChangedMergeBaseDiscardsAPatchEvenWithTheSameBranchAndHead() async throws {
        let peer = Peer()
        try peer.list("work")
        peer.model.loadChanges(key: "run")
        try await until { peer.gitReads == 1 && peer.diffReads == 1 }
        try peer.git("work", head: "head", mergeBase: "base-1")
        try await until { peer.model.diffIsFromBase(key: "run") }
        peer.patch("from HEAD")
        try await until { peer.diffReads == 2 }
        peer.model.loadChanges(key: "run")
        try await until { peer.gitReads == 2 }
        try peer.git("work", head: "head", mergeBase: "base-2")
        try await until { peer.model.runGit(for: "run")?.git?.fromBase?.mergeBase == "base-2" }
        peer.patch("from base-1")
        try await until { peer.diffReads == 3 }
        XCTAssertNil(peer.displayed)
        peer.patch("from base-2")
        try await until { peer.displayed == "from base-2" }
    }
}
