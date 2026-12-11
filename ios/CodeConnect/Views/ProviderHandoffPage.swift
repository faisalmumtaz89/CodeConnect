import CodeConnectKit
import SwiftUI

/// **Continue this conversation with another agent** (minor 89), in the settings sheet where its model was picked: what
/// the new agent will be sent, the summary of the conversation, shown whole and read to its end before Continue can be
/// pressed, and what became of it. Only that text is sent.
struct ProviderHandoffPage: View {
    let flow: ProviderHandoffFlow
    let sentence: (ProviderHandoffFlow.Preview) -> String
    /// Back to the models, nothing sent.
    let back: () -> Void
    let openNew: (String) -> Void

    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var viewport: CGFloat = 0
    private static let space = "handoff.read"

    private var agent: String { flow.choice.agent.displayName }

    var body: some View {
        VStack(spacing: 0) {
            switch flow.step {
            case .previewing:
                status(HandoffWords.previewing, busy: true)
            case .ready(let shown):
                reading(shown) { choices }
            case .sending(let shown):
                reading(shown, dimmed: true) { waiting }
            case .refused(let detail):
                status(detail, busy: false)
                CCActionBar { CCButton(HandoffWords.cancel, variant: .secondary, fullWidth: true, action: back) }
            case .uncertain(let uid, let detail):
                status(detail, busy: false)
                CCActionBar {
                    if let uid {
                        CCButton(HandoffWords.openNew, fullWidth: true) { openNew(uid) }
                            .accessibilityIdentifier("handoff.open")
                    }
                    CCButton("Close", variant: .secondary, fullWidth: true, action: back)
                }
            case .started(let uid):
                status(HandoffWords.sending(agent), busy: true)
                    .task { openNew(uid) }
            case .cancelled:
                Color.clear.task { back() }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("handoff.page")
    }

    /// The wait for the new agent to take the summary; while the conversation's reply runs, Cancel gives it up.
    @ViewBuilder private var waiting: some View {
        statusLine(HandoffWords.sending(agent), busy: true)
        if flow.canCancel {
            CCButton(HandoffWords.cancel, variant: .secondary, fullWidth: true) { Task { await flow.cancelWaiting() } }
                .accessibilityIdentifier("handoff.cancel")
        }
    }

    /// Cancel and Continue: side by side, and one above the other at the accessibility sizes, where a half-width
    /// column would break the reason Continue waits into pieces of words.
    @ViewBuilder private var choices: some View {
        let cancel = CCButton(HandoffWords.cancel, variant: .secondary, fullWidth: true, action: back)
            .accessibilityIdentifier("handoff.cancel")
        let go = CCButton(
            HandoffWords.continue, fullWidth: true,
            disabledReason: flow.canContinue ? nil : CCDisabledReason(HandoffWords.scrollFirst)
        ) { Task { await flow.continueWithBrief() } }
        .accessibilityIdentifier("handoff.continue")
        if typeSize.isAccessibilitySize {
            VStack(spacing: CC.space.sm) { go; cancel }
        } else {
            HStack(spacing: CC.space.sm) { cancel; go }
        }
    }

    /// The sentence, then the summary whole in the mono block, which the page scrolls. The summary is prose in a
    /// monospaced face, so its lines break at the spaces, and its block stands on the page's edge, in line with the
    /// sentence. Its end is measured against the foot of what is visible, as the decision card measures its command.
    /// The foot is the pinned action bar; at the accessibility sizes it would leave the summary a sliver, so it joins
    /// the page's own scroll after the summary.
    private func reading<Foot: View>(
        _ shown: ProviderHandoffFlow.Preview, dimmed: Bool = false, @ViewBuilder foot: () -> Foot
    ) -> some View {
        let tail = foot()
        let inline = typeSize.isAccessibilitySize
        return VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: CC.space.md) {
                    if flow.replyRunning {
                        Text(HandoffWords.replyRunning)
                            .ccType(CC.type.reading)
                            .foregroundStyle(CC.text.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("handoff.running")
                    }
                    VStack(alignment: .leading, spacing: CC.space.md) {
                        Text(sentence(shown))
                            .ccType(CC.type.reading)
                            .foregroundStyle(CC.text.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        CCMonoBlock(shown.brief, showsCopy: false, wraps: true)
                            .onContainerEdge()
                            .accessibilityIdentifier("handoff.brief")
                        Text(HandoffWords.size(shown.brief))
                            .ccType(CC.type.footnote)
                            .foregroundStyle(CC.text.tertiary)
                    }
                    .opacity(dimmed ? 0.5 : 1)
                    Color.clear.frame(height: 1)
                        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(Self.space)).maxY } action: {
                            flow.briefMeasured(bottom: $0, visibleBottom: viewport)
                        }
                    if inline { tail }
                }
                .padding(CC.space.md)
            }
            .coordinateSpace(.named(Self.space))
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { viewport = $0 }
            .scrollBounceBehavior(.basedOnSize)
            if !inline { CCActionBar { tail } }
        }
    }

    private func status(_ words: String, busy: Bool) -> some View {
        ScrollView { statusLine(words, busy: busy).padding(CC.space.md) }
            .scrollBounceBehavior(.basedOnSize)
    }

    private func statusLine(_ words: String, busy: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: CC.space.sm) {
            if busy { ProgressView().controlSize(.small).accessibilityHidden(true) }
            Text(words)
                .ccType(CC.type.reading)
                .foregroundStyle(CC.text.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("handoff.status")
    }
}
