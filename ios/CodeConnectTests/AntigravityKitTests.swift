import XCTest

@testable import CodeConnect
@testable import CodeConnectKit

/// **An Antigravity run, as the Kit reads it.** A computer that hosts Antigravity lists it among the agents a start can
/// use; ccd's entry for a found agy is `{"agent": "antigravity", "available": true}` (ccd's
/// `antigravity_is_listed_when_an_agy_is_found`), its models and sign-in left out as ccd leaves them out. Its runs are
/// agent-host runs, as a hosted Claude run is: stopped through `claude_interrupt`, sent plain text, and their cards
/// answered Allow or Deny through the host. The recorded frames are ccd's own (`minor-33-wire.json`,
/// `minor-36-wire.json`, `minor-28-wire.json`).
@MainActor
final class AntigravityKitTests: XCTestCase {

    private func wire(_ name: String) throws -> [String: JSONValue] {
        let url = try XCTUnwrap(Bundle(for: type(of: self)).url(forResource: name, withExtension: "json"))
        return try XCTUnwrap(try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url)).objectValue)
    }

    /// The recorded `projects` frame, with ccd's Antigravity entry added after Claude's and Codex's when `listed`.
    private func projects(listingAntigravity listed: Bool) throws -> ServerMessage {
        var frame = try XCTUnwrap(try wire("minor-33-wire")["projects"]?.objectValue)
        var agents = try XCTUnwrap(frame["agents"]?.arrayValue)
        if listed { agents.append(.object(["agent": .string("antigravity"), "available": .bool(true)])) }
        frame["agents"] = .array(agents)
        return try JSONDecoder().decode(ServerMessage.self, from: Data(JSONValue.object(frame).canonicalJSONString.utf8))
    }

    /// A computer that has answered with `frame`.
    private func context(_ frame: ServerMessage) throws -> StartContext {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("antigravity-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(
            cache: EventCache(root: root),
            codexSpentLedger: CodexSpentLedger(defaults: UserDefaults(suiteName: "cc.tests.\(UUID().uuidString)")!))
        let advertised = try XCTUnwrap(try wire("minor-28-wire")["hello_ack_capabilities"])
        model.connection.simulateConnectedForTesting()
        model.connection.simulateCapabilitiesForTesting(
            try JSONDecoder().decode(Capabilities.self, from: Data(advertised.canonicalJSONString.utf8)), minor: 33)
        model.connection.sendStub = { _ in }
        addTeardownBlock { @MainActor in model.scenePhaseChanged(to: .background) }
        model.connection.injectForTesting(frame)
        return StartContext(model: model)
    }

    private func card(_ key: String) throws -> ApprovalCard {
        try XCTUnwrap(try wire("minor-36-wire")[key]?.decoded(ApprovalCard.self), "no \(key) in minor-36-wire.json")
    }

    func testTheAgentAndItsEventsSourceDecodeByName() throws {
        let agent = try JSONDecoder().decode(AgentKind.self, from: Data("\"antigravity\"".utf8))
        XCTAssertEqual(agent, .antigravity)
        XCTAssertEqual(agent.displayName, "Antigravity")
        XCTAssertEqual(agent.productName, "Antigravity")
        XCTAssertEqual(AgentKind(.antigravity), .antigravity)
        XCTAssertEqual(try JSONDecoder().decode(EventSource.self, from: Data("\"acp\"".utf8)), .acp)
    }

    /// A computer that lists Antigravity offers it, its one choice the agent's Default; one that does not (every
    /// computer before it) offers Claude Code and Codex as ever, and no Antigravity section.
    func testAStartOffersAntigravityOnlyWhereTheComputerListsIt() throws {
        let listing = try context(try projects(listingAntigravity: true))
        XCTAssertEqual(listing.startAgents, [.claude, .codex, .antigravity])
        XCTAssertEqual(
            listing.models(.antigravity),
            .choices([StartModelChoice(agent: .antigravity, model: nil, label: "Default", detail: nil)]))
        XCTAssertTrue(listing.modelChoices.contains { $0.agent == .antigravity })
        let older = try context(try projects(listingAntigravity: false))
        XCTAssertEqual(older.startAgents, [.claude, .codex])
        XCTAssertFalse(older.modelChoices.contains { $0.agent == .antigravity })
        XCTAssertEqual(StartAgent.withAccounts, [.claude, .codex])
    }

    /// A card on a held request is answered Allow or Deny, never "for this session", even on a card that offers it; one
    /// not held is not answerable; and it is never a question card.
    func testAnAntigravityCardIsAnsweredAllowOrDenyThroughItsHost() throws {
        for key in ["card_offering", "card_not_offering"] {
            XCTAssertEqual(
                DecisionCard.answerSurface(
                    card: try card(key), agent: .antigravity, hold: .held, hookOnlyApprovals: true),
                .allowDeny(allowForSession: false), key)
        }
        XCTAssertEqual(
            DecisionCard.answerSurface(
                card: try card("card_not_offering"), agent: .antigravity, hold: nil, hookOnlyApprovals: true),
            .noneAnswerable)
        XCTAssertNil(DecisionCard.questionCard(card: try card("card_not_offering"), agent: .antigravity))
        XCTAssertNil(AppModel.decisionMismatch(decision: .allow, agent: .antigravity, answersApprovalsByHook: true))
        XCTAssertNil(AppModel.decisionMismatch(decision: .deny, agent: .antigravity, answersApprovalsByHook: true))
        XCTAssertNotNil(
            AppModel.decisionMismatch(
                decision: .optionId("acceptForSession"), agent: .antigravity, answersApprovalsByHook: true))
        XCTAssertNotNil(AppModel.decisionMismatch(decision: .allow, agent: .antigravity, answersApprovalsByHook: false))
    }

    /// agy's two card shapes as ccd filed them in a real run (0.19.39, 2026-12-01): a command, titled by its own
    /// command line with the command in `CommandLine`, and a file edit, its file in `Path`. Each matches its hash and
    /// its rendering, so the card shows what will run, as a Claude card does, and never the unverifiable sentence;
    /// beside its name it draws the command once.
    func testAnAntigravityCardShowsTheCommandOrFileItAsksAbout() throws {
        let command = #"""
            {"display_text": "ls -la && ls -la fx 2>/dev/null || true\n{\"CommandLine\":\"ls -la && ls -la fx 2>/dev/null || true\",\"WaitMsBeforeAsync\":5000,\"toolSummary\":\"List directory contents\"}", "generation": 0, "identity_bound": true, "payload_hash": "a8b932d69e234a246d186cf2a0fee9bd3286aac36f8ad41784f1ab30a8223c4f", "question_hold": "held", "request_id": "bfefbfe2-93aa-4bd9-9b48-2649bd2c02bc/1", "risk": {"class": "medium"}, "tool_input": {"CommandLine": "ls -la && ls -la fx 2>/dev/null || true", "WaitMsBeforeAsync": 5000, "toolSummary": "List directory contents"}, "tool_name": "ls -la && ls -la fx 2>/dev/null || true"}
            """#
        let edit = #"""
            {"display_text": "File notes/README.md\n{\"Path\":\"/private/tmp/ccln.hnWsma/h/fx-antigravity/notes/README.md\",\"Replacement\":\"# notes\\nseen 2\",\"Target\":\"# notes\"}", "generation": 0, "identity_bound": true, "payload_hash": "99d638c2f1869a4d36f6dc80f5bf4e6e160101cef83ef7b890a7df55e0c738cb", "question_hold": "held", "request_id": "bfefbfe2-93aa-4bd9-9b48-2649bd2c02bc/13", "risk": {"class": "medium"}, "tool_input": {"Path": "/private/tmp/ccln.hnWsma/h/fx-antigravity/notes/README.md", "Replacement": "# notes\nseen 2", "Target": "# notes"}, "tool_name": "File notes/README.md"}
            """#
        for (frame, shown) in [
            (command, "ls -la && ls -la fx 2>/dev/null || true"),
            (edit, "/private/tmp/ccln.hnWsma/h/fx-antigravity/notes/README.md"),
        ] {
            let card = try JSONDecoder().decode(ApprovalCard.self, from: Data(frame.utf8))
            XCTAssertTrue(card.verification.hashMatchesDisplayText, shown)
            XCTAssertTrue(card.verification.renderMatchesDisplayText, shown)
            XCTAssertEqual(card.primaryText(verification: card.verification, agent: .antigravity), shown)
            // Beside its name (fleet row, timeline row) the command card's name is its command: not drawn twice.
            XCTAssertEqual(card.argumentBesideName, frame == command ? nil : shown)
            // Its heading says the act, as a Codex command card's does, rather than the command above the command.
            XCTAssertEqual(
                CardWords.asks("Antigravity", card: card, kind: .antigravity),
                frame == command ? "Antigravity asks to run a command" : "Antigravity asks to use File notes/README.md")
        }
    }

    /// Every known agent's Allow-or-Deny card takes a Deny's words: Claude's in the denial, Codex's and Antigravity's as
    /// the next message. An agent this build can't drive takes none.
    func testEveryKnownAgentsCardTakesADenysWords() {
        XCTAssertTrue(AgentKind.claude.takesDenyReason)
        XCTAssertTrue(AgentKind.antigravity.takesDenyReason)
        XCTAssertTrue(AgentKind.codex.takesDenyReason)
        XCTAssertFalse(AgentKind.unsupported("gemini").takesDenyReason)
    }

    /// A recorded hosted summary (`minor-46-wire.json`) as an Antigravity run's, with `changes` applied: the menus,
    /// facts and label in the shapes ccd's `an_antigravity_runs_settings_are_agys_own` emits for one.
    private func summary(_ key: String, _ changes: [String: JSONValue]) throws -> SessionSummary {
        var frame = try XCTUnwrap(try wire("minor-46-wire")[key]?.objectValue)
        frame["agent"] = .string("antigravity")
        for (field, value) in changes { frame[field] = value }
        return try JSONDecoder().decode(SessionSummary.self, from: Data(JSONValue.object(frame).canonicalJSONString.utf8))
    }

    private func fact(_ value: String) -> JSONValue { .object(["value": .string(value), "seq": .int(4)]) }

    /// A live Antigravity run with menus draws them as a hosted run's: agy's families, the chosen one's efforts, and
    /// agy's modes, each selected from its facts. Ended, its model reads by its family's name.
    func testAnAntigravityRunsSettingsAreDrawnFromItsMenus() throws {
        let model: (String, String, [String]) -> JSONValue = { value, label, efforts in
            .object(["value": .string(value), "label": .string(label), "efforts": .array(efforts.map { .string($0) })])
        }
        let menus: JSONValue = .object([
            "models": .array([
                model("gemini-4-neon", "Gemini 4 Neon", ["high", "xhigh", "medium", "low"]),
                model("gemini-3.8-flash", "Gemini 3.8 Flash", ["high", "medium", "low"]),
            ]),
            "modes": .array(
                [("default", "Default"), ("accept-edits", "Accept edits"), ("auto", "Auto"), ("plan", "Plan")].map {
                    .object(["value": .string($0.0), "label": .string($0.1)])
                }),
            "selected_model": .string("gemini-4-neon"),
        ])
        let live = try summary(
            "session_hosted_live",
            ["menus": menus, "model": fact("gemini-4-neon"), "effort": fact("high"), "permission_mode": fact("plan")])
        guard case .hostedLive(let settings) = RunSettings.of(summary: live) else {
            return XCTFail("an Antigravity run with menus draws no settings: \(RunSettings.of(summary: live))")
        }
        XCTAssertEqual(settings.models.map(\.value), ["gemini-4-neon", "gemini-3.8-flash"])
        XCTAssertEqual(settings.selectedModel?.value, "gemini-4-neon")
        XCTAssertEqual(settings.efforts.map(\.value), ["high", "xhigh", "medium", "low"])
        XCTAssertEqual(settings.selectedEffort?.value, "high")
        XCTAssertEqual(settings.modes.map(\.value), ["default", "accept-edits", "auto", "plan"])
        XCTAssertEqual(settings.selectedMode?.value, "plan")
        XCTAssertFalse(settings.modes.contains(where: \.confirm), "none of agy's modes asks nothing")

        let ended = try summary(
            "session_hosted_ended", ["model": fact("gemini-4-neon"), "model_label": .string("Gemini 4 Neon")])
        XCTAssertEqual(
            RunSettings.of(summary: ended), .hostedReadOnly(model: RunModelName(text: "Gemini 4 Neon", reported: false)))
    }

    /// Antigravity's sign-in as a computer lists it (`fixtures/accounts/antigravity-sign-in-wire.json`, what ccd's
    /// `antigravity_sign_in_frames` emits), read from the source file.
    private func signInBook(_ key: String) throws -> AccountBook {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: repoRoot.appendingPathComponent("fixtures/accounts/antigravity-sign-in-wire.json"))
        let frame = try XCTUnwrap(try JSONDecoder().decode(JSONValue.self, from: data)[key], key)
        guard case .accounts(_, let book) = try JSONDecoder().decode(
            ServerMessage.self, from: Data(frame.canonicalJSONString.utf8))
        else { throw XCTSkip("\(key) is not an accounts frame") }
        return book
    }

    /// Antigravity's one row says its plan alone, exactly as agy names it ("Google AI Pro" here), as Claude Code's says
    /// "Max"; "Signed in" when agy names none, and nothing of its own while it is signed out or signing in (the row says those); its "…" offers Sign Out…
    /// signed in, Sign In… signed out, and nothing while a sign-in is going.
    func testAntigravitysRowSaysItsSignInAndItsPlanAsAgyNamesIt() throws {
        let line: (AccountBook) -> String? = { book in
            book.agentSignIn(for: .antigravity)?.line(plan: book.defaultFacts(for: .antigravity)?.plan)
        }
        let pro = try signInBook("signed_in_pro")
        XCTAssertEqual(line(pro), "Google AI Pro")
        XCTAssertEqual(pro.agentSignIn(for: .antigravity)?.acts, [.signOut])
        XCTAssertEqual(line(try signInBook("signed_in_no_tier")), "Signed in")
        let out = try signInBook("signed_out")
        XCTAssertNil(line(out))
        XCTAssertEqual(out.agentSignIn(for: .antigravity)?.signedOut, true)
        XCTAssertEqual(out.agentSignIn(for: .antigravity)?.acts, [.signIn])
        let going = try signInBook("signing_in")
        XCTAssertNil(line(going))
        XCTAssertEqual(going.agentSignIn(for: .antigravity)?.signingIn, true)
        XCTAssertEqual(going.agentSignIn(for: .antigravity)?.acts, [])
        XCTAssertEqual(AccountRowAct.signIn.title, "Sign In…")
        XCTAssertEqual(AccountRowAct.signOut.title, "Sign Out…")
    }

    /// **A signed-out Default is never chosen** (306, round 1 C6): a click on Antigravity's Default chooses it only while
    /// its own sign-in reads signed in (or is not known); signed out, or signing in, the click signs it in instead, so no
    /// session moves onto a Default that can't start.
    func testASignedOutDefaultIsNotChoosable() throws {
        XCTAssertEqual(try signInBook("signed_in_pro").agentSignIn(for: .antigravity)?.choosable, true)
        XCTAssertEqual(try signInBook("signed_out").agentSignIn(for: .antigravity)?.choosable, false)
        XCTAssertEqual(try signInBook("signing_in").agentSignIn(for: .antigravity)?.choosable, false)
    }

    /// An answer to an Antigravity card, confirmed through its host, says it was handed to Antigravity, not to Claude;
    /// a Claude card's still says Claude.
    func testAnAnsweredAntigravityCardSaysItWentToAntigravity() {
        let applied = AnswerOutcome(
            requestID: "r", sessionID: "cc-1", decision: .allow, resolvedBy: .phone, appliedVia: .hookReturn,
            resolvedAt: "2026-11-25T12:00:00.000Z", detail: nil, indeterminate: false)
        XCTAssertEqual(
            DecisionCard.resultBanner(for: .applied(applied), agent: .antigravity, on: .iPhone).provenance,
            "handed straight to Antigravity")
        XCTAssertEqual(
            DecisionCard.resultBanner(for: .applied(applied), agent: .claude, on: .iPhone).provenance,
            "handed straight to Claude")
    }

    /// Setup asks for the person only when the service is missing or no agent is ready (the owner's rule): a computer
    /// with only Claude Code, only Codex or only Antigravity is fine; one with none, or no service, is not; an agent
    /// still being checked is not missing.
    func testSetupNeedsThePersonOnlyWhenNoAgentIsReady() {
        let needed = { (service: Bool, agents: [Bool]) in
            SetupAttention.needed(serviceMissing: service, agentsMissing: agents)
        }
        XCTAssertFalse(needed(false, [false, true, true]), "Claude Code only")
        XCTAssertFalse(needed(false, [true, false, true]), "Codex only")
        XCTAssertFalse(needed(false, [true, true, false]), "Antigravity only")
        XCTAssertTrue(needed(false, [true, true, true]), "none")
        XCTAssertTrue(needed(true, [false, false, false]), "no service")
    }

    /// A missing agent's row is drawn as lacking only while no agent can start: beside a ready one it is on offer.
    func testAMissingAgentIsLackingOnlyWhenNoAgentIsReady() {
        let lacking = { (missing: Bool, agents: [Bool]) in
            SetupAttention.agentLacking(missing: missing, serviceMissing: false, agentsMissing: agents)
        }
        XCTAssertFalse(lacking(true, [false, false, true]), "Antigravity missing, Claude Code and Codex ready")
        XCTAssertFalse(lacking(true, [false, true, true]), "Codex missing, Claude Code ready")
        XCTAssertTrue(lacking(true, [true, true, true]), "none ready")
        XCTAssertFalse(lacking(false, [false, true, true]), "a ready agent is never lacking")
    }

    /// **Antigravity's plan limits are one window, Gemini's week, read as Claude Code's are** (minor 55; the owner's
    /// ruling, 2026-11-26): ccd's own frame gives Antigravity's Default one window, captioned "Weekly" with its reset, and
    /// the bar's figures are that window alone; none of the "Claude and GPT models" windows reaches the app. A daemon of
    /// 54 sends its windows by group in `grouped_windows`, which this app reads as none.
    func testAntigravitysLimitsAreGeminisWeekAlone() throws {
        let now = Date(timeIntervalSince1970: 1_795_660_000)
        let facts = try XCTUnwrap(try signInBook("signed_in_usage").defaultFacts(for: .antigravity))
        let limits = ReplyBar.limits(facts, now: now)
        XCTAssertEqual(limits.map(\.caption), ["Weekly"])
        XCTAssertEqual(limits.map(\.usedPercent), [20])
        XCTAssertEqual(limits.first?.resets, "resets in 6d 22h")
        let older = try JSONDecoder().decode(
            AccountFacts.self,
            from: Data(
                #"{"read_at": "2026-11-26T04:10:00.000Z", "grouped_windows": [{"used_percent": 0, "window_minutes": 10080, "resets_at": 0, "group": "Claude and GPT models"}]}"#
                    .utf8))
        XCTAssertEqual(ReplyBar.limits(older, now: now), [], "a 54 daemon's grouped windows are read as none")
        let unopened = UsageWindow(usedPercent: 0, windowMinutes: 10080, resetsAt: 0)
        XCTAssertEqual(AccountSwitchWords.resets(unopened, now: now), "not started")
    }

    /// An Antigravity run's "/" offers model, effort, compact and diff: agy has no `/clear`. Compact's words name
    /// Antigravity, and its wait ends with the turn agy runs `/compact` in (a turn end after the send), as Claude's ends
    /// with Claude Code's own receipt; a turn end does not settle a Claude compact.
    func testAntigravitysSlashRowsAndCompactAreItsOwn() {
        XCTAssertEqual(SlashPalette.rows(for: .antigravity).map(\.command), ["model", "effort", "compact", "diff"])
        XCTAssertEqual(SlashPalette.rows(for: .claude).map(\.command), ["model", "effort", "compact", "clear", "diff"])
        XCTAssertNil(SlashPalette.content(for: "/cl", agent: .antigravity))
        XCTAssertEqual(SlashPalette.content(for: "/cl", agent: .claude)?.rows.map(\.command), ["clear"])
        XCTAssertEqual(
            CompactPrompt.explanation(for: .antigravity),
            "Ask Antigravity to compact its current context. Instructions are optional.")
        XCTAssertEqual(CompactPrompt.placeholder(for: .antigravity), "What should Antigravity preserve?")

        XCTAssertNil(
            NativeCommand.compact(instructions: "").receiptPhase(
                from: SessionState.Receipts(compact: nil, compactSeq: 0, turnEndSeq: 12), after: 10, agent: .claude),
            "Claude's waits for its receipt")
    }

    /// **An Antigravity `/compact` is answered by its own turn alone**, as ccd files it: the send as `say:<uuid>`, the
    /// prompt's turn under that uuid. A turn running when it was sent ends without settling it; its own turn settles it,
    /// confirmed only when agy ended it as done.
    func testAnAntigravityCompactIsSettledByItsOwnTurnOnly() throws {
        func event(_ json: String) throws -> Event { try JSONDecoder().decode(Event.self, from: Data(json.utf8)) }
        func row(_ seq: Int, _ body: String) throws -> Event {
            try event(#"{"seq":\#(seq),"session_id":"cc-1","ts":"2026-11-25T20:00:00.000Z",\#(body)}"#)
        }
        let sent = try row(11, #""kind":"user_message","source":"daemon","source_event_id":"say:U2","payload":{"text":"/compact"}"#)
        let earlier = try row(12, #""kind":"turn_complete","source":"acp","turn_id":"U1","payload":{"stop_reason":"end_turn"}"#)
        func own(_ reason: String) throws -> Event {
            try row(14, #""kind":"turn_complete","source":"acp","turn_id":"U2","payload":{"stop_reason":"\#(reason)"}"#)
        }
        let compact = NativeCommand.compact(instructions: "")
        func phase(_ events: [Event], after baseline: UInt64 = 10) -> CommandPhase? {
            compact.receiptPhase(
                from: SessionState.Receipts(
                    compact: nil, compactSeq: 0, turnEndSeq: events.last?.seq ?? 0,
                    compactTurn: SessionState.compactTurn(in: events)),
                after: baseline, agent: .antigravity)
        }
        XCTAssertNil(phase([sent, earlier]), "the turn running when it was sent does not answer it")
        XCTAssertEqual(phase([sent, earlier, try own("end_turn")]), .confirmed("Antigravity compacted its context."))
        XCTAssertEqual(phase([sent, earlier, try own("cancelled")]), .failed("Antigravity didn’t finish compacting."))
        XCTAssertEqual(phase([sent, try own("error")]), .failed("Antigravity didn’t finish compacting."))
        XCTAssertNil(phase([sent, try own("end_turn")], after: 11), "a /compact at the fence is not this send")
    }

    /// Stop follows the hosted rule, and its sentences name Antigravity.
    func testAnAntigravityTurnIsStoppedAsAHostedOne() {
        XCTAssertNil(
            CodexProse.stopUnavailable(
                agent: .antigravity, daemonHonoursStop: true, isLive: true, link: .subscribed, runLink: .attached,
                runningTurn: "turn-1"))
        let tooOld = CodexProse.stopUnavailable(
            agent: .antigravity, daemonHonoursStop: false, isLive: true, link: .subscribed, runLink: .attached,
            runningTurn: "turn-1")
        XCTAssertTrue(tooOld?.contains("too old to stop an Antigravity turn") == true, tooOld ?? "nil")
        XCTAssertNotNil(
            CodexProse.stopUnavailable(
                agent: .antigravity, daemonHonoursStop: true, isLive: true, link: .subscribed, runLink: .attached,
                runningTurn: nil))
    }

    /// Minor 75 `Capabilities.agents` decodes `AgentDescriptor` entries dynamically and every new ACP provider
    /// decodes cleanly while unknown agents still remain `.unsupported`.
    func testDynamicAcpAgentDescriptorsAndAllowOtherQuestionCards() throws {
        let json = """
        {
          "can_approve_reliably": true,
          "send_text": true,
          "claude_interrupt": true,
          "question_card": true,
          "hook_only_approvals": true,
          "agents": [
            {
              "id": "opencode",
              "display_name": "OpenCode",
              "product_name": "OpenCode",
              "protocol": "acp",
              "supports_accounts": false,
              "supports_agent_sign_in": false,
              "supports_mcp_bridge": true,
              "asks_folder_trust": true,
              "safe_modes": ["default", "plan"],
              "compact_command": "/compact"
            },
            {
              "id": "cursor",
              "display_name": "Cursor",
              "product_name": "Cursor",
              "protocol": "acp",
              "supports_mcp_bridge": true,
              "asks_folder_trust": true,
              "safe_modes": ["ask", "plan", "default"]
            }
          ]
        }
        """
        let caps = try JSONDecoder().decode(Capabilities.self, from: Data(json.utf8))
        XCTAssertEqual(caps.agents.count, 2)
        let ocDesc = try XCTUnwrap(caps.descriptor(for: .opencode))
        XCTAssertEqual(ocDesc.agentProtocol, .acp)
        XCTAssertEqual(ocDesc.compactCommand, "/compact")
        let curDesc = try XCTUnwrap(caps.descriptor(for: .cursor))
        XCTAssertNil(curDesc.compactCommand)
        XCTAssertNil(AgentKind.cursor.compactCommand(using: curDesc))
        XCTAssertEqual(AgentKind.opencode.compactCommand(using: ocDesc), "/compact")

        for wire in [
            "opencode", "hermes", "omp", "grok", "kimi", "cursor", "copilot", "droid", "qwen-code", "devin",
        ] {
            let decoded = try JSONDecoder().decode(AgentKind.self, from: Data("\"\(wire)\"".utf8))
            XCTAssertTrue(decoded.isAcp, "\(wire) must decode as ACP")
            XCTAssertTrue(decoded.runsInAgentHost)
            XCTAssertTrue(decoded.takesDenyReason)
        }
        let unknown = try JSONDecoder().decode(AgentKind.self, from: Data("\"future-agent\"".utf8))
        XCTAssertEqual(unknown, .unsupported("future-agent"))
        XCTAssertFalse(unknown.isAcp)

        // Closed-choice ACP question cards honor `allowOther: false` and answer via `answers`/`decline`, never `allow`.
        let closedInput: JSONValue = .object([
            "questions": .array([
                .object([
                    "header": .string("Cursor"),
                    "question": .string("Pick a database"),
                    "multiSelect": .bool(false),
                    "allowOther": .bool(false),
                    "options": .array([
                        .object(["label": .string("Postgres")]),
                        .object(["label": .string("SQLite")]),
                    ]),
                ])
            ])
        ])
        let displayText = "\(QuestionCard.toolName)\n\(closedInput.canonicalJSONString)"
        let draftCard = ApprovalCard(
            requestID: "req-acp-q",
            payloadHash: "",
            toolName: QuestionCard.toolName,
            toolInput: closedInput,
            displayText: displayText,
            permissionSuggestions: nil,
            permissionMode: nil,
            risk: nil,
            questionHold: .held)
        let closedCard = ApprovalCard(
            requestID: draftCard.requestID,
            payloadHash: draftCard.sha256OfDisplayText,
            toolName: draftCard.toolName,
            toolInput: draftCard.toolInput,
            displayText: draftCard.displayText,
            permissionSuggestions: nil,
            permissionMode: nil,
            risk: nil,
            questionHold: .held)
        XCTAssertTrue(closedCard.verification.hashMatchesDisplayText)
        XCTAssertTrue(closedCard.verification.renderMatchesDisplayText)
        let parsedQ = try XCTUnwrap(DecisionCard.questionCard(card: closedCard, agent: .cursor))
        XCTAssertEqual(parsedQ.questions.count, 1)
        XCTAssertFalse(parsedQ.questions[0].allowOther)
        XCTAssertFalse(parsedQ.questions[0].takesOther)
        XCTAssertEqual(
            DecisionCard.answerSurface(card: closedCard, agent: .cursor, hold: .held, hookOnlyApprovals: true),
            .noneAnswerable)
        XCTAssertNil(
            AppModel.decisionMismatch(
                decision: .answers([QuestionAnswer(selected: [0], other: nil, notes: nil)]),
                agent: .cursor, isQuestion: true, answersQuestions: true, answersApprovalsByHook: true))
        XCTAssertNotNil(
            AppModel.decisionMismatch(
                decision: .allow, agent: .cursor, isQuestion: true, answersQuestions: true,
                answersApprovalsByHook: true))

        // Closed-choice QuestionDraft ignores mutated `otherChosen = true` when `allowOther == false`.
        var closedDraft = QuestionDraft(card: parsedQ)
        closedDraft.entries[0].otherChosen = true
        closedDraft.entries[0].otherText = "bypass attempt"
        XCTAssertNil(closedDraft.answer(for: 0, in: parsedQ))
        closedDraft.tap(option: 0, of: 0, in: parsedQ)
        XCTAssertEqual(closedDraft.answer(for: 0, in: parsedQ), QuestionAnswer(selected: [0]))

        // Verified ACP approval cards with `summary`/`target` render their summary, never `unverifiableCodexLine`.
        let kimiInput: JSONValue = .object(["summary": .string("Edit src/main.rs")])
        let kimiDisplay = "Edit\n\(kimiInput.canonicalJSONString)"
        let kimiDraft = ApprovalCard(
            requestID: "req-kimi", payloadHash: "", toolName: "Edit", toolInput: kimiInput,
            displayText: kimiDisplay, permissionSuggestions: nil, permissionMode: nil, risk: nil,
            questionHold: .held)
        let kimiCard = ApprovalCard(
            requestID: kimiDraft.requestID, payloadHash: kimiDraft.sha256OfDisplayText,
            toolName: kimiDraft.toolName, toolInput: kimiDraft.toolInput,
            displayText: kimiDraft.displayText, permissionSuggestions: nil, permissionMode: nil,
            risk: nil, questionHold: .held)
        XCTAssertEqual(kimiCard.primaryText(verification: kimiCard.verification, agent: .kimi), "Edit src/main.rs")

        // All 11 ACP providers match Rust `AcpSpec` names and fallback `compactCommand` values.
        let expectedAcp: [(AgentKind, String, String, String?)] = [
            (.antigravity, "Antigravity", "Antigravity", "/compact"),
            (.opencode, "OpenCode", "OpenCode", "/compact"),
            (.hermes, "Hermes", "Hermes", "/compress"),
            (.omp, "OMP", "Oh My Pi", "/compact"),
            (.grok, "Grok", "Grok", "/compact"),
            (.kimi, "Kimi", "Kimi Code", "/compact"),
            (.cursor, "Cursor", "Cursor", nil),
            (.copilot, "Copilot", "GitHub Copilot", "/compact"),
            (.droid, "Droid", "Factory Droid", nil),
            (.qwenCode, "Qwen Code", "Qwen Code", "/compress"),
            (.devin, "Devin", "Devin", "/compact"),
        ]
        for (kind, display, product, compact) in expectedAcp {
            XCTAssertEqual(kind.displayName, display, kind.rawValue)
            XCTAssertEqual(kind.productName, product, kind.rawValue)
            XCTAssertEqual(kind.compactCommand(using: nil), compact, kind.rawValue)
        }

        // Slash palette honors per-provider compaction availability and `/compress` turns settle compaction.
        XCTAssertEqual(
            SlashPalette.rows(for: .cursor, descriptor: curDesc).map(\.command),
            ["model", "effort", "diff"])
        XCTAssertEqual(
            SlashPalette.rows(for: .opencode, descriptor: ocDesc).map(\.command),
            ["model", "effort", "compact", "diff"])
        XCTAssertEqual(
            SlashPalette.rows(for: .copilot).map(\.command),
            ["model", "effort", "compact", "diff"])
        XCTAssertEqual(
            SlashPalette.rows(for: .devin).map(\.command),
            ["model", "effort", "compact", "diff"])
        let compressSent = try JSONDecoder().decode(
            Event.self,
            from: Data(
                #"{"seq":21,"session_id":"cc-1","ts":"2026-11-25T20:00:00.000Z","kind":"user_message","source":"daemon","source_event_id":"say:U9","payload":{"text":"/compress keep plan"}}"#
                    .utf8))
        let compressDone = try JSONDecoder().decode(
            Event.self,
            from: Data(
                #"{"seq":22,"session_id":"cc-1","ts":"2026-11-25T20:00:00.000Z","kind":"turn_complete","source":"acp","turn_id":"U9","payload":{"stop_reason":"end_turn"}}"#
                    .utf8))
        let compressTurn = try XCTUnwrap(SessionState.compactTurn(in: [compressSent, compressDone]))
        XCTAssertEqual(compressTurn.sentSeq, 21)
        XCTAssertEqual(compressTurn.endReason, "end_turn")

        XCTAssertEqual(
            ModeConfirmation.words(for: .opencode).title,
            "Let OpenCode work without asking?")
    }
}
