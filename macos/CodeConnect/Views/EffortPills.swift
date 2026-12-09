import CodeConnectKit
import SwiftUI

/// **The effort control under a model card's list** (the session panel's and the Start menu's): the heading, then a pill
/// for each level of the model's scale, wrapping to the card's width. The agent's own default, where it lists one, stands
/// first with a rule after it, then the levels from the weakest to the strongest (`EffortScale`); the one in force is
/// filled. A model that lists no levels says so in one quiet line, so the card keeps its height between models.
///
/// To the keys every pill is a row of the panel, in the order they are drawn, from `firstRow`, as the segments were.
struct EffortPills: View {
    let levels: [EffortChoice]
    /// The level drawn chosen: the effort the run or the start is at, else the model's own default; nil when none is.
    let marked: String?
    /// No effort was chosen, so the one in force is the agent's own: the heading says so.
    let isDefault: Bool
    let firstRow: Int
    /// An effort that choosing makes the person's own. The marked one is not offered, unless it is only the default.
    let offers: (EffortChoice) -> Bool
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
        let pinned = scale.auto == nil ? 0 : 1
        return VStack(alignment: .leading, spacing: 0) {
            MenuHeader(text: isDefault ? "Effort · Default" : "Effort")
            EffortFlow(spacing: Theme.size(5)) {
                if let auto = scale.auto {
                    pill(auto, row: firstRow)
                    Rectangle().fill(Theme.hairline).frame(width: 1, height: Theme.size(16))
                }
                ForEach(Array(scale.steps.enumerated()), id: \.offset) { at, level in
                    pill(level, row: firstRow + pinned + at)
                }
            }
            .padding(.horizontal, Theme.size(10))
            .padding(.bottom, Theme.size(6))
        }
    }

    private func pill(_ level: EffortChoice, row: Int) -> some View {
        EffortPill(
            text: level.label, chosen: level.value == marked, row: row, id: "effort.level.\(level.value)",
            offered: offers(level), choose: { choose(level) })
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
