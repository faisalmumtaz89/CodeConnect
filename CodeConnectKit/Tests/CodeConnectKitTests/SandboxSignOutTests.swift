import XCTest
@testable import CodeConnectKit

/// The sign-out before a delete (minor 96): bounded, said in one line, never in the way of the delete.
final class SandboxSignOutTests: XCTestCase {
    final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var _steps: [String] = []
        var steps: [String] { lock.withLock { _steps } }
        func add(_ step: String) { lock.withLock { _steps.append(step) } }
    }

    struct Provider: SandboxClient {
        let log: Log
        /// What the sign-out command prints, or how long it hangs.
        var output = ""
        var hang = false
        var failure: Error?
        let release = SandboxRelease(version: "0.19.70", image: "image", installer: Data(), versions: Data())
        let box = ActiveSandbox(id: "sbx-1", address: URL(string: "https://8787-sbx-1.example")!, headers: [:],
                                commandURL: URL(string: "https://command.example")!, commandHeaders: [:], timerSeconds: 3600)

        func checkKey() async throws {}
        func make(name: String, sessionID: String, secret: String, size: SandboxSize) async throws -> ActiveSandbox { box }
        func wake(_ id: String) async throws -> ActiveSandbox { log.add("wake \(id)"); return box }
        func pause(_ id: String) async throws {}
        func setTimer(_ box: ActiveSandbox) async throws {}
        func command(_ script: String, in box: ActiveSandbox) async throws -> String {
            log.add("command")
            if let failure { throw failure }
            if hang { try await Task.sleep(for: .seconds(600)) }
            return output
        }
        func startCCD(in box: ActiveSandbox, sessionID: String, secret: String, root: String?) async throws {}
        func list() async throws -> [SandboxListing] { [] }
        func delete(_ id: String) async throws { log.add("delete \(id)") }
    }

    static let signedOut = """
    Successfully logged out from your Anthropic account.
    claude-logout-exit 0
    Successfully logged out
    codex-logout-exit 0
    claude-status: {   "loggedIn": false,   "authMethod": "none" }
    codex-status: Not logged in
    """

    func run(_ provider: Provider, limit: Duration = .seconds(12)) async -> SandboxSignOut.Result {
        await SandboxSignOut.run(client: provider, id: "sbx-1", box: provider.box, limit: limit)
    }

    /// **Both agents out is confirmed.** Must-fail: a reading that confirms on any output says confirmed for the next ones.
    func testBothAgentsSignedOutIsConfirmed() async {
        let result = await run(Provider(log: Log(), output: Self.signedOut))
        XCTAssertEqual(result, .confirmed("Signed out."))
    }

    /// **What could not be confirmed is one line.** Claude's own "didn't confirm", a logout that timed out, and an agent
    /// still signed in are each unconfirmed.
    func testWhatCannotBeConfirmedIsOneLine() async {
        let claude = Self.signedOut.replacingOccurrences(
            of: "Successfully logged out from your Anthropic account.",
            with: "Logged out on this computer, but Anthropic didn't confirm the login was revoked.")
        let timedOut = Self.signedOut.replacingOccurrences(of: "codex-logout-exit 0", with: "codex-logout-exit 124")
        let still = Self.signedOut.replacingOccurrences(of: "codex-status: Not logged in", with: "codex-status: Logged in using ChatGPT")
        for text in [claude, timedOut, still] {
            guard case .unconfirmed(let line) = await run(Provider(log: Log(), output: text)) else { return XCTFail(text) }
            XCTAssertFalse(line.contains("\n"))
            XCTAssertFalse(line.isEmpty)
        }
        guard case .unconfirmed = await run(Provider(log: Log(), failure: SandboxError.invalidResponse)) else {
            return XCTFail("a failed command")
        }
        // No word from the agents is no confirmation: empty output, and logouts that failed with no status to read.
        for text in ["", "claude-logout-exit 1\ncodex-logout-exit 1\nclaude-status: unavailable\ncodex-status: unavailable"] {
            guard case .unconfirmed = await run(Provider(log: Log(), output: text)) else { return XCTFail("\"\(text)\" was confirmed") }
        }
    }

    /// **A command that hangs is bounded.** It answers by the limit, with the command still running.
    func testAHangingCommandIsBounded() async {
        let started = Date()
        let result = await run(Provider(log: Log(), hang: true), limit: .milliseconds(300))
        guard case .unconfirmed = result else { return XCTFail("\(result)") }
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }

    /// **A sandbox that is not awake is woken to sign out.**
    func testASleepingSandboxIsWokenToSignOut() async {
        let log = Log()
        let provider = Provider(log: log, output: Self.signedOut)
        let result = await SandboxSignOut.run(client: provider, id: "sbx-1", box: nil)
        XCTAssertEqual(result, .confirmed("Signed out."))
        XCTAssertEqual(log.steps, ["wake sbx-1", "command"])
    }

    /// **The delete comes after the sign-out, and comes whatever the sign-out came to.** A move out that fails deletes
    /// its sandbox after a sign-out that hangs, one that fails and one that is unconfirmed; the one line is told.
    func testTheDeleteHappensAfterEverySignOut() async throws {
        let record = SandboxRecord(provider: .e2b, id: "sbx-1", size: SandboxSize(), sessionID: "UID1", home: "Mac",
                                   secret: "s3cret", root: "/r")
        for provider in [Provider(log: Log(), output: Self.signedOut),
                         Provider(log: Log(), output: "claude-logout-exit 124"),
                         Provider(log: Log(), failure: SandboxError.invalidResponse)] {
            let told = Told()
            let move = SandboxMove(provider: .e2b, client: provider,
                                   records: SandboxMove.Records(save: { _ in }, remove: { _ in }),
                                   budget: SandboxBudget(cap: 500, used: 0), signedOut: { told.add($0) }) { message in
                guard case .cancelMove = message else { return MoveState(moveID: "m", stage: .unknown) }
                return MoveState(moveID: "m", stage: .cancelled)
            }
            try await move.cancel(moveID: "m", direction: .out, record: record)
            XCTAssertEqual(provider.log.steps, ["wake sbx-1", "command", "delete sbx-1"])
            XCTAssertEqual(told.results.count, 1)
        }
    }

    final class Told: @unchecked Sendable {
        private let lock = NSLock()
        private var _results: [SandboxSignOut.Result] = []
        var results: [SandboxSignOut.Result] { lock.withLock { _results } }
        func add(_ result: SandboxSignOut.Result) { lock.withLock { _results.append(result) } }
    }
}
