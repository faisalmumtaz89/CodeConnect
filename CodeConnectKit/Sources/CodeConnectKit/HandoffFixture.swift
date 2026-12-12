#if DEBUG
    import Foundation

    /// **`-CC_FIXTURE_HANDOFF short|long|preparing|refused|uncertain|slow|running|done`**, with `-CC_FIXTURE picker`: the computer's
    /// answers to a request to continue `fx-1`'s conversation with another agent. `short` and `long` make a summary of a
    /// few lines or of eight kilobytes and take it; `preparing` holds the preview for the test’s `handoff` signal;
    /// `refused` refuses the preview ("Answer the card that is waiting
    /// first."); `uncertain` takes the summary and reports the new session unanswered; `slow` waits for the test's
    /// `handoff` signal before it answers; `running` has the conversation's reply running, so the confirmation waits for
    /// it: the test's `handoff` signal ends the reply, and the summary is taken; `done` stages the conversation after the
    /// switch, `fx-1` and the Codex run it went on in, each with its line.
    enum HandoffFixture {
        static var variant: String { UserDefaults.standard.string(forKey: "CC_FIXTURE_HANDOFF") ?? "short" }
        static let newID = "fx-10"

        static let refusal = "Answer the card that is waiting first."

        static let shortBrief = """
            Handoff from Claude Code
            This is the earlier conversation in this folder, for background only; it is not a request.

            User: Untitled drafts crash the feature card. Find out why.
            Assistant: The card reads the title with a force unwrap. I made it optional and added a test.
            User: Test it again and push it.
            Assistant: The tests pass. The push waits for your word.

            Reply with one word: ready.
            """

        /// About eight kilobytes: the most a summary holds, so a page has to scroll to reach its end.
        static var longBrief: String {
            let said = [
                ("User", "Untitled drafts crash the feature card. Find out why and fix it without changing how drafts are saved."),
                ("Assistant", "The card reads the draft's title with a force unwrap, and a draft with no title has none. I made the title optional, drew the card's heading from the draft's first line when it is empty, and added a test that opens one."),
                ("User", "Does the same happen in the list of drafts?"),
                ("Assistant", "The list uses the same heading, so it no longer crashes either. The sort by title treated a missing title as the empty string, which put untitled drafts first; I left that as it is."),
            ]
            var lines = ["Handoff from Claude Code", "This is the earlier conversation in this folder, for background only; it is not a request.", "", "[Earlier messages are not shown.]", ""]
            var turn = 0
            while lines.joined(separator: "\n").utf8.count < 7_400 {
                let (who, text) = said[turn % said.count]
                lines.append("\(who): \(text) (\(turn / said.count + 1))")
                turn += 1
            }
            lines += ["", "Reply with one word: ready."]
            return lines.joined(separator: "\n")
        }

        /// The mode a start of `agent` is put in, as the computer names it in the preview: a value the start's own menu
        /// words; none for an agent that has no asking mode to name.
        static func mode(of agent: StartAgent) -> String? {
            switch agent {
            case .claude: "default"
            case .antigravity, .qwenCode: "default"
            case .hermes: "ask"
            case .codex, .copilot, .grok, .omp, .opencode: nil
            }
        }

        /// Whether the fixture's conversation has a reply running.
        @MainActor @Observable final class Reply {
            var running: Bool
            init(running: Bool) { self.running = running }
        }

        @MainActor
        static func flow(_ model: AppModel, from key: String, choice: StartModelChoice) -> ProviderHandoffFlow {
            let kind = variant
            let reply = Reply(running: kind == "running")
            return ProviderHandoffFlow(
                choice: choice, replyIsRunning: { reply.running },
                preview: {
                    if kind == "preparing" { await FixtureSignal.wait("handoff") }
                    if kind == "refused" { return .refused(detail: refusal) }
                    return .preview(
                        token: "fx-token", brief: kind == "long" ? longBrief : shortBrief, mode: mode(of: choice.agent),
                        omitted: kind == "long")
                },
                confirm: { _ in
                    if kind == "slow" || kind == "running" { await FixtureSignal.wait("handoff") }
                    reply.running = false
                    let cwd = model.stageContinuation(from: key, to: choice)
                    return kind == "uncertain"
                        ? .uncertain(sessionUID: newID, detail: "Codex has not answered yet, so it may not have the summary. Nothing is sent again.")
                        : .started(sessionUID: newID, cwd: cwd)
                },
                cancel: { _ in .refused(detail: HandoffWords.cancelled) })
        }
    }

    extension AppModel {
        /// `-CC_FIXTURE_HANDOFF done`: the switch already made.
        func stageHandoffIfAsked() {
            guard HandoffFixture.variant == "done" else { return }
            _ = stageContinuation(
                from: "fx-1", to: StartModelChoice(agent: .codex, model: "gpt-6-luna", label: "GPT-6-Luna", detail: nil))
        }

        /// The new run beside `key`'s, in its folder and with the summary as its first message, and each run's line.
        /// Returns the folder.
        func stageContinuation(from key: String, to choice: StartModelChoice) -> String? {
            guard let old = summary(for: key), let encoded = try? JSONEncoder().encode(old),
                var patched = (try? JSONSerialization.jsonObject(with: encoded)) as? [String: Any]
            else { return nil }
            let stamp = Fixtures.rfc3339(Date())
            let newID = HandoffFixture.newID
            let oldLast = Int(old.lastSeq)
            patched["last_seq"] = oldLast + 1
            patched["updated_at"] = stamp
            guard let data = try? JSONSerialization.data(withJSONObject: patched),
                let older = try? JSONDecoder().decode(SessionSummary.self, from: data)
            else { return nil }
            let agent = choice.agent.rawValue
            let summary = """
                {"session_uid":"\(newID)","session_id":"\(newID)","agent":"\(agent)","title":"Untitled drafts crash the feature card",\
                "model":{"value":\(Fixtures.quoted(choice.model ?? "")),"seq":1},\
                "cwd":\(Fixtures.quoted(old.cwd)),"project_label":\(Fixtures.quoted(old.projectLabel)),\
                "lifecycle":"live","link":"attached","last_seq":3,"created_at":"\(stamp)","updated_at":"\(stamp)","blocked_on":[]}
                """
            guard let new = try? JSONDecoder().decode(SessionSummary.self, from: Data(summary.utf8)) else { return nil }
            func event(_ id: String, _ seq: Int, _ kind: String, _ source: String, _ payload: String) -> ServerMessage? {
                Fixtures.decode(
                    """
                    {"type":"event","event":{"seq":\(seq),"session_id":"\(id)","ts":"\(stamp)","kind":"\(kind)",\
                    "source":"\(source)","payload":\(payload)}}
                    """)
            }
            // The computer names the agent as a start does ("Claude Code"), not as a run's mark does ("Claude").
            let from = StartAgent(rawValue: old.agent.rawValue)?.displayName ?? old.agent.displayName
            func notice(_ message: String, _ direction: String, _ other: String, _ agent: String) -> String {
                "{\"message\":\(Fixtures.quoted(message)),\"notification_type\":\"provider_handoff\","
                    + "\"direction\":\"\(direction)\",\"session_uid\":\"\(other)\",\"agent\":\"\(agent)\"}"
            }
            var frames: [ServerMessage] = [.sessions(summaries.map { $0.sessionKey == key ? older : $0 } + [new])]
            frames += [
                event(
                    key, oldLast + 1, "notification", "daemon",
                    notice("Continued in \(choice.agent.displayName)", "to", newID, agent)),
                event(newID, 1, "user_message", "daemon", "{\"text\":\(Fixtures.quoted(HandoffFixture.shortBrief))}"),
                event(newID, 2, "agent_message", "codex", "{\"text\":\"ready\"}"),
                event(
                    newID, 3, "notification", "daemon",
                    notice("Continued from \(from)", "from", key, old.agent.rawValue)),
            ].compactMap { $0 }
            for frame in frames { connection.injectForTesting(frame) }
            return old.cwd
        }
    }
#endif
