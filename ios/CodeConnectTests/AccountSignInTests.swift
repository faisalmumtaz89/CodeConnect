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
                case .addAccount(let id, _, _, true, _), .signInAccount(let id, _, true, _): return id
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
        for (method, backend) in [(AccountSignIn.Method.codexDevice, "openai-codex"), (.anthropic, "anthropic")] {
            let host = Host()
            let form = AccountSignIn(model: host.model, agent: .omp, row: nil)
            host.begin(form)
            XCTAssertEqual(form.phase, .provider)
            XCTAssertTrue(host.sent.isEmpty)
            form.choose(method)
            host.begin(form)
            guard case .addAccount(_, "omp", "", true, method.rawValue) = host.sent.first else {
                return XCTFail("Expected the selected OMP method")
            }
            form.cancel()

            let reconnect = Host()
            let row = try JSONDecoder().decode(AgentAccount.self, from: Data(
                #"{"id":"existing","agent":"omp","label":"","provider_id":"\#(backend):subject"}"#.utf8))
            let renewal = AccountSignIn(model: reconnect.model, agent: .omp, row: row)
            XCTAssertEqual(renewal.phase, .starting)
            reconnect.begin(renewal)
            guard case .signInAccount(_, "existing", true, method.rawValue) = reconnect.sent.first else {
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
        XCTAssertEqual(form.input, "https://example.test/complete?code=test")
        XCTAssertTrue(form.submitted)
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
        try await wait { form.fieldError != nil }
        XCTAssertEqual(form.phase, .browser(link: page, needsCode: true, hint: message, userCode: nil))
        XCTAssertEqual(form.input, "wrong-code")
        XCTAssertFalse(form.canSubmit)
        XCTAssertFalse(host.finished)

        XCTAssertNotNil(form.fieldError)
        form.input = "corrected-code"
        XCTAssertNil(form.fieldError)
        XCTAssertTrue(form.canSubmit)
        form.submitCode()
        XCTAssertTrue(form.submitted)
        try await wait { host.sent.count == 3 }
        guard case .submitAccountLoginCode(id, "corrected-code") = host.sent.last else {
            return XCTFail("Expected the correction on the original request")
        }
        let verified = try book(.antigravity)
        host.receive(.accounts(requestID: id, book: verified))
        try await wait { host.finished }
        XCTAssertEqual(host.added, verified.accounts.first)
    }

    func testCopilotStartsWithTheBrowserAndDeviceCode() async throws {
        let host = Host()
        let form = AccountSignIn(model: host.model, agent: .copilot, row: nil)
        host.begin(form)
        let id = try XCTUnwrap(host.id)
        host.receive(.accountLoginStarted(requestID: id, link: page, needsCode: false, hint: "Enter this code.", userCode: "ABCD-EFGH"))
        try await wait { form.phase == .browser(link: self.page, needsCode: false, hint: "Enter this code.", userCode: "ABCD-EFGH") }
        XCTAssertFalse(form.canSubmit)
        form.cancel()
    }

    func testOpenCodeStartsWithItsOnlyMethodAndCanRetryAnExpiredRequest() async throws {
        let host = Host()
        let form = AccountSignIn(model: host.model, agent: .opencode, row: nil)
        XCTAssertEqual(form.phase, .starting)
        XCTAssertEqual(form.choices, [.openCode])
        host.begin(form)
        guard case .addAccount(let id, "opencode", "", true, "openai-codex") = host.sent.last else {
            return XCTFail("Expected OpenCode's ChatGPT method")
        }
        host.receive(.accountLoginStarted(requestID: id, link: page, needsCode: false, hint: "", userCode: nil))
        try await wait { form.phase == .browser(link: self.page, needsCode: false, hint: "", userCode: nil) }
        form.recordOpen(true, link: page)
        host.receive(.accountsRefused(requestID: id, code: "login_expired", message: "Sign-in timed out."))
        try await wait { form.canRetry }
        form.retry()
        XCTAssertNil(form.pageOpened)
        host.begin(form)
        guard case .addAccount(let next, "opencode", "", true, "openai-codex") = host.sent.last else {
            return XCTFail("Expected to retry the selected method")
        }
        XCTAssertNotEqual(id, next)
        form.cancel()

        let reconnect = Host()
        let row = try XCTUnwrap(try book(.opencode).accounts.first)
        let renewal = AccountSignIn(model: reconnect.model, agent: .opencode, row: row)
        reconnect.begin(renewal)
        guard case .signInAccount(_, row.id, true, "openai-codex") = reconnect.sent.last else {
            return XCTFail("Expected the same upstream on reconnect")
        }
        renewal.cancel()
    }

    /// From minor 85 OpenCode offers four subscriptions, each sent by its own method; signing in again uses the
    /// account's own, named by its identity's prefix, with no provider step. An older Mac service offers ChatGPT alone.
    func testOpenCodeOffersFourSubscriptionsAndSignsInAgainToTheAccountsOwn() async throws {
        let older = Host(minor: 84)
        XCTAssertEqual(AccountSignIn(model: older.model, agent: .opencode, row: nil).choices.map(\.rawValue), ["openai-codex"])
        let methods = ["openai-codex", "github-copilot", "xai", "opencode"]
        for method in methods {
            let host = Host(minor: 85)
            let form = AccountSignIn(model: host.model, agent: .opencode, row: nil)
            XCTAssertEqual(form.choices.map(\.rawValue), methods)
            XCTAssertEqual(form.choices.map(\.title), ["ChatGPT Plus/Pro", "GitHub Copilot", "SuperGrok", "OpenCode account"])
            XCTAssertEqual(form.phase, .provider)
            form.choose(try XCTUnwrap(AccountSignIn.Method(rawValue: method)))
            host.begin(form)
            guard case .addAccount(let id, "opencode", "", true, method) = host.sent.first else {
                return XCTFail("Expected OpenCode's \(method) subscription")
            }
            host.receive(.accountLoginStarted(requestID: id, link: page, needsCode: false, hint: "", userCode: nil))
            try await wait { form.phase == .browser(link: self.page, needsCode: false, hint: "", userCode: nil) }
            form.cancel()
        }
        for (providerID, method) in [("github-copilot:123", "github-copilot"), ("xai:s1", "xai"),
                                     ("opencode:acc1", "opencode"), ("user-abc", "openai-codex")] {
            let host = Host(minor: 85)
            let row = try JSONDecoder().decode(AgentAccount.self, from: Data(
                #"{"id":"existing","agent":"opencode","label":"","provider_id":"\#(providerID)"}"#.utf8))
            let renewal = AccountSignIn(model: host.model, agent: .opencode, row: row)
            XCTAssertEqual(renewal.phase, .starting, providerID)
            host.begin(renewal)
            guard case .signInAccount(_, "existing", true, method) = host.sent.first else {
                return XCTFail("Expected \(providerID) to sign in again by \(method)")
            }
            renewal.cancel()
        }
    }

    /// OpenCode's device sign-ins open the browser only when the person asks: a link with no code beside it is not
    /// opened by itself, whichever subscription it is for.
    func testAnOpenCodeSignInNeverOpensTheBrowserByItself() async throws {
        let choices: [(UInt32, AccountSignIn.Method?)] = [(84, nil), (85, .openCode), (85, .copilot),
                                                          (85, .superGrok), (85, .openCodeAccount)]
        for (minor, method) in choices {
            let host = Host(minor: minor)
            let form = AccountSignIn(model: host.model, agent: .opencode, row: nil)
            if let method { form.choose(method) }
            host.begin(form)
            let id = try XCTUnwrap(host.id)
            let hint = "Finish signing in on the provider’s website."
            host.receive(.accountLoginStarted(requestID: id, link: page, needsCode: false, hint: hint, userCode: nil))
            try await wait { form.phase == .browser(link: self.page, needsCode: false, hint: hint, userCode: nil) }
            XCTAssertNil(form.localBrowserLink, "\(method?.rawValue ?? "openai-codex")")
            form.cancel()
        }
    }

    /// The sheet names the subscription or provider once it is chosen.
    func testTheSheetNamesTheChosenSubscription() {
        let host = Host(minor: 85)
        let form = AccountSignIn(model: host.model, agent: .opencode, row: nil)
        let content = AccountSignInContent(signIn: form, begin: {}, cancel: {})
        XCTAssertEqual(content.context, "OpenCode")
        form.choose(.copilot)
        XCTAssertEqual(content.context, "OpenCode · GitHub Copilot")
        form.cancel()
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
                guard case .signInAccount(id, "existing", true, nil) = host.sent.first else {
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

    func testFinishedBookNeedsOnlyAStableIDFromAnAccountWithoutAnEmail() async throws {
        let host = Host()
        let form = AccountSignIn(model: host.model, agent: .hermes, row: nil)
        host.begin(form)
        let id = try XCTUnwrap(host.id)
        let row = try JSONDecoder().decode(AgentAccount.self, from: Data(
            #"{"id":"new","agent":"hermes","label":"Work","provider_id":"subject","signed_in":true}"#.utf8))
        host.receive(.accounts(requestID: id, book: AccountBook(accounts: [row], active: [], signedInAccountID: "new")))
        try await wait { host.finished }
        XCTAssertEqual(host.added?.id, "new")
    }

    func testFinishedBookMustNameTheReconnectedRowAndItsVerifiedIdentity() async throws {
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

    /// **Allowing a Claude account in sandboxes finishes once the computer lists it allowed**: the account named is asked
    /// for in the way for sandboxes, and a list that does not have it allowed is no approval. The account's own sign-in,
    /// here run out and of an account that names no person, has no say in it.
    func testAllowingAnAccountInSandboxesFinishesOnceItIsAllowed() async throws {
        for allowed in [true, false] {
            let host = Host(minor: Wire.sandboxStartMinor)
            func row(_ allowed: Bool) throws -> AgentAccount {
                try JSONDecoder().decode(AgentAccount.self, from: Data(
                    #"{"id":"mine","agent":"claude","label":"Work","signed_in":false,"sandboxes":\#(allowed)}"#.utf8))
            }
            let form = AccountSignIn(model: host.model, agent: .claude, row: try row(false), forSandboxes: true)
            host.begin(form)
            let id = try XCTUnwrap(host.id)
            guard case .signInAccount(_, "mine", true, "sandboxes")? = host.sent.first else { return XCTFail("\(host.sent)") }
            host.receive(.accounts(requestID: id, book: AccountBook(accounts: [try row(allowed)], active: [], signedInAccountID: "mine")))
            try await wait { allowed ? host.finished : form.phase == .refused("The computer could not verify the account.") }
            XCTAssertEqual(host.finished, allowed)
        }
    }

    /// **A code Claude refuses can be tried again**, as the refusal asks: the sheet's only other way out gives up the
    /// start that waits behind it.
    func testARefusedCodeForSandboxesCanBeTriedAgain() async throws {
        let host = Host(minor: Wire.sandboxStartMinor)
        let row = try JSONDecoder().decode(AgentAccount.self, from: Data(#"{"id":"mine","agent":"claude","label":"Work"}"#.utf8))
        let form = AccountSignIn(model: host.model, agent: .claude, row: row, forSandboxes: true)
        host.begin(form)
        let id = try XCTUnwrap(host.id)
        host.receive(.accountsRefused(requestID: id, code: "accounts_unavailable", message: "Sign in again to get a new code."))
        try await wait { form.phase == .refused("Sign in again to get a new code.") }
        XCTAssertTrue(form.canRetry)
        form.retry()
        host.begin(form)
        guard case .signInAccount(let next, "mine", true, "sandboxes")? = host.sent.last else { return XCTFail("\(host.sent)") }
        XCTAssertNotEqual(next, id)
        XCTAssertFalse(host.finished)
        form.cancel()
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
