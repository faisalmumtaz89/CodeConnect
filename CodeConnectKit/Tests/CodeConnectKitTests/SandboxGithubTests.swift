import XCTest

@testable import CodeConnectKit

/// The GitHub side of a session in a sandbox (minor 99): home reads the pull request and does Create PR, Push and
/// Merge, asked by the device with the sandbox's address and secret and the epoch home lists for the session.
@MainActor
final class SandboxGithubTests: XCTestCase {
    private let uid = "01K8N0AAAAAAAAAAAAAAAAAAAA"
    private let reach = SandboxReach(
        address: URL(string: "https://8787-sbx-1.example")!, headers: ["traffic": "token"], secret: "s3cret")

    // MARK: - The rig

    private func run(_ json: String) throws -> RunGit {
        try JSONDecoder().decode(RunGit.self, from: Data(json.utf8))
    }

    /// The session as its sandbox's own daemon reads it: a branch with a commit and changes, nothing of GitHub.
    private func own(head: String = "bbb") throws -> RunGit {
        try run(
            """
            {"branch":"feature","head_oid":"\(head)","changed":{"files":2,"added":3,"removed":1,"complete":true},
             "ahead":1,"pushed":false,"unmerged":false,"read_at":"2026-12-14T10:00:05Z"}
            """)
    }

    /// The session as its home reads it: the open pull request at `head`.
    private func github(head: String = "aaa", pushed: Bool = false) throws -> RunGit {
        try run(
            """
            {"branch":"feature","head_oid":"zzz","changed":{"files":0,"added":0,"removed":0,"complete":true},
             "ahead":1,"pushed":\(pushed),"unmerged":false,"read_at":"2026-12-14T10:00:00Z","gh":"signed_in",
             "gh_host":"github.com","gh_repo":"o/r","gh_read_at":"2026-12-14T10:00:00Z",
             "pr":{"number":7,"url":"https://github.com/o/r/pull/7","state":"open","base":"main","head_oid":"\(head)"}}
            """)
    }

    /// What home was asked, and how it answers.
    private final class Home {
        var epoch: UInt64? = 5
        var offline = false
        var read: Result<RunGit, Error> = .failure(CancellationError())
        var answer = GitActionResult.pullRequest(number: 7, url: "https://github.com/o/r/pull/7")
        var reads: [(UInt64, String)] = []
        var done: [(UInt64, SandboxGithubAction, String)] = []
    }

    /// A sandbox's model for the session, whose own daemon answers `own`, and its GitHub side asking `home`.
    private func sandbox(_ home: Home, own: RunGit? = nil) throws -> AppModel {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(sandboxSession: uid, cache: EventCache(root: root))
        model.connection.simulateConnectedForTesting()
        model.connection.simulateCapabilitiesForTesting(
            Capabilities(canApproveReliably: true, sendText: true, extra: ["changes": .bool(true)]), minor: 100)
        let reach = reach
        let uid = uid
        model.connection.sendStub = { [unowned model] frame in
            guard case .getRunGit = frame, let own else { return }
            model.connection.injectForTesting(.runGit(RunGitReply(sessionID: uid, git: own, note: nil)))
        }
        let summary = try JSONDecoder().decode(
            SessionSummary.self,
            from: Data(
                """
                {"session_uid":"\(uid)","session_id":"\(uid)","cwd":"/work/app","lifecycle":"live","link":"attached",
                 "last_seq":0,"created_at":"2026-12-14T10:00:00Z","updated_at":"2026-12-14T10:00:00Z","agent":"claude",
                 "git_branch":"feature"}
                """.utf8))
        model.connection.injectForTesting(.sessions([summary]))
        model.sandboxGithub = SandboxGithub(
            reach: { _ in reach },
            epoch: { home.epoch },
            read: { epoch, reach in
                home.reads.append((epoch, reach.secret))
                return RunGitReply(sessionID: uid, git: try home.read.get(), note: nil)
            },
            act: { epoch, reach, action, requestID in
                home.done.append((epoch, action, reach.secret))
                return home.answer
            },
            home: { ("lumen5090", home.offline) })
        return model
    }

    private func until(_ done: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<500 where !done() { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(done(), file: file, line: line)
    }

    // MARK: - The wire

    func testAPlaceNamesItsEpochAndAnOlderHomeNamesNone() throws {
        let place = { (json: String) throws -> SessionPlace in try JSONDecoder().decode(SessionPlace.self, from: Data(json.utf8)) }
        XCTAssertEqual(try place(#"{"at":"E2B","here":false,"epoch":5}"#).epoch, 5)
        XCTAssertNil(try place(#"{"at":"E2B","here":false}"#).epoch)
    }

    func testHomeIsAskedForAReadAndForEachActionAsItsWireTakesThem() throws {
        func frame(_ requestID: String?, _ action: SandboxGithubAction?) throws -> [String: Any] {
            let message = ClientMessage.sandboxGithub(
                sessionUID: uid, epoch: 5, address: reach.address, headers: reach.headers, secret: reach.secret,
                requestID: requestID, action: action)
            return try JSONSerialization.jsonObject(with: JSONEncoder().encode(message)) as! [String: Any]
        }
        let read = try frame(nil, nil)
        XCTAssertEqual(read["type"] as? String, "sandbox_github")
        XCTAssertEqual(read["session_uid"] as? String, uid)
        XCTAssertEqual(read["epoch"] as? Int, 5)
        XCTAssertEqual(read["address"] as? String, "https://8787-sbx-1.example")
        XCTAssertEqual(read["headers"] as? [String: String], ["traffic": "token"])
        XCTAssertEqual(read["secret"] as? String, "s3cret")
        XCTAssertNil(read["request_id"])
        XCTAssertNil(read["action"])
        XCTAssertEqual(try frame("r1", .createPullRequest)["action"] as? [String: String], ["kind": "create_pr"])
        let push = try frame("r2", .push(number: 7, headOID: "aaa"))
        XCTAssertEqual(push["request_id"] as? String, "r2")
        XCTAssertEqual(push["action"] as? [String: AnyHashable], ["kind": "push", "number": 7, "head_oid": "aaa"])
        let merge = try frame("r3", .merge(number: 7, method: .squash, headOID: "aaa"))
        XCTAssertEqual(
            merge["action"] as? [String: AnyHashable],
            ["kind": "merge", "number": 7, "method": "squash", "head_oid": "aaa"])
    }

    // MARK: - What the panel reads

    /// The pull request, its checks and gh's state are home's; the branch, the head and the changes stay the sandbox's
    /// own, live; and with home away the last read of GitHub stays.
    func testTheGithubSideIsHomesAndStaysWhenHomeIsAway() async throws {
        let home = Home()
        home.read = .success(try github())
        let model = try sandbox(home, own: try own())
        model.loadRunGit(key: uid)
        await until { model.runGit(for: uid)?.git?.pullRequest != nil }
        let git = try XCTUnwrap(model.runGit(for: uid)?.git)
        XCTAssertEqual(git.pullRequest?.number, 7)
        XCTAssertEqual(git.gh, .signedIn)
        XCTAssertEqual(git.ghRepo, "o/r")
        XCTAssertEqual(git.headOID, "bbb", "the sandbox's own head")
        XCTAssertEqual(git.changed.files, 2, "the sandbox's own changes")
        XCTAssertEqual(home.reads.map(\.0), [5])
        XCTAssertEqual(home.reads.map(\.1), ["s3cret"])

        home.offline = true
        home.read = .failure(ConnectionError.notConnected)
        model.loadRunGit(key: uid)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(model.runGit(for: uid)?.git?.pullRequest?.number, 7, "the last read stays")
        XCTAssertEqual(model.runGit(for: uid)?.git?.ghReadAt, "2026-12-14T10:00:00Z", "with its age")
        XCTAssertEqual(model.githubHome?.offline, true)
        XCTAssertEqual(model.githubHome?.name, "lumen5090")
    }

    func testHomeIsNotAskedWithoutAnEpoch() async throws {
        let home = Home()
        home.epoch = nil
        home.read = .success(try github())
        let model = try sandbox(home, own: try own())
        model.loadRunGit(key: uid)
        await until { model.runGit(for: uid)?.git != nil }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(home.reads.isEmpty)
        XCTAssertNil(model.runGit(for: uid)?.git?.pullRequest)
        XCTAssertNil(model.githubHome)
        XCTAssertFalse(model.opensPullRequests)
        XCTAssertFalse(model.pushesToPullRequests)
    }

    func testASessionOnAComputerHasNoGithubHome() {
        let model = AppModel(cache: EventCache(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)))
        XCTAssertNil(model.githubHome)
        XCTAssertFalse(model.pushesToPullRequests)
    }

    // MARK: - What the panel does

    func testCreatePrPushAndMergeAreDoneByHomeWithTheEpoch() async throws {
        let home = Home()
        let model = try sandbox(home, own: try own())
        XCTAssertTrue(model.opensPullRequests)
        XCTAssertTrue(model.mergesPullRequests)
        XCTAssertTrue(model.pushesToPullRequests)
        var sent: [ClientMessage] = []
        model.connection.sendStub = { sent.append($0) }

        model.createPullRequest(key: uid)
        await until { home.done.count == 1 }
        XCTAssertEqual(home.done[0].0, 5)
        XCTAssertEqual(home.done[0].1, .createPullRequest)
        XCTAssertEqual(home.done[0].2, "s3cret")

        model.pushPullRequest(key: uid, number: 7, headOID: "aaa")
        await until { home.done.count == 2 }
        XCTAssertEqual(home.done[1].1, .push(number: 7, headOID: "aaa"))

        model.mergePullRequest(key: uid, number: 7, method: .squash, headOID: "aaa")
        await until { home.done.count == 3 }
        XCTAssertEqual(home.done[2].1, .merge(number: 7, method: .squash, headOID: "aaa"))
        let actedOnTheSandbox = sent.contains {
            switch $0 {
            case .createPullRequest, .mergePullRequest, .sandboxGithub: true
            default: false
            }
        }
        XCTAssertFalse(actedOnTheSandbox, "its own daemon is asked for no pull request")
    }

    func testAPushHomeRefusedIsSaidInTheAppsWordsAndPassesOnceThePullRequestHasTheHead() async throws {
        let home = Home()
        home.answer = .refused(code: "head_moved", detail: nil)
        let model = try sandbox(home, own: try own())
        model.pushPullRequest(key: uid, number: 7, headOID: "aaa")
        await until { if case .refused = model.gitActionState(for: uid) { true } else { false } }
        XCTAssertEqual(
            model.gitActionState(for: uid),
            .refused("The pull request changed since the panel showed it, so nothing was pushed.", step: .push))

        home.read = .success(try github(head: "bbb", pushed: true))
        model.loadRunGit(key: uid)
        await until { model.gitActionState(for: uid) == .idle }
    }

    func testAnActionThatCouldNotReachTheSandboxSaysSoInItsWords() async throws {
        let home = Home()
        let model = try sandbox(home, own: try own())
        model.sandboxGithub = SandboxGithub(
            reach: { _ in throw SandboxMove.Failure.refused(SandboxGithubWords.noRecord) }, epoch: { 5 },
            read: { _, _ in throw CancellationError() }, act: { _, _, _, _ in throw CancellationError() },
            home: { ("lumen5090", false) })
        model.createPullRequest(key: uid)
        await until { model.gitActionState(for: uid) != .working }
        XCTAssertEqual(
            model.gitActionState(for: uid), .refused(SandboxGithubWords.noRecord, step: .pullRequest))
    }

    // MARK: - Reaching the sandbox

    private struct Provider: SandboxClient {
        let state: String
        let log: Log
        let release = SandboxRelease(version: "0.19.70", image: "image", installer: Data(), versions: Data())

        final class Log: @unchecked Sendable {
            var woken = 0
        }

        func checkKey() async throws {}
        func make(name: String, sessionID: String, secret: String, size: SandboxSize) async throws -> ActiveSandbox { fatalError() }
        func wake(_ id: String) async throws -> ActiveSandbox {
            log.woken += 1
            return ActiveSandbox(
                id: id, address: URL(string: "https://8787-sbx-1.example")!, headers: ["traffic": "token"],
                commandURL: URL(string: "https://command.example")!, commandHeaders: [:], timerSeconds: 3600)
        }
        func pause(_ id: String) async throws {}
        func setTimer(_ box: ActiveSandbox) async throws {}
        func command(_ script: String, in box: ActiveSandbox) async throws -> String { "" }
        func startCCD(in box: ActiveSandbox, sessionID: String, secret: String, root: String?) async throws {}
        func list() async throws -> [SandboxListing] { [SandboxListing(id: "sbx-1", name: "cc-\(state)", state: state)] }
        func delete(_ id: String) async throws {}
    }

    private var record: SandboxRecord {
        SandboxRecord(provider: .e2b, id: "sbx-1", size: SandboxSize(), sessionID: uid, home: "lumen5090", secret: "s3cret")
    }

    /// A read never wakes a paused sandbox; an action does.
    func testAReadLeavesAPausedSandboxAsleepAndAnActionWakesIt() async throws {
        let log = Provider.Log()
        let paused = Provider(state: "paused", log: log)
        let read = try await SandboxGithub.reach(record, through: paused, wake: false)
        XCTAssertNil(read)
        XCTAssertEqual(log.woken, 0)
        let acted = try await SandboxGithub.reach(record, through: paused, wake: true)
        XCTAssertEqual(acted?.secret, "s3cret")
        XCTAssertEqual(acted?.address.absoluteString, "https://8787-sbx-1.example")
        XCTAssertEqual(acted?.headers, ["traffic": "token"])
        XCTAssertEqual(log.woken, 1)
        let running = try await SandboxGithub.reach(record, through: Provider(state: "running", log: log), wake: false)
        XCTAssertEqual(running?.secret, "s3cret")
    }

    // MARK: - From home's listing to its connection

    /// The epoch is the one home lists for the session, and the request goes to home's connection.
    func testTheEpochComesFromHomesListingAndTheRequestGoesToHome() async throws {
        let pairing = PairingStore(ephemeral: true)
        pairing.save(DaemonEndpoint(host: "studio.tail1234.ts.net", port: 8787, credential: .token("t"), useTLS: false))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("github-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let machines = Machines(
            pairing: pairing, cache: EventCache(root: root),
            settings: AppSettings(defaults: UserDefaults(suiteName: UUID().uuidString)!))
        addTeardownBlock { for model in machines.models + machines.sandboxes { model.leave() } }
        let home = machines.models[0]
        home.connection.simulateConnectedForTesting()
        let summary = try JSONDecoder().decode(
            SessionSummary.self,
            from: Data(
                """
                {"session_uid":"\(uid)","session_id":"\(uid)","cwd":"/work/app","lifecycle":"live","link":"attached",
                 "last_seq":0,"created_at":"2026-12-14T10:00:00Z","updated_at":"2026-12-14T10:00:00Z","agent":"claude",
                 "place":{"at":"E2B","here":false,"epoch":5}}
                """.utf8))
        home.connection.injectForTesting(.sessions([summary]))
        let held = try XCTUnwrap(machines.holdSandbox(session: uid))
        let wired = try XCTUnwrap(held.sandboxGithub)
        XCTAssertEqual(wired.epoch(), 5)
        XCTAssertTrue(wired.available)

        var asked: [ClientMessage] = []
        let answer = try github()
        home.connection.sendStub = { frame in
            asked.append(frame)
            home.connection.injectForTesting(.runGit(RunGitReply(sessionID: self.uid, git: answer, note: nil)))
        }
        let stubbed = SandboxGithub(
            reach: { _ in self.reach }, epoch: wired.epoch, read: wired.read, act: wired.act, home: wired.home)
        let read = try await stubbed.repository()
        XCTAssertEqual(read?.pullRequest?.number, 7)
        guard case .sandboxGithub(let session, let epoch, let address, _, let secret, let requestID, let action)? = asked.first
        else { return XCTFail("home was not asked: \(asked)") }
        XCTAssertEqual([session, address.absoluteString, secret], [uid, "https://8787-sbx-1.example", "s3cret"])
        XCTAssertEqual(epoch, 5)
        XCTAssertNil(requestID)
        XCTAssertNil(action)
    }
}
