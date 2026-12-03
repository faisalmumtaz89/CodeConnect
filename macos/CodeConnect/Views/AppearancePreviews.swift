import CodeConnectKit
import SwiftUI

/// A tiny CodeConnect window in a theme's own colours: the list's lines, the card, the input field and the accent on
/// Start. Drawn at Theme's 98×64; Mode's 36×24 is the same drawing scaled.
struct MiniWindow: View {
    let palette: ResolvedPalette

    static let size = CGSize(width: 98, height: 64)

    var body: some View {
        let p = palette
        ZStack(alignment: .topLeading) {
            p.sidebar
            VStack(alignment: .leading, spacing: 5) {
                bar(0.70, p.text, 0.85)
                bar(0.85, p.text2, 0.55)
                bar(0.60, p.text2, 0.55)
                bar(0.75, p.text2, 0.55)
            }
            .frame(width: 18, alignment: .leading)
            .offset(x: 7, y: 11)
            card(p)
                .frame(width: Self.size.width - 33, height: Self.size.height - 8)
                .offset(x: 29, y: 4)
        }
        .frame(width: Self.size.width, height: Self.size.height)
    }

    private func card(_ p: ResolvedPalette) -> some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 4).fill(p.raised)
            RoundedRectangle(cornerRadius: 4).strokeBorder(p.hairline)
            VStack(alignment: .leading, spacing: 5) {
                bar(0.72, p.text, 0.9)
                bar(0.50, p.text2, 0.6)
            }
            .frame(width: Self.size.width - 33 - 17, alignment: .leading)
            .offset(x: 8, y: 8)
            VStack {
                Spacer()
                ZStack(alignment: .topTrailing) {
                    RoundedRectangle(cornerRadius: 3).fill(p.sidebar)
                    RoundedRectangle(cornerRadius: 3).strokeBorder(p.hairline)
                    RoundedRectangle(cornerRadius: 2).fill(p.submitFill)
                        .frame(width: 8, height: 8)
                        .padding(2)
                }
                .frame(height: 12)
            }
            .padding(7)
        }
    }

    private func bar(_ fraction: CGFloat, _ color: Color, _ opacity: Double) -> some View {
        GeometryReader { geo in
            RoundedRectangle(cornerRadius: 2).fill(color).opacity(opacity)
                .frame(width: geo.size.width * fraction)
        }
        .frame(height: 2.4)
    }
}

/// The chosen preview's ring: a 1pt silver edge 2.5pt outside the preview, white at 92% at the top fading to 55% and
/// then 28% at the bottom, over a soft shadow (the board's 18pt blur, 6pt down); the same in every theme. Unchosen
/// previews keep the same spacing.
struct PreviewRing<Content: View>: View {
    let chosen: Bool
    /// The preview's own corner radius.
    let radius: CGFloat
    @ViewBuilder let content: Content

    var body: some View {
        content
            .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(Theme.hairline))
            .padding(2.5)
            .background(Theme.window, in: RoundedRectangle(cornerRadius: radius + 2.5, style: .continuous))
            .padding(1)
            .background {
                if chosen {
                    RoundedRectangle(cornerRadius: radius + 3.5, style: .continuous)
                        .fill(
                            LinearGradient(
                                stops: [
                                    .init(color: Color(white: 1).opacity(0.92), location: 0),
                                    .init(color: Color(red: 205 / 255, green: 205 / 255, blue: 212 / 255).opacity(0.55), location: 0.5),
                                    .init(color: Color(white: 1).opacity(0.28), location: 1),
                                ],
                                startPoint: .top, endPoint: .bottom)
                        )
                        .shadow(color: .black.opacity(0.6), radius: 9, y: 6)
                }
            }
    }
}

/// Mode's preview: a 36×24 window in the theme's light or dark colours; System shows both, split on a slant.
struct ModePreview: View {
    let light: ResolvedPalette
    let dark: ResolvedPalette
    let mode: AppearanceMode

    static let size = CGSize(width: 36, height: 24)

    var body: some View {
        ZStack {
            switch mode {
            case .light: window(light)
            case .dark: window(dark)
            case .system:
                window(light)
                window(dark).clipShape(Slant())
            }
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Theme.hairline))
    }

    private func window(_ p: ResolvedPalette) -> some View {
        MiniWindow(palette: p)
            .scaleEffect(
                x: Self.size.width / MiniWindow.size.width, y: Self.size.height / MiniWindow.size.height,
                anchor: .topLeading)
            .frame(width: Self.size.width, height: Self.size.height, alignment: .topLeading)
    }

    /// The dark half: from 55% along the top to 45% along the bottom, and everything right of that.
    private struct Slant: Shape {
        func path(in rect: CGRect) -> Path {
            var path = Path()
            path.move(to: CGPoint(x: rect.width * 0.55, y: 0))
            path.addLine(to: CGPoint(x: rect.width, y: 0))
            path.addLine(to: CGPoint(x: rect.width, y: rect.height))
            path.addLine(to: CGPoint(x: rect.width * 0.45, y: rect.height))
            path.closeSubpath()
            return path
        }
    }
}

/// A start screen background's preview: 124×78 of the home screen's ground with that background drawn in the theme's
/// greys, at the previews' 0.62 scale.
struct StartPreview: View {
    let palette: ResolvedPalette
    let start: StartAnimationConfig

    static let size = CGSize(width: 124, height: 78)

    var body: some View {
        ZStack {
            palette.sidebar
            if start.style != .off {
                NumericGround(clear: Self.clear, previewPalette: palette, previewStart: start, scale: 0.62)
            }
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .allowsHitTesting(false)
    }

    /// Where the input field would stand, in the preview's own points: a quiet patch at its centre.
    private static let clear = CGRect(x: 43.4, y: 32.2, width: 37.2, height: 13.6)
}
