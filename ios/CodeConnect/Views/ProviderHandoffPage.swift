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

    @State private var viewport: CGFloat = 0
    private static let space = "handoff.read"

    private var agent: String { flow.choice.agent.displayName }

    var body: some View {
        VStack(spacing: 0) {
            switch flow.step {
            case .previewing:
                status(HandoffWords.previewing, busy: true)
            case .ready(let shown):
                reading(shown)
                CCActionBar {
                    HStack(spacing: CC.space.sm) {
                        CCButton(HandoffWords.cancel, variant: .secondary, fullWidth: true, action: back)
                            .accessibilityIdentifier("handoff.cancel")
                        CCButton(
                            HandoffWords.continue, fullWidth: true,
                            disabledReason: flow.canContinue ? nil : CCDisabledReason(HandoffWords.scrollFirst)
                        ) { Task { await flow.continueWithBrief() } }
                        .accessibilityIdentifier("handoff.continue")
                    }
                }
            case .sending(let shown):
                reading(shown).opacity(0.5)
                CCActionBar { statusLine(HandoffWords.sending(agent), busy: true) }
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
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("handoff.page")
    }

    /// The sentence, then the summary whole in the mono block, which the page scrolls: its end measured against the
    /// foot of what is visible, as the decision card measures its command.
    private func reading(_ shown: ProviderHandoffFlow.Preview) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: CC.space.md) {
                Text(sentence(shown))
                    .ccType(CC.type.reading)
                    .foregroundStyle(CC.text.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                CCMonoBlock(shown.brief, showsCopy: false)
                    .accessibilityIdentifier("handoff.brief")
                Text(HandoffWords.size(shown.brief))
                    .ccType(CC.type.footnote)
                    .foregroundStyle(CC.text.tertiary)
                Color.clear.frame(height: 1)
                    .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(Self.space)).maxY } action: {
                        flow.briefMeasured(bottom: $0, visibleBottom: viewport)
                    }
            }
            .padding(CC.space.md)
        }
        .coordinateSpace(.named(Self.space))
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { viewport = $0 }
        .scrollBounceBehavior(.basedOnSize)
    }

    private func status(_ words: String, busy: Bool) -> some View {
        VStack { statusLine(words, busy: busy).padding(CC.space.md) }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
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
