import XCTest

@testable import CodeConnectKit

@MainActor
final class GitHubAccountTests: XCTestCase {
    private func frame(_ body: String) throws -> ServerMessage {
        try JSONDecoder().decode(ServerMessage.self, from: Data(body.utf8))
    }

    private func connected(minor: UInt32 = 90, advertising: Bool = true) -> DaemonConnection {
        let connection = DaemonConnection()
        connection.simulateCapabilitiesForTesting(
            Capabilities(extra: advertising ? ["github_account": .bool(true)] : [:]), minor: minor)
        connection.simulateConnectedForTesting()
        return connection
    }

    func testTheRequestIsSentAsTheComputerReadsIt() throws {
        let data = try JSONEncoder().encode(ClientMessage.getGitHubAccount(requestID: "r1"))
        let sent = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: String])
        XCTAssertEqual(sent, ["type": "get_github_account", "request_id": "r1"])
    }

    /// Each state the computer names, and the ones it should not send, read as a state of this build.
    func testTheAnswerIsReadByItsState() throws {
        func account(_ fields: String) throws -> GitHubAccount? {
            let message = try frame(#"{"type":"github_account","request_id":"r1",\#(fields)}"#)
            guard case .githubAccount("r1", let account) = message else { return nil }
            return account
        }
        XCTAssertEqual(try account(#""gh":"signed_in","login":"octocat""#), .signedIn(login: "octocat"))
        XCTAssertEqual(try account(#""gh":"signed_out""#), .signedOut)
        XCTAssertEqual(try account(#""gh":"missing""#), .missing)
        XCTAssertEqual(try account(#""gh":"unknown""#), .unknown)
        XCTAssertEqual(try account(#""gh":"signed_in""#), .unknown, "signed in as nobody is not an answer")
        XCTAssertEqual(try account(#""gh":"no_github_remote""#), .unknown, "no repository was asked about")
        XCTAssertEqual(try account(#""gh":"later""#), .unknown, "a state this build does not name")
    }

    func testTheIntegrationsLineSaysWhereGhRuns() {
        XCTAssertEqual(
            IntegrationsWords.githubLine,
            "Create PR and Merge use gh on the session’s home computer. CodeConnect never signs in to GitHub itself.")
    }

    func testTheStatesAreNamedInTheAgentsSignInWordsWithTheirReasons() {
        XCTAssertEqual(
            [GitHubAccount.signedIn(login: "octocat"), .signedOut, .missing, .unknown].map(\.words),
            ["Signed in", "Not signed in", "Not installed", "Not known"])
        XCTAssertNil(GitHubAccount.signedIn(login: "octocat").reason)
        XCTAssertEqual(
            GitHubAccount.signedOut.reason, [.words("Run "), .command("gh auth login"), .words(" there.")])
        XCTAssertEqual(GitHubAccount.missing.reason, [.words("Install gh from cli.github.com.")])
        XCTAssertEqual(GitHubAccount.unknown.reason, [.words("GitHub didn’t answer.")])
        XCTAssertEqual(GitHubAccount.signedOut.reasonSentence, "Run gh auth login there.")
        XCTAssertNil(GitHubAccount.signedIn(login: "octocat").reasonSentence)
        XCTAssertEqual(GitHubAccount.signedIn(login: "octocat").login, "octocat")
        XCTAssertNil(GitHubAccount.signedOut.login)
    }

    func testNoRequestLeavesWithoutTheCapability() async {
        let connection = connected(advertising: false)
        var sent: [ClientMessage] = []
        connection.sendStub = { sent.append($0) }
        do {
            _ = try await connection.githubAccount()
            XCTFail("a computer that does not advertise github_account must not be asked")
        } catch let error as ConnectionError {
            guard case .incompatible = error else { return XCTFail("\(error)") }
        } catch { XCTFail("\(error)") }
        XCTAssertTrue(sent.isEmpty)
    }

    /// The answer is the one for the request that asked: its own id.
    func testTheAnswerReachesTheRequestThatAskedAndNoOther() async throws {
        let connection = connected()
        var sent: [ClientMessage] = []
        connection.sendStub = { sent.append($0) }
        let asked = Task { try await connection.githubAccount() }
        while sent.isEmpty { await Task.yield() }
        guard case .getGitHubAccount(let id) = sent[0] else { return XCTFail("\(sent)") }
        connection.injectForTesting(try frame(#"{"type":"github_account","request_id":"other","gh":"missing"}"#))
        connection.injectForTesting(
            try frame(#"{"type":"github_account","request_id":"\#(id)","gh":"signed_in","login":"octocat"}"#))
        let account = try await asked.value
        XCTAssertEqual(account, .signedIn(login: "octocat"))
    }

    private func staged(advertising: Bool = true, linked: Bool = true) -> AppModel {
        let service = Keychain.service
        Keychain.service = nil
        defer { Keychain.service = service }
        let model = AppModel()
        guard linked else { return model }
        model.connection.simulateCapabilitiesForTesting(
            Capabilities(extra: advertising ? ["github_account": .bool(true)] : [:]), minor: advertising ? 90 : 89)
        model.connection.simulateConnectedForTesting()
        return model
    }

    /// A computer is read when asked and again each time it is: the row has nothing before the first answer.
    func testAComputersAccountIsReadEachTimeItIsAsked() async throws {
        let model = staged()
        XCTAssertNil(model.githubAccount)
        var sent: [ClientMessage] = []
        model.connection.sendStub = { sent.append($0) }
        for (index, answer) in [("signed_out", ""), ("signed_in", #","login":"octocat""#)].enumerated() {
            let reading = Task { await model.loadGitHubAccount() }
            while sent.count <= index { await Task.yield() }
            guard case .getGitHubAccount(let id) = sent[index] else { return XCTFail("\(sent)") }
            model.connection.injectForTesting(
                try frame(#"{"type":"github_account","request_id":"\#(id)","gh":"\#(answer.0)"\#(answer.1)}"#))
            await reading.value
            XCTAssertEqual(model.githubAccount, index == 0 ? .signedOut : .signedIn(login: "octocat"))
        }
    }

    /// A read the link cannot carry reads Not known, as one GitHub does not answer does.
    func testAReadThatFailsReadsNotKnown() async {
        let model = staged()
        model.connection.sendStub = { _ in throw ConnectionError.notConnected }
        await model.loadGitHubAccount()
        XCTAssertEqual(model.githubAccount, .unknown)
    }

    /// An older computer is never asked, and reads Not known; a computer not connected is not asked either.
    func testAnOlderComputerReadsNotKnownWithoutBeingAsked() async {
        let model = staged(advertising: false)
        var sent: [ClientMessage] = []
        model.connection.sendStub = { sent.append($0) }
        await model.loadGitHubAccount()
        XCTAssertEqual(model.githubAccount, .unknown)
        XCTAssertTrue(sent.isEmpty)

        let offline = staged(linked: false)
        await offline.loadGitHubAccount()
        XCTAssertNil(offline.githubAccount)
    }
}
