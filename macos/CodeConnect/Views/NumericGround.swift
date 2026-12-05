import CodeConnectKit
import SwiftUI

/// The start pane's generative ground (`NumericField` + `StartField`): the start screen's background chosen in
/// Settings › Appearance (Digits, Dots, Lines, Glow or Off), in the active theme's greys, staying calm around what
/// stands on it (`clear`).
/// The pointer lights a soft lens; a click on the bare ground sends one ring outward.
/// Decoration only: hidden from accessibility, never takes focus, pauses under Reduce Motion,
/// inactive windows, `Still` motion, or while Settings covers the workspace.
struct NumericGround: View {
    /// Where the form stands, in this view's coordinates: the field is calm there.
    let clear: CGRect
    /// Non-nil when driven by a local preview palette (`AppearancePreviewStage` / `ThemeEditor`),
    /// bypassing `AppearanceStore.shared` and `agentsShown` gating so Theme Editor edits preview live.
    var previewPalette: ResolvedPalette? = nil
    /// Non-nil when a preview shows one particular background (each choice in Settings › Appearance draws its own).
    var previewStart: StartAnimationConfig? = nil
    /// Virtual scale factor (`1.0` on `StartPane`; `< 1.0` in miniature previews so the calm halo scales honestly).
    var scale: CGFloat = 1.0

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The window is key in the active app: the drift runs only there. A render draws its inactive app's window with the
    /// key window's look (`RenderLook`), which `appearsActive` follows, so the app's own activity is read from AppKit
    /// too (`appActive`); without it the drift ran on in a render, which never settled.
    @Environment(\.appearsActive) private var appearsActive
    @State private var appActive = NSApp.isActive
    /// Settings covers the pane without removing it: the drift and theme sync pause while it does.
    @Environment(\.agentsShown) private var agentsShown
    @State private var traces = Traces()
    @State private var numericCache = NumericField.Cache()
    @State private var gridCache = StartField.GridCache()

    @State private var activeStart: StartAnimationConfig = AppearanceStore.shared.preferences.startScreen
    @State private var activeStops: [ThemeColor] = Theme.palette.numericStops
    @State private var activeMaxAlpha: Double = Theme.palette.numericMaxAlpha

    private var isPreview: Bool { previewPalette != nil || previewStart != nil }

    private var effectiveStart: StartAnimationConfig {
        previewStart ?? activeStart
    }

    private var effectiveStops: [ThemeColor] {
        previewPalette?.numericStops ?? activeStops
    }

    private var effectiveMaxAlpha: Double {
        previewPalette?.numericMaxAlpha ?? activeMaxAlpha
    }

    /// The pointer's lens and rings, held outside the view's state: a change is drawn at the drift's next frame, so
    /// moving the pointer never redraws the ground by itself (as state, each move redrew it, about 80 times a second).
    private final class Traces {
        var hover: CGPoint?
        var ripples: [NumericField.Ripple] = []
    }

    #if DEBUG
        @Environment(\.numericFieldMoment) private var renderMoment
    #endif

    private func moment(at date: Date, still: Bool) -> NumericField.Moment {
        #if DEBUG
            if let renderMoment { return renderMoment }
        #endif
        return NumericField.moment(at: date, still: still, hover: traces.hover, ripples: traces.ripples)
    }

    var body: some View {
        let start = effectiveStart
        let style = start.style
        let stops = effectiveStops
        let alphaScale = effectiveMaxAlpha / 0.62 * start.intensity.alphaMultiplier
        let isStill = reduceMotion || start.motion == .still
        let isActive = (isPreview || agentsShown) && appearsActive && appActive

        Group {
            if style == .off {
                Color.clear
            } else {
                TimelineView(NumericField.schedule(still: isStill, active: isActive)) { timeline in
                    let baseMoment = moment(at: timeline.date, still: isStill)
                    switch style {
                    case .digits:
                        numericCanvas(stops: stops, alphaScale: alphaScale, moment: baseMoment)
                    case .dots, .lines:
                        geometricCanvas(style: style, stops: stops, alphaScale: alphaScale, moment: baseMoment)
                    case .glow:
                        glowCanvas(peak: stops[stops.count - 1], alphaScale: alphaScale, moment: baseMoment)
                    case .off:
                        Color.clear
                    }
                }
            }
        }
        .onAppear { if !isPreview { syncAppearance() } }
        .onChange(of: agentsShown) { _, shown in if !isPreview && shown { syncAppearance() } }
        .onChange(of: AppearanceStore.shared.activePalette.numericStops) { _, _ in
            if !isPreview && agentsShown { syncAppearance() }
        }
        .onChange(of: AppearanceStore.shared.activePalette.numericMaxAlpha) { _, _ in
            if !isPreview && agentsShown { syncAppearance() }
        }
        .onChange(of: AppearanceStore.shared.preferences.startScreen) { _, _ in
            if !isPreview && agentsShown { syncAppearance() }
        }
        .contentShape(Rectangle())
        // What stands on the ground (the box, its menus) takes the pointer, so the lens never lights under it.
        .onContinuousHover { phase in
            switch phase {
            case .active(let point):
                traces.hover = scale == 1 ? point : CGPoint(x: point.x / scale, y: point.y / scale)
            case .ended:
                traces.hover = nil
            }
        }
        .simultaneousGesture(
            SpatialTapGesture().onEnded { tap in
                let pt = scale == 1 ? tap.location : CGPoint(x: tap.location.x / scale, y: tap.location.y / scale)
                let virtualClear = scaledClear
                traces.ripples = NumericField.ring(
                    at: pt, time: Date.timeIntervalSinceReferenceDate, adding: traces.ripples, clear: virtualClear,
                    still: isStill)
            }
        )
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            appActive = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            appActive = false
        }
        .accessibilityHidden(true)
    }

    private var scaledClear: CGRect {
        guard scale != 1, scale > 0 else { return clear }
        return CGRect(
            x: clear.minX / scale,
            y: clear.minY / scale,
            width: clear.width / scale,
            height: clear.height / scale
        )
    }

    private func numericCanvas(stops: [ThemeColor], alphaScale: Double, moment: NumericField.Moment) -> some View {
        let virtualClear = scaledClear
        let drawScale = scale
        let compact = isPreview
        return Canvas(rendersAsynchronously: true) { context, size in
            let virtualSize = drawScale == 1 ? size : CGSize(width: size.width / drawScale, height: size.height / drawScale)
            var ctx = context
            if drawScale != 1 { ctx.scaleBy(x: drawScale, y: drawScale) }
            // Each glyph in each neutral is drawn once, as a symbol, and placed per mark: a quarter of the cost of
            // laying out a glyph of text per mark (5.0 ms a frame against 17.4 ms for a 1164×846 panel, offscreen).
            for mark in NumericField.marks(
                size: virtualSize, clear: virtualClear, cache: numericCache, moment: moment, compact: compact
            ) {
                guard let symbol = ctx.resolveSymbol(id: Self.symbol(mark.glyph, mark.stop)) else { continue }
                var placed = ctx
                placed.opacity = mark.opacity * alphaScale
                // SVG text on this grid has its baseline 3.4 pt below the cell centre.
                placed.draw(symbol, at: CGPoint(x: mark.point.x, y: mark.point.y - 0.5), anchor: .center)
            }
        } symbols: {
            // One list, so every symbol's id is its own (a ForEach inside a ForEach repeats the inner ids).
            ForEach(0..<(NumericField.glyphs.count * NumericField.stops.count), id: \.self) { id in
                // Menlo Regular sits on the field’s fixed 8.4 × 11.6 grid.
                Text(NumericField.glyphs[id / NumericField.stops.count])
                    .font(Theme.fixedMenlo(9.8))
                    .foregroundStyle(stops[id % stops.count].color)
                    .tag(id)
            }
        }
    }

    private func geometricCanvas(
        style: StartAnimationStyle, stops: [ThemeColor], alphaScale: Double, moment: NumericField.Moment
    ) -> some View {
        let virtualClear = scaledClear
        let drawScale = scale
        let compact = isPreview
        let resolvedColors = stops.map(\.color)
        return Canvas(rendersAsynchronously: true) { context, size in
            let virtualSize = drawScale == 1 ? size : CGSize(width: size.width / drawScale, height: size.height / drawScale)
            var ctx = context
            if drawScale != 1 { ctx.scaleBy(x: drawScale, y: drawScale) }

            let elements = StartField.elements(
                style: style,
                size: virtualSize,
                clear: virtualClear,
                cache: gridCache,
                moment: moment,
                compact: compact
            )

            for el in elements {
                let color = resolvedColors[min(el.stop, resolvedColors.count - 1)]
                let alpha = min(1, el.opacity * alphaScale)
                let shading = GraphicsContext.Shading.color(color.opacity(alpha))

                switch el.shape {
                case .dot(let r):
                    let rect = CGRect(x: el.point.x - r, y: el.point.y - r, width: r * 2, height: r * 2)
                    ctx.fill(Path(ellipseIn: rect), with: shading)

                case .dash(let length, let angle):
                    let dx = CGFloat(cos(angle)) * length * 0.5
                    let dy = CGFloat(sin(angle)) * length * 0.5
                    var path = Path()
                    path.move(to: CGPoint(x: el.point.x - dx, y: el.point.y - dy))
                    path.addLine(to: CGPoint(x: el.point.x + dx, y: el.point.y + dy))
                    ctx.stroke(path, with: shading, style: StrokeStyle(lineWidth: 1.3, lineCap: .round))
                }
            }
        }
    }

    /// The Glow: two soft lights of the theme's brightest grey, each fading to nothing over its radius.
    private func glowCanvas(peak: ThemeColor, alphaScale: Double, moment: NumericField.Moment) -> some View {
        let color = peak.color
        return Canvas(rendersAsynchronously: true) { context, size in
            for light in StartField.lights(moment: moment) {
                var ctx = context
                // The light's radius is a fraction of each side, so it is an ellipse the shape of the ground.
                ctx.scaleBy(x: size.width, y: size.height)
                let gradient = Gradient(stops: [
                    .init(color: color.opacity(min(1, light.opacity * alphaScale)), location: 0),
                    .init(color: color.opacity(0), location: 1),
                ])
                ctx.fill(
                    Path(CGRect(x: 0, y: 0, width: 1, height: 1)),
                    with: .radialGradient(gradient, center: light.center, startRadius: 0, endRadius: light.radius))
            }
        }
    }

    private func syncAppearance() {
        let p = AppearanceStore.shared.activePalette
        let start = AppearanceStore.shared.preferences.startScreen
        if activeStart != start { activeStart = start }
        if activeStops != p.numericStops { activeStops = p.numericStops }
        if activeMaxAlpha != p.numericMaxAlpha { activeMaxAlpha = p.numericMaxAlpha }
    }

    private static func symbol(_ glyph: Int, _ stop: Int) -> Int { glyph * NumericField.stops.count + stop }
}

#if DEBUG
    extension EnvironmentValues {
        /// A repeatable instant of the pointer and clock for offscreen renders.
        @Entry var numericFieldMoment: NumericField.Moment? = nil
    }
#endif
