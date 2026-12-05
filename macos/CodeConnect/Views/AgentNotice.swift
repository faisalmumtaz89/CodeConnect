import AppKit
import CodeConnectKit
import SwiftUI

/// Why an agent can't start on the form's computer, under its folders, by the Kit's one rule for every agent
/// (`StartContext.agentNotices`): the computer's own sentence for each, and for Claude Code signed out on a computer
/// other than this Mac, how to sign in there (the owner's 2A). Nothing while each agent it would name can start.
struct AgentNotice: View {
    let context: StartContext
    /// The form's computer is not this Mac.
    let elsewhere: Bool

    var body: some View {
        let notices = context.agentNotices
        if !notices.isEmpty {
            VStack(alignment: .leading, spacing: Theme.size(8)) {
                ForEach(notices, id: \.agent) { notice in
                    self.notice(notice.sentence, signIn: elsewhere && notice.agent == .claude && claudeSignedOut)
                }
            }
        }
    }

    private var claudeSignedOut: Bool {
        if case .signedOut = context.models(.claude) { return true }
        return false
    }

    private func notice(_ sentence: String, signIn: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.size(9)) {
            Image(systemName: "exclamationmark.circle").foregroundStyle(Theme.amber).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Theme.size(8)) {
                Text(sentence).font(Theme.ui(12.5, .medium)).foregroundStyle(Theme.text)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("agent.notice.sentence")
                if signIn {
                    Text(context.signInThere).font(Theme.ui(12)).foregroundStyle(Theme.text2)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("agent.notice.there")
                        // "CodeConnect sees it when you're done": see `StartContext.watchSignIn`.
                        .task(id: context.id) { await context.watchSignIn() }
                    Text(StartContext.claudeSignIn).font(Theme.code(12)).foregroundStyle(Theme.text)
                        .textSelection(.enabled)
                        .padding(.leading, Theme.size(10))
                        .padding(.trailing, CopyButton.slot)
                        .padding(.vertical, Theme.size(6))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Theme.code, in: RoundedRectangle(cornerRadius: Theme.size(6)))
                        .accessibilityIdentifier("agent.notice.command")
                        .overlay(alignment: .trailing) {
                            CopyButton(text: StartContext.claudeSignIn, id: "agent.notice.copy")
                        }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(Theme.size(12))
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.boxFill, in: RoundedRectangle(cornerRadius: Theme.size(8)))
        .overlay(RoundedRectangle(cornerRadius: Theme.size(8)).strokeBorder(Theme.hairline))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("agent.notice")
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
