import XCTest

@testable import CodeConnectKit

/// What the Accounts page says of each account: whether new sessions use it, which one wears Active, and which usage
/// columns an agent's group has.
@MainActor
final class AccountsPageTests: XCTestCase {
    private func book(spread: Bool = false, extra: String = "") throws -> AccountBook {
        let window = { (minutes: Int, used: Int) in
            #"{"used_percent":\#(used),"window_minutes":\#(minutes),"resets_at":0}"#
        }
        let frame = """
        {"type":"accounts","accounts":[
          {"id":"a","agent":"claude","label":"Default","signed_in":true,
           "facts":{"plan":"Max","windows":[\(window(300, 3)),\(window(10080, 41))],"read_at":"t"}},
          {"id":"b","agent":"claude","label":"Work","signed_in":true,
           "facts":{"plan":"Team","windows":[\(window(10080, 18)),\(window(300, 62))],"read_at":"t"}},
          {"id":"c","agent":"claude","label":"Old","signed_in":false},
          {"id":"d","agent":"claude","label":"Busy","signing_in":true},
          {"id":"x","agent":"codex","label":"Only","signed_in":true}\(extra)],
         "active":[{"agent":"claude","account_id":"a"},{"agent":"codex","account_id":"x"}],
         "settings":[{"agent":"claude","spread":\(spread),"rows":[
           {"account_id":"a","enabled":true},{"account_id":"b","enabled":false},
           {"account_id":"c","enabled":true},{"account_id":"d","enabled":true}]}]}
        """
        guard case .accounts(_, let book) = try JSONDecoder().decode(ServerMessage.self, from: Data(frame.utf8))
        else { throw XCTSkip("not an accounts frame") }
        return book
    }

    private func row(_ book: AccountBook, _ id: String) throws -> AgentAccount {
        try XCTUnwrap(book.accounts.first { $0.id == id })
    }

    /// The account in use wears Active, with one account as with several; signed-out and signing-in ones never do.
    func testTheAccountInUseWearsActiveWhateverTheCount() throws {
        let book = try book()
        XCTAssertTrue(book.showsActive(try row(book, "a"), for: .claude))
        XCTAssertFalse(book.showsActive(try row(book, "b"), for: .claude), "another account is not the one in use")
        XCTAssertTrue(book.showsActive(try row(book, "x"), for: .codex), "the only account is the one in use")
        // The account in use, signed out since: not Active.
        let signedOutActive = try JSONDecoder().decode(
            AgentAccount.self, from: Data(#"{"id":"a","agent":"claude","label":"Default","signed_in":false}"#.utf8))
        XCTAssertTrue(signedOutActive.needsSignIn)
        XCTAssertFalse(book.showsActive(signedOutActive, for: .claude))
        XCTAssertFalse(book.showsActive(try row(book, "d"), for: .claude), "a sign-in is going on")
    }

    /// With Spread usage on several accounts are in use and none wears Active; an account is in use when it is enabled.
    func testSpreadUsageUsesTheEnabledAccountsAndShowsNoActive() throws {
        let book = try book(spread: true)
        XCTAssertFalse(book.showsActive(try row(book, "a"), for: .claude))
        XCTAssertTrue(book.usesForNewSessions(try row(book, "a"), for: .claude))
        XCTAssertFalse(book.usesForNewSessions(try row(book, "b"), for: .claude), "disabled")
        XCTAssertFalse(book.usesForNewSessions(try row(book, "c"), for: .claude), "enabled but signed out")
        XCTAssertTrue(book.usesForNewSessions(try row(book, "x"), for: .codex), "the other agent, not in spread: its account in use")
    }

    func testWithoutSpreadOnlyTheActiveAccountIsInUse() throws {
        let book = try book()
        XCTAssertEqual(
            try ["a", "b", "c", "d"].map { book.usesForNewSessions(try row(book, $0), for: .claude) },
            [true, false, false, false])
    }

    /// A row is called by the label the person gave it, with its address and plan beneath; with no label of its own it
    /// is called by its address, with the plan beneath. A signed-out row says nothing of a plan.
    func testARowIsCalledByItsLabelWithItsAddressAndPlanBeneath() throws {
        func account(_ fields: String) throws -> AgentAccount {
            try JSONDecoder().decode(AgentAccount.self, from: Data(("{\"id\":\"a\",\"agent\":\"codex\"," + fields + "}").utf8))
        }
        let plan = #""facts":{"plan":"Max","read_at":"t"}"#
        let labelled = try account(#""label":"Default","email":"fm@example.test","signed_in":true,"# + plan)
        XCTAssertEqual([labelled.rowTitle, labelled.rowDetail ?? ""], ["Default", "fm@example.test · Max"])
        let byAddress = try account(#""label":"fm@example.test","email":"fm@example.test","signed_in":true,"# + plan)
        XCTAssertEqual([byAddress.rowTitle, byAddress.rowDetail ?? ""], ["fm@example.test", "Max"])
        let unread = try account(#""label":"Default","signed_in":true"#)
        XCTAssertEqual([unread.rowTitle, unread.rowDetail ?? "none"], ["Default", "none"])
        let signedOut = try account(#""label":"Old","email":"old@example.test","signed_in":false,"# + plan)
        XCTAssertEqual([signedOut.rowTitle, signedOut.rowDetail ?? ""], ["Old", "old@example.test"])
    }

    /// A group has one column per window length its accounts report, shortest first, whatever order each reports them in.
    func testAGroupsColumnsAreTheWindowLengthsItsAccountsReport() throws {
        let book = try book()
        XCTAssertEqual(book.usageColumns(for: .claude), [300, 10080])
        XCTAssertEqual(book.usageColumns(for: .codex), [])
    }

    /// An account that has to sign in again shows no figures, so what it once reported makes no column.
    func testASignedOutAccountsWindowsMakeNoColumn() throws {
        let window = #"{"used_percent":1,"window_minutes":60,"resets_at":0}"#
        let book = try book(extra: #",{"id":"s","agent":"codex","label":"Old","signed_in":false,"facts":{"windows":[\#(window)],"read_at":"t"}}"#)
        XCTAssertEqual(book.usageColumns(for: .codex), [])
    }
}

/// The menu item "Use for New Sessions": under Spread usage it enables or disables the account; otherwise it makes it the
/// one new sessions use, and running sessions stay where they are (a row click moves them: `AppModel.choose`).
@MainActor
final class UseForNewSessionsTests: XCTestCase {
    private func staged(spread: Bool, minor: UInt32 = Wire.newSessionsOnlyMinor) throws -> (AppModel, AgentAccount) {
        let service = Keychain.service
        Keychain.service = nil
        defer { Keychain.service = service }
        let model = AppModel()
        model.connection.simulateCapabilitiesForTesting(
            Capabilities(extra: ["accounts": .bool(true)]), minor: minor)
        model.connection.simulateConnectedForTesting()
        model.connection.injectForTesting(try frame(spread: spread, active: "a"))
        return (model, try XCTUnwrap(model.accountBook?.accounts.first { $0.id == "b" }))
    }

    private func frame(spread: Bool, active: String, requestID: String? = nil) throws -> ServerMessage {
        let request = requestID.map { #""request_id":"\#($0)","# } ?? ""
        let body = """
        {"type":"accounts",\(request)"accounts":[
          {"id":"a","agent":"claude","label":"A","signed_in":true},{"id":"b","agent":"claude","label":"B","signed_in":true}],
         "active":[{"agent":"claude","account_id":"\(active)"}],
         "settings":[{"agent":"claude","spread":\(spread),"rows":[
           {"account_id":"a","enabled":true},{"account_id":"b","enabled":false}]}]}
        """
        return try JSONDecoder().decode(ServerMessage.self, from: Data(body.utf8))
    }

    private func sentOnce(_ model: AppModel, _ ask: @escaping () async -> Bool, spread: Bool, active: String) async throws
        -> ClientMessage
    {
        var sent: [ClientMessage] = []
        model.connection.sendStub = { sent.append($0) }
        let asking = Task { await ask() }
        while sent.isEmpty { await Task.yield() }
        let message = sent[0]
        let id: String
        switch message {
        case .activateAccount(let requestID, _, _, _), .updateAccountSettings(let requestID, _, _, _, _, _): id = requestID
        default: throw XCTSkip("\(message)")
        }
        model.connection.injectForTesting(try frame(spread: spread, active: active, requestID: id))
        let accepted = await asking.value
        XCTAssertTrue(accepted)
        return message
    }

    func testWithoutSpreadUsageItChoosesTheAccountForNewSessionsOnly() async throws {
        let (model, account) = try staged(spread: false)
        let message = try await sentOnce(model, { await model.setUsedForNewSessions(account, true) }, spread: false, active: "b")
        guard case .activateAccount(_, "claude", "b", true) = message else { return XCTFail("\(message)") }
        let left = await model.setUsedForNewSessions(account, false)
        XCTAssertFalse(left, "the one in use is never left out: another is chosen instead")
    }

    /// A row's click is the move: it asks the computer to move the agent's running sessions too.
    func testAClickOnARowMovesItsSessions() async throws {
        let (model, account) = try staged(spread: false)
        let message = try await sentOnce(model, { await model.choose(account) }, spread: false, active: "b")
        guard case .activateAccount(_, "claude", "b", false) = message else { return XCTFail("\(message)") }
    }

    /// A computer below minor 91 would move the sessions whatever the menu said, so nothing is sent to it.
    func testAComputerThatWouldMoveTheSessionsIsNotAsked() async throws {
        let (model, account) = try staged(spread: false, minor: Wire.newSessionsOnlyMinor - 1)
        var sent: [ClientMessage] = []
        model.connection.sendStub = { sent.append($0) }
        let used = await model.setUsedForNewSessions(account, true)
        XCTAssertFalse(used)
        XCTAssertTrue(sent.isEmpty, "\(sent)")
        XCTAssertEqual(model.accountsProblem, "Update CodeConnect on this computer to use an account for new sessions only.")
    }

    func testWithSpreadUsageItEnablesOrDisablesTheAccount() async throws {
        let (model, account) = try staged(spread: true)
        let message = try await sentOnce(model, { await model.setUsedForNewSessions(account, true) }, spread: true, active: "a")
        guard case .updateAccountSettings(_, "claude", "b"?, true?, nil, nil) = message else { return XCTFail("\(message)") }
        let off = try await sentOnce(model, { await model.setUsedForNewSessions(account, false) }, spread: true, active: "a")
        guard case .updateAccountSettings(_, "claude", "b"?, false?, nil, nil) = off else { return XCTFail("\(off)") }
    }
}

/// The page's intro: what a click on a row does, or, with Spread usage on for every agent of several accounts, what the
/// checks mean.
final class AccountsIntroTests: XCTestCase {
    func testTheIntroFollowsSpreadUsage() {
        XCTAssertEqual(
            AccountSwitchWords.intro(spreading: false),
            "Each agent uses its Active account. Click another to move its sessions to it.")
        XCTAssertEqual(
            AccountSwitchWords.intro(spreading: true), "Each agent spreads its sessions across its checked accounts.")
    }

    /// The checks are spoken of only when every agent with more than one account spreads its usage; an agent with one
    /// account counts for neither, and with no agent of several accounts the page says what a click does.
    func testTheSpreadIntroWantsEveryAgentOfSeveralAccountsSpreading() throws {
        func intro(_ groups: [(agent: StartAgent, accounts: Int, spread: Bool)]) throws -> String {
            let accounts = try groups.flatMap { group in
                try (0..<group.accounts).map { n in
                    try JSONDecoder().decode(AgentAccount.self, from: Data(
                        #"{"id":"\#(group.agent.rawValue)\#(n)","agent":"\#(group.agent.rawValue)","label":"L","signed_in":true}"#.utf8))
                }
            }
            let settings = groups.map { AgentAccountSettings(agent: $0.agent.rawValue, spread: $0.spread, rows: []) }
            return AccountSwitchWords.intro(spreading: AccountBook(accounts: accounts, active: [], settings: settings).everyAgentSpreads)
        }
        let normal = AccountSwitchWords.intro(spreading: false), spread = AccountSwitchWords.intro(spreading: true)
        XCTAssertEqual(try intro([(.claude, 2, true), (.codex, 2, false)]), normal, "one agent of several accounts does not spread")
        XCTAssertEqual(try intro([(.claude, 2, true), (.codex, 3, true)]), spread)
        XCTAssertEqual(try intro([(.claude, 1, true), (.codex, 1, false)]), normal, "no agent has several accounts")
        XCTAssertEqual(try intro([]), normal, "no accounts")
        XCTAssertEqual(try intro([(.claude, 2, true), (.codex, 1, false)]), spread, "an agent of one account counts for neither")
    }
}
