import CodeConnectKit
import SwiftUI

/// The start screen's background chosen in Settings › Appearance, drawn by `StartGround.metal` in the active theme's grey
/// or one tint, staying calm around what stands on it (`clear`).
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
    @Environment(\.displayScale) private var displayScale
    @State private var appActive = NSApp.isActive
    /// Settings covers the pane without removing it: the drift and theme sync pause while it does.
    @Environment(\.agentsShown) private var agentsShown
    @State private var traces = Traces()

    @State private var activeStart: StartAnimationConfig = AppearanceStore.shared.preferences.startScreen
    @State private var activeStops: [ThemeColor] = Theme.palette.numericStops
    @State private var activeDark: Bool = Theme.palette.isDark
    @State private var activeMaxAlpha: Double = Theme.palette.numericMaxAlpha

    private var isPreview: Bool { previewPalette != nil || previewStart != nil }

    private var effectiveStart: StartAnimationConfig {
        previewStart ?? activeStart
    }

    private var effectiveStops: [ThemeColor] {
        previewPalette?.numericStops ?? activeStops
    }

    /// The one colour the background is drawn in: the chosen tint, or the theme's brightest grey.
    private var ink: ThemeColor {
        effectiveStart.color.tint(dark: previewPalette?.isDark ?? activeDark) ?? effectiveStops[effectiveStops.count - 1]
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
        let alphaScale = effectiveMaxAlpha / 0.62 * start.intensity.alphaMultiplier
        let isStill = reduceMotion || start.motion == .still
        let isActive = (isPreview || agentsShown) && appearsActive && appActive

        Group {
            if style == .off {
                Color.clear
            } else {
                TimelineView(NumericField.schedule(still: isStill, active: isActive)) { timeline in
                    ground(start, strength: alphaScale, moment: moment(at: timeline.date, still: isStill))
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

    /// The chosen background, drawn by its function in `StartGround.metal`.
    private func ground(_ start: StartAnimationConfig, strength: Double, moment: NumericField.Moment) -> some View {
        let box = clear, scale = scale, tight = isPreview ? min(1, 0.19 / scale) : 1.0, pixel = 1 / displayScale
        // The still moment as it is; any other at the chosen pace, within a day, which is what a `Float` holds to a frame.
        let clock = moment.time == NumericField.stillTime
            ? moment.time : (moment.time * start.motion.pace).truncatingRemainder(dividingBy: 86_400)
        let hover = moment.hover.map { ($0.x, $0.y, 1.0) } ?? (0, 0, 0)
        let rings = moment.ripples.flatMap {
            [Float($0.point.x), Float($0.point.y), Float(moment.time - $0.birth)]
        }
        return GeometryReader { geometry in
            Rectangle().fill(.white).colorEffect(
                Shader(
                    function: ShaderFunction(library: .default, name: "start_\(start.style.rawValue)"),
                    arguments: [
                        .float2(geometry.size), .float4(box.minX, box.minY, box.width, box.height), .float(clock),
                        .float3(hover.0, hover.1, hover.2), .float(scale), .float(tight), .float(pixel),
                        .color(ink.color), .float(strength), .floatArray(rings),
                    ] + (start.style == .digits ? [.image(Self.figures)] : [])))
        }
    }

    /// The ten figures in a row, each in the middle of its 8 × 12 cell, which `start_digits` picks from.
    private static let figures: Image = {
        let cell = CGSize(width: 8, height: 12), scale: CGFloat = 2
        let context = CGContext(
            data: nil, width: Int(cell.width * 10 * scale), height: Int(cell.height * scale), bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.scaleBy(x: scale, y: scale)
        let face = CTFontCreateWithName("Menlo-Regular" as CFString, 9.8, nil)
        for figure in 0..<10 {
            let line = CTLineCreateWithAttributedString(
                NSAttributedString(string: "\(figure)", attributes: [.font: face, .foregroundColor: NSColor.white]))
            let width = CTLineGetTypographicBounds(line, nil, nil, nil)
            context.textPosition = CGPoint(x: (CGFloat(figure) + 0.5) * cell.width - width / 2, y: 2.5)
            CTLineDraw(line, context)
        }
        return Image(decorative: context.makeImage()!, scale: scale)
    }()

    private func syncAppearance() {
        let p = AppearanceStore.shared.activePalette
        let start = AppearanceStore.shared.preferences.startScreen
        if activeStart != start { activeStart = start }
        if activeStops != p.numericStops { activeStops = p.numericStops }
        if activeDark != p.isDark { activeDark = p.isDark }
        if activeMaxAlpha != p.numericMaxAlpha { activeMaxAlpha = p.numericMaxAlpha }
    }
}

#if DEBUG
    extension EnvironmentValues {
        /// A repeatable instant of the pointer and clock for offscreen renders.
        @Entry var numericFieldMoment: NumericField.Moment? = nil
    }
#endif
