import XCTest

@testable import CodeConnectKit

@MainActor
final class ProviderHandoffFlowTests: XCTestCase {
    private let codex = StartModelChoice(agent: .codex, model: "gpt-6-luna", label: "GPT-6-Luna", detail: nil)
    private let ready = HandoffResult.preview(token: "t1", brief: "Handoff from Claude Code\nUser: hi", mode: "default", omitted: false)

    /// A flow whose computer answers `previewed`, then each confirmation with the next of `confirmed`, and which says what
    /// it was asked to confirm.
    private func flow(
        previewed: HandoffResult, confirmed: [Result<HandoffResult, Error>] = [], sent: Box = Box()
    ) -> ProviderHandoffFlow {
        var answers = confirmed
        return ProviderHandoffFlow(
            choice: codex, replyIsRunning: { sent.running }, preview: { previewed },
            confirm: { shown in
                sent.confirmed.append((shown.token, shown.brief))
                return try answers.removeFirst().get()
            },
            cancel: { _ in
                XCTFail("nobody cancelled")
                return .unknown(status: "x")
            })
    }

    /// A flow whose confirmation waits for the reply to end: it stays asked until the test answers it through `sent`,
    /// and each cancel is answered with the next of `cancels`.
    private func waitingFlow(_ sent: Box, cancels: [Result<HandoffResult, Error>] = []) -> ProviderHandoffFlow {
        var answers = cancels
        let summary = ready
        return ProviderHandoffFlow(
            choice: codex, replyIsRunning: { sent.running }, preview: { summary },
            confirm: { shown in
                sent.confirmed.append((shown.token, shown.brief))
                return try await withCheckedThrowingContinuation { sent.waiting = $0 }
            },
            cancel: { shown in
                sent.cancelled.append(shown.token)
                return try answers.removeFirst().get()
            })
    }

    final class Box {
        var confirmed: [(String, String)] = []
        var cancelled: [String] = []
        /// The conversation's reply is running.
        var running = false
        /// The confirmation that waits for its answer.
        var waiting: CheckedContinuation<HandoffResult, Error>?
    }

    /// Opens a flow on a running reply, reads its summary and presses Continue: it returns once the computer holds the
    /// confirmation.
    private func confirmedWhileRunning(_ flow: ProviderHandoffFlow, _ sent: Box) async -> Task<Void, Never> {
        sent.running = true
        await flow.begin()
        read(flow)
        let pressed = Task { await flow.continueWithBrief() }
        while sent.waiting == nil { await Task.yield() }
        return pressed
    }

    private func read(_ flow: ProviderHandoffFlow) {
        flow.briefViewport(400)
        flow.briefEnd(300)
    }

    func testTheSummaryCannotBeConfirmedUntilItsEndHasBeenOnScreen() async {
        let sent = Box()
        let flow = flow(previewed: ready, confirmed: [.success(.started(sessionUID: "u2", cwd: nil))], sent: sent)
        await flow.begin()
        XCTAssertFalse(flow.canContinue)
        await flow.continueWithBrief()
        XCTAssertTrue(sent.confirmed.isEmpty, "a summary nobody has read to its end is not sent")
        flow.briefViewport(400)
        XCTAssertFalse(flow.canContinue, "an unmeasured end is not read")
        flow.briefEnd(900)
        XCTAssertFalse(flow.canContinue, "its end below the visible edge is not read")
        flow.briefEnd(300)
        XCTAssertTrue(flow.canContinue)
        flow.briefEnd(900)
        XCTAssertTrue(flow.canContinue, "scrolling back up does not unread it")
    }

    /// A summary that fits in the card is read to its end whichever of its two measurements arrives first: the Mac's card
    /// measured the end before it knew its own height and never judged again, so Continue stayed disabled for any summary
    /// that did not scroll (measured on the real app, 403 bytes).
    func testASummaryThatFitsIsReadWhicheverEdgeArrivesFirst() async {
        let endFirst = flow(previewed: ready, confirmed: [])
        await endFirst.begin()
        endFirst.briefEnd(300)
        XCTAssertFalse(endFirst.canContinue, "its height is not known yet")
        endFirst.briefViewport(400)
        XCTAssertTrue(endFirst.canContinue, "the height arrived after the end: it fits, so it is read")

        let heightFirst = flow(previewed: ready, confirmed: [])
        await heightFirst.begin()
        heightFirst.briefViewport(400)
        heightFirst.briefEnd(300)
        XCTAssertTrue(heightFirst.canContinue)

        let none = flow(previewed: ready, confirmed: [])
        await none.begin()
        none.briefViewport(0)
        none.briefEnd(300)
        XCTAssertFalse(none.canContinue, "a layout that has not happened reads nothing")
    }

    /// A long summary stays unread until its end is in view, and a card that grows taller brings the end into view.
    func testALongSummaryIsReadWhenItsEndComesIntoView() async {
        let long = flow(previewed: ready, confirmed: [])
        await long.begin()
        long.briefViewport(240)
        long.briefEnd(900)
        XCTAssertFalse(long.canContinue)
        long.briefViewport(1000)
        XCTAssertTrue(long.canContinue, "the card grew until the end is inside it")
    }

    func testContinueSendsExactlyTheTextAndTokenShownAndOnlyOnce() async {
        let sent = Box()
        let flow = flow(previewed: ready, confirmed: [.success(.started(sessionUID: "u2", cwd: nil))], sent: sent)
        await flow.begin()
        read(flow)
        await flow.continueWithBrief()
        await flow.continueWithBrief()
        XCTAssertEqual(sent.confirmed.count, 1)
        XCTAssertEqual(sent.confirmed[0].0, "t1")
        XCTAssertEqual(sent.confirmed[0].1, "Handoff from Claude Code\nUser: hi")
        XCTAssertEqual(flow.step, .started(sessionUID: "u2"))
    }

    func testAFlowNobodyConfirmsSendsNothing() async {
        let sent = Box()
        let flow = flow(previewed: ready, sent: sent)
        await flow.begin()
        read(flow)
        XCTAssertTrue(sent.confirmed.isEmpty, "the preview and its reading send nothing")
        guard case .ready = flow.step else { return XCTFail("\(flow.step)") }
    }

    func testTheComputersRefusalIsShownInItsWordsAndNothingCanBeConfirmed() async {
        let sent = Box()
        let flow = flow(previewed: .refused(detail: "Answer the card that is waiting first."), sent: sent)
        await flow.begin()
        XCTAssertEqual(flow.step, .refused("Answer the card that is waiting first."))
        read(flow)
        await flow.continueWithBrief()
        XCTAssertTrue(sent.confirmed.isEmpty)
    }

    func testALinkThatCannotAskIsARefusalInItsOwnWords() async {
        let flow = ProviderHandoffFlow(
            choice: codex, replyIsRunning: { false }, preview: { throw ConnectionError.notConnected },
            confirm: { _ in .unknown(status: "x") }, cancel: { _ in .unknown(status: "x") })
        await flow.begin()
        XCTAssertEqual(flow.step, .refused(ConnectionError.notConnected.localizedDescription))
    }

    func testAnswersAfterTheConfirmationAreEachShownAsWhatTheyAre() async {
        for (answer, expected) in [
            (Result<HandoffResult, Error>.success(.uncertain(sessionUID: "u2", detail: "Not answered yet.")),
                ProviderHandoffFlow.Step.uncertain(sessionUID: "u2", detail: "Not answered yet.")),
            (.success(.refused(detail: "Codex is signed out.")), .refused("Codex is signed out.")),
            (.failure(ConnectionError.sentButUnanswered), .uncertain(sessionUID: nil, detail: HandoffWords.unanswered)),
            (.failure(ConnectionError.notConnected), .refused(ConnectionError.notConnected.localizedDescription)),
            (.success(.unknown(status: "later")), .refused(HandoffWords.unknownAnswer)),
        ] {
            let flow = flow(previewed: ready, confirmed: [answer])
            await flow.begin()
            read(flow)
            await flow.continueWithBrief()
            XCTAssertEqual(flow.step, expected)
        }
    }

    // MARK: A reply that is still running

    func testASummaryMadeWhileTheReplyRunsSaysSoUntilThatReplyEnds() async {
        let sent = Box()
        sent.running = true
        let flow = flow(previewed: ready, sent: sent)
        XCTAssertFalse(flow.replyRunning, "nothing is up yet")
        await flow.begin()
        guard case .ready = flow.step else { return XCTFail("a summary is made while a reply runs: \(flow.step)") }
        XCTAssertTrue(flow.replyRunning)
        sent.running = false
        XCTAssertFalse(flow.replyRunning, "the reply ended: the page's sentence goes")
        let quiet = Box()
        let other = self.flow(previewed: ready, sent: quiet)
        await other.begin()
        XCTAssertFalse(other.replyRunning, "a conversation whose reply has ended has nothing to say")
    }

    func testContinueWhileTheReplyRunsWaitsForTheComputerAndSendsOnce() async {
        let sent = Box()
        let flow = waitingFlow(sent)
        let pressed = await confirmedWhileRunning(flow, sent)
        guard case .sending = flow.step else { return XCTFail("\(flow.step)") }
        XCTAssertTrue(flow.replyRunning, "the sentence stays while the confirmed summary waits")
        XCTAssertTrue(flow.canCancel)
        await flow.continueWithBrief()
        XCTAssertEqual(sent.confirmed.count, 1, "a second press while it waits sends nothing")
        sent.running = false
        sent.waiting?.resume(returning: .started(sessionUID: "u2", cwd: nil))
        await pressed.value
        XCTAssertEqual(flow.step, .started(sessionUID: "u2"))
        XCTAssertEqual(sent.confirmed.count, 1)
    }

    func testCancelWhileTheConfirmationWaitsSendsTheTokenAndLeavesTheConversationAlone() async {
        let sent = Box()
        let flow = waitingFlow(sent, cancels: [.success(.refused(detail: HandoffWords.cancelled))])
        let pressed = await confirmedWhileRunning(flow, sent)
        await flow.cancelWaiting()
        XCTAssertEqual(sent.cancelled, ["t1"], "the cancel names the summary that was confirmed")
        XCTAssertEqual(flow.step, .cancelled)
        sent.waiting?.resume(returning: .refused(detail: HandoffWords.cancelled))
        await pressed.value
        XCTAssertEqual(flow.step, .cancelled, "the waiting confirmation's own answer is not shown as a refusal")
    }

    func testTheWaitingConfirmationsCancelledAnswerIsNotAnErrorEvenBeforeTheCancelIsAnswered() async {
        let sent = Box()
        let flow = waitingFlow(sent)
        let pressed = await confirmedWhileRunning(flow, sent)
        sent.waiting?.resume(returning: .refused(detail: HandoffWords.cancelled))
        await pressed.value
        XCTAssertEqual(flow.step, .cancelled)
    }

    func testACancelThatComesTooLateKeepsTheWaitAndShowsNoError() async {
        let sent = Box()
        let tooLate = "Too late to cancel: the new session has started."
        let flow = waitingFlow(sent, cancels: [.success(.refused(detail: tooLate))])
        let pressed = await confirmedWhileRunning(flow, sent)
        await flow.cancelWaiting()
        guard case .sending = flow.step else { return XCTFail("\(flow.step)") }
        sent.waiting?.resume(returning: .started(sessionUID: "u2", cwd: nil))
        await pressed.value
        XCTAssertEqual(flow.step, .started(sessionUID: "u2"), "the handoff went through, as the computer then said")
    }

    func testACancelThatCannotBeSentKeepsTheWait() async {
        let sent = Box()
        let flow = waitingFlow(sent, cancels: [.failure(ConnectionError.notConnected)])
        let pressed = await confirmedWhileRunning(flow, sent)
        await flow.cancelWaiting()
        guard case .sending = flow.step else { return XCTFail("\(flow.step)") }
        sent.waiting?.resume(throwing: ConnectionError.sentButUnanswered)
        await pressed.value
        XCTAssertEqual(flow.step, .uncertain(sessionUID: nil, detail: HandoffWords.unanswered))
    }

    func testOnceTheReplyHasEndedNothingIsLeftToCancel() async {
        let sent = Box()
        let flow = waitingFlow(sent, cancels: [.success(.refused(detail: HandoffWords.cancelled))])
        let pressed = await confirmedWhileRunning(flow, sent)
        sent.running = false
        XCTAssertFalse(flow.replyRunning)
        XCTAssertFalse(flow.canCancel)
        await flow.cancelWaiting()
        XCTAssertTrue(sent.cancelled.isEmpty, "the handoff has begun: no cancel is sent")
        sent.waiting?.resume(returning: .started(sessionUID: "u2", cwd: nil))
        await pressed.value
    }

    func testAConfirmationOnAConversationThatIsNotRunningCannotBeCancelled() async {
        let sent = Box()
        let flow = waitingFlow(sent)
        await flow.begin()
        read(flow)
        let pressed = Task { await flow.continueWithBrief() }
        while sent.waiting == nil { await Task.yield() }
        XCTAssertFalse(flow.canCancel)
        sent.waiting?.resume(returning: .started(sessionUID: "u2", cwd: nil))
        await pressed.value
    }

    func testTheWaitsSentencesAreTheScreensAndTheComputers() {
        XCTAssertEqual(HandoffWords.cancelled, "Cancelled. This conversation is unchanged.")
        XCTAssertEqual(
            HandoffWords.replyRunning,
            "This summary includes what the running reply has said so far, and is sent when that reply ends.")
    }

    func testTheConfirmationNamesTheAgentTheModelAndTheModeAndSaysOnlyTheSummaryIsSent() {
        XCTAssertEqual(HandoffWords.title("Codex"), "Continue with Codex")
        XCTAssertEqual(
            HandoffWords.sentence(agent: "Codex", model: "GPT-6-Luna", mode: "Ask before edits"),
            "Codex starts in this folder with GPT-6-Luna, set to Ask before edits. Only the summary below is sent.")
        XCTAssertEqual(
            HandoffWords.sentence(agent: "Copilot", model: "GPT-6", mode: nil),
            "Copilot starts in this folder with GPT-6. Only the summary below is sent.")
    }

    func testTheSizeIsASentenceOfItsOwn() {
        let brief = String(repeating: "a", count: 3000)
        XCTAssertEqual(HandoffWords.size(brief), "The summary is \(Attachment.sizeText(3000)).")
    }

    // MARK: The conversation and its notices

    private func event(_ seq: Int, kind: String, payload: String) throws -> Event {
        try JSONDecoder().decode(
            Event.self,
            from: Data(
                #"{"kind":"\#(kind)","payload":\#(payload),"seq":\#(seq),"session_id":"s1","session_uid":"s1","source":"daemon","ts":"2026-12-11T10:00:0\#(seq).000Z"}"#
                    .utf8))
    }

    func testTheComputersNoticeIsALineThatPointsToTheOtherSession() throws {
        let to = try event(
            1, kind: "notification",
            payload:
                #"{"message":"Continued in Codex","notification_type":"provider_handoff","direction":"to","session_uid":"u2","agent":"codex"}"#
        )
        let from = try event(
            2, kind: "notification",
            payload:
                #"{"message":"Continued from Claude Code","notification_type":"provider_handoff","direction":"from","session_uid":"u0","agent":"claude"}"#
        )
        let lines = TimelineBuilder.build([to, from]).compactMap { item -> (String, String?)? in
            if case .notice(let notice) = item.content { (notice.title, notice.continuation) } else { nil }
        }
        XCTAssertEqual(lines.map(\.0), ["Continued in Codex", "Continued from Claude Code"])
        XCTAssertEqual(lines.map(\.1), ["u2", "u0"])
    }

    /// The conversation moved on by itself: the person did not end the old session, so it never says "You ended this
    /// session"; a session the person ends after continuing from another one still says so.
    func testASessionTheConversationMovedOutOfDoesNotSayThePersonEndedIt() throws {
        let person = #"{"exit_code":null,"reason":"Stopped","ended_by":"person"}"#
        func lines(_ events: [Event]) -> [String] {
            TimelineBuilder.build(events).compactMap { item -> String? in
                if case .notice(let notice) = item.content { notice.title } else { nil }
            }
        }
        let to = try event(
            1, kind: "notification",
            payload:
                #"{"message":"Continued in Codex","notification_type":"provider_handoff","direction":"to","session_uid":"u2","agent":"codex"}"#
        )
        let from = try event(
            1, kind: "notification",
            payload:
                #"{"message":"Continued from Claude Code","notification_type":"provider_handoff","direction":"from","session_uid":"u0","agent":"claude"}"#
        )
        let end = try event(2, kind: "session_end", payload: person)
        XCTAssertEqual(lines([to, end]), ["Continued in Codex", "Session ended"])
        XCTAssertEqual(lines([from, end]), ["Continued from Claude Code", "You ended this session"])
        XCTAssertEqual(lines([end]), ["You ended this session"])
    }

    func testANoticeThatNamesNoSessionIsDrawnAsAnyOtherNotice() throws {
        let broken = try event(
            1, kind: "notification",
            payload: #"{"message":"Continued in Codex","notification_type":"provider_handoff"}"#)
        let lines = TimelineBuilder.build([broken]).compactMap { item -> String? in
            if case .notice(let notice) = item.content, notice.continuation == nil { notice.title } else { nil }
        }
        XCTAssertEqual(lines, ["Provider Handoff"])
    }

    // MARK: The conversation the picker asks about

    private func staged(cache: EventCache = EventCache()) async -> AppModel {
        let service = Keychain.service
        Keychain.service = nil
        defer { Keychain.service = service }
        let model = AppModel(cache: cache)
        model.connection.simulateCapabilitiesForTesting(Capabilities(extra: ["provider_handoff": .bool(true)]), minor: 89)
        model.connection.simulateConnectedForTesting()
        for frame in Fixtures.frames(variant: .picker) { model.connection.injectForTesting(frame) }
        for _ in 0..<250 where model.shown(for: "fx-1")?.timeline.isEmpty != false { try? await Task.sleep(for: .milliseconds(20)) }
        return model
    }

    func testAConversationHasSomethingToCarryOnceItsHistoryHoldsAMessage() async {
        let model = await staged()
        XCTAssertTrue(model.hasConversation("fx-1"), "a run with a finished turn")
        XCTAssertFalse(model.hasConversation("nothing-here"), "a run this app holds no history of")
    }

    func testAPickContinuesTheConversationOnlyWhereThereIsOneAndTheComputerCanMakeTheSummary() async {
        let model = await staged()
        XCTAssertTrue(model.continuesConversation("fx-1"))
        XCTAssertFalse(model.continuesConversation("nothing-here"), "nothing to carry: a new session, as before")
        model.connection.simulateCapabilitiesForTesting(Capabilities(), minor: 88)
        XCTAssertFalse(model.continuesConversation("fx-1"), "a computer that cannot make the summary: a new session")
    }

    func testTheSummaryIsAskedForByTheSessionsOwnNameTheAgentAndTheModel() async throws {
        let model = await staged()
        var sent: [ClientMessage] = []
        model.connection.sendStub = { sent.append($0) }
        let uid = try XCTUnwrap(model.summary(for: "fx-1")?.sessionUID)
        let flow = try XCTUnwrap(model.continueConversation("fx-1", with: codex))
        let asked = Task { await flow.begin() }
        while sent.isEmpty { await Task.yield() }
        guard case .previewHandoff(let session, _, let agent, let modelName) = sent[0] else { return XCTFail("\(sent)") }
        XCTAssertEqual([session, agent, modelName], [uid, "codex", "gpt-6-luna"])
        asked.cancel()
        let anyDefault = StartModelChoice(agent: .codex, model: nil, label: "Default", detail: nil)
        sent = []
        let second = try XCTUnwrap(model.continueConversation("fx-1", with: anyDefault))
        let again = Task { await second.begin() }
        while sent.isEmpty { await Task.yield() }
        guard case .previewHandoff(_, _, _, let none) = sent[0] else { return XCTFail("\(sent)") }
        XCTAssertEqual(none, "default", "a Default names no model; the computer says so in its words")
        again.cancel()
        XCTAssertNil(model.continueConversation("nothing-here", with: codex))
    }

    func testAConversationsReplyIsRunningFromItsPromptUntilItsTurnEnds() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = await staged(cache: EventCache(root: folder))
        XCTAssertFalse(model.replyIsRunning("fx-1"), "a run with a finished turn")
        XCTAssertFalse(model.replyIsRunning("nothing-here"))
        let next = PickerFixture.events(of: PickerFixture.fleet[0], now: Date()).count + 1
        let prompt = try XCTUnwrap(
            Fixtures.decode(
                #"{"type":"event","event":{"seq":\#(next),"session_id":"fx-1","ts":"2026-12-11T10:00:00.000Z","kind":"user_message","source":"daemon","payload":{"text":"go on"}}}"#
            ))
        model.connection.injectForTesting(prompt)
        for _ in 0..<250 where !model.replyIsRunning("fx-1") { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(model.replyIsRunning("fx-1"), "a prompt after the last turn starts the next one")
    }
}
