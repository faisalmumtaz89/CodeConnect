import XCTest

@testable import CodeConnect
@testable import CodeConnectKit

@MainActor
final class AccountSignInTests: XCTestCase {
    private let page = URL(string: "https://example.test/sign-in")!

    @MainActor private final class Host {
        let model: AppModel
        var sent: [ClientMessage] = []
        var finished = false
        var added: AgentAccount?
        var serverBook: AccountBook?

        init(minor: UInt32 = 84) {
            #if os(macOS)
            Keychain.service = nil
            #endif
            model = AppModel()
            model.connection.simulateConnectedForTesting()
            model.connection.simulateCapabilitiesForTesting(Capabilities(extra: ["accounts": .bool(true)]), minor: minor)
            model.connection.sendStub = { [weak self] message in
                self?.sent.append(message)
                if case .listAccounts(let id) = message, let book = self?.serverBook {
                    self?.model.connection.injectForTesting(.accounts(requestID: id, book: book))
                }
            }
        }

        func begin(_ signIn: AccountSignIn) {
            signIn.begin { self.finished = true; self.added = $0 }
        }

        func receive(_ frame: ServerMessage) {
            if case .accounts(_, let book) = frame { serverBook = book }
            model.connection.injectForTesting(frame)
        }

        var id: String? {
            for message in sent {
                switch message {
                case .addAccount(let id, _, _, _, true, _), .signInAccount(let id, _, _, true, _): return id
                default: continue
                }
            }
            return nil
        }
    }

    private func book(_ agent: StartAgent, id: String = "verified") throws -> AccountBook {
        let row = try JSONDecoder().decode(AgentAccount.self, from: Data(
            #"{"id":"\#(id)","agent":"\#(agent.rawValue)","label":"","email":"person@example.test","provider_id":"subject","signed_in":true}"#.utf8))
        return AccountBook(accounts: [row], active: [], signedInAccountID: id)
    }

    private func wait(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<100 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Expected sign-in state", file: file, line: line)
    }

    func testLocalCallbackWaitsForItsCommittedRowAfterABroadcast() async throws {
        let host = Host()
        let form = AccountSignIn(model: host.model, agent: .claude, row: nil)
        host.begin(form)
        let id = try XCTUnwrap(host.id)
        XCTAssertEqual(form.phase, .starting)
        let hint = "Finish signing in on the website."
        host.receive(.accountLoginStarted(requestID: id, link: page, needsCode: false, hint: hint, userCode: nil))
        try await wait { form.phase == .browser(link: self.page, needsCode: false, hint: hint, userCode: nil) }
        let verified = try book(.claude)
        host.receive(.accounts(requestID: nil, book: verified))
        host.receive(.accounts(requestID: "another-request", book: verified))
        await Task.yield()
        XCTAssertFalse(host.finished)
        XCTAssertFalse(form.canSubmit)
        host.receive(.accounts(requestID: id, book: verified))
        try await wait { host.finished }
        XCTAssertEqual(host.added?.displayName, "person@example.test")
        form.cancel()
        await Task.yield()
        XCTAssertEqual(host.sent.count, 1)
    }

    func testFinalBeforeBroadcastShowsTheVerifiedEmailBeforeTheSheetCloses() async throws {
        let host = Host()
        host.receive(.accounts(requestID: nil, book: AccountBook(accounts: [], active: [])))
        let form = AccountSignIn(model: host.model, agent: .claude, row: nil)
        var visibleAtClose: String?
        form.begin { account in
            visibleAtClose = host.model.accountBook?.accounts.first(where: { $0.id == account?.id })?.displayName
            host.finished = true
        }
        let id = try XCTUnwrap(host.id)
        host.receive(.accounts(requestID: id, book: try book(.claude)))
        try await wait { host.finished }
        XCTAssertEqual(visibleAtClose, "person@example.test")
    }

    func testDismissingWhileTheCommittedBookLoadsDoesNotFinishANewerSheet() async throws {
        let host = Host()
        let form = AccountSignIn(model: host.model, agent: .claude, row: nil)
        host.model.connection.sendStub = { [weak host] in host?.sent.append($0) }
        host.begin(form)
        let login = try XCTUnwrap(host.id)
        let verified = try book(.claude)
        host.receive(.accounts(requestID: login, book: verified))
        try await wait { host.sent.count == 2 }
        guard case .listAccounts(let listing) = host.sent.last else { return XCTFail("Expected an accounts read") }
        form.cancel()
        host.receive(.accounts(requestID: listing, book: verified))
        host.receive(.accounts(requestID: nil, book: verified))
        await Task.yield()
        XCTAssertFalse(host.finished)
        XCTAssertEqual(host.sent.count, 2)
        XCTAssertEqual(host.model.accountBook, verified)
    }

    func testOmpStartsWithTheChosenProviderAndReconnectsUsingItsVerifiedBinding() async throws {
        for (method, backend) in [(AccountSignIn.OmpMethod.codexDevice, "openai-codex"), (.anthropic, "anthropic")] {
            let host = Host()
            let form = AccountSignIn(model: host.model, agent: .omp, row: nil)
            host.begin(form)
            XCTAssertEqual(form.phase, .ompProvider)
            XCTAssertTrue(host.sent.isEmpty)
            form.chooseOmpMethod(method)
            host.begin(form)
            guard case .addAccount(_, "omp", "", nil, true, method.rawValue) = host.sent.first else {
                return XCTFail("Expected the selected OMP method")
            }
            form.cancel()

            let reconnect = Host()
            let row = try JSONDecoder().decode(AgentAccount.self, from: Data(
                #"{"id":"existing","agent":"omp","label":"","provider_id":"\#(backend):subject"}"#.utf8))
            let renewal = AccountSignIn(model: reconnect.model, agent: .omp, row: row)
            XCTAssertEqual(renewal.phase, .starting)
            reconnect.begin(renewal)
            guard case .signInAccount(_, "existing", nil, true, method.rawValue) = reconnect.sent.first else {
                return XCTFail("Expected the existing provider for reconnect")
            }
            renewal.cancel()
        }
    }

    func testDeviceCodeStaysReadOnlyAndAnotherConnectionCannotAdvanceTheSheet() async throws {
        let host = Host()
        let other = Host()
        let form = AccountSignIn(model: host.model, agent: .codex, row: nil)
        host.begin(form)
        let id = try XCTUnwrap(host.id)
        let frame = ServerMessage.accountLoginStarted(requestID: id, link: page, needsCode: false,
                                                      hint: "Enter this on the website.", userCode: "ABCD-EFGH")
        other.receive(frame)
        other.receive(.accounts(requestID: id, book: try book(.codex)))
        await Task.yield()
        XCTAssertEqual(form.phase, .starting)
        XCTAssertFalse(host.finished)
        host.receive(frame)
        try await wait { form.phase == .browser(link: self.page, needsCode: false, hint: "Enter this on the website.", userCode: "ABCD-EFGH") }
        form.input = "ABCD-EFGH"
        form.submitCode()
        XCTAssertFalse(form.canSubmit)
        XCTAssertEqual(host.sent.count, 1)
        form.cancel()
    }

    func testPasteAcceptsOneBoundedLineAndWaitsForVerification() async throws {
        let host = Host()
        let form = AccountSignIn(model: host.model, agent: .antigravity, row: nil)
        host.begin(form)
        let id = try XCTUnwrap(host.id)
        host.receive(.accountLoginStarted(requestID: id, link: page, needsCode: true, hint: "Paste the final page address.", userCode: nil))
        try await wait { form.phase != .starting }
        for invalid in [" ", "line\nbreak", String(repeating: "é", count: 4097)] {
            form.input = invalid
            XCTAssertFalse(form.canSubmit)
            form.submitCode()
        }
        form.input = "https://example.test/complete?code=test"
        XCTAssertTrue(form.canSubmit)
        form.submitCode()
        form.submitCode()
        XCTAssertEqual(form.input, "")
        XCTAssertEqual(form.phase, .verifying)
        try await wait { host.sent.count == 2 }
        guard case .submitAccountLoginCode(id, "https://example.test/complete?code=test") = host.sent.last else {
            return XCTFail("Expected one response for the originating request")
        }
        XCTAssertFalse(host.finished)
        host.receive(.accounts(requestID: id, book: try book(.antigravity)))
        try await wait { host.finished }
    }

    func testARejectedPasteCanBeCorrectedOnTheSameRequest() async throws {
        let host = Host()
        let form = AccountSignIn(model: host.model, agent: .antigravity, row: nil)
        host.begin(form)
        let id = try XCTUnwrap(host.id)
        host.receive(.accountLoginStarted(requestID: id, link: page, needsCode: true, hint: "", userCode: nil))
        try await wait { form.phase != .starting }
        form.input = "wrong-code"
        form.submitCode()
        try await wait { host.sent.count == 2 }
        guard case .submitAccountLoginCode(id, "wrong-code") = host.sent.last else {
            return XCTFail("Expected the first paste on the open request")
        }

        let message = "This URL belongs to another sign-in."
        host.receive(.accountLoginStarted(requestID: id, link: page, needsCode: false, hint: "", userCode: nil))
        host.receive(.accountLoginStarted(requestID: "other", link: page, needsCode: true, hint: message, userCode: nil))
        host.receive(.accountLoginStarted(requestID: id, link: page, needsCode: true, hint: message, userCode: nil))
        try await wait { form.phase != .verifying }
        XCTAssertEqual(form.phase, .browser(link: page, needsCode: true, hint: message, userCode: nil))
        XCTAssertEqual(form.input, "")
        XCTAssertFalse(form.canSubmit)
        XCTAssertFalse(host.finished)

        form.input = "corrected-code"
        XCTAssertTrue(form.canSubmit)
        form.submitCode()
        XCTAssertEqual(form.phase, .verifying)
        try await wait { host.sent.count == 3 }
        guard case .submitAccountLoginCode(id, "corrected-code") = host.sent.last else {
            return XCTFail("Expected the correction on the original request")
        }
        let verified = try book(.antigravity)
        host.receive(.accounts(requestID: id, book: verified))
        try await wait { host.finished }
        XCTAssertEqual(host.added, verified.accounts.first)
    }

    func testCopilotWaitsForATokenAndCanFinishWithoutOpeningABrowser() async throws {
        let host = Host()
        let form = AccountSignIn(model: host.model, agent: .copilot, row: nil)
        host.begin(form)
        XCTAssertEqual(form.phase, .token(problem: nil))
        XCTAssertTrue(host.sent.isEmpty)
        let verified = try book(.copilot)
        host.model.connection.sendStub = { [weak host] message in
            guard let host else { return }
            host.sent.append(message)
            if case .addAccount(let id, _, _, _, true, _) = message {
                host.receive(.accounts(requestID: id, book: verified))
            } else if case .listAccounts(let id) = message {
                host.receive(.accounts(requestID: id, book: verified))
            }
        }
        form.input = "fixture"
        host.begin(form)
        XCTAssertEqual(form.phase, .verifying)
        XCTAssertEqual(form.input, "")
        guard case .addAccount(_, "copilot", "", "fixture", true, nil) = host.sent.first else {
            return XCTFail("Expected an in-app token add")
        }
        try await wait { host.finished }
    }

    func testRejectedCopilotTokenCanBeReplacedInTheSameSheet() async throws {
        let host = Host()
        let form = AccountSignIn(model: host.model, agent: .copilot, row: nil)
        form.input = "first"
        host.begin(form)
        let first = try XCTUnwrap(host.id)
        let message = "This token does not have Copilot access."
        host.receive(.accountsRefused(requestID: first, code: "bad_request", message: message))
        try await wait { form.phase == .token(problem: message) }
        XCTAssertEqual(form.input, "")
        XCTAssertFalse(form.canSubmit)
        form.input = "replacement"
        host.begin(form)
        guard case .addAccount(let second, "copilot", "", "replacement", true, nil) = host.sent.last else {
            return XCTFail("Expected the replacement token")
        }
        XCTAssertNotEqual(first, second)
        host.receive(.accounts(requestID: second, book: try book(.copilot)))
        try await wait { host.finished }
    }

    func testCancelBeforeTheLinkSendsOnceAndIgnoresALateFinish() async throws {
        let host = Host()
        let form = AccountSignIn(model: host.model, agent: .qwenCode, row: nil)
        host.begin(form)
        let id = try XCTUnwrap(host.id)
        form.cancel()
        form.cancel()
        try await wait { host.sent.count == 2 }
        guard case .cancelAccountLogin(id) = host.sent.last else { return XCTFail("Missing cancel") }
        host.receive(.accounts(requestID: id, book: try book(.qwenCode)))
        await Task.yield()
        XCTAssertFalse(host.finished)
    }

    func testMissingIdentityShowsTheRefusalAndLeavesTheBookAlone() async throws {
        for reconnect in [false, true] {
            let host = Host()
            let original = reconnect ? try book(.claude, id: "existing") : AccountBook(accounts: [], active: [])
            host.receive(.accounts(requestID: nil, book: original))
            let form = AccountSignIn(model: host.model, agent: .claude, row: original.accounts.first)
            host.begin(form)
            let id = try XCTUnwrap(host.id)
            if reconnect {
                guard case .signInAccount(id, "existing", nil, true, nil) = host.sent.first else {
                    return XCTFail("Expected the original account ID")
                }
            }
            let message = "The provider exited without a verified email."
            host.receive(.accountsRefused(requestID: id, code: "identity_unavailable", message: message))
            try await wait { form.phase == .refused(message) }
            XCTAssertFalse(host.finished)
            XCTAssertEqual(host.model.accountBook, original)
        }
    }

    func testFinishedBookMustNameTheReconnectedRowAndItsVerifiedEmail() async throws {
        for missingEmail in [true, false] {
            let host = Host()
            let original = try book(.codex, id: "old")
            let form = AccountSignIn(model: host.model, agent: .codex, row: original.accounts.first)
            host.begin(form)
            let id = try XCTUnwrap(host.id)
            let response: AccountBook
            if missingEmail {
                let row = try JSONDecoder().decode(AgentAccount.self, from: Data(
                    #"{"id":"old","agent":"codex","label":"Work","signed_in":true}"#.utf8))
                response = AccountBook(accounts: [row], active: [], signedInAccountID: "old")
            } else {
                response = try book(.codex, id: "different")
            }
            host.receive(.accounts(requestID: id, book: response))
            try await wait { form.phase == .refused("The computer could not verify the account.") }
            XCTAssertFalse(host.finished)
        }
    }

    func testMinor83CopilotStillUsesItsCorrelatedTokenRequest() async throws {
        let host = Host(minor: 83)
        let form = AccountSignIn(model: host.model, agent: .copilot, row: nil)
        form.input = "fixture"
        host.begin(form)
        try await wait { !host.sent.isEmpty }
        guard case .addAccount(let id, "copilot", "", "fixture", false, nil) = host.sent.first else {
            return XCTFail("Expected the original token request")
        }
        let verified = try book(.copilot)
        host.receive(.accounts(requestID: nil, book: verified))
        XCTAssertFalse(host.finished)
        host.receive(.accounts(requestID: id, book: verified))
        try await wait { host.finished }
        XCTAssertEqual(host.model.accountBook, verified)
    }

    func testDisconnectEndsThePendingSheetWithoutReportingAnAccount() async throws {
        let host = Host()
        let form = AccountSignIn(model: host.model, agent: .hermes, row: nil)
        host.begin(form)
        host.model.connection.simulateDisconnectForTesting()
        try await wait {
            if case .refused(let message) = form.phase { return !message.isEmpty }
            return false
        }
        XCTAssertFalse(host.finished)
        XCTAssertNil(host.added)
    }

    func testOlderDaemonExplainsTheRequiredUpdateInTheSheet() async throws {
        let host = Host(minor: 83)
        let form = AccountSignIn(model: host.model, agent: .grok, row: nil)
        host.begin(form)
        try await wait { form.phase == .refused("Update CodeConnect to add accounts.") }
        XCTAssertTrue(host.sent.isEmpty)
    }
}
