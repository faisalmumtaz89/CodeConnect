import CodeConnectKit
import SwiftUI

/// **The effort control under a model card's list** (the session panel's and the Start menu's): the heading, then a pill
/// for each level of the model's scale, wrapping to the card's width. **Default** stands first, a rule after it, then
/// the levels from the weakest to the strongest (`EffortScale`); the one in force is filled, Default while no level of
/// the scale is. A model that lists no levels says so in one quiet line, so the card keeps its height between models.
///
/// To the keys every pill is a row of the panel, in the order they are drawn, from `firstRow`, as the segments were.
struct EffortPills: View {
    let levels: [EffortChoice]
    /// The level drawn chosen; nil while the effort is the agent's own default, which Default stands for.
    let marked: String?
    /// The words of the Default pill: it names the level the model starts at where its agent names one.
    let defaultLabel: String
    /// Choosing Default, or nil where it cannot be chosen: a running agent whose menu has no level for it.
    let chooseDefault: (() -> Void)?
    let firstRow: Int
    let choose: (EffortChoice) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            MenuDivider().padding(.vertical, Theme.size(5))
            if levels.isEmpty {
                none
            } else {
                scale(EffortScale(levels))
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Effort")
    }

    private func scale(_ scale: EffortScale) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            MenuHeader(text: "Effort")
            EffortFlow(spacing: Theme.size(5)) {
                EffortPill(
                    text: defaultLabel, chosen: marked == nil, row: firstRow, id: "effort.level.default",
                    offered: marked != nil && chooseDefault != nil, choose: { chooseDefault?() })
                Rectangle().fill(Theme.hairline).frame(width: 1, height: Theme.size(16))
                ForEach(Array(scale.steps.enumerated()), id: \.offset) { at, level in
                    EffortPill(
                        text: level.label, chosen: level.value == marked, row: firstRow + 1 + at,
                        id: "effort.level.\(level.value)", offered: level.value != marked, choose: { choose(level) })
                }
            }
            .padding(.horizontal, Theme.size(10))
            .padding(.bottom, Theme.size(6))
        }
    }

    private var none: some View {
        HStack {
            Text("Effort").font(Theme.ui(11, .medium)).foregroundStyle(Theme.text3)
            Spacer()
            Text("No effort levels").font(Theme.ui(11.5)).foregroundStyle(Theme.text3)
        }
        .padding(.horizontal, Theme.size(10))
        .padding(.vertical, Theme.size(4))
    }
}

/// One level, a capsule: filled with the selection's own fill while it is the one in force.
private struct EffortPill: View {
    let text: String
    let chosen: Bool
    let row: Int
    let id: String
    let offered: Bool
    let choose: () -> Void

    var body: some View {
        Button {
            if offered { choose() }
        } label: {
            Text(text).font(Theme.ui(11.5, chosen ? .medium : .regular))
                .foregroundStyle(chosen ? Theme.text : Theme.text2)
                .padding(.horizontal, Theme.size(9))
                .frame(height: Theme.size(22))
                .background(chosen ? Theme.selected : .clear, in: Capsule())
                .overlay(Capsule().strokeBorder(chosen ? Theme.selectedBorder : Theme.hairline))
                .contentShape(Capsule())
        }
        .buttonStyle(.panelRow)
        .panelRow(row, id: id, choosable: offered, lifts: true, choose: choose)
        // A level that is not the one in force and cannot be sent (Default of an agent that cannot go back to it) is off.
        .disabled(!chosen && !offered)
        .accessibilityIdentifier(id)
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }
}

/// Pills in lines: as many on a line as fit the width offered, the next on the line under it.
private struct EffortFlow: Layout {
    let spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let frames = place(subviews, width: proposal.width ?? .infinity)
        return CGSize(width: proposal.width ?? frames.map(\.maxX).max() ?? 0, height: frames.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, frame) in zip(subviews, place(subviews, width: bounds.width)) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), proposal: .unspecified)
        }
    }

    private func place(_ subviews: Subviews, width: CGFloat) -> [CGRect] {
        var frames: [CGRect] = []
        var point = CGPoint.zero
        var line: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if point.x > 0, point.x + size.width > width {
                point = CGPoint(x: 0, y: point.y + line + spacing)
                line = 0
            }
            frames.append(CGRect(origin: point, size: size))
            point.x += size.width + spacing
            line = max(line, size.height)
        }
        return frames
    }
}
