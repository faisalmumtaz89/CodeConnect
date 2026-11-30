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

    @State private var keyboardScrolling = false
    @State private var hoveredIndex: Int?
    @State private var scrollTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(content.rows.enumerated()), id: \.element.id) { index, row in
                            Button { run(row) } label: {
                                MenuRow {
                                    Image(systemName: Self.symbol(for: row)).font(.system(size: 11))
                                        .foregroundStyle(Theme.text3)
                                        .frame(width: 14)
                                        .accessibilityHidden(true)
                                    Text(verbatim: row.title).font(Theme.mono(12)).foregroundStyle(Theme.text).fixedSize()
                                    ModelDetail(text: row.subtitle)
                                    if let scope = row.scope {
                                        Spacer(minLength: 6)
                                        Text(scope.label)
                                            .font(Theme.ui(10, .medium))
                                            .foregroundStyle(Theme.text3)
                                            .fixedSize()
                                    }
                                }
                                .environment(\.menuRowLit, index == lit)
                            }
                            .buttonStyle(.panelRow)
                            .accessibilityLabel(row.title)
                            .accessibilityIdentifier("session.slash.\(row.command)")
                            .accessibilityAddTraits(index == lit ? .isSelected : [])
                            .onHover { inside in hoveredIndex = inside ? index : (hoveredIndex == index ? nil : hoveredIndex); if inside && !keyboardScrolling { light(index) } }
                            .id(index)
                        }
                    }
                }
                .onChange(of: lit) { _, target in
                    guard hoveredIndex != target else { return }
                    keyboardScrolling = true
                    proxy.scrollTo(target)
                    scrollTask?.cancel()
                    scrollTask = Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(80))
                        guard !Task.isCancelled else { return }
                        keyboardScrolling = false
                    }
                }
                .onDisappear { scrollTask?.cancel() }
            }
            .frame(maxHeight: 280)
            .fixedSize(horizontal: false, vertical: true)
            if let caption = content.caption {
                Text(caption).font(Theme.ui(11.5)).foregroundStyle(Theme.text3)
                    .padding(.horizontal, 12)
                    .padding(.top, 5)
                    .padding(.bottom, 2)
            }
        }
        .menuCard()
    }

    /// Each command or skill's mark in SF Symbols.
    private static func symbol(for row: SlashRow) -> String {
        switch row.command {
        case "model": "cpu"
        case "effort": "gauge.with.dots.needle.50percent"
        case "compact": PanelSymbol.compact
        case "clear": PanelSymbol.clear
        case "diff": "plusminus"
        case "skill": "bolt.fill"
        default: "bolt"
        }
    }
}
