import Foundation
import Observation

/// What the screens say of continuing a conversation with another agent (minor 89). Both apps draw these words.
public enum HandoffWords {
    /// Under another agent's models in the picker, while the conversation has something to carry.
    public static let note = "Continues this conversation"
    public static let cancel = "Cancel"
    public static let `continue` = "Continue"
    public static let previewing = "Reading this conversation"
    public static let scrollFirst = "Scroll to the end of the summary before continuing."
    public static let openNew = "Open the new session"
    public static let unknownAnswer = "This computer answered in a way this version of CodeConnect does not know."
    /// The link went quiet after the summary was sent: nobody knows whether the new session took it.
    public static let unanswered =
        "The link went quiet before the answer came, so it is not known whether the new session took the summary. "
        + "Nothing is sent again."

    /// Above the summary, and in the wait, while the conversation's reply is still running.
    public static let replyRunning = "This summary includes what the running reply has said so far, and is sent when that reply ends."
    /// The computer's own answer when a wait was cancelled and nothing was started.
    public static let cancelled = "Cancelled. This conversation is unchanged."

    public static func title(_ agent: String) -> String { "Continue with \(agent)" }

    /// What the confirmation says it does, and that nothing but the summary is sent.
    public static func sentence(agent: String, model: String, mode: String?) -> String {
        let start = "\(agent) starts in this folder with \(model)"
        return (mode.map { start + ", set to \($0)." } ?? start + ".") + " Only the summary below is sent."
    }

    public static func size(_ brief: String) -> String { "The summary is \(Attachment.sizeText(brief.utf8.count))." }

    public static func sending(_ agent: String) -> String { "Waiting for \(agent) to take the summary" }
}

/// One request to continue a conversation with another agent: the summary the computer made for it, what the person
/// does with it, and what became of it. The summary is shown whole before Continue can be pressed, and exactly that text
/// and the token it came with are what Continue sends.
@MainActor
@Observable
public final class ProviderHandoffFlow {
    public struct Preview: Equatable, Sendable {
        public let token: String
        public let brief: String
        public let mode: String?
        public let omitted: Bool
    }

    public enum Step: Equatable, Sendable {
        /// The computer is making the summary.
        case previewing
        /// The summary is up, to read and confirm.
        case ready(Preview)
        /// The summary is sent; the new session has not answered it yet.
        case sending(Preview)
        /// Nothing was started and the old session was not touched.
        case refused(String)
        /// The new session may or may not have the summary. Nothing is sent again.
        case uncertain(sessionUID: String?, detail: String)
        /// The new session took the summary.
        case started(sessionUID: String)
        /// The person gave up the wait for the reply to end, and nothing was started.
        case cancelled
    }

    public let choice: StartModelChoice
    public private(set) var step: Step = .previewing
    /// The summary's end has been on screen. Sticky, as the decision card's read gate is.
    public private(set) var hasSeenBrief = false
    private var briefBottom: CGFloat?
    private var briefVisibleBottom: CGFloat = 0

    private let replyIsRunning: @MainActor () -> Bool
    private let preview: () async throws -> HandoffResult
    private let confirm: (Preview) async throws -> HandoffResult
    private let cancel: (Preview) async throws -> HandoffResult

    /// `replyIsRunning`: whether the conversation's reply is still running, read whenever the screen draws.
    public init(
        choice: StartModelChoice, replyIsRunning: @escaping @MainActor () -> Bool,
        preview: @escaping () async throws -> HandoffResult,
        confirm: @escaping (Preview) async throws -> HandoffResult,
        cancel: @escaping (Preview) async throws -> HandoffResult
    ) {
        self.choice = choice
        self.replyIsRunning = replyIsRunning
        self.preview = preview
        self.confirm = confirm
        self.cancel = cancel
    }

    /// The conversation's reply is still running while the summary is up or waiting: the summary has what the reply has
    /// said so far, and the computer sends it when that reply has ended.
    public var replyRunning: Bool {
        switch step {
        case .ready, .sending: replyIsRunning()
        default: false
        }
    }

    /// The confirmed summary waits for the reply to end, and the person can give the wait up.
    public var canCancel: Bool {
        if case .sending = step { return replyIsRunning() }
        return false
    }

    /// Gives up the wait. Once the new session has started the computer says it is too late, and the wait goes on, as
    /// it does when the cancel cannot be sent.
    public func cancelWaiting() async {
        guard canCancel, case .sending(let shown) = step else { return }
        guard case .refused(let detail)? = try? await cancel(shown), detail == HandoffWords.cancelled else { return }
        if case .sending = step { step = .cancelled }
    }

    /// Asks the computer for the summary.
    public func begin() async {
        guard step == .previewing else { return }
        do {
            switch try await preview() {
            case .preview(let token, let brief, let mode, let omitted):
                step = .ready(Preview(token: token, brief: brief, mode: mode, omitted: omitted))
            case .refused(let detail):
                step = .refused(detail)
            case .started, .uncertain, .unknown:
                step = .refused(HandoffWords.unknownAnswer)
            }
        } catch {
            step = .refused(error.localizedDescription)
        }
    }

    /// Where the summary's end stands in the scroll view's space, as the view measures it. Its end and the visible edge
    /// arrive in no fixed order and each is judged against the other as it arrives, as the decision card judges its
    /// command: a summary that fits is read as soon as both are known.
    public func briefEnd(_ bottom: CGFloat) {
        briefBottom = bottom
        judgeBrief()
    }

    /// Where the readable part of the scroll view ends (its height), as the view measures it.
    public func briefViewport(_ visibleBottom: CGFloat) {
        briefVisibleBottom = visibleBottom
        judgeBrief()
    }

    private func judgeBrief() {
        if DecisionCard.ReadGate.isVisible(bottom: briefBottom, visibleBottom: briefVisibleBottom) { hasSeenBrief = true }
    }

    public var canContinue: Bool {
        if case .ready = step { return hasSeenBrief }
        return false
    }

    /// Sends the summary shown and its token; the answer comes when the new session has taken it, or not: while the
    /// conversation's reply runs, when that reply has ended and the computer has done it.
    public func continueWithBrief() async {
        guard canContinue, case .ready(let shown) = step else { return }
        step = .sending(shown)
        let ended: Step
        do {
            switch try await confirm(shown) {
            case .started(let uid, _):
                ended = .started(sessionUID: uid)
            case .uncertain(let uid, let detail):
                ended = .uncertain(sessionUID: uid, detail: detail)
            case .refused(let detail):
                ended = detail == HandoffWords.cancelled ? .cancelled : .refused(detail)
            case .preview, .unknown:
                ended = .refused(HandoffWords.unknownAnswer)
            }
        } catch ConnectionError.sentButUnanswered {
            ended = .uncertain(sessionUID: nil, detail: HandoffWords.unanswered)
        } catch {
            ended = .refused(error.localizedDescription)
        }
        if case .sending = step { step = ended }
    }
}

extension AppModel {
    /// Whether this conversation has a message to carry to another agent.
    public func hasConversation(_ key: String) -> Bool {
        shown(for: key)?.timeline.contains {
            switch $0.content {
            case .userMessage, .agentMessage: true
            default: false
            }
        } ?? false
    }

    /// Whether another agent's model picked in this conversation continues it: the computer can make the summary, which it
    /// names the session by its uid for, and there is a message to carry. Otherwise the pick starts a new session, as before.
    /// A session that runs in a sandbox never continues in place: the pick starts a new session at its home.
    public func continuesConversation(_ key: String) -> Bool {
        sandboxSession == nil && connection.capabilities?.supportsProviderHandoff == true
            && summary(for: key).map { !$0.sessionUID.isEmpty && $0.sandboxProvider == nil } == true && hasConversation(key)
    }

    /// A request to continue `key`'s conversation with `choice`'s agent and model, its summary on its way.
    public func continueConversation(_ key: String, with choice: StartModelChoice) -> ProviderHandoffFlow? {
        #if DEBUG
            if fixturesActive { return HandoffFixture.flow(self, from: key, choice: choice) }
        #endif
        guard sandboxSession == nil, let uid = summary(for: key).flatMap({ $0.sessionUID.isEmpty ? nil : $0.sessionUID })
        else { return nil }
        // A Default names no model; the computer says so in its own words.
        let model = choice.model ?? "default"
        let agent = AgentKind(choice.agent)
        return ProviderHandoffFlow(
            choice: choice,
            replyIsRunning: { [weak self] in self?.replyIsRunning(key) ?? false },
            preview: { [connection] in try await connection.previewHandoff(session: uid, agent: agent, model: model) },
            confirm: { [connection] shown in
                try await connection.confirmHandoff(
                    session: uid, agent: agent, model: model, token: shown.token, brief: shown.brief)
            },
            cancel: { [connection] shown in try await connection.cancelHandoff(token: shown.token) })
    }

    /// Whether this conversation's reply is still running: its turn has not ended, whether the agent works or a card
    /// waits for the person.
    public func replyIsRunning(_ key: String) -> Bool {
        guard let summary = shownSummary(for: key) else { return false }
        switch FleetStatusRule.status(summary: summary, shown: shown(for: key), reviewedSeq: 0) {
        case .running, .blocked: return true
        default: return false
        }
    }
}
