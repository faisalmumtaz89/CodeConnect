import CodeConnectKit
import SwiftUI

/// The computer's explanation when an installed agent cannot start.
struct AgentNotice: View {
    let context: StartContext
    let withoutAccount: [StartAgent]

    var body: some View {
        ForEach(context.agentNotices.filter { !withoutAccount.contains($0.agent) }, id: \.agent) { notice in
            Label(notice.sentence, systemImage: "exclamationmark.circle")
                .font(Theme.ui(13)).foregroundStyle(Theme.text2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("agent.notice.sentence.\(notice.agent.rawValue)")
        }
    }
}

/// For an agent that runs commands without asking (`StartAgent.runsWithoutAsking`): one line under the form's box,
/// lined up with the box's own text, once it is the form's agent.
struct NoAskNotice: View {
    let sentence: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.size(6)) {
            Image(systemName: "exclamationmark.triangle").font(.system(size: Theme.size(11))).foregroundStyle(Theme.amber)
                .accessibilityHidden(true)
            Text(sentence).font(Theme.ui(12)).foregroundStyle(Theme.text2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.leading, Theme.size(20))
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("start.no-ask")
    }
}
