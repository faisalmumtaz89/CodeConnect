import XCTest

@testable import CodeConnectKit

@MainActor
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

@MainActor
final class RepositoryReviewTests: XCTestCase {
    @MainActor private final class Peer {
        let model: AppModel
        var gitReads = 0
        var diffReads = 0
        var conflictReads = 0
        var fileReads: [String] = []
        var filePaths: [String] = []
        var onDiff: (() throws -> Void)?

        init() {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            model = AppModel(cache: EventCache(root: root))
            model.connection.simulateConnectedForTesting()
            model.connection.simulateCapabilitiesForTesting(
                Capabilities(canApproveReliably: true, sendText: true, extra: ["changes": .bool(true), "conflicts": .bool(true)]), minor: 78)
            model.connection.sendStub = { [weak self] frame in
                guard let self else { return }
                switch frame {
                case .getRunGit: gitReads += 1
                case .getConflicts: conflictReads += 1
                case .getConflict(let session, let path, let head, let base):
                    XCTAssertEqual(session, "run")
                    XCTAssertEqual(head, "head")
                    fileReads.append(base)
                    filePaths.append(path)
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

        func repository(_ ref: String, ahead: Int = 1, panel: Bool = true) async throws {
            let git = try JSONDecoder().decode(RunGit.self, from: Data("""
                {"branch":"work","head_oid":"head","base":{"name":"base","remote":"origin","ref":"\(ref)"},"ahead":\(ahead),
                 "changed":{"files":0,"added":0,"removed":0,"complete":true},"pushed":false,"unmerged":false,"read_at":"now"}
                """.utf8))
            let count = gitReads
            if panel { model.loadRunGit(key: "run") }
            let task = Task { await model.readRunGit(key: "run") }
            try await until { self.gitReads == count + 1 }
            model.connection.injectForTesting(.runGit(RunGitReply(sessionID: "run", git: git, note: nil)))
            let received = await task.value
            XCTAssertEqual(received, git)
        }

        func compared(_ ref: String, oid: String, path: String = "shared.txt", clean: Bool = false) throws {
            let files = clean ? "[]" : "[\"\(path)\"]"
            let result = try JSONDecoder().decode(RunConflicts.self, from: Data("""
                {"base":{"name":"base","remote":"origin","ref":"\(ref)"},"base_oid":"\(oid)","head_oid":"head",
                 "clean":\(clean),"files":\(files),"files_complete":true,"read_at":"now"}
                """.utf8))
            model.connection.injectForTesting(.conflicts(ConflictsReply(sessionID: "run", conflicts: result, note: nil)))
        }

        func hunk(_ text: String, path: String = "shared.txt") {
            model.connection.injectForTesting(.conflict(ConflictReply(
                sessionID: "run", path: path, hunks: [ConflictHunk(ours: text, theirs: "base")],
                hunksComplete: true, note: nil)))
        }

        func timeOutConflict(path: String?) async throws {
            let connection = model.connection
            connection.requestTimeoutForTesting = .zero
            defer { connection.requestTimeoutForTesting = nil }
            do {
                if let path {
                    _ = try await connection.conflict(session: "run", path: path, headOID: "head", baseOID: "a")
                } else {
                    _ = try await connection.conflicts(session: "run")
                }
                XCTFail("Expected an unanswered request")
            } catch ConnectionError.sentButUnanswered {}
        }

        var displayed: String? {
            guard case .loaded(let raw, _, _) = model.displayedDiff(for: "run") else { return nil }
            return raw.unified
        }
    }

    func testConflictListFollowsLatestCheckoutAfterHeldReadAndReturnToA() async throws {
        let peer = Peer()
        try peer.list("work")
        try await peer.repository("A")
        try await until { peer.conflictReads == 1 }
        try peer.list("B")
        try peer.list("work")
        try await peer.repository("A")
        try peer.compared("A", oid: "old")
        try await until { peer.conflictReads == 2 }
        XCTAssertNil(peer.model.conflicts(for: "run"))
        try peer.compared("A", oid: "fresh")
        try await until { peer.model.conflicts(for: "run")?.baseOID == "fresh" }
        try await peer.repository("B")
        try await until { peer.conflictReads == 3 }
        XCTAssertNil(peer.model.conflicts(for: "run"))
        try peer.compared("B", oid: "clean", clean: true)
        try await until { peer.model.conflicts(for: "run")?.clean == true }
        try await peer.repository("B")
        XCTAssertEqual(peer.conflictReads, 3)
        XCTAssertEqual(peer.fileReads, [])
        try await peer.repository("B", ahead: 0)
        XCTAssertNil(peer.model.conflicts(for: "run"))
        try await peer.repository("C", panel: false)
        XCTAssertEqual(peer.conflictReads, 3)
    }

    func testSamePathRejectsLateHunksAndKeepsTheCurrentResult() async throws {
        let peer = Peer()
        try peer.list("work")
        let first = "refs/heads/caf\u{e9}"
        let second = "refs/heads/cafe\u{301}"
        let oldPath = "caf\u{e9}.txt"
        let newPath = "cafe\u{301}.txt"
        try await peer.repository(first)
        try await until { peer.conflictReads == 1 }
        try peer.compared(first, oid: "a", path: oldPath)
        try await until { peer.model.conflicts(for: "run") != nil }
        peer.model.loadConflict(key: "run", path: oldPath)
        try await until { peer.fileReads == ["a"] }
        try await peer.repository(second)
        try await until { peer.conflictReads == 2 }
        try peer.compared(second, oid: "b", path: newPath)
        try await until { peer.model.conflicts(for: "run")?.baseOID == "b" }
        peer.model.loadConflict(key: "run", path: newPath)
        peer.hunk("old", path: oldPath)
        try await until { peer.fileReads == ["a", "b"] }
        XCTAssertEqual(peer.filePaths.map { Array($0.utf8) }, [oldPath, newPath].map { Array($0.utf8) })
        XCTAssertNil(peer.model.conflict(for: "run", path: newPath))
        peer.hunk("new", path: newPath)
        try await until { peer.model.conflict(for: "run", path: newPath)?.hunks?.first?.ours == "new" }
        try await peer.repository(second)
        XCTAssertEqual(peer.model.conflict(for: "run", path: newPath)?.hunks?.first?.ours, "new")
        XCTAssertEqual(peer.conflictReads, 2)
        try peer.list("away")
        XCTAssertNil(peer.model.conflicts(for: "run"))
        XCTAssertNil(peer.model.conflict(for: "run", path: newPath))
    }

    func testTimedOutConflictReadsReleaseOnlyTheLatestComparison() async throws {
        for path in [nil, "shared.txt"] {
            let peer = Peer()
            var draining = false
            peer.model.connection.onConflictDrainForTesting = { draining = true }
            try peer.list("work")
            try await peer.repository("A", panel: false)
            try await peer.timeOutConflict(path: path)
            for (index, ref) in ["B", "C"].enumerated() {
                try await peer.repository(ref)
                if let path {
                    try await until { peer.conflictReads == index + 1 }
                    try peer.compared(ref, oid: ref)
                    try await until { peer.model.conflicts(for: "run")?.baseOID == ref }
                    peer.model.loadConflict(key: "run", path: path)
                }
                if index == 0 { try await until { draining } }
            }
            if let path {
                XCTAssertEqual(peer.fileReads, ["a"])
                peer.hunk("late A")
                try await until { peer.fileReads == ["a", "C"] }
                XCTAssertNil(peer.model.conflict(for: "run", path: path))
                peer.hunk("current C")
                try await until { peer.model.conflict(for: "run", path: path)?.hunks?.first?.ours == "current C" }
            } else {
                XCTAssertEqual(peer.conflictReads, 1)
                try peer.compared("A", oid: "a")
                try await until { peer.conflictReads == 2 }
                XCTAssertNil(peer.model.conflicts(for: "run"))
                try peer.compared("C", oid: "C")
                try await until { peer.model.conflicts(for: "run")?.baseOID == "C" }
            }
        }
    }

    func testDisconnectReleasesBothTimedOutConflictSlots() async throws {
        for path in [nil, "shared.txt"] {
            let peer = Peer()
            let connection = peer.model.connection
            try await peer.timeOutConflict(path: path)
            var draining = false
            var disconnected = false
            connection.onConflictDrainForTesting = { draining = true }
            let wait = Task {
                do {
                    try await connection.drainConflictReply(session: "run", path: path)
                    XCTFail("A closed socket cannot deliver the old reply")
                } catch ConnectionError.sentButUnanswered {
                    disconnected = true
                }
            }
            try await until { draining }
            connection.simulateDisconnectForTesting()
            try await until { disconnected }
            try await wait.value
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
        peer.model.loadDiff(key: "run")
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
        peer.model.loadDiff(key: "run")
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
