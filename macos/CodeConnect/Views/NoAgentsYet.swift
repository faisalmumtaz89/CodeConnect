import CodeConnectKit
import SwiftUI

/// The list with nothing in it, under its Sessions heading: one quiet line of where sessions come from (13 t2, then 12
/// t3), S14e. New Session stays in the tools row (⌘N); there is no second button.
struct NoAgentsYet: View {
    var body: some View {
        VStack(alignment: .leading, spacing: Theme.size(8)) {
            Text(FleetWords.noRunsYet).font(Theme.ui(13)).foregroundStyle(Theme.text2)
            Text(FleetWords.runsComeFrom)
                .font(Theme.ui(12))
                .foregroundStyle(Theme.text3)
                .lineSpacing(Theme.size(2.5))
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .contain)
    }
}
