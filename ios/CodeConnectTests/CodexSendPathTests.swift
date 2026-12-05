import XCTest

@testable import CodeConnect
@testable import CodeConnectKit

/// **The send path, counted at the socket.**
///
/// Every assertion here is on frames that actually left, recorded by
/// `DaemonConnection.sendStub`. That is the only kind of evidence that
/// distinguishes a real gate from a hidden control: a test that asks the
/// *offering* path ("would the button be shown?") rather than the
/// *transmission* path ("did a frame leave?") passes over a control that is
/// hidden but still transmits.
///
/// Two such defects are pinned here, and each of them was measured leaving the
/// socket before the fix:
///
///   * `codex_link` was checked when deciding whether to draw a
///     control and not when deciding whether to transmit, so an `interrupt`
///     and a `compose` both left for a session the phone already knew was
///     `bound` / `offline` / `none`.
///   * an `indeterminate` outcome retired its request id, so tapping
///     Send again on the *same words* minted a new id and said the same thing
///     to Codex a second time.
@MainActor
final class CodexSendPathTests: XCTestCase {

    // MARK: Harness

    /// Records what reached the socket, and answers with a staged result.
    private final class Wire {
        var frames: [ClientMessage] = []
        /// What to answer each request with, by frame type. Absent ⇒ the request
        /// is left hanging, which is what a lost result frame looks like.
        var interruptResult: InterruptResult?
        var composeResult: ComposeResult?
        /// Set when the stub should refuse to transmit at all — the
        /// `failedBeforeSend` shape.
        var throwOnSend: Error?

        var types: [String] {
            frames.compactMap { message in
                guard let data = try? JSONEncoder().encode(message),
                    let object = try? JSONDecoder().decode(JSONValue.self, from: data)
                else { return nil }
                return object["type"]?.stringValue
            }
        }

        /// Only the two Codex mutations. `subscribe` rides the same stub and is
        /// never what these tests are counting.
        var codexTypes: [String] { types.filter { $0 == "interrupt" || $0 == "compose" } }
    }

    private func model(
        link: String, agent: String = "codex", uid: String = "01K1B3XQ8ZC0DE5FGH7JKMNPQR",
        interrupt: Bool = true, compose: Bool = true, claudeInterrupt: Bool = false,
        minor: UInt32 = 19
    ) -> (AppModel, Wire) {
        // Its own defaults suite: the spent-material ledger is durable by
        // design, so a shared one would let the first test's uncertainty refuse
        // the second test's first tap.
        let model = AppModel(
            cache: EventCache(),
            codexSpentLedger: CodexSpentLedger(
                defaults: UserDefaults(suiteName: "cc.tests.\(UUID().uuidString)")!))
        model.connection.simulateConnectedForTesting()
        model.connection.simulateCapabilitiesForTesting(
            Capabilities(
                canApproveReliably: true, sendText: true,
                extra: [
                    "codex_interrupt": .bool(interrupt), "codex_compose": .bool(compose),
                    "claude_interrupt": .bool(claudeInterrupt), "settle_not_sent": .bool(true),
                ]),
            minor: minor)
        model.connection.injectForTesting(
            .sessions([Self.summary(uid: uid, agent: agent, link: link)]))
        // A running turn on the envelope, so Stop has something to name.
        model.connection.injectForTesting(
            .event(Self.turnEvent(uid: uid.isEmpty ? "cc-1" : uid)))

        let wire = Wire()
        model.connection.sendStub = { [weak connection = model.connection] message in
            if let error = wire.throwOnSend { throw error }
            wire.frames.append(message)
            switch message {
            case .interrupt(let session, let requestID, _, _):
                guard let result = wire.interruptResult else { return }
                connection?.injectForTesting(
                    .interruptResult(sessionID: session, requestID: requestID, result: result))
            case .compose(let session, let requestID, _, _, _):
                guard let result = wire.composeResult else { return }
                connection?.injectForTesting(
                    .composeResult(sessionID: session, requestID: requestID, result: result))
            default:
                break
            }
        }
        return (model, wire)
    }

    private static func summary(
        uid: String, agent: String, link: String, runLink: String = "attached"
    ) -> SessionSummary {
        let uidClause = uid.isEmpty ? "" : #""session_uid":"\#(uid)","#
        return try! JSONDecoder().decode(
            SessionSummary.self,
            from: Data(
                """
                {\(uidClause)"session_id":"cc-1",
                 "cwd":"/work","project_label":"work","lifecycle":"live","link":"\(runLink)",
                 "last_seq":1,"created_at":"2026-09-04T21:31:59.000Z",
                 "updated_at":"2026-09-04T21:31:59.000Z","blocked_on":[],
                 "agent":"\(agent)","codex_link":"\(link)"}
                """.utf8))
    }

    private static func turnEvent(uid: String) -> Event {
        try! JSONDecoder().decode(
            Event.self,
            from: Data(
                """
                {"seq":1,"session_uid":"\(uid)","session_id":"cc-1",
                 "ts":"2026-09-04T21:31:59.000Z","kind":"tool_call","source":"codex",
                 "turn_id":"turn-9","payload":{}}
                """.utf8))
    }

    private func key(_ uid: String = "01K1B3XQ8ZC0DE5FGH7JKMNPQR") -> String { uid }

    // MARK: Stopped cards: each card's resend is its own message

    /// Codex's own trace (attack-codex-r1, 1): "continue" stopped in one turn and again in a later one, each card sent.
    /// The same words twice are two messages: a compose id made of the words alone made ccd replay the first for the
    /// second, and both cards settled on one delivery. (Which notices make cards is `StoppedCardsTests`' and the
    /// catch-up tests' business; here the two cards are given.)
    func testTwoCardsWithTheSameWordsAreTwoMessages() async throws {
        let (model, wire) = model(link: "subscribed")
        let uid = key()
        let cards = [StoppedCards.Card(requestID: "r-a", text: "continue"), StoppedCards.Card(requestID: "r-b", text: "continue")]
        wire.composeResult = .started(turnID: "turn-10")
        _ = await model.sendStopped(cards[0], to: uid)
        _ = await model.sendStopped(cards[1], to: uid)
        let ids = wire.frames.compactMap { message -> String? in
            if case .compose(_, let requestID, _, _, _) = message { return requestID }
            return nil
        }
        XCTAssertEqual(ids.count, 2, "two composes")
        guard ids.count == 2 else { return }
        XCTAssertNotEqual(ids[0], ids[1], "two cards' sends of the same words are two messages")
    }

    // MARK: The link state is enforced on the SEND path

    /// **Measured leaving the socket before this fix**, for all three states:
    /// `framesSent=["compose","subscribe"]`.
    func testComposeIsNotTransmittedUnlessTheLinkIsSubscribed() async {
        for link in ["bound", "offline", "none"] {
            let (model, wire) = model(link: link)
            _ = await model.composeToCodex(sessionKey: key(), text: "hello")
            XCTAssertEqual(
                wire.codexTypes, [],
                "link=\(link): no compose may leave for a session the phone knows cannot take it")
        }
    }

    /// The same, for Stop. Measured before the fix as
    /// `framesSent=["interrupt","subscribe"]` at `link=offline`.
    func testInterruptIsNotTransmittedUnlessTheLinkIsSubscribed() async {
        for link in ["bound", "offline", "none"] {
            let (model, wire) = model(link: link)
            _ = await model.stopCodexTurn(sessionKey: key())
            XCTAssertEqual(wire.codexTypes, [], "link=\(link): no interrupt may leave")
        }
    }

    /// And `subscribed` transmits exactly one of each — the gate must not have
    /// been closed by shutting everything.
    func testASubscribedLinkTransmitsExactlyOneFrame() async {
        let (composeModel, composeWire) = model(link: "subscribed")
        composeWire.composeResult = .started(turnID: "turn-9")
        _ = await composeModel.composeToCodex(sessionKey: key(), text: "hello")
        XCTAssertEqual(composeWire.codexTypes, ["compose"])

        let (stopModel, stopWire) = model(link: "subscribed")
        stopWire.interruptResult = .aborted(turnID: "turn-9")
        _ = await stopModel.stopCodexTurn(sessionKey: key())
        XCTAssertEqual(stopWire.codexTypes, ["interrupt"])
    }

    /// The refusal the reader sees names the link, in the phone's own words —
    /// the daemon has said nothing, because nothing was sent.
    func testTheLinkRefusalIsTheAppsOwnSentence() async {
        let (model, _) = model(link: "none")
        _ = await model.composeToCodex(sessionKey: key(), text: "hello")
        guard case .notSent(let reason) = model.codexControls(for: key()).compose else {
            return XCTFail("expected a not-sent outcome")
        }
        XCTAssertEqual(reason, CodexLinkState.none.blockedReason(for: .compose))
        XCTAssertEqual(
            model.outcomeNote(for: key(), lastSend: nil),
            ComposeProse.Note(text: reason, tone: .warning, icon: "warning-circle-fill"))
    }

    // MARK: An indeterminate mutation is never re-sent

    /// **The blocker, as a two-call wire count.** Send `deploy`, receive
    /// `indeterminate`, tap Send again without editing: the second call must put
    /// nothing on the socket.
    func testAnUnchangedComposeIsNotResentAfterIndeterminate() async {
        let (model, wire) = model(link: "subscribed")
        wire.composeResult = .indeterminate(reason: "written, outcome unknown")

        _ = await model.composeToCodex(sessionKey: key(), text: "deploy")
        XCTAssertEqual(wire.codexTypes, ["compose"], "the first attempt is sent")

        _ = await model.composeToCodex(sessionKey: key(), text: "deploy")
        XCTAssertEqual(
            wire.codexTypes, ["compose"],
            "the same words after an indeterminate outcome must never be said twice")
    }

    /// **Changed words are a new message**, and must still go. The rule is
    /// "never resend *this*", not "never speak again".
    func testChangedTextIsStillSentAfterIndeterminate() async {
        let (model, wire) = model(link: "subscribed")
        wire.composeResult = .indeterminate(reason: "written, outcome unknown")

        _ = await model.composeToCodex(sessionKey: key(), text: "deploy")
        _ = await model.composeToCodex(sessionKey: key(), text: "deploy now")
        XCTAssertEqual(wire.codexTypes, ["compose", "compose"])
    }

    /// A stop whose outcome is unknown is not sent again either.
    func testAnUnchangedStopIsNotResentAfterIndeterminate() async {
        let (model, wire) = model(link: "subscribed")
        wire.interruptResult = .indeterminate(reason: "already sent; it will not be sent again")

        _ = await model.stopCodexTurn(sessionKey: key())
        XCTAssertEqual(wire.codexTypes, ["interrupt"])

        _ = await model.stopCodexTurn(sessionKey: key())
        XCTAssertEqual(
            wire.codexTypes, ["interrupt"],
            "the same turn after an indeterminate stop must never be aborted twice")
    }

    /// **`.aborted` retires the turn locally, at once** — before any
    /// `turn_complete` arrives. Otherwise the turn stays "running" in the event
    /// log the phone holds, Stop stays offered, and a second tap sends a second
    /// interrupt at a turn that is already gone.
    func testAStoppedTurnIsNotStoppedAgain() async {
        let (model, wire) = model(link: "subscribed")
        wire.interruptResult = .aborted(turnID: "turn-9")

        _ = await model.stopCodexTurn(sessionKey: key())
        XCTAssertEqual(wire.codexTypes, ["interrupt"])

        XCTAssertNil(
            model.runningTurn(for: key()),
            "an aborted turn is retired locally the moment the daemon says so")
        XCTAssertNotNil(
            model.stopUnavailable(for: key()), "and Stop stops being offered for it")

        _ = await model.stopCodexTurn(sessionKey: key())
        XCTAssertEqual(wire.codexTypes, ["interrupt"], "no second interrupt for a dead turn")
    }

    /// A `duplicate` says the same thing about that turn: it is gone.
    func testADuplicateStopAlsoRetiresTheTurn() async {
        let (model, wire) = model(link: "subscribed")
        wire.interruptResult = .duplicate(turnID: "turn-9")
        _ = await model.stopCodexTurn(sessionKey: key())
        XCTAssertNil(model.runningTurn(for: key()))
        _ = await model.stopCodexTurn(sessionKey: key())
        XCTAssertEqual(wire.codexTypes, ["interrupt"])
    }

    // MARK: Sent-but-unanswered is not "nothing was sent"

    /// **The daemon took the frame and the answer never came back.** Recorded as
    /// not-sent, that is a promise the phone cannot keep: the words may well
    /// have reached Codex. It must read as *sent, no answer heard* — and it must
    /// block an unchanged retry for the same reason `indeterminate` does.
    func testATimedOutComposeReadsAsSentNotAsNothingWasSent() async {
        let (model, wire) = model(link: "subscribed")
        wire.composeResult = nil  // accepted, and nothing ever comes back

        _ = await model.composeToCodex(sessionKey: key(), text: "deploy")
        XCTAssertEqual(wire.codexTypes, ["compose"], "the frame did leave")

        // **Its own activity, not a wire status.** The wire enums mirror
        // `ws.rs` and must stay exactly what the daemon can say; "the daemon
        // took this and I never heard back" is the *app's* observation, so it
        // lives on the activity beside `notSent` rather than being smuggled into
        // `ComposeResult`.
        guard case .sentNoAnswer(let reason) = model.codexControls(for: key()).compose else {
            return XCTFail(
                "a sent-but-unanswered compose is its own outcome, got "
                    + "\(model.codexControls(for: key()).compose)")
        }
        XCTAssertEqual(
            model.outcomeNote(for: key(), lastSend: nil),
            ComposeProse.Note(text: reason, tone: .warning, icon: "question-fill"))

        _ = await model.composeToCodex(sessionKey: key(), text: "deploy")
        XCTAssertEqual(
            wire.codexTypes, ["compose"],
            "words that may already have landed are not said again")
    }

    /// The sentences for a stop or a message nobody heard back about, and for the retry refused because of it,
    /// read as English: it will not be *sent* again. A stop too, as the computer says it: "stopped" would claim the
    /// turn ended.
    func testAnUnansweredStopOrMessageSaysItWillNotBeSentAgain() async {
        let (composeModel, composeWire) = model(link: "subscribed")
        composeWire.composeResult = nil
        _ = await composeModel.composeToCodex(sessionKey: key(), text: "deploy")
        XCTAssertEqual(
            composeModel.codexControls(for: key()).compose,
            .sentNoAnswer(
                "This left the phone and the computer never answered, so what became of it is not known; "
                    + "it will not be sent again. Check the computer."))
        _ = await composeModel.composeToCodex(sessionKey: key(), text: "deploy")
        XCTAssertEqual(
            composeModel.codexControls(for: key()).compose,
            .notSent(
                "This was already sent and what became of it is not known; it will not be sent again. "
                    + "Check the computer."))

        let (stopModel, stopWire) = model(link: "subscribed")
        stopWire.interruptResult = nil
        _ = await stopModel.stopCodexTurn(sessionKey: key())
        XCTAssertEqual(
            stopModel.codexStop(for: key()),
            .sentNoAnswer(
                "This left the phone and the computer never answered, so what became of it is not known; "
                    + "it will not be sent again. Check the computer."))
        _ = await stopModel.stopCodexTurn(sessionKey: key())
        XCTAssertEqual(
            stopModel.codexStop(for: key()),
            .notSent(
                "This was already sent and what became of it is not known; it will not be sent again. "
                    + "Check the computer."))
    }

    /// A failure **before** the send is still honestly not-sent.
    func testAFailureBeforeTheSendIsStillNotSent() async {
        let (model, wire) = model(link: "subscribed")
        wire.throwOnSend = ConnectionError.notConnected

        _ = await model.composeToCodex(sessionKey: key(), text: "deploy")
        XCTAssertEqual(wire.codexTypes, [], "nothing left")
        guard case .notSent = model.codexControls(for: key()).compose else {
            return XCTFail("a frame that never left is not-sent")
        }
    }

    // MARK: The uid or nothing

    /// **Fail closed on an empty uid.** The tmux name is handed to the next run,
    /// so hashing and sending it can aim a mutation at a session the reader
    /// never saw.
    func testAnEmptyUidSendsNothing() async {
        let (model, wire) = model(link: "subscribed", uid: "")
        _ = await model.stopCodexTurn(sessionKey: "cc-1")
        guard case .notSent = model.codexControls(for: "cc-1").stop else {
            return XCTFail("expected a typed not-sent for the stop")
        }
        // **Then the compose**, and in that order: one slot, one question, so
        // the second attempt's answer replaces the first's. Asserting both
        // at once would be asserting the bug the ordered rule removed.
        _ = await model.composeToCodex(sessionKey: "cc-1", text: "hello")
        XCTAssertEqual(wire.codexTypes, [], "no uid, no mutation")
        guard case .notSent(let reason) = model.codexControls(for: "cc-1").compose else {
            return XCTFail("expected a typed not-sent")
        }
        XCTAssertTrue(
            reason.contains("id of its own"),
            "the refusal names the missing fact in the reader's terms: \(reason)")
    }

    /// And what does go carries the uid, never the name.
    func testTheFrameCarriesTheUid() async throws {
        let (model, wire) = model(link: "subscribed")
        wire.composeResult = .started(turnID: "turn-9")
        _ = await model.composeToCodex(sessionKey: key(), text: "hello")
        guard case .compose(let session, _, _, let hash, _) = wire.frames.first(where: {
            if case .compose = $0 { return true }
            return false
        }) else { return XCTFail("no compose frame") }
        XCTAssertEqual(session, "01K1B3XQ8ZC0DE5FGH7JKMNPQR")
        XCTAssertEqual(hash, CodexHash.compose(sessionRef: session, text: "hello"))
    }

    // MARK: The answer vocabulary follows the session, not the card

    /// A Claude session never transmits `option_id`, whatever `tool_input`
    /// happens to contain — `tool_input` is agent-authored content, not an
    /// agent discriminator.
    func testAClaudeSessionNeverTransmitsAnOptionId() async {
        let (model, wire) = model(link: "none", agent: "claude")
        let item = Self.approvalItem(sessionKey: key(), withOptions: true)
        _ = await model.answer(item: item, decision: .optionId("accept"))
        XCTAssertFalse(
            wire.types.contains("answer"),
            "an option_id aimed at a Claude session is refused by the Mac by name")
    }

    /// And a Codex session never transmits allow/deny.
    func testACodexSessionNeverTransmitsAllowOrDeny() async {
        let (model, wire) = model(link: "subscribed")
        let item = Self.approvalItem(sessionKey: key(), withOptions: true)
        _ = await model.answer(item: item, decision: .allow)
        _ = await model.answer(item: item, decision: .deny)
        XCTAssertFalse(wire.types.contains("answer"))
    }

    // MARK: The interlock outlives the process

    /// **Quitting the app is not evidence about what the Mac did.**
    ///
    /// `indeterminate` and `sentNoAnswer` both mean the mutation may have
    /// happened and nobody can account for it, so the material must never go
    /// again. It was kept only in `CodexControls`, which dies with the process:
    /// a relaunch forgot it, minted a fresh `request_id`, and the same words
    /// went to Codex a second time — under a new id, so the daemon's own replay
    /// ledger could not catch it either.
    ///
    /// This is the relaunch, done honestly: a second `CodexControls` built from
    /// the persisted store, exactly as `AppModel` builds one on a cold start.
    func testSpentMaterialSurvivesARelaunch() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "cc.tests.\(UUID().uuidString)"))
        defer { defaults.removePersistentDomain(forName: defaults.description) }
        let ledger = CodexSpentLedger(defaults: defaults)
        let session = "01K1B3XQ8ZC0DE5FGH7JKMNPQR"
        let stopMaterial = CodexHash.interrupt(sessionRef: session, turnID: "turn-9")
        let composeMaterial = CodexHash.compose(sessionRef: session, text: "hello")

        let before = CodexControls(sessionKey: session, ledger: ledger)
        before.beginStop()
        before.settleStop(
            .indeterminate(reason: "already sent"), material: stopMaterial, turnID: "turn-9")
        before.beginCompose()
        before.settleCompose(.indeterminate(reason: "already written"), material: composeMaterial)
        XCTAssertTrue(before.stopIsSpent(material: stopMaterial))

        // The process ends. A new launch reads the store from disk.
        let reloaded = CodexSpentLedger(defaults: defaults)
        let after = CodexControls(sessionKey: session, ledger: reloaded)
        XCTAssertTrue(
            after.stopIsSpent(material: stopMaterial),
            "a relaunch must not be able to abort that turn again")
        XCTAssertTrue(
            after.composeIsSpent(material: composeMaterial),
            "a relaunch must not be able to say those words again")

        // Scoped: another run's identical material is untouched, and a
        // departed run takes its own entries with it.
        let other = CodexControls(sessionKey: "01OTHEROTHEROTHEROTHEROTHE", ledger: reloaded)
        XCTAssertFalse(other.stopIsSpent(material: stopMaterial))
        reloaded.forget(session: session)
        XCTAssertFalse(
            CodexControls(sessionKey: session, ledger: reloaded).stopIsSpent(material: stopMaterial))
    }

    /// And the store is bounded: a safety interlock, not a history nobody can
    /// sweep. The newest entries are the ones that survive.
    func testTheSpentStoreIsBounded() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "cc.tests.\(UUID().uuidString)"))
        defer { defaults.removePersistentDomain(forName: defaults.description) }
        let ledger = CodexSpentLedger(defaults: defaults)
        for index in 0..<(CodexSpentLedger.capacity + 10) {
            ledger.markSpent(.stop, session: "s-\(index)", material: "m-\(index)")
        }
        let stored = defaults.stringArray(forKey: CodexSpentLedger.defaultsKey) ?? []
        XCTAssertEqual(stored.count, CodexSpentLedger.capacity)
        XCTAssertTrue(ledger.isSpent(.stop, session: "s-57", material: "m-57"), "the newest stay")
        XCTAssertFalse(ledger.isSpent(.stop, session: "s-0", material: "m-0"), "the oldest go")
    }

    // MARK: An unreadable status is not an actuation claim

    /// **`.unknown` must not spend the material.**
    ///
    /// The arm exists precisely so the phone claims neither "it happened" nor
    /// "it did not". Spending the material made the next tap say *"This was
    /// already sent and what became of it is not known"* — an actuation claim,
    /// in the app's own voice, about a word this build cannot read. A status it
    /// cannot interpret licenses nothing, including a refusal.
    func testAnUnknownStatusDoesNotSpendTheMaterial() async {
        let (stopModel, stopWire) = model(link: "subscribed")
        stopWire.interruptResult = .unknown(status: "quiesced")
        _ = await stopModel.stopCodexTurn(sessionKey: key())
        XCTAssertEqual(stopWire.codexTypes, ["interrupt"])

        _ = await stopModel.stopCodexTurn(sessionKey: key())
        XCTAssertEqual(
            stopWire.codexTypes, ["interrupt", "interrupt"],
            "an unreadable status is not a reason to refuse the next tap")

        let (composeModel, composeWire) = model(link: "subscribed")
        composeWire.composeResult = .unknown(status: "quiesced")
        _ = await composeModel.composeToCodex(sessionKey: key(), text: "hello")
        _ = await composeModel.composeToCodex(sessionKey: key(), text: "hello")
        XCTAssertEqual(composeWire.codexTypes, ["compose", "compose"])
    }

    /// **And the retry goes under the SAME request id.**
    ///
    /// Not spending the material was right; clearing the open id with it was
    /// not. A fresh id is a brand-new mutation as far as the Mac is concerned —
    /// it cannot match it against the first one, so its replay ledger cannot
    /// dedupe it, and if the unreadable status happened to mean *the interrupt
    /// landed*, the second tap actuates a second time. Retaining the id is what
    /// makes the retry safe: same id, same material, so the daemon either
    /// replays its first answer or refuses the duplicate — its choice, on facts
    /// it holds and this phone does not.
    func testAnUnknownStatusKeepsItsRequestId() async throws {
        let (stopModel, stopWire) = model(link: "subscribed")
        stopWire.interruptResult = .unknown(status: "quiesced")
        _ = await stopModel.stopCodexTurn(sessionKey: key())
        _ = await stopModel.stopCodexTurn(sessionKey: key())

        let ids = stopWire.frames.compactMap { message -> String? in
            if case .interrupt(_, let requestID, _, _) = message { return requestID }
            return nil
        }
        XCTAssertEqual(ids.count, 2, "the unchanged retry is allowed")
        XCTAssertEqual(
            ids[0], ids[1],
            "an unchanged retry of an unreadable answer must reuse the id the daemon already saw")

        let (composeModel, composeWire) = model(link: "subscribed")
        composeWire.composeResult = .unknown(status: "quiesced")
        _ = await composeModel.composeToCodex(sessionKey: key(), text: "hello")
        _ = await composeModel.composeToCodex(sessionKey: key(), text: "hello")
        let composeIDs = composeWire.frames.compactMap { message -> String? in
            if case .compose(_, let requestID, _, _, _) = message { return requestID }
            return nil
        }
        XCTAssertEqual(composeIDs.count, 2)
        XCTAssertEqual(composeIDs[0], composeIDs[1], "the same words keep the same id")

        // And **changed** material still mints a new one: the id is the
        // identity of what is being said, not of the tap.
        _ = await composeModel.composeToCodex(sessionKey: key(), text: "different words")
        let afterChange = composeWire.frames.compactMap { message -> String? in
            if case .compose(_, let requestID, _, _, _) = message { return requestID }
            return nil
        }
        XCTAssertEqual(afterChange.count, 3)
        XCTAssertNotEqual(
            afterChange[2], afterChange[1],
            "different words are a different thing to say, so a different id")
    }

    /// And the sentence stays neutral rather than becoming "already sent".
    func testTheUnknownSentenceNeverClaimsActuation() throws {
        let sentence = try XCTUnwrap(CodexProse.interrupt(.unknown(status: "quiesced"))).message
        XCTAssertTrue(sentence.contains("quiesced"), "the word is named verbatim")
        for claim in ["already sent", "will not be sent again", "was sent"] {
            XCTAssertFalse(
                sentence.localizedCaseInsensitiveContains(claim),
                "\(claim): an unreadable status claims nothing either way")
        }
    }

    /// **A card whose run nobody can describe is not Claude's.**
    ///
    /// `summary(for:) ?? .claude` was the default, and `.claude` is the one
    /// agent whose vocabulary transmits: an `allow` for a run that has left the
    /// fleet, or one the daemon has not described yet, went out on the wire.
    /// Unknown fails closed — every decision, not just the Codex ones.
    func testAnUnknownAgentAnswersNothing() async {
        let (model, wire) = model(link: "subscribed")
        // A card for a run the fleet has never heard of.
        let item = Self.approvalItem(sessionKey: "01ZZZZZZZZZZZZZZZZZZZZZZZZ", withOptions: true)
        for decision in [
            AnswerDecision.allow, .deny, .optionId("accept"), .text("no thanks"),
        ] {
            _ = await model.answer(item: item, decision: decision)
        }
        XCTAssertFalse(
            wire.types.contains("answer"),
            "no decision may be sent for a run whose agent is unknown")
    }

    /// **`.text` is Claude's deny-with-a-reason path**, which types free text
    /// into a composer Codex does not have. It was permitted only because the
    /// control is not drawn on a Codex card — a view fact standing in for a
    /// send-path guarantee.
    func testACodexSessionNeverTransmitsFreeText() async {
        let (model, wire) = model(link: "subscribed")
        let item = Self.approvalItem(sessionKey: key(), withOptions: true)
        _ = await model.answer(item: item, decision: .text("do it differently"))
        XCTAssertFalse(wire.types.contains("answer"))
    }

    // MARK: The line above the composer

    /// A Codex run's own outcome outranks the last Claude send: on a Codex run
    /// the Claude sentences describe machinery that is not there. A stop and a
    /// message share the one slot, the later act's outcome in it, and a message
    /// that landed leaves it empty.
    func testTheComposerLineShowsCodexsOwnOutcomeOverAClaudeSend() async throws {
        let (model, wire) = model(link: "subscribed")
        let typed = ComposeAttempt.refused("the composer is not on screen.")
        XCTAssertEqual(
            model.outcomeNote(for: key(), lastSend: typed)?.text, "Not typed: the composer is not on screen.",
            "nothing from Codex yet")

        wire.composeResult = .steered(turnID: "turn-9")
        _ = await model.composeToCodex(sessionKey: key(), text: "hello")
        XCTAssertNil(model.outcomeNote(for: key(), lastSend: typed), "a landed message says nothing")

        wire.interruptResult = .rejected(reason: "the turn already ended.")
        _ = await model.stopCodexTurn(sessionKey: key())
        let refused = try XCTUnwrap(CodexProse.interrupt(.rejected(reason: "the turn already ended.")))
        let stop = model.outcomeNote(for: key(), lastSend: typed)
        XCTAssertEqual(stop?.text, refused.oneLine)
        XCTAssertEqual(stop?.icon, refused.icon)
    }

    /// A landed send leaves the line above the field empty: a message typed into Claude, one typed earlier, and a
    /// Codex message that started a turn, joined one, or was a replay of one that did. The message appearing in the
    /// conversation is what says it went.
    func testALandedSendLeavesNoLine() async {
        let (claude, _) = model(link: "subscribed")
        XCTAssertNil(claude.outcomeNote(for: key(), lastSend: .sent(matched: "cc-1")))
        XCTAssertNil(claude.outcomeNote(for: key(), lastSend: .alreadyApplied(appliedAt: "2026-11-10T03:00:00Z")))

        let landed: [ComposeResult] = [
            .started(turnID: "turn-9"), .steered(turnID: "turn-9"), .duplicate(turnID: "turn-9", started: true),
            .duplicate(turnID: "turn-9", started: false),
        ]
        for (index, result) in landed.enumerated() {
            let (model, wire) = model(link: "subscribed")
            wire.composeResult = result
            _ = await model.composeToCodex(sessionKey: key(), text: "message \(index)")
            XCTAssertNil(model.outcomeNote(for: key(), lastSend: nil), "\(result)")
        }
    }

    /// Every outcome that is not a landed send reads, word for word, as it did before a landed send went quiet:
    /// a refusal or a message or stop nobody could account for.
    func testEveryOtherOutcomeReadsAsBefore() async {
        let unknown =
            "Answer not recognised. The computer answered with a status this app does not know (“quiesced”), so "
            + "what became of this is not something the app can say. Update the app, and check the computer."
        let messages: [(ComposeResult, String, ComposeProse.Tone, String)] = [
            (.rejected(reason: "the turn already ended."), "The computer refused this: the turn already ended.",
             .warning, "warning-fill"),
            (.indeterminate(reason: "written, outcome unknown"), "Sent, outcome unknown: written, outcome unknown",
             .warning, "question"),
            (.unknown(status: "quiesced"), unknown, .warning, "question"),
        ]
        for (result, text, tone, icon) in messages {
            let (model, wire) = model(link: "subscribed")
            wire.composeResult = result
            _ = await model.composeToCodex(sessionKey: key(), text: "hello")
            let note = model.outcomeNote(for: key(), lastSend: nil)
            XCTAssertEqual(note?.text, text, "\(result)")
            XCTAssertEqual(note?.tone, tone, "\(result)")
            XCTAssertEqual(note?.icon, icon, "\(result)")
        }
        let stops: [(InterruptResult, String, ComposeProse.Tone, String)] = [
            (.rejected(reason: "the turn already ended."), "The computer refused this: the turn already ended.",
             .warning, "warning-fill"),
            (.indeterminate(reason: "written, outcome unknown"), "Sent, outcome unknown: written, outcome unknown",
             .warning, "question"),
            (.unknown(status: "quiesced"), unknown, .warning, "question"),
        ]
        for (result, text, tone, icon) in stops {
            let (model, wire) = model(link: "subscribed")
            wire.interruptResult = result
            _ = await model.stopCodexTurn(sessionKey: key())
            let note = model.outcomeNote(for: key(), lastSend: nil)
            XCTAssertEqual(note?.text, text, "\(result)")
            XCTAssertEqual(note?.tone, tone, "\(result)")
            XCTAssertEqual(note?.icon, icon, "\(result)")
        }
    }

    /// A Stop has two replies: the acknowledgment to this app and the turn end every app receives.
    func testAConfirmedStopAppearsOnceAcrossTheTimelineAndComposer() async throws {
        let recording = try XCTUnwrap(WireRecording.json("declined-command-wire") as? [String: Any])
        let frames = try XCTUnwrap(recording["frames"] as? [[String: Any]])
        let codex = try XCTUnwrap(try WireRecording.decode(frames.compactMap { $0["event"] as? [String: Any] })
            .first(where: \.isStoppedTurnEnd))
        let claude = try WireRecording.events("sdk-session-events", through: .max)
        let stoppedTurn = try XCTUnwrap(claude.first(where: \.isStoppedTurnEnd)?.turnID)
        let acp = try WireRecording.decode([[
            "kind": "turn_complete", "seq": 2, "session_id": "cc-1", "ts": "2026-09-04T21:32:00.000Z",
            "source": "acp", "turn_id": "turn-9", "payload": ["stop_reason": "cancelled"],
        ]])

        for agent in StartAgent.allCases {
            let (model, wire) = model(link: "subscribed", agent: agent.rawValue, claudeInterrupt: true)
            wire.interruptResult = .aborted(turnID: "turn-9")
            let result = await model.stopCodexTurn(sessionKey: key())
            XCTAssertEqual(result, wire.interruptResult, agent.rawValue)
            let events: [Event]
            switch agent {
            case .codex: events = [codex]
            case .claude: events = claude.filter { $0.turnID == stoppedTurn }
            default: events = acp
            }
            let rows = TimelineBuilder.drawn(TimelineBuilder.build(events)).compactMap { item -> String? in
                guard case .notice(let notice) = item.content, notice.kind == .turnInterrupted || notice.kind == .turnComplete
                else { return nil }
                return notice.title
            }
            let note = model.outcomeNote(for: key(), lastSend: nil)
            XCTAssertEqual(rows + [note?.text].compactMap { $0 }, ["Stopped"], agent.rawValue)
        }
    }

    /// **A send retires the stale Stop note (round 1, F3).** After a Claude Stop the outcome sits
    /// in the shared slot until a new turn registers; the resend the hand-back invites may not
    /// answer, so no new turn rotates it away — the send itself must. Codex does this in
    /// `beginCompose`; the Claude send path does it in `sendUnchecked`.
    /// Must-fail without the reset: `outcomeNote` keeps returning the stop note over the send.
    func testAHostedClaudeSendRetiresTheStaleStopNote() async {
        let (model, wire) = model(
            link: "subscribed", agent: "claude", claudeInterrupt: true)
        wire.interruptResult = .rejected(reason: "the turn already ended.")
        _ = await model.stopCodexTurn(sessionKey: key())
        XCTAssertEqual(
            model.outcomeNote(for: key(), lastSend: nil)?.text, "The computer refused this: the turn already ended.",
            "precondition: the stop outcome shows right after Stop")

        model.connection.sendStub = { message in
            MainActor.assumeIsolated { wire.frames.append(message) }
            throw ConnectionError.sentButUnanswered
        }
        let attempt = await model.send(text: "and the docs", to: key())
        XCTAssertNotEqual(
            model.outcomeNote(for: key(), lastSend: attempt)?.text,
            "The computer refused this: the turn already ended.",
            "a send retires the stale stop note so it cannot shadow the send's own outcome")
    }

    /// Why a Codex run cannot be sent to: the draft's own ceiling first, then
    /// the run's availability. With neither, a run that can only be observed
    /// says so and offers "Why?".
    func testWhySendingToACodexRunCannotWork() async throws {
        let (model, _) = model(link: "subscribed")
        XCTAssertNil(model.sendBlockedReason(for: key(), draft: "hello"))
        XCTAssertNil(model.standingNote(for: key(), draft: "hello"))

        let long = String(repeating: "a", count: 8193)
        XCTAssertTrue(ComposeDraft(text: long).isOverCeiling)
        let ceiling = try XCTUnwrap(ComposeDraft(text: long).blockedReason)
        XCTAssertEqual(
            model.standingNote(for: key(), draft: long),
            ComposeProse.Note(text: ceiling, tone: .warning, icon: "warning-circle-fill"))

        let (unlinked, _) = self.model(link: "none")
        let unavailable = try XCTUnwrap(unlinked.composeUnavailable(for: key()))
        XCTAssertEqual(unlinked.sendBlockedReason(for: key(), draft: "hello"), unavailable)
        XCTAssertEqual(
            unlinked.sendBlockedReason(for: key(), draft: long), ceiling, "the draft's own ceiling comes first")

        model.adoptSummariesForTesting([
            Self.summary(uid: key(), agent: "codex", link: "subscribed", runLink: "detached")
        ])
        XCTAssertNil(model.sendBlockedReason(for: key(), draft: "hello"))
        XCTAssertEqual(
            model.standingNote(for: key(), draft: "hello"),
            ComposeProse.Note(
                text: "Observe only. The computer has lost its link to this session. It can be answered again once the link is back.",
                tone: .neutral, icon: nil, offersWhy: true))
    }

    /// "Observe only" says the run's own reason it cannot be answered from here, the capability rule's sentence, for
    /// each reason a Codex run with a reply box can have: its link to the run lost, and a computer that can't promise an
    /// answer reaches the agent. (An ended run takes no reply, so it shows no box and no note: `takesNoReply`.)
    func testObserveOnlySaysTheRunsOwnReason() throws {
        let (model, _) = model(link: "subscribed")
        func note(_ summary: SessionSummary) -> String? {
            model.adoptSummariesForTesting([summary])
            return model.standingNote(for: key(), draft: "hello")?.text
        }
        XCTAssertEqual(
            note(Self.summary(uid: key(), agent: "codex", link: "subscribed", runLink: "detached")),
            "Observe only. The computer has lost its link to this session. It can be answered again once the link is back.")
        model.connection.simulateCapabilitiesForTesting(
            Capabilities(
                canApproveReliably: false, sendText: true,
                extra: ["codex_interrupt": .bool(true), "codex_compose": .bool(true)]),
            minor: 19)
        XCTAssertEqual(
            note(Self.summary(uid: key(), agent: "codex", link: "subscribed")),
            "Observe only. The computer can’t promise an answer will reach the agent.")
    }

    /// Why a Claude run cannot be typed into: the link first, then a computer
    /// that takes no typed text, then the run itself. A run that cannot be
    /// answered says why, not merely "observe only".
    func testWhySendingToAClaudeRunCannotWork() throws {
        let (model, _) = model(link: "none", agent: "claude")
        XCTAssertNil(model.sendBlockedReason(for: key(), draft: "hello"))
        let detached = Self.summary(uid: key(), agent: "claude", link: "none", runLink: "detached")
        model.adoptSummariesForTesting([detached])
        let runReason = try XCTUnwrap(
            FleetStatusRule.capability(summary: detached, capabilities: model.connection.capabilities).reason)
        XCTAssertEqual(
            model.standingNote(for: key(), draft: "hello"),
            ComposeProse.Note(text: runReason, tone: .warning, icon: "warning-circle-fill"))
        model.connection.simulateCapabilitiesForTesting(
            Capabilities(canApproveReliably: true, sendText: false, extra: [:]), minor: 19)
        XCTAssertEqual(
            model.sendBlockedReason(for: key(), draft: "hello"), "The computer’s CodeConnect can’t take typed text.")
        model.connection.setPhaseForTesting(.connecting)
        let link = try XCTUnwrap(model.linkHealth.disabledReason)
        XCTAssertEqual(model.sendBlockedReason(for: key(), draft: "hello"), link, "the link's reason comes first")
    }

    /// A Codex run takes every draft as a message, a leading slash included;
    /// a Claude run answers its own commands before anything is typed.
    func testACodexRunTakesEveryDraftAsAMessageAndClaudeAnswersItsCommands() {
        let (codex, _) = model(link: "subscribed")
        XCTAssertEqual(codex.submission(of: "/model opus", to: key()), .codex)
        let (claude, _) = model(link: "none", agent: "claude")
        XCTAssertEqual(claude.submission(of: "hello", to: key()), .claude)
        guard case .command(.nativeModel) = claude.submission(of: "/model opus", to: key()) else {
            return XCTFail("/model opens the model control on a Claude run")
        }
    }

    /// An Antigravity run takes its words as typed, but a typed `/compact` opens Compact's own controls with its
    /// words, as on a Claude run: typed through, the sender would refuse it.
    func testAnAntigravityRunOpensCompactForATypedCompact() {
        let (agy, _) = model(link: "none", agent: "antigravity")
        XCTAssertEqual(
            agy.submission(of: "/compact keep the plan", to: key()),
            .command(.nativeCompact(prefillInstructions: "keep the plan")))
        XCTAssertEqual(agy.submission(of: "/compact", to: key()), .command(.nativeCompact(prefillInstructions: "")))
        XCTAssertEqual(agy.submission(of: "/clear", to: key()), .claude, "agy has no clear")
        XCTAssertEqual(agy.submission(of: "hello", to: key()), .claude)
    }

    /// **A reply typed while the last send was out is the next message, not this
    /// one.** A landed send empties the composer only when the box still holds
    /// exactly the words that were sent; an edit made while the send was in flight
    /// stays. The Mac guards the identical paths (`Composer.swift`,
    /// `kept.reply == draft`), and the iPhone `send()`/`sendToCodex()` landed
    /// clears route through this rule. The rendered path is not driven here (a
    /// deterministic held-ack UI harness was out of proportion to the guard); this
    /// pins the decision the clears call. Mutant: make `landedSendConsumesDraft`
    /// ignore the edit (return `true`) and the kept-edit assertion fails — the
    /// typed-ahead message is lost, which is the shipped defect.
    func testALandedSendEmptiesTheBoxOnlyIfItStillHoldsWhatWasSent() {
        // No edit while the send was out: the words that landed are consumed.
        XCTAssertTrue(
            SessionDetailView.landedSendConsumesDraft(
                current: "Run the tests", submitted: "Run the tests"),
            "an unchanged draft is the message that landed, so the box empties")
        // A new message typed while the send was out: it is kept.
        XCTAssertFalse(
            SessionDetailView.landedSendConsumesDraft(
                current: "and check lint too", submitted: "Run the tests"),
            "a reply typed while the send was out is the next message and stays")
        // Exact match only: a draft differing by a trailing space is still an edit.
        XCTAssertFalse(
            SessionDetailView.landedSendConsumesDraft(
                current: "Run the tests ", submitted: "Run the tests"),
            "the box empties on an exact match, never a near one")
    }

    private static func approvalItem(sessionKey: String, withOptions: Bool) -> ApprovalItem {
        let input =
            withOptions
            ? #"{"command":"ls","options":[{"id":"accept","label":"Yes"}]}"#
            : #"{"command":"ls"}"#
        let display = "command\n\(input)"
        let card = ApprovalCard(
            requestID: "rid", payloadHash: "h", toolName: "command",
            toolInput: try! JSONDecoder().decode(JSONValue.self, from: Data(input.utf8)),
            displayText: display, permissionSuggestions: nil,
            permissionMode: nil, risk: nil)
        return ApprovalItem(
            card: card, requestedAt: Date(), sessionKey: sessionKey, outcome: nil,
            codexResolution: nil, risk: nil)
    }

    // MARK: F2 — a Stop drops the cancelled send's retry identity, so the resend is fresh

    /// **A send a Stop cancelled re-sends fresh.** An unanswered send keeps its identity so a
    /// retry is the recognisable one the daemon replays. But a `send_not_sent {reason:"stopped"}`
    /// says the daemon dropped it — the identity is cleared by its request id, so the text handed
    /// back to the composer goes as a NEW send and not the "already applied" the retry would get.
    func testASendAStopCancelledDropsItsRetryIdentity() async throws {
        let (model, wire) = model(link: "subscribed", agent: "claude", claudeInterrupt: true)
        model.connection.sendStub = { message in
            MainActor.assumeIsolated { wire.frames.append(message) }
            throw ConnectionError.sentButUnanswered
        }
        _ = await model.send(text: "and the docs", to: key())
        XCTAssertTrue(
            model.holdsSendIdentity(text: "and the docs", to: key()),
            "an unanswered send keeps its identity, so a resend is the recognisable retry")

        let frame = try XCTUnwrap(wire.frames.last, "the send left a frame")
        let object = try XCTUnwrap(
            try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(frame)).objectValue)
        let requestID = try XCTUnwrap(object["request_id"]?.stringValue, "the send carried a request id")

        model.connection.injectForTesting(.event(try sendNotSentStopped(requestID: requestID)))
        XCTAssertFalse(
            model.holdsSendIdentity(text: "and the docs", to: key()),
            "the stopped send's identity is dropped: the handed-back text re-sends fresh")
    }

    /// **B5 regression:** without a Stop, an unanswered send KEEPS its identity — only a
    /// `send_not_sent` notice drops one. Dropping it otherwise would re-type the same words.
    func testAnUnconfirmedSendKeepsItsIdentityWithoutAStop() async throws {
        let (model, wire) = model(link: "subscribed", agent: "claude", claudeInterrupt: true)
        model.connection.sendStub = { message in
            MainActor.assumeIsolated { wire.frames.append(message) }
            throw ConnectionError.sentButUnanswered
        }
        _ = await model.send(text: "and the docs", to: key())
        XCTAssertTrue(
            model.holdsSendIdentity(text: "and the docs", to: key()),
            "no stop notice: the identity is kept and the resend retries under it (B5)")
    }

    private func sendNotSentStopped(requestID: String) throws -> Event {
        let idJSON = JSONValue.string(requestID).canonicalJSONString
        let json = """
            {"seq":9,"session_uid":"\(key())","session_id":"cc-1","ts":"2026-09-04T21:32:00.000Z",
             "kind":"notification","source":"daemon",
             "payload":{"notification_type":"send_not_sent","request_id":\(idJSON),"reason":"stopped",
             "message":"Not sent: stopped"}}
            """
        return try JSONDecoder().decode(Event.self, from: Data(json.utf8))
    }
}
