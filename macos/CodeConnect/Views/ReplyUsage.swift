import CodeConnectKit
import SwiftUI

/// What a run's reply bar shows before Send (`ReplyBar`): the conversation's size against its model's window in
/// figures, a hairline, and one small ring with its share (`ReplyBar.ring`: the window at the run's usage limit, else
/// the account's shortest), 8 pt apart; hovered, a card with every window and the details. Each part is drawn only where the Kit holds it. It asks the computer nothing: it draws what the app holds,
/// again each minute while shown, so a reset's countdown stays current.
struct ReplyUsage: View {
    let model: AppModel
    let key: String
    /// The pointer is on the figures, and the card shows.
    @Binding var hovered: Bool

    var body: some View {
        TimelineView(.everyMinute) { _ in
            if let bar = model.replyBar(for: key, now: .now), bar.context != nil || bar.ring != nil {
                // Never cut: the figures keep their width, and the bar's words give way.
                figures(bar)
                    .fixedSize()
                    .contentShape(Rectangle())
                    .onHover { hovered = $0 }
                    // Above the figures, its trailing edge on theirs, clear of them by the panels' one gap: its foot on
                    // theirs, then raised by their height and the gap.
                    .overlay(alignment: .bottomTrailing) {
                        // Or as if, for a test launch's `-CC_HOVER session.composer.usage`.
                        if hovered || HoverButtonStyle.forced("session.composer.usage") {
                            card(bar)
                                .fixedSize()
                                .offset(y: -(Self.figuresHeight + Theme.panelGap))
                        }
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(bar.spoken)
                    .accessibilityIdentifier("session.composer.usage")
                    // As far from Send as the bar's chips stand from each other, label to label: 8 + 2 + 8 pt, of
                    // which the bar's own spacing gives 6.
                    .padding(.trailing, Theme.size(12))
            }
        }
    }

    private func figures(_ bar: ReplyBar) -> some View {
        HStack(spacing: Theme.size(8)) {
            if let context = bar.context {
                let window = Text(" / \(context.window)").foregroundStyle(Theme.text3)
                Text("\(Text(context.used).foregroundStyle(Theme.text2))\(window)").font(Theme.mono(11))
            }
            if bar.context != nil && bar.ring != nil {
                Rectangle().fill(Theme.menuBorder).frame(width: 1, height: Theme.size(14))
            }
            if let ring = bar.ring {
                UsageRing(percent: ring.usedPercent, red: ring.usedPercent >= 100)
                Text("\(ring.usedPercent)%").font(Theme.mono(11))
                    .foregroundStyle(ring.usedPercent >= 100 ? Theme.red : Theme.text2)
            }
        }
        .frame(height: Self.figuresHeight)
    }

    private static var figuresHeight: CGFloat { Theme.size(30) }

    /// Context, each window with its share and reset, then the account: the rows the Kit holds, in that order.
    private func card(_ bar: ReplyBar) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let context = bar.context { row("Context", value: context.used, rest: "of \(context.window)") }
            ForEach(bar.limits, id: \.caption) { limit in
                row(limit.caption, value: "\(limit.usedPercent)%", rest: limit.resets)
            }
            if let note = bar.limitsNote { row(note) }
            if let account = bar.account { row("Account", rest: account) }
        }
        // A tip, not a menu: as wide as its rows, its own fill, border, corners and room, under the box's shadows.
        .padding(.vertical, Theme.size(9))
        .padding(.horizontal, Theme.size(13))
        .background {
            BoxShadow(radius: Theme.size(12))
            RoundedRectangle(cornerRadius: Theme.size(12)).fill(Theme.palette.cardFill)
        }
        .overlay(RoundedRectangle(cornerRadius: Theme.size(12)).strokeBorder(Theme.menuBorder))
    }

    /// A card row: its label muted in a 62 pt column, its value bright in Menlo beside it, then the rest muted at the
    /// trailing side.
    private func row(_ label: String, value: String? = nil, rest: String? = nil) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.size(8)) {
            Text(label).font(Theme.ui(12)).foregroundStyle(Theme.palette.cardMuted).frame(width: Theme.size(62), alignment: .leading)
            if let value { Text(value).font(Theme.mono(11.5)).foregroundStyle(Theme.text) }
            Spacer(minLength: Theme.size(8))
            if let rest { Text(rest).font(Theme.ui(11.5)).foregroundStyle(Theme.palette.cardMuted).fadingLine() }
        }
        .padding(.vertical, Theme.size(4))
    }
}

/// A usage window's share as a small ring: a dark track, filled clockwise from the top; red for a window that is full.
struct UsageRing: View {
    let percent: Int
    var red = false

    var body: some View {
        ZStack {
            // Inside its frame: the track's border and the share's arc stand within the 14 pt, never across its edge.
            Circle().strokeBorder(Theme.palette.usageTrack, lineWidth: Theme.size(2.6))
            Circle().inset(by: Theme.size(1.3)).trim(from: 0, to: CGFloat(percent) / 100)
                .stroke(red ? Theme.red : Theme.palette.usageFill, lineWidth: Theme.size(2.6))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: Theme.size(14), height: Theme.size(14))
    }
}
