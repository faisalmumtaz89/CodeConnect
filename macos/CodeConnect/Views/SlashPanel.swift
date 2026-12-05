import CodeConnectKit
import SwiftUI

/// The slash palette above a Claude run's reply box (Kit's `SlashPalette`): the commands this app answers itself, the
/// lit one lit as every panel's row is (`MenuRow`), the caption under a bare `/`. A click runs a row; the
/// pointer entering a row lights it (`light`), and the keys are the reply box's (`SlashPalette.outcome`).
struct SlashPanel: View {
    let content: SlashPalette.Content
    let lit: Int
    let light: (Int) -> Void
    let run: (SlashRow) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(content.rows.enumerated()), id: \.element.id) { index, row in
                let item = presentation(row)
                let rowID = "session.slash.\(row.command)"
                Button { run(row) } label: {
                    MenuRow {
                        Image(systemName: item.symbol).font(.system(size: Theme.size(11)))
                            .foregroundStyle(Theme.text3)
                            .frame(width: Theme.size(14))
                            .accessibilityHidden(true)
                        Text(verbatim: row.title).font(Theme.ui(12.5)).foregroundStyle(Theme.text).fixedSize()
                        ModelDetail(text: item.subtitle)
                    }
                    .environment(\.menuRowLit, index == lit || HoverButtonStyle.forced(rowID))
                    .environment(\.menuRowExternalGap, true)
                }
                .buttonStyle(.panelRow)
                .onHover { if $0 { light(index) } }
                .accessibilityLabel(row.title)
                .accessibilityIdentifier(rowID)
                .accessibilityAddTraits(index == lit ? .isSelected : [])
                .padding(.top, index == 0 ? 0 : MenuMetrics.rowGap)
            }
            if let caption = content.caption {
                Rectangle().fill(Theme.hairline).frame(height: 1).padding(.top, Theme.size(5))
                Text(caption).font(Theme.ui(11.5)).foregroundStyle(Theme.text3)
                    .padding(.horizontal, Theme.size(10))
                    .padding(.top, Theme.size(8))
                    .padding(.bottom, Theme.size(4))
            }
        }
        .padding(1)
        .menuCard()
    }

    private func presentation(_ row: SlashRow) -> (symbol: String, subtitle: String) {
        switch row.command {
        case "model": ("rectangle.stack", "Choose the model and effort")
        case "effort": ("bolt", "Choose the effort")
        case "compact": ("list.bullet", "Compact the context, with optional instructions")
        case "clear": ("trash", "Clear Claude’s context")
        case "diff": ("sidebar.right", "Show Changes")
        default: ("terminal", row.subtitle)
        }
    }
}
