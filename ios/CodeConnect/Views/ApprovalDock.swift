#if DEBUG
    import CodeConnectKit
    import SwiftUI

    /// `-CC_APPROVAL_OPTION 4 to 8`: how the chat draws a waiting approval, for choosing between designs on one fixture
    /// (`-CC_FIXTURE_APPROVALS`). Absent, the row is today's card. An answered approval is the Mac's one line in every
    /// option; the options differ in the waiting one.
    enum ApprovalCardOption: Int {
        /// The reply box's place is taken by the approval: what Claude asks, the whole call, Deny and Allow.
        case dock = 4
        /// The reply box itself asks: the call over its field, Deny and Allow in its bar.
        case answerBox
        /// One slim row over the reply box: the call's name and Review.
        case slimBar
        /// No box at all: a flat prompt in the conversation, the whole row opening the decision.
        case quietLine
        /// The flat prompt of 7 with Deny and Allow under the call, in the conversation; the reply box stays.
        case inlineAnswer

        static var current: ApprovalCardOption? {
            ApprovalCardOption(rawValue: UserDefaults.standard.integer(forKey: "CC_APPROVAL_OPTION"))
        }

        /// The conversation says what the foot of the screen shows.
        var answersBelow: Bool { self != .quietLine && self != .inlineAnswer }
    }

    extension ApprovalItem {
        /// A call the options draw: not a question, a message step or a start ask, whose rows keep their own cards.
        func isPlainCall(agent: AgentKind?) -> Bool {
            isPending && codexResolution == nil && StartAsk.verified(card) == nil
                && MessageCard.step(card: card, agent: agent) == nil
                && DecisionCard.questionCard(card: card, agent: agent) == nil
        }
    }

    /// Puts the approval where the option says: in the reply box's place, over it, or nowhere.
    struct ApprovalDockSlot<Compose: View>: View {
        let key: String
        let agent: AgentKind?
        let onReview: (ApprovalItem) -> Void
        @ViewBuilder let compose: Compose
        @Environment(AppModel.self) private var model
        @Environment(\.dynamicTypeSize) private var typeSize

        private var waiting: ApprovalItem? {
            guard !typeSize.isAccessibilitySize, let option = ApprovalCardOption.current, option.answersBelow
            else { return nil }
            return model.shown(for: key)?.pendingApprovals.first
        }

        var body: some View {
            if let approval = waiting, approval.isPlainCall(agent: agent), let option = ApprovalCardOption.current {
                switch option {
                case .slimBar:
                    VStack(spacing: -26) {
                        ApprovalSlimBar(approval: approval, agent: agent, onReview: { onReview(approval) })
                        compose
                    }
                case .dock, .answerBox:
                    ApprovalDock(option: option, approval: approval, agent: agent, onReview: { onReview(approval) })
                case .quietLine, .inlineAnswer:
                    compose
                }
            } else {
                compose
            }
        }
    }

    /// The call as the reply box's neighbours draw it: whole, wrapping after a slash so a file name is not split unless it
    /// is longer than the line.
    private struct DockCommand: View {
        let text: String

        var body: some View {
            Text(text.replacingOccurrences(of: "/", with: "/\u{200B}"))
                .ccType(CC.type.monoSmall)
                .foregroundStyle(CC.text.primary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityLabel(text)
        }
    }

    /// Deny and Allow for a waiting call.
    ///
    /// An answer that says yes needs the call on screen first (`DecisionCard.ReadGate`): the options draw the call whole,
    /// unfaded, so Allow is offered here only for a call this short, and a longer one gets Review, which opens the
    /// decision card that reads it in its own scroll. Deny is not gated.
    struct ApprovalAnswers: View {
        let approval: ApprovalItem
        let agent: AgentKind?
        var fullWidth = false
        var reason = ""
        let onReview: () -> Void
        @Environment(AppModel.self) private var model

        private var call: String { approval.card.primaryText(verification: approval.card.verification, agent: agent) }
        private var blocked: String? { model.answerBlockedReason(for: approval, inFlight: model.isAnswering(approval)) }

        private var allowsHere: Bool {
            if case .noneAnswerable = model.answerSurface(for: approval) { return false }
            return call.count <= 400 && call.split(separator: "\n", omittingEmptySubsequences: false).count <= 6
        }

        private func answer(_ decision: AnswerDecision) {
            Task { _ = await DecisionCardView.send(decision, for: approval, model: model) }
        }

        var body: some View {
            HStack(spacing: CC.space.sm) {
                CCButton(
                    reason.isEmpty ? CardWords.deny : CardWords.denyAndSend, variant: .secondary, size: .md,
                    fullWidth: fullWidth, disabledReason: CCDisabledReason(blocked)
                ) { answer(reason.isEmpty ? .deny : .text(reason)) }
                if allowsHere {
                    CCButton(
                        CardWords.allow, variant: .primary, size: .md, fullWidth: fullWidth,
                        disabledReason: CCDisabledReason(blocked)
                    ) { answer(.allow) }
                } else {
                    CCButton("Review", variant: .primary, size: .md, fullWidth: fullWidth, action: onReview)
                }
            }
        }
    }

    /// The approval in the reply box's place (options 4 and 5).
    private struct ApprovalDock: View {
        let option: ApprovalCardOption
        let approval: ApprovalItem
        let agent: AgentKind?
        let onReview: () -> Void
        @State private var reason = ""

        private var agentName: String { agent?.displayName ?? "The agent" }
        private var call: String { approval.card.primaryText(verification: approval.card.verification, agent: agent) }

        var body: some View {
            Group {
                if option == .answerBox { answerBox } else { dock }
            }
            .background { CCBoxSurface() }
            .padding(.horizontal, 12)
            .padding(.top, 34)
            .padding(.bottom, 8)
            .background { CC.color.bg.ignoresSafeArea(.container, edges: .bottom) }
        }

        private var dock: some View {
            VStack(alignment: .leading, spacing: CC.space.sm) {
                Text(CardWords.asks(agentName, card: approval.card, kind: agent))
                    .ccType(CC.type.footnote.weight(.semibold)).foregroundStyle(CC.text.primary).ccFade()
                DockCommand(text: call)
                ApprovalAnswers(approval: approval, agent: agent, fullWidth: true, onReview: onReview)
            }
            .padding(CC.space.md)
        }

        private var answerBox: some View {
            VStack(alignment: .leading, spacing: 0) {
                Text(approval.card.toolName).ccType(CC.type.footnote).foregroundStyle(CC.text.secondary)
                    .padding(.top, 12).padding(.horizontal, 14)
                DockCommand(text: call).padding(.top, 2).padding(.horizontal, 14)
                TextField(
                    "", text: $reason,
                    prompt: Text(CardWords.denyPrompt(agentName)).foregroundStyle(CC.text.placeholder), axis: .vertical
                )
                .lineLimit(1...3)
                .ccType(CC.type.callout)
                .foregroundStyle(CC.text.primary)
                .padding(.top, 12).padding(.horizontal, 14).padding(.bottom, 2)
                HStack(spacing: 0) {
                    Spacer(minLength: 0)
                    ApprovalAnswers(approval: approval, agent: agent, reason: reason, onReview: onReview)
                }
                .padding(CC.space.sm)
            }
        }
    }

    /// One slim row over the reply box (option 6): what is asked, by its name, and Review.
    private struct ApprovalSlimBar: View {
        let approval: ApprovalItem
        let agent: AgentKind?
        let onReview: () -> Void

        private var name: String {
            let call = approval.card.primaryText(verification: approval.card.verification, agent: agent)
            guard let line = call.firstLine.split(separator: "/").last, call.hasPrefix("/") else { return call.firstLine }
            return String(line)
        }

        var body: some View {
            HStack(spacing: CC.space.sm) {
                Text(approval.card.toolName).ccType(CC.type.reading).foregroundStyle(CC.text.primary)
                Text(name).ccType(CC.type.reading).foregroundStyle(CC.text.secondary).ccFade()
                    .frame(maxWidth: .infinity, alignment: .leading)
                CCButton("Review", variant: .primary, size: .md, action: onReview)
            }
            .padding(.leading, CC.space.md)
            .padding(.trailing, CC.space.xs)
            .padding(.vertical, CC.space.xs)
            .background(CC.color.surfaceRaised, in: RoundedRectangle(cornerRadius: CCBoxSurface.radius, style: .continuous))
            .padding(.horizontal, 12)
            .padding(.top, CC.space.sm)
        }
    }
#endif
