import CodeConnectKit
import SwiftUI

/// The Active list with nothing in it: where runs come from, in plain words at the list's top (14 medium over 13 t3),
/// and New Session as the page type's button; ⌘N is the window's own shortcut.
struct NoAgentsYet: View {
    let newAgent: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.size(8)) {
            Text(FleetWords.noRunsYet).font(Theme.ui(14, .medium)).foregroundStyle(Theme.text)
            Text(FleetWords.runsComeFrom)
                .font(Theme.ui(13))
                .foregroundStyle(Theme.text3)
                .lineSpacing(Theme.size(2))
                .fixedSize(horizontal: false, vertical: true)
            SettingsButton(title: AddKind.agent.title, id: "noAgents.newAgent", action: newAgent)
                .padding(.top, Theme.size(6))
        }
        .accessibilityElement(children: .contain)
    }
}
