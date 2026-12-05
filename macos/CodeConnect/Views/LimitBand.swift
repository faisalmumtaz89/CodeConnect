import CodeConnectKit
import SwiftUI

/// Over the reply box while the run is at a usage limit (`LimitFoot`): which limit, when it resets, the account's
/// windows with the full one red, and the account. It holds no state and asks the computer nothing: it draws what the
/// app holds, again each minute, so the countdown stays current.
struct LimitBand: View {
    let model: AppModel
    let key: String
    @State private var problem: String?

    var body: some View {
        TimelineView(.everyMinute) { context in
            if let foot = model.limitFoot(for: key, now: context.date) {
                VStack(alignment: .leading, spacing: Theme.size(10)) {
                    VStack(alignment: .leading, spacing: Theme.size(10)) {
                        HStack(spacing: Theme.size(8)) {
                            UsageRing(percent: 100, red: true)
                            Text(foot.title).font(Theme.ui(12.5, .medium)).foregroundStyle(Theme.text)
                            Spacer(minLength: Theme.size(12))
                            if let resets = foot.resets {
                                Text(resets).font(Theme.ui(12)).foregroundStyle(Theme.text3).fadingLine()
                            }
                        }
                        if !foot.limits.isEmpty || foot.account != nil {
                            HStack(spacing: Theme.size(16)) {
                                ForEach(foot.limits, id: \.caption) { limit in
                                    let full = limit.caption == foot.full
                                    HStack(spacing: Theme.size(5)) {
                                        UsageRing(percent: limit.usedPercent, red: full)
                                        Text(limit.caption).font(Theme.ui(12)).foregroundStyle(Theme.text2)
                                        Text("\(limit.usedPercent)%").font(Theme.mono(11))
                                            .foregroundStyle(full ? Theme.red : Theme.text3)
                                    }
                                }
                                if let account = foot.account {
                                    Text("· \(account)").font(Theme.ui(12)).foregroundStyle(Theme.text3)
                                        .fadingLine(start: true)
                                }
                            }
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("session.limit")
                    if let account = model.nextAccount(for: key) {
                        Button { Task { problem = await model.continueOnAccount(account, for: key) } } label: {
                            Text("Continue on \(account.label)")
                        }
                        .buttonStyle(.hover(radius: Theme.size(5), id: "session.limit.continue"))
                        .disabled(model.accountsBusy)
                        .accessibilityIdentifier("session.limit.continue")
                    }
                    if let problem { Text(problem).accessibilityIdentifier("session.limit.problem") }
                }
                .padding(.horizontal, Theme.size(24))
                .padding(.top, Theme.size(14))
                .padding(.bottom, Theme.size(8))
                .overlay(alignment: .top) { Rectangle().fill(Theme.hairline).frame(height: 1) }
                .padding(.horizontal, Theme.size(4))
                .onConversationColumn()
            }
        }
    }
}
