import SwiftUI

/// The one box a message is written in, the start form's and a run's reply box alike: the message on top, and under it
/// one bar, its controls on the leading side and Submit (or what stands in its place) on the trailing side, always one
/// row (`BarLayout`). It draws only the box: each place hands in its own field and controls, with their actions, keys
/// and identifiers.
struct InputBox<Field: View, Leading: View, Trailing: View>: View {
    /// 44 before a run, 46 in one.
    let barHeight: CGFloat
    /// The box's measures: a run's reply box keeps `.reply`; the start form's is `.start`.
    var metrics: InputBoxMetrics = .reply
    @ViewBuilder let field: Field
    @ViewBuilder let leading: Leading
    @ViewBuilder let trailing: Trailing
    @Environment(\.filesOver) private var filesOver

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            field
                .padding(.top, metrics.fieldTop)
                .padding(.horizontal, metrics.fieldSide)
                .padding(.bottom, metrics.fieldBottom)
            BarLayout(spacing: metrics.barSpacing) {
                leading
                Group { trailing }.layoutValue(key: BarLayout.Trailing.self, value: true)
            }
            .frame(height: Theme.size(barHeight))
            .padding(.horizontal, metrics.barInset)
        }
        .environment(\.inputBoxMetrics, metrics)
        // Drawn behind the contents, rim and all: a menu opened from the bar may sit over the box's edge and covers it.
        .background {
            rim
            surface
        }
    }

    /// A dark fill, darker toward the foot; a fine border; a faint line of light along the inside of its top; the
    /// box's shadows under it.
    private var surface: some View {
        let shape = RoundedRectangle(cornerRadius: metrics.radius)
        let p = Theme.palette
        return ZStack(alignment: .top) {
            BoxShadow(radius: metrics.radius, compact: metrics == .start)
            shape.fill(LinearGradient(
                colors: [p.inputTop, p.inputBottom], startPoint: .top, endPoint: .bottom))
            shape.strokeBorder(p.inputBorder)
            Rectangle().fill(p.inputSheen).frame(height: 1)
                .padding(.horizontal, metrics.radius + 1)
                .padding(.top, 2)
        }
    }

    /// The lit rim: a fine line `metrics.rimGap` outside the box all round, brightest at its top, and brighter while files are
    /// dragged over where they would land. It takes no clicks.
    private var rim: some View {
        let p = Theme.palette
        let stops = p.inputRimStops
        return RoundedRectangle(cornerRadius: metrics.radius + metrics.rimGap)
            .strokeBorder(
                LinearGradient(
                    stops: [
                        .init(color: stops[0], location: 0),
                        .init(color: stops[1], location: 0.6),
                        .init(color: stops[2], location: 1),
                    ],
                    startPoint: .top, endPoint: .bottom),
                lineWidth: 1)
            .overlay {
                if filesOver {
                    let color = p.isDark ? Theme.text.opacity(0.55) : p.inputRimDropStops[0]
                    RoundedRectangle(cornerRadius: metrics.radius + metrics.rimGap + 1.5)
                        .strokeBorder(color, lineWidth: 1.5)
                        .padding(-1.5)
                }
            }
            .padding(-metrics.rimGap)
            .allowsHitTesting(false)
    }
}

/// The box's submit: a prominent square while it can be pressed, a faint one with a muted arrow while it
/// cannot. What it does, when, and what it is called are its place's own.
struct InputBoxSubmit: View {
    let enabled: Bool
    let id: String
    let label: String
    let help: String
    let action: () -> Void
    @Environment(\.inputBoxMetrics) private var metrics

    /// The lit fill, the app's active submit fill: the update button wears it too.
    @MainActor static var lit: Color { Theme.submitFill }

    var body: some View {
        Button(action: action) {
            Group {
                if metrics == .start {
                    StartGlyph.submit
                } else {
                    Image(systemName: "arrow.up").font(.system(size: Theme.size(metrics.submitGlyph), weight: .bold))
                }
            }
            .foregroundStyle(enabled ? Theme.onSubmit : Theme.text3)
            .frame(width: metrics.submitSize, height: metrics.submitSize)
            .background(
                enabled ? (metrics == .start ? Theme.accent : Self.lit) : Theme.palette.inputDisabledSubmit,
                in: RoundedRectangle(cornerRadius: metrics.submitRadius))
        }
        // The hover style takes a click on its whole frame, so the square's corners press; its faint face is its off look,
        // with no fade on top.
        .buttonStyle(.hover(radius: metrics.submitRadius, over: true, fades: false, id: id))
        .disabled(!enabled)
        .help(help)
        .accessibilityLabel(label)
        .accessibilityIdentifier(id)
    }
}

/// A bar of controls in one row, `spacing` apart: the leading ones from its leading edge, those marked `Trailing` at its
/// trailing edge, at least 8 pt from them. A control marked `yields(_:)` has words that fade where cut, and gives way
/// when the bar is short of room; every other control keeps its own width. Room is shared in two rounds: first every
/// yielding control gets its words up to `InputBoxChip.floor` (all of them, if shorter), and where even that does not
/// fit, the lowest `yields` gives its floor up first; then what is left goes to them whole, highest `yields` first.
/// The bar is wider than it is given only when its controls at their least do not fit; the floors never widen it.
struct BarLayout: Layout {
    /// The control stands at the bar's trailing edge.
    struct Trailing: LayoutValueKey { static let defaultValue = false }
    /// How late the control's words give way: the lowest first. Nil for a control that keeps its width.
    struct Yields: LayoutValueKey { static let defaultValue: Int? = nil }

    var spacing: CGFloat = Theme.size(6)
    static var gap: CGFloat { Theme.size(8) }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let widths = widths(for: proposal.width, subviews)
        let used = widths.reduce(0, +) + gaps(subviews)
        let height = subviews.indices.map { subviews[$0].sizeThatFits(.init(width: widths[$0], height: nil)).height }
            .max() ?? 0
        // As wide as it is given, and never narrower than its controls at their least: what holds it learns what it
        // truly needs, and is never widened by the floors.
        return CGSize(width: max(proposal.width ?? used, used), height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let widths = widths(for: bounds.width, subviews)
        var x = bounds.minX
        var trailingX = bounds.maxX - subviews.indices.filter { subviews[$0][Trailing.self] }
            .reduce(0) { $0 + widths[$1] + spacing } + spacing
        for index in subviews.indices {
            let size = ProposedViewSize(width: widths[index], height: bounds.height)
            if subviews[index][Trailing.self] {
                subviews[index].place(at: CGPoint(x: trailingX, y: bounds.midY), anchor: .leading, proposal: size)
                trailingX += widths[index] + spacing
            } else {
                subviews[index].place(at: CGPoint(x: x, y: bounds.midY), anchor: .leading, proposal: size)
                x += widths[index] + spacing
            }
        }
    }

    private func gaps(_ subviews: Subviews) -> CGFloat {
        let split = subviews.contains { $0[Trailing.self] } && subviews.contains { !$0[Trailing.self] }
        return CGFloat(max(subviews.count - 1, 0)) * spacing + (split ? max(Self.gap - spacing, 0) : 0)
    }

    /// Each control's width in a bar `width` wide (nil: as wide as they want).
    private func widths(for width: CGFloat?, _ subviews: Subviews) -> [CGFloat] {
        let whole = subviews.map { $0.sizeThatFits(.unspecified).width }
        guard let width else { return whole }
        var widths = whole
        let yielding = subviews.indices.filter { subviews[$0][Yields.self] != nil }
            .sorted { subviews[$0][Yields.self]! < subviews[$1][Yields.self]! }
        var least: [Int: CGFloat] = [:]
        for index in yielding {
            least[index] = subviews[index].sizeThatFits(.init(width: 0, height: nil)).width
            widths[index] = min(whole[index], least[index]! + InputBoxChip.floor)
        }
        var room = width - gaps(subviews) - widths.reduce(0, +)
        // Short even of the floors: the lowest gives its floor up first, down to its least.
        for index in yielding where room < 0 {
            let given = min(-room, widths[index] - least[index]!)
            widths[index] -= given
            room += given
        }
        // Room to spare: the highest takes its whole words first.
        for index in yielding.reversed() where room > 0 {
            let taken = min(room, whole[index] - widths[index])
            widths[index] += taken
            room -= taken
        }
        return widths
    }
}

extension View {
    /// A bar control whose words fade where cut when the bar is short of room, `order` saying how late: the lowest
    /// first (`BarLayout`).
    func yields(_ order: Int) -> some View { layoutValue(key: BarLayout.Yields.self, value: order) }

    /// A chip in the box's bar, drawn around its label to the box's measures (`InputBoxMetrics`): its side inset, height
    /// and corners, filled while its menu is `open`; `bordered`, the model chip's fine border. Its whole frame takes a
    /// click.
    func inputBoxChip(open: Bool, bordered: Bool = false, side: CGFloat? = nil) -> some View {
        modifier(InputBoxChipShape(open: open, bordered: bordered, side: side))
    }
}

private struct InputBoxChipShape: ViewModifier {
    let open: Bool
    let bordered: Bool
    let side: CGFloat?
    @Environment(\.inputBoxMetrics) private var metrics

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: metrics.chipRadius)
        content
            .padding(.horizontal, side ?? metrics.chipSide)
            .frame(height: metrics.chipHeight)
            .background(open && metrics != .start ? Theme.selected : .clear, in: shape)
            .overlay {
                if bordered { shape.strokeBorder(Theme.palette.controlBorder) }
            }
            .contentShape(Rectangle())
    }
}

/// An input box's measures. A run's reply box (`.reply`) keeps its own; the start form's box (`.start`) is drawn at
/// 720×116: corners 10 with the rim 3 outside them, its words 14 pt on 20 pt lines 13 pt from the top and 16 from the
/// sides, a 44 pt bar 8 in from the sides, chips 26 tall with corners of 7, and Start 28 with corners of 8.
struct InputBoxMetrics: Equatable {
    var radius: CGFloat
    var rimGap: CGFloat
    var fieldTop: CGFloat
    var fieldSide: CGFloat
    var fieldBottom: CGFloat
    var textSize: CGFloat
    var lineSpacing: CGFloat
    var barInset: CGFloat
    var barSpacing: CGFloat
    var chipHeight: CGFloat
    var chipRadius: CGFloat
    var chipSide: CGFloat
    var submitSize: CGFloat
    var submitRadius: CGFloat
    var submitGlyph: CGFloat

    /// The reply box's measures at 100%: `textSize` and `submitGlyph` are type sizes, which `Theme`'s fonts scale.
    static var reply: InputBoxMetrics {
        InputBoxMetrics(
            radius: Theme.size(16), rimGap: Theme.size(4), fieldTop: Theme.size(18), fieldSide: Theme.size(20),
            fieldBottom: Theme.size(10), textSize: 15, lineSpacing: Theme.size(5), barInset: Theme.size(12),
            barSpacing: Theme.size(6), chipHeight: Theme.size(28), chipRadius: Theme.size(8), chipSide: Theme.size(8),
            submitSize: Theme.size(30), submitRadius: Theme.size(9), submitGlyph: 13)
    }
    static var start: InputBoxMetrics {
        InputBoxMetrics(
            radius: Theme.size(10), rimGap: Theme.size(3), fieldTop: Theme.size(13), fieldSide: Theme.size(16),
            fieldBottom: 0, textSize: 14, lineSpacing: Theme.size(3), barInset: Theme.size(8),
            barSpacing: Theme.size(4), chipHeight: Theme.size(26), chipRadius: Theme.size(7), chipSide: Theme.size(7),
            submitSize: Theme.size(28), submitRadius: Theme.size(8), submitGlyph: 12)
    }
    /// The start box's least height, its bar included.
    static var startHeight: CGFloat { Theme.size(116) }
}

extension EnvironmentValues {
    @Entry var inputBoxMetrics = InputBoxMetrics.reply
}

/// The box's measures its places share: the bar's side inset, and the message's line spacing (its text at 15 pt
/// stands 1.55 lines apart).
enum InputBoxLayout {
    static var barInset: CGFloat { Theme.size(12) }
    static var lineSpacing: CGFloat { Theme.size(5) }
    /// From what stands above the box to the box itself: 30 pt to its lit rim, which is 4 pt outside it.
    static var above: CGFloat { Theme.size(30 + 4) }
}

/// The bar's chips' words, 12.5 pt medium; words cut keep `floor` while the bar has room for every chip's
/// (`BarLayout`). Their size is the box's (`InputBoxMetrics`).
enum InputBoxChip {
    @MainActor static var font: Font { Theme.ui(12.5, .medium) }
    /// About four letters: a chip cut to it still says which it is.
    static var floor: CGFloat { Theme.size(40) }
}

/// Template artwork for the start box and its menus, at the interface scale.
enum StartGlyph: String, View {
    case attach, monitor, server, folder, branch, chevron, submit

    var body: some View {
        let side: CGFloat = switch self {
        case .attach: Theme.size(13)
        case .chevron: Theme.size(8)
        default: Theme.size(12)
        }
        Image("start-\(rawValue)").resizable()
            .frame(width: side, height: side)
            .accessibilityHidden(true)
    }
}

/// The input box's deep and close shadows. Insetting the backing shapes controls their spread.
struct BoxShadow: View {
    let radius: CGFloat
    var compact = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius)
        let p = Theme.palette
        if compact {
            let margin = Theme.size(40)
            Canvas { context, size in
                let box = CGRect(origin: .zero, size: size).insetBy(dx: margin, dy: margin)
                let spread = Theme.size(10)
                let deep = box.insetBy(dx: spread, dy: spread).offsetBy(dx: 0, dy: Theme.size(16))
                context.drawLayer { layer in
                    layer.addFilter(.blur(radius: Theme.size(11)))
                    layer.fill(Path(roundedRect: deep, cornerRadius: max(0, radius - spread)), with: .color(p.boxShadowDeepColor))
                }
                context.addFilter(.blur(radius: Theme.size(3)))
                context.fill(Path(roundedRect: box.offsetBy(dx: 0, dy: Theme.size(3)), cornerRadius: radius),
                             with: .color(p.boxShadowCloseColor))
            }
            .padding(-margin)
            .allowsHitTesting(false)
        } else if p.isDark {
            // The canvas extends beyond the box so its bounds leave room for the shadow to fade.
            let margin = p.boxShadowDeepY + p.boxShadowDeepRadius
            Canvas { context, size in
                let box = CGRect(origin: .zero, size: size).insetBy(dx: margin, dy: margin)
                context.drawLayer { layer in
                    layer.addFilter(.blur(radius: p.boxShadowDeepRadius / 2))
                    let deep = box.offsetBy(dx: 0, dy: p.boxShadowDeepY)
                    layer.fill(shape.inset(by: Theme.size(10)).path(in: deep), with: .color(p.boxShadowDeepColor))
                }
                context.drawLayer { layer in
                    layer.addFilter(.blur(radius: p.boxShadowCloseRadius / 2))
                    layer.fill(shape.path(in: box.offsetBy(dx: 0, dy: p.boxShadowCloseY)), with: .color(p.boxShadowCloseColor))
                }
            }
            .padding(-margin)
            .allowsHitTesting(false)
        } else {
            ZStack {
                shape.inset(by: Theme.size(12)).fill(p.boxShadowBacking)
                    .shadow(color: p.boxShadowDeepColor, radius: p.boxShadowDeepRadius, y: p.boxShadowDeepY)
                shape.inset(by: Theme.size(2)).fill(p.boxShadowBacking)
                    .shadow(color: p.boxShadowCloseColor, radius: p.boxShadowCloseRadius, y: p.boxShadowCloseY)
            }
        }
    }
}
