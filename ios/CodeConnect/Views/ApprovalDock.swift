import CodeConnectKit
import SwiftUI

extension EnvironmentValues {
    /// The ids of the waiting approvals the session screen answers at its foot (`ApprovalDockSlot`): their rows in the
    /// conversation say where to look instead of drawing a card.
    @Entry var dockedApprovals: Set<String> = []
}

/// Whether the dock offers Allow for a waiting call, or Review in its place.
///
/// An answer that says yes needs the call on screen first (`DecisionCard.ReadGate`). The dock draws the call whole and
/// unfaded, so Allow is offered for a call this short that has room, and Review, which opens the decision card that
/// reads the call in its own scroll, for a longer one. A file change always says Review: its call is a path or a count
/// of files, and the decision card shows the change. Deny is never gated.
enum ApprovalDockRule {
    static let maxCharacters = 400
    static let maxLines = 6

    static func offersAllow(card: ApprovalCard, agent: AgentKind?, call: String, wholeCallShown: Bool) -> Bool {
        !card.isFileChange(agent: agent) && wholeCallShown && call.count <= maxCharacters
            && call.split(separator: "\n", omittingEmptySubsequences: false).count <= maxLines
    }

    /// Whether Allow for This Session is offered: a grant says yes beyond this call, so it is offered where the card
    /// offers it and Allow is, and waits as Allow waits.
    static func offersAllowForSession(
        grantOffered: Bool, card: ApprovalCard, agent: AgentKind?, call: String, wholeCallShown: Bool
    ) -> Bool {
        grantOffered && offersAllow(card: card, agent: agent, call: call, wholeCallShown: wholeCallShown)
    }

    /// The waiting approvals the dock answers, oldest first.
    @MainActor static func waiting(_ pending: [ApprovalItem], agent: AgentKind?, model: AppModel) -> [ApprovalItem] {
        pending.filter { dockable($0, agent: agent, surface: model.answerSurface(for: $0)) }
    }

    /// A waiting call that Allow and Deny answer. A question, a message step, an ask to start sessions and a Codex card
    /// that names its own options keep their own cards and decision screens.
    static func dockable(_ approval: ApprovalItem, agent: AgentKind?, surface: DecisionCard.AnswerSurface) -> Bool {
        guard approval.isPending, approval.codexResolution == nil, StartAsk.verified(approval.card) == nil,
            MessageCard.step(card: approval.card, agent: agent) == nil,
            DecisionCard.questionCard(card: approval.card, agent: agent) == nil,
            case .allowDeny = surface
        else { return false }
        return true
    }
}

extension DecisionCard.AnswerSurface {
    /// Whether the computer offers Allow for This Session on this card.
    var offersSessionGrant: Bool {
        if case .allowDeny(allowForSession: true) = self { return true }
        return false
    }
}

/// What Allow for This Session grants, as Claude writes the rule and read before the buttons: the rule can be broader
/// than the one call asked, and a person must not grant more than they can read.
struct SessionGrantCaption: View {
    let card: ApprovalCard
    let color: Color

    var body: some View {
        if let rule = DecisionCard.sessionRuleCaption(card: card) {
            Text(CardWords.allowingGrants(rule))
                .ccType(CC.type.footnote)
                .foregroundStyle(color)
                .ccFade(lines: DecisionCard.sessionCaptionLineLimit)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Puts the first waiting approval in the reply box's place, as the Mac does; with none waiting it is the reply box. An
/// approval whose answer has been confirmed, or is on its way unconfirmed, leaves the dock for the next while its row
/// waits for the computer's own word.
struct ApprovalDockSlot<Compose: View>: View {
    let approvals: [ApprovalItem]
    let agent: AgentKind?
    /// The conversation's height over the dock: the call takes at most a third of it.
    let screenHeight: CGFloat
    let onReview: (ApprovalItem) -> Void
    @ViewBuilder let compose: Compose
    @Environment(AppModel.self) private var model

    private var queue: [ApprovalItem] {
        approvals.filter {
            DecisionCard.actionBarAvailable(
                outcome: $0.outcome, codex: $0.codexResolution, attempt: model.lastAttempt(for: $0), isBacked: true)
        }
    }

    var body: some View {
        if let first = queue.first {
            ApprovalDock(
                approval: first, more: queue.count - 1, agent: agent, screenHeight: screenHeight,
                onReview: { onReview(first) }
            )
            // A request of its own: the next one starts with its own measure of its call.
            .id(first.id)
        } else {
            compose
        }
    }
}

/// What Claude asks, the whole call, and Deny and Allow; the requests behind it are counted on its heading, and the next
/// takes the dock when this one is answered.
private struct ApprovalDock: View {
    let approval: ApprovalItem
    let more: Int
    let agent: AgentKind?
    let screenHeight: CGFloat
    let onReview: () -> Void
    @Environment(AppModel.self) private var model

    private var agentName: String { agent?.displayName ?? "The agent" }
    private var call: String { approval.card.primaryText(verification: approval.card.verification, agent: agent) }

    var body: some View {
        VStack(alignment: .leading, spacing: CC.space.sm) {
            CCAdaptiveStack(horizontalSpacing: CC.space.sm, verticalSpacing: CC.space.xxs) {
                Text(CardWords.asks(agentName, card: approval.card, kind: agent))
                    .ccType(CC.type.footnote.weight(.semibold))
                    .foregroundStyle(CC.text.primary)
                    .fixedSize(horizontal: false, vertical: true)
                CCAdaptiveSpacer(minLength: CC.space.xs)
                if more > 0 {
                    Text("\(more) more waiting").ccType(CC.type.footnote).foregroundStyle(CC.text.tertiary)
                }
            }
            ApprovalAnswers(approval: approval, agent: agent, call: call, screenHeight: screenHeight, onReview: onReview)
            if let attempt = model.lastAttempt(for: approval) {
                Text(DecisionCard.resultBanner(for: attempt, agent: agent ?? .claude).message)
                    .ccType(CC.type.footnote).foregroundStyle(CC.color.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(CC.space.md)
        .background { CCBoxSurface() }
        .padding(.horizontal, 12)
        .padding(.top, 34)
        .padding(.bottom, 8)
        .background { CC.color.bg.ignoresSafeArea(.container, edges: .bottom) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("approval-dock")
    }
}

/// The call as the reply box's neighbours draw it: whole, wrapping after a slash so a file name is not split unless it
/// is longer than the line. A call taller than `maxHeight` shows as many whole lines as fit and its last line fades at
/// its end; `measured` is the whole call's height.
private struct DockCall: View {
    let text: String
    let maxHeight: CGFloat
    @Binding var measured: CGFloat
    @State private var oneLine: CGFloat = 0
    @State private var twoLines: CGFloat = 0

    private var display: String { text.replacingOccurrences(of: "/", with: "/\u{200B}") }

    /// The lines that fit `maxHeight`: one line is `oneLine` tall and each further line adds `twoLines - oneLine`.
    private var lines: Int? {
        guard oneLine > 0, twoLines > oneLine else { return nil }
        return max(1, Int(((maxHeight - oneLine) / (twoLines - oneLine)).rounded(.down)) + 1)
    }

    private func call(_ text: String) -> some View {
        Text(text)
            .ccType(CC.type.monoSmall)
            .foregroundStyle(CC.text.primary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    var body: some View {
        call(display)
            .ccFade(lines: lines)
            .background(alignment: .topLeading) {
                // Unseen copies of the same type, measured: the whole call, one line, two lines.
                ZStack(alignment: .topLeading) {
                    call(display).onGeometryChange(for: CGFloat.self) { $0.size.height } action: { measured = $0 }
                    call("0").onGeometryChange(for: CGFloat.self) { $0.size.height } action: { oneLine = $0 }
                    call("0\n0").onGeometryChange(for: CGFloat.self) { $0.size.height } action: { twoLines = $0 }
                }
                .hidden()
                .accessibilityHidden(true)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(text)
    }
}

extension AppModel {
    /// Why the control that stops a turn cannot act now: a stop on its way, or a moment after a turn changes. The reply
    /// box's circle and the dock's Stop read this one rule.
    func stopBlockedReason(for key: String) -> String? {
        if codexStop(for: key) == .inFlight { return SessionWords.stopping }
        return codexControls(for: key).isStopGreyed(now: now) ? SessionWords.tryAgainInAMoment : nil
    }
}

/// The waiting call, Deny and Allow for it, and the turn's Stop, quiet, while it can be stopped, as the reply box has it;
/// Review where `ApprovalDockRule` withholds Allow.
private struct ApprovalAnswers: View {
    let approval: ApprovalItem
    let agent: AgentKind?
    let call: String
    let screenHeight: CGFloat
    let onReview: () -> Void
    @State private var measured: CGFloat = 0
    @State private var callAndGrant: CGFloat = 0
    @Environment(AppModel.self) private var model

    /// A third of the conversation left over the dock, which is a quarter of it with the call and the grant taken out of
    /// the dock. Neither moves that sum, so what this decides, the call's lines and whether the grant shows, never
    /// changes it.
    private var callHeight: CGFloat { (screenHeight + callAndGrant) / 4 }
    private var wholeCallShown: Bool { measured > 0 && measured <= callHeight }

    private var blocked: String? { model.answerBlockedReason(for: approval, inFlight: model.isAnswering(approval)) }

    private func answer(_ decision: AnswerDecision) {
        Task { _ = await DecisionCardView.send(decision, for: approval, model: model) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: CC.space.sm) {
            VStack(alignment: .leading, spacing: CC.space.sm) {
                DockCall(text: call, maxHeight: callHeight, measured: $measured)
                if ApprovalDockRule.offersAllowForSession(
                    grantOffered: model.answerSurface(for: approval).offersSessionGrant, card: approval.card, agent: agent,
                    call: call, wholeCallShown: wholeCallShown)
                {
                    SessionGrantCaption(card: approval.card, color: CC.text.secondary)
                    CCButton(
                        CardWords.allowForSession, variant: .secondary, size: .md, fullWidth: true,
                        disabledReason: CCDisabledReason(blocked)
                    ) { answer(.optionId("acceptForSession")) }
                    .accessibilityIdentifier("approval-dock-allow-for-session")
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { callAndGrant = $0 }
            let offersAllow = ApprovalDockRule.offersAllow(
                card: approval.card, agent: agent, call: call, wholeCallShown: wholeCallShown)
            // Top-aligned, so a reason under one button moves neither.
            CCAdaptiveStack(horizontalSpacing: CC.space.sm, verticalSpacing: CC.space.sm, verticalAlignment: .top) {
                // What stops Deny stops Allow too, and Allow says it, as the decision card has it: two copies side by
                // side read as two problems. Beside Review, Deny is the one that says it.
                if offersAllow {
                    CCButton(CardWords.deny, variant: .secondary, size: .md, fullWidth: true) { answer(.deny) }
                        .disabled(blocked != nil)
                        .accessibilityHint(blocked ?? "")
                    CCButton(
                        CardWords.allow, variant: .primary, size: .md, fullWidth: true,
                        disabledReason: CCDisabledReason(blocked)
                    ) { answer(.allow) }
                } else {
                    CCButton(
                        CardWords.deny, variant: .secondary, size: .md, fullWidth: true,
                        disabledReason: CCDisabledReason(blocked)
                    ) { answer(.deny) }
                    CCButton("Review", variant: .primary, size: .md, fullWidth: true, action: onReview)
                }
                if model.stopUnavailable(for: approval.sessionKey) == nil {
                    CCButton(
                        "Stop", variant: .ghost, size: .md,
                        disabledReason: model.stopBlockedReason(for: approval.sessionKey).map(CCDisabledReason.init)
                    ) { Task { await model.stopCodexTurn(sessionKey: approval.sessionKey) } }
                    .accessibilityIdentifier("stop-\(approval.sessionKey)")
                }
            }
        }
    }
}
