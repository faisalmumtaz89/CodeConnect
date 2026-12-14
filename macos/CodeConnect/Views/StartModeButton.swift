import CodeConnectKit
import SwiftUI

/// The permission mode of a start, beside the model button: the chip and the list of the modes the agent offers that a
/// run's reply box draws (`HostedSettingsButton`), a mode the list marks `confirm` in red and chosen only once the form's
/// confirmation is answered (`confirmMode`). It names the mode chosen; while none is, the first of the agent's list,
/// its own starting mode, named and checked. Its list opens upward over the form with its trailing edge on the chip's, as the model's does.
struct StartModeButton: View {
    let modes: [MenuMode]
    /// The mode chosen; nil starts in the agent's own.
    let selected: MenuMode?
    @Binding var open: Bool
    let choose: (MenuMode) -> Void
    /// A mode the list marks `confirm` was chosen: nothing is held until the form's confirmation is.
    let confirmMode: (MenuMode) -> Void

    @Environment(\.startBox) private var startBox
    /// The chip, in `StartForm.space`.
    @State private var chip: CGRect = .zero

    private static let width: CGFloat = 220
    /// The mode a start runs in: the one chosen, else the first of the list (`RunSettings.standingMode`'s asking default).
    private var inForce: MenuMode? { selected ?? modes.first }
    private var label: String { inForce?.label ?? RunSettingWords.permissionMode }
    private var help: String { "\(RunSettingWords.permissionMode): \(label)" }

    /// The list, its trailing edge on the chip's and inside the box.
    private var placed: (x: CGFloat, width: CGFloat) {
        let width = startBox.width > 0 ? min(Theme.size(Self.width), startBox.width) : Theme.size(Self.width)
        return (max(startBox.minX, chip.maxX - width), width)
    }

    var body: some View {
        Button {
            open.toggle()
        } label: {
            HStack(spacing: Theme.size(5)) {
                Text(label).foregroundStyle(inForce?.confirm == true ? Theme.red : Theme.text).fadingLine()
                Image(systemName: "chevron.down").font(.system(size: Theme.size(8), weight: .semibold))
            }
            .font(InputBoxChip.font)
            .foregroundStyle(Theme.text2)
            .inputBoxChip(open: open)
        }
        .buttonStyle(.hover(radius: InputBoxMetrics.start.chipRadius, id: "start.mode"))
        .help(help)
        .expandable(RunSettingWords.permissionMode, value: label, help: help, open: open) { open.toggle() }
        .accessibilityIdentifier("start.mode")
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(StartForm.space)) } action: { chip = $0 }
        .overlay(alignment: .bottomLeading) {
            if open {
                card.openPanel()
                    .offset(x: placed.x - chip.minX, y: -(InputBoxMetrics.start.chipHeight + Theme.panelGap))
            }
        }
        .closesPanel($open)
    }

    /// The menus' one card, its rows the modes in the agent's order, those that ask first under a rule.
    private var card: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(modes.enumerated()), id: \.element.value) { index, mode in
                if mode.confirm, index > 0, !modes[index - 1].confirm { MenuDivider().padding(.vertical, Theme.size(5)) }
                row(index, mode)
            }
        }
        .frame(width: placed.width - 2 * (MenuMetrics.inset + 1))
        .fixedSize(horizontal: false, vertical: true)
        .padding(1)
        .menuCard()
        // The card takes every click inside it: one on a gap does nothing, rather than reaching the form under it.
        .contentShape(RoundedRectangle(cornerRadius: MenuMetrics.cardRadius))
        .onTapGesture {}
    }

    /// Row `index`. The checked one is the chosen mode, drawn in full with its check; a click on it only closes the list.
    private func row(_ index: Int, _ mode: MenuMode) -> some View {
        let marked = mode == inForce
        let id = "start.mode.\(mode.value)"
        let gap = index > 0 && !mode.confirm ? MenuMetrics.rowGap : 0
        let act = {
            open = false
            if !marked { if mode.confirm { confirmMode(mode) } else { choose(mode) } }
        }
        return Button(action: act) {
            MenuRow(chosen: marked) {
                Text(mode.label).font(Theme.ui(12.5)).foregroundStyle(mode.confirm ? Theme.red : Theme.text)
                    .fadingLine()
                    .layoutPriority(1)
            }
        }
        .buttonStyle(.panelRow)
        .panelRow(index, id: id, choosable: !marked, gap: gap, choose: act)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(id)
        .accessibilityAddTraits(marked ? .isSelected : [])
    }
}
