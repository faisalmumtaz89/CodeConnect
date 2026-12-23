import XCTest
@testable import CodeConnectKit

/// Settings › Integrations › Sandboxes: keys, caps and the Default, kept as the board says.
@MainActor
final class SandboxProvidersTests: XCTestCase {
    final class Memory: @unchecked Sendable {
        private let lock = NSLock()
        private var keys: [SandboxProvider: String] = [:]
        private var caps: [SandboxProvider: Double] = [:]
        private var chosen: SandboxProvider?
        private var place: AgentPlace?
        var locked = false
        var refused: Set<String> = []
        var held: [SandboxProvider: Int] = [:]

        var store: SandboxProviders.Store {
            SandboxProviders.Store(
                key: { p in self.lock.withLock { self.keys[p] } },
                setKey: { p, key in self.lock.withLock { self.keys[p] = key } },
                budget: { p in self.lock.withLock { SandboxBudget(cap: self.caps[p] ?? 500, used: 38) } },
                setCap: { p, cap in self.lock.withLock { self.caps[p] = cap } },
                chosen: { self.lock.withLock { self.chosen } },
                choose: { p in self.lock.withLock { self.chosen = p } },
                place: { self.lock.withLock { self.locked ? nil : self.place } }, setPlace: { p in self.lock.withLock { self.place = p } })
        }

        var provider: SandboxProviders.Provider {
            SandboxProviders.Provider(
                verify: { _, key in
                    if self.refused.contains(key) { throw SandboxError.refused(401, "Invalid API key") }
                },
                held: { p, _ in self.held[p] ?? 0 })
        }

        @MainActor func providers() -> SandboxProviders { SandboxProviders(store: store, provider: provider) }
    }

    func row(_ providers: SandboxProviders, _ provider: SandboxProvider) -> SandboxProviders.Row {
        providers.rows.first { $0.provider == provider }!
    }

    func testRowsAreAlphabeticalAndNoneIsAddedYet() {
        let providers = Memory().providers()
        XCTAssertEqual(providers.rows.map(\.provider.listName), ["Daytona", "E2B", "Vercel Sandbox"])
        XCTAssertTrue(providers.rows.allSatisfy { !$0.added && !$0.isDefault })
    }

    func testTheFirstProviderAddedBecomesTheDefaultAndTheNextDoesNot() async throws {
        let providers = Memory().providers()
        try await providers.add(.e2b, key: " e2b_key \n", cap: 500)
        try await providers.add(.daytona, key: "d", cap: 100)
        XCTAssertTrue(row(providers, .e2b).isDefault)
        XCTAssertFalse(row(providers, .daytona).isDefault)
        XCTAssertEqual(row(providers, .daytona).budget.cap, 100)
        try providers.makeDefault(.daytona)
        XCTAssertTrue(row(providers, .daytona).isDefault)
        XCTAssertFalse(row(providers, .e2b).isDefault)
    }

    func testWhereAgentsRunIsAskedUntilChosenAndEveryDeviceOfTheStoreReadsIt() throws {
        let memory = Memory()
        let (mac, phone) = (memory.providers(), memory.providers())
        XCTAssertEqual(mac.agentPlace, .ask)
        try mac.choose(.computer("d1", "Studio"))
        phone.reload()
        XCTAssertEqual(phone.agentPlace, .computer("d1", "Studio"))
        XCTAssertEqual(Memory().providers().agentPlace, .ask, "another store")
        memory.locked = true
        phone.reload()
        XCTAssertEqual(phone.agentPlace, .computer("d1", "Studio"), "a keychain that cannot be read changes nothing")
    }

    func testAKeyTheProviderRefusesIsNotKept() async {
        let memory = Memory()
        memory.refused = ["bad"]
        let providers = memory.providers()
        do {
            try await providers.add(.e2b, key: "bad", cap: 500)
            XCTFail("the refused key was added")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Invalid API key")
        }
        XCTAssertFalse(row(providers, .e2b).added)
        XCTAssertNil(memory.store.chosen())
    }

    func testAnEmptyCapIsNoCapAndReadsWithoutOne() async throws {
        let providers = Memory().providers()
        try await providers.add(.e2b, key: "k", cap: nil)
        XCTAssertFalse(row(providers, .e2b).budget.hasCap)
        XCTAssertEqual(SandboxWords.use(row(providers, .e2b).budget), "38 vCPU-hours")
        XCTAssertGreaterThan(row(providers, .e2b).budget.seconds(cpus: 2), 3600, "no cap never stops a sandbox")
        try providers.setCap(.e2b, cap: 500)
        XCTAssertEqual(SandboxWords.use(row(providers, .e2b).budget), "38 of 500 vCPU-hours")
    }

    func testReplacingAKeyKeepsTheCapAndTheDefaultAndARefusedOneKeepsTheOldKey() async throws {
        let memory = Memory()
        let providers = memory.providers()
        try await providers.add(.e2b, key: "old", cap: 120)
        memory.refused = ["bad"]
        do { try await providers.replaceKey(.e2b, key: "bad"); XCTFail("replaced with a refused key") } catch {}
        XCTAssertEqual(memory.store.key(.e2b), "old")
        try await providers.replaceKey(.e2b, key: "new")
        XCTAssertEqual(memory.store.key(.e2b), "new")
        XCTAssertEqual(row(providers, .e2b).budget.cap, 120)
        XCTAssertTrue(row(providers, .e2b).isDefault)
    }

    func testRemovingTheDefaultLeavesNoneAndRemovingAnotherLeavesTheDefault() async throws {
        let providers = Memory().providers()
        try await providers.add(.e2b, key: "a", cap: 500)
        try await providers.add(.daytona, key: "b", cap: 500)
        try providers.remove(.daytona)
        XCTAssertTrue(row(providers, .e2b).isDefault)
        XCTAssertFalse(row(providers, .daytona).added)
        try providers.remove(.e2b)
        XCTAssertTrue(providers.rows.allSatisfy { !$0.isDefault && !$0.added })
        XCTAssertEqual(row(providers, .e2b).budget.cap, 500)
        try await providers.add(.daytona, key: "c", cap: 500)
        XCTAssertTrue(row(providers, .daytona).isDefault, "no provider was added, so this is the first")
    }

    func testOnlyAnAddedProviderCanBeTheDefault() throws {
        let providers = Memory().providers()
        try providers.makeDefault(.vercel)
        XCTAssertTrue(providers.rows.allSatisfy { !$0.isDefault })
    }

    func testWhatAProviderHoldsComesFromTheProvider() async throws {
        let memory = Memory()
        memory.held = [.e2b: 2]
        let providers = memory.providers()
        let none = try await providers.held(by: .e2b)
        XCTAssertEqual(none, 0, "no key, nothing to ask")
        try await providers.add(.e2b, key: "a", cap: 500)
        let held = try await providers.held(by: .e2b)
        XCTAssertEqual(held, 2)
        XCTAssertEqual(SandboxWords.onProvider(2, .e2b), "2 sessions are on E2B")
        XCTAssertEqual(SandboxWords.onProvider(1, .daytona), "1 session is on Daytona")
    }

    func testTheCapAsTyped() {
        XCTAssertEqual(SandboxWords.capEntry(""), .none)
        XCTAssertEqual(SandboxWords.capEntry("  "), .none)
        XCTAssertEqual(SandboxWords.capEntry(" 250 "), .hours(250))
        XCTAssertEqual(SandboxWords.capEntry("12.5"), .hours(12.5))
        for bad in ["0", "-5", "abc", "1e12", "nan", "inf", "500 vCPU-hours"] {
            XCTAssertEqual(SandboxWords.capEntry(bad), .invalid, bad)
        }
    }

    func testTheBoardsWords() {
        XCTAssertEqual(SandboxWords.addTitle(.e2b), "Add E2B")
        XCTAssertEqual(SandboxWords.capTitle(.e2b), "E2B’s monthly cap")
        XCTAssertEqual(SandboxWords.replaceTitle(.e2b), "Replace E2B’s key")
        XCTAssertEqual(SandboxWords.billing(.e2b), "Usage and Billing on E2B")
        XCTAssertEqual(SandboxWords.removal(.e2b).title, "Remove E2B?")
        XCTAssertEqual(SandboxWords.removal(.e2b).items.map(\.words), ["Your devices forget its key and cap"])
        XCTAssertEqual(SandboxWords.removal(.e2b).note, "You can add it again with Add Key.")
        XCTAssertEqual(SandboxProvider.e2b.keyStep.before + SandboxProvider.e2b.keyStep.link + SandboxProvider.e2b.keyStep.after,
                       "Copy an API key from the E2B Console › API keys. New accounts get $100 of free credit.")
    }

    /// **Every screen of an app draws the one set of providers.** Settings changes the Default and the keys; a fleet and a
    /// Start that each read their own copy kept the Default a move was made with from before. Must-fail: a copy for each.
    func testEveryScreenDrawsTheSameProviders() {
        XCTAssertTrue(SandboxProviders.app() === SandboxProviders.app())
    }

    func testVercelNeedsATeamScopedToken() {
        XCTAssertThrowsError(try VercelSandbox.team([["type": "team", "teamId": "a"], ["type": "team", "teamId": "b"]]))
        XCTAssertEqual(try VercelSandbox.team([["type": "team", "teamId": "a"]]), "a")
    }
}
