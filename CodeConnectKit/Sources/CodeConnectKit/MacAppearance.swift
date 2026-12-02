import Foundation
import SwiftUI

// =============================================================================
//  CodeConnect macOS — Appearance & Theming Foundation
// =============================================================================
//
//  Pure value types, curated dual-polarity palettes, contrast math, and
//  deterministic palette resolution. Zero AppKit imports so `CodeConnectKit`
//  stays clean on iOS 17+ and gets CI-gated unit test coverage alongside
//  `MacColumnLayout`. iOS's dark-only `DesignTokens.swift` (`CC`) is untouched.

/// A 24-bit sRGB color stored as `0xRRGGBB` and serialized as `"#RRGGBB"`.
public struct ThemeColor: Hashable, Sendable, Codable {
    public var hex: UInt32

    public init(_ hex: UInt32) {
        self.hex = hex & 0x00FF_FFFF
    }

    public init(red: Double, green: Double, blue: Double) {
        let r = UInt32((Self.clamp01(red) * 255).rounded())
        let g = UInt32((Self.clamp01(green) * 255).rounded())
        let b = UInt32((Self.clamp01(blue) * 255).rounded())
        self.hex = (r << 16) | (g << 8) | b
    }

    /// Parses `"#RRGGBB"`, `"RRGGBB"`, or `"#RGB"` / `"RGB"` shorthand.
    /// Rejects empty, malformed, alpha-bearing, or non-hex inputs cleanly.
    public init?(hexString raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = trimmed.hasPrefix("#") ? String(trimmed.dropFirst()) : trimmed
        guard body.allSatisfy({ $0.isHexDigit }) else { return nil }
        if body.count == 6, let value = UInt32(body, radix: 16) {
            self.hex = value
        } else if body.count == 3, let short = UInt32(body, radix: 16) {
            let r = (short >> 8) & 0xF
            let g = (short >> 4) & 0xF
            let b = short & 0xF
            self.hex = ((r * 17) << 16) | ((g * 17) << 8) | (b * 17)
        } else {
            return nil
        }
    }

    public var red8: UInt8 { UInt8((hex >> 16) & 0xFF) }
    public var green8: UInt8 { UInt8((hex >> 8) & 0xFF) }
    public var blue8: UInt8 { UInt8(hex & 0xFF) }

    public var red: Double { Double(red8) / 255 }
    public var green: Double { Double(green8) / 255 }
    public var blue: Double { Double(blue8) / 255 }

    public var color: Color {
        Color(.sRGB, red: red, green: green, blue: blue)
    }

    public func color(opacity: Double) -> Color {
        Color(.sRGB, red: red, green: green, blue: blue, opacity: opacity)
    }

    public var hexString: String {
        String(format: "#%06X", hex)
    }

    /// Linear sRGB blend toward `other` (`amount = 0` keeps `self`, `1` returns `other`).
    public func mixed(with other: ThemeColor, amount: Double) -> ThemeColor {
        let t = Self.clamp01(amount)
        return ThemeColor(
            red: red + (other.red - red) * t,
            green: green + (other.green - green) * t,
            blue: blue + (other.blue - blue) * t
        )
    }

    /// Standard HSB components in `0...1` sRGB space.
    public var hsb: (hue: Double, saturation: Double, brightness: Double) {
        let maxC = max(red, max(green, blue))
        let minC = min(red, min(green, blue))
        let delta = maxC - minC
        let brightness = maxC
        let saturation = maxC == 0 ? 0 : delta / maxC
        var hue = 0.0
        if delta > 0 {
            if maxC == red {
                hue = ((green - blue) / delta).truncatingRemainder(dividingBy: 6)
            } else if maxC == green {
                hue = (blue - red) / delta + 2
            } else {
                hue = (red - green) / delta + 4
            }
            hue /= 6
            if hue < 0 { hue += 1 }
        }
        return (hue, saturation, brightness)
    }

    public init(hue: Double, saturation: Double, brightness: Double) {
        let h = (hue.isFinite ? hue : 0).truncatingRemainder(dividingBy: 1)
        let normH = h < 0 ? h + 1 : h
        let s = Self.clamp01(saturation)
        let v = Self.clamp01(brightness)
        let i = Int(floor(normH * 6))
        let f = normH * 6 - Double(i)
        let p = v * (1 - s)
        let q = v * (1 - f * s)
        let t = v * (1 - (1 - f) * s)
        switch i % 6 {
        case 0: self.init(red: v, green: t, blue: p)
        case 1: self.init(red: q, green: v, blue: p)
        case 2: self.init(red: p, green: v, blue: t)
        case 3: self.init(red: p, green: q, blue: v)
        case 4: self.init(red: t, green: p, blue: v)
        default: self.init(red: v, green: p, blue: q)
        }
    }

    /// WCAG 2.1 relative luminance in `0...1`.
    public var relativeLuminance: Double {
        func linear(_ c: Double) -> Double {
            c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }

    /// WCAG 2.1 contrast ratio (`1.0...21.0`).
    public func contrastRatio(against other: ThemeColor) -> Double {
        let l1 = max(relativeLuminance, other.relativeLuminance)
        let l2 = min(relativeLuminance, other.relativeLuminance)
        return (l1 + 0.05) / (l2 + 0.05)
    }

    /// Nudges `self` toward white or black (preserving hue as much as possible) to clear `minRatio`
    /// against `background`. If pure white/black in the preferred direction cannot clear `minRatio`
    /// (for example, mid-grey `#808080` where white is only `3.95:1`), tries the opposite pole and
    /// returns the highest-contrast achievable color.
    public func adjustedForContrast(against background: ThemeColor, minRatio: Double = 4.6) -> ThemeColor {
        if contrastRatio(against: background) >= minRatio { return self }
        let white = ThemeColor(0xFFFFFF)
        let black = ThemeColor(0x000000)
        let whiteRatio = white.contrastRatio(against: background)
        let blackRatio = black.contrastRatio(against: background)

        func search(toward target: ThemeColor) -> ThemeColor {
            var lo = 0.0
            var hi = 1.0
            for _ in 0..<18 {
                let mid = (lo + hi) * 0.5
                if mixed(with: target, amount: mid).contrastRatio(against: background) >= minRatio {
                    hi = mid
                } else {
                    lo = mid
                }
            }
            return mixed(with: target, amount: hi)
        }

        let preferWhite = background.relativeLuminance < 0.179
        let primaryTarget = preferWhite ? white : black
        let primaryMax = preferWhite ? whiteRatio : blackRatio
        let secondaryTarget = preferWhite ? black : white
        let secondaryMax = preferWhite ? blackRatio : whiteRatio

        if primaryMax >= minRatio {
            return search(toward: primaryTarget)
        }
        if secondaryMax >= minRatio {
            return search(toward: secondaryTarget)
        }
        return primaryMax >= secondaryMax ? primaryTarget : secondaryTarget
    }

    /// Adjusts `background` slightly away from mid-grey if neither black nor white text can clear
    /// `minRatio` against it, then returns a `(foreground, background)` pair guaranteed to clear `minRatio`.
    public static func guaranteeContrast(
        foreground: ThemeColor, background: ThemeColor, minRatio: Double = 4.6, preferDarkSurface: Bool
    ) -> (foreground: ThemeColor, background: ThemeColor) {
        if foreground.contrastRatio(against: background) >= minRatio {
            return (foreground, background)
        }
        let adjustedFG = foreground.adjustedForContrast(against: background, minRatio: minRatio)
        if adjustedFG.contrastRatio(against: background) >= minRatio {
            return (adjustedFG, background)
        }
        // Background is near mid-grey (#767676..#888888): nudge surface slightly toward its polarity pole.
        let pole = ThemeColor(preferDarkSurface ? 0x000000 : 0xFFFFFF)
        var lo = 0.0
        var hi = 1.0
        for _ in 0..<18 {
            let mid = (lo + hi) * 0.5
            let candidateBG = background.mixed(with: pole, amount: mid)
            let candidateFG = foreground.adjustedForContrast(against: candidateBG, minRatio: minRatio)
            if candidateFG.contrastRatio(against: candidateBG) >= minRatio {
                hi = mid
            } else {
                lo = mid
            }
        }
        let finalBG = background.mixed(with: pole, amount: hi)
        let finalFG = foreground.adjustedForContrast(against: finalBG, minRatio: minRatio)
        return (finalFG, finalBG)
    }

    /// Adjusts `self` (a surface background) toward its polarity pole until `foreground` clears `minRatio`
    /// against it, keeping `foreground` completely unchanged.
    public func adjustedSurfaceForContrast(
        against foreground: ThemeColor, minRatio: Double = 4.6, preferDark: Bool
    ) -> ThemeColor {
        if foreground.contrastRatio(against: self) >= minRatio { return self }
        let primaryPole = ThemeColor(preferDark ? 0x000000 : 0xFFFFFF)
        let secondaryPole = ThemeColor(preferDark ? 0xFFFFFF : 0x000000)

        func search(toward pole: ThemeColor) -> ThemeColor {
            var lo = 0.0
            var hi = 1.0
            for _ in 0..<18 {
                let mid = (lo + hi) * 0.5
                if foreground.contrastRatio(against: mixed(with: pole, amount: mid)) >= minRatio {
                    hi = mid
                } else {
                    lo = mid
                }
            }
            return mixed(with: pole, amount: hi)
        }

        if foreground.contrastRatio(against: primaryPole) >= minRatio {
            return search(toward: primaryPole)
        }
        if foreground.contrastRatio(against: secondaryPole) >= minRatio {
            return search(toward: secondaryPole)
        }
        return foreground.contrastRatio(against: primaryPole) >= foreground.contrastRatio(against: secondaryPole)
            ? primaryPole : secondaryPole
    }

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        guard let parsed = ThemeColor(hexString: raw) else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "Invalid hex color: \(raw)"))
        }
        self = parsed
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(hexString)
    }

    private static func clamp01(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return min(max(value, 0), 1)
    }
}

public enum ThemePolarity: String, Codable, Hashable, Sendable, CaseIterable {
    case light
    case dark

    public var label: String {
        switch self {
        case .light: "Light"
        case .dark: "Dark"
        }
    }
}

public enum AppearanceMode: String, Codable, Hashable, Sendable, CaseIterable {
    case system
    case light
    case dark

    public var label: String {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }
}

/// Monospace font family used for code blocks, diffs, commands, and the embedded terminal.
public enum CodeFont: Hashable, Sendable, Codable {
    case menlo
    case sfMono
    case custom(String)

    public var displayName: String {
        switch self {
        case .menlo: "Menlo"
        case .sfMono: "SF Mono"
        case .custom(let family): family
        }
    }

    public var storageValue: String {
        switch self {
        case .menlo: "menlo"
        case .sfMono: "sf-mono"
        case .custom(let family): family
        }
    }

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        switch trimmed {
        case "", "menlo", "Menlo", "Menlo-Regular": self = .menlo
        case "sf-mono", "SF Mono": self = .sfMono
        default: self = .custom(trimmed)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(storageValue)
    }
}

/// Content-lane typography settings. Scoped to fluid-height reading surfaces (conversation prose,
/// code blocks, diffs, terminal) so fixed-height macOS chrome never clips.
public struct TypographyPreferences: Codable, Hashable, Sendable {
    public static let readingSizeSteps: [Double] = [12.5, 13.5, 15.0, 16.5]
    public static let readingSizeRange: ClosedRange<Double> = 12.0...17.0
    public static let codeSizeRange: ClosedRange<Double> = 10.0...16.0
    public static let terminalSizeRange: ClosedRange<Double> = 10.0...16.0

    public static let defaultReadingSize: Double = 13.5
    public static let defaultCodeSize: Double = 12.0
    public static let defaultTerminalSize: Double = 11.5

    public static let `default` = TypographyPreferences()

    public var readingSize: Double
    public var codeFont: CodeFont
    public var codeSize: Double
    public var terminalSize: Double

    public init(
        readingSize: Double = defaultReadingSize,
        codeFont: CodeFont = .menlo,
        codeSize: Double = defaultCodeSize,
        terminalSize: Double = defaultTerminalSize
    ) {
        self.readingSize = Self.clamp(readingSize, to: Self.readingSizeRange, fallback: Self.defaultReadingSize)
        self.codeFont = codeFont
        self.codeSize = Self.clamp(codeSize, to: Self.codeSizeRange, fallback: Self.defaultCodeSize)
        self.terminalSize = Self.clamp(terminalSize, to: Self.terminalSizeRange, fallback: Self.defaultTerminalSize)
    }

    public var readingDelta: CGFloat { CGFloat(readingSize - Self.defaultReadingSize) }
    public var codeDelta: CGFloat { CGFloat(codeSize - Self.defaultCodeSize) }

    public var isDefault: Bool { self == .default }

    public mutating func stepLarger() {
        guard let next = Self.readingSizeSteps.first(where: { $0 > readingSize + 0.01 }) else { return }
        readingSize = next
        codeSize = Self.clamp(codeSize + 1.0, to: Self.codeSizeRange, fallback: Self.defaultCodeSize)
    }

    public mutating func stepSmaller() {
        guard let prev = Self.readingSizeSteps.last(where: { $0 < readingSize - 0.01 }) else { return }
        readingSize = prev
        codeSize = Self.clamp(codeSize - 1.0, to: Self.codeSizeRange, fallback: Self.defaultCodeSize)
    }

    public mutating func resetSizes() {
        readingSize = Self.defaultReadingSize
        codeSize = Self.defaultCodeSize
        terminalSize = Self.defaultTerminalSize
    }

    private enum CodingKeys: String, CodingKey {
        case readingSize, codeFont, codeSize, terminalSize
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            readingSize: (try? c.decodeIfPresent(Double.self, forKey: .readingSize)) ?? Self.defaultReadingSize,
            codeFont: (try? c.decodeIfPresent(CodeFont.self, forKey: .codeFont)) ?? .menlo,
            codeSize: (try? c.decodeIfPresent(Double.self, forKey: .codeSize)) ?? Self.defaultCodeSize,
            terminalSize: (try? c.decodeIfPresent(Double.self, forKey: .terminalSize)) ?? Self.defaultTerminalSize
        )
    }

    private static func clamp(_ value: Double, to range: ClosedRange<Double>, fallback: Double) -> Double {
        guard value.isFinite else { return fallback }
        return min(max(value, range.lowerBound), range.upperBound)
    }
}

/// Generative background pattern rendered behind the Start Pane (`StartPane` / `NumericGround`).
public enum StartAnimationStyle: String, CaseIterable, Codable, Hashable, Sendable, Identifiable {
    case numeric
    case dots
    case contour
    case aurora
    case starfield
    case rain
    case none

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .numeric: "Numeric"
        case .dots: "Dots"
        case .contour: "Contour"
        case .aurora: "Aurora"
        case .starfield: "Starfield"
        case .rain: "Rain"
        case .none: "None"
        }
    }

    public var summary: String {
        switch self {
        case .numeric: "Drifting Menlo figures gathering in slow clouds."
        case .dots: "Precision dot matrix breathing in calm interference waves."
        case .contour: "Flowing drafting strokes curving around the prompt."
        case .aurora: "Vertical shimmer ribbons sweeping quietly across."
        case .starfield: "Sparse twinkling constellations with subtle glints."
        case .rain: "Tranquil cascading vertical streams."
        case .none: "Calm solid surface with no background animation."
        }
    }
}

/// Motion speed for the Start Screen background animation.
/// macOS Reduce Motion always overrides to a deterministic still frame.
public enum StartAnimationMotion: String, CaseIterable, Codable, Hashable, Sendable, Identifiable {
    case still
    case calm
    case normal
    case lively

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .still: "Still"
        case .calm: "Calm"
        case .normal: "Normal"
        case .lively: "Lively"
        }
    }

    public var speedMultiplier: Double {
        switch self {
        case .still: 0.0
        case .calm: 0.55
        case .normal: 1.0
        case .lively: 1.65
        }
    }
}

/// Visual prominence / opacity scale for the Start Screen background animation.
public enum StartAnimationIntensity: String, CaseIterable, Codable, Hashable, Sendable, Identifiable {
    case subtle
    case normal
    case vivid

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .subtle: "Subtle"
        case .normal: "Normal"
        case .vivid: "Vivid"
        }
    }

    public var alphaMultiplier: Double {
        switch self {
        case .subtle: 0.65
        case .normal: 1.0
        case .vivid: 1.38
        }
    }
}

/// Theme-scoped Start Screen background animation settings.
public struct StartAnimationConfig: Codable, Hashable, Sendable {
    public var style: StartAnimationStyle
    public var motion: StartAnimationMotion
    public var intensity: StartAnimationIntensity
    /// Optional peak tint color for the animation's 4-stop tonal ramp (`nil` derives automatically from the theme).
    public var color: ThemeColor?

    public init(
        style: StartAnimationStyle = .numeric,
        motion: StartAnimationMotion = .normal,
        intensity: StartAnimationIntensity = .normal,
        color: ThemeColor? = nil
    ) {
        self.style = style
        self.motion = motion
        self.intensity = intensity
        self.color = color
    }

    public static let `default` = StartAnimationConfig()

    private enum CodingKeys: String, CodingKey {
        case style, motion, intensity, color
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.style = (try? c.decodeIfPresent(StartAnimationStyle.self, forKey: .style)) ?? .numeric
        self.motion = (try? c.decodeIfPresent(StartAnimationMotion.self, forKey: .motion)) ?? .normal
        self.intensity = (try? c.decodeIfPresent(StartAnimationIntensity.self, forKey: .intensity)) ?? .normal
        self.color = try? c.decodeIfPresent(ThemeColor.self, forKey: .color)
    }
}

/// Core authored colors for one theme polarity (Light or Dark).
/// Eight core roles are always present; seven advanced roles are optional overrides that
/// auto-derive harmoniously from the core when `nil`.
public struct ThemePalette: Codable, Hashable, Sendable {
    // Tier 1 — 8 Core Concepts
    public var window: ThemeColor
    public var sidebar: ThemeColor
    public var text: ThemeColor
    public var accent: ThemeColor
    public var code: ThemeColor
    public var amber: ThemeColor
    public var green: ThemeColor
    public var red: ThemeColor

    // Tier 2 — 7 Optional Advanced Overrides (auto-derived when nil)
    public var raised: ThemeColor?
    public var sheet: ThemeColor?
    public var text2: ThemeColor?
    public var text3: ThemeColor?
    public var terminal: ThemeColor?
    public var terminalText: ThemeColor?
    public var onAccent: ThemeColor?

    // Optional curated micro-tokens (used by built-in palettes to preserve exact craft; derived for custom themes)
    public var pane: ThemeColor?
    public var link: ThemeColor?
    public var diffAddBg: ThemeColor?
    public var diffRemoveBg: ThemeColor?
    public var inputTop: ThemeColor?
    public var inputBottom: ThemeColor?
    public var usageTrack: ThemeColor?
    public var usageFill: ThemeColor?
    public var numericStops: [ThemeColor]?
    public var chromeInk: ThemeColor?
    public var startAnimation: StartAnimationConfig?

    public init(
        window: ThemeColor,
        sidebar: ThemeColor,
        text: ThemeColor,
        accent: ThemeColor,
        code: ThemeColor,
        amber: ThemeColor,
        green: ThemeColor,
        red: ThemeColor,
        raised: ThemeColor? = nil,
        sheet: ThemeColor? = nil,
        text2: ThemeColor? = nil,
        text3: ThemeColor? = nil,
        terminal: ThemeColor? = nil,
        terminalText: ThemeColor? = nil,
        onAccent: ThemeColor? = nil,
        pane: ThemeColor? = nil,
        link: ThemeColor? = nil,
        diffAddBg: ThemeColor? = nil,
        diffRemoveBg: ThemeColor? = nil,
        inputTop: ThemeColor? = nil,
        inputBottom: ThemeColor? = nil,
        usageTrack: ThemeColor? = nil,
        usageFill: ThemeColor? = nil,
        numericStops: [ThemeColor]? = nil,
        chromeInk: ThemeColor? = nil,
        startAnimation: StartAnimationConfig? = nil
    ) {
        self.window = window
        self.sidebar = sidebar
        self.text = text
        self.accent = accent
        self.code = code
        self.amber = amber
        self.green = green
        self.red = red
        self.raised = raised
        self.sheet = sheet
        self.text2 = text2
        self.text3 = text3
        self.terminal = terminal
        self.terminalText = terminalText
        self.onAccent = onAccent
        self.pane = pane
        self.link = link
        self.diffAddBg = diffAddBg
        self.diffRemoveBg = diffRemoveBg
        self.inputTop = inputTop
        self.inputBottom = inputBottom
        self.usageTrack = usageTrack
        self.usageFill = usageFill
        self.numericStops = numericStops
        self.chromeInk = chromeInk
        self.startAnimation = startAnimation
    }

    /// Defensive decoding so partial/future JSON falls back to sensible defaults per slot.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let window = try c.decode(ThemeColor.self, forKey: .window)
        let isDark = window.relativeLuminance < 0.25
        let fallback = isDark ? ThemePalette.defaultDark : ThemePalette.defaultLight
        self.window = window
        self.sidebar = (try? c.decodeIfPresent(ThemeColor.self, forKey: .sidebar)) ?? fallback.sidebar
        self.text = (try? c.decodeIfPresent(ThemeColor.self, forKey: .text)) ?? fallback.text
        self.accent = (try? c.decodeIfPresent(ThemeColor.self, forKey: .accent)) ?? fallback.accent
        self.code = (try? c.decodeIfPresent(ThemeColor.self, forKey: .code)) ?? fallback.code
        self.amber = (try? c.decodeIfPresent(ThemeColor.self, forKey: .amber)) ?? fallback.amber
        self.green = (try? c.decodeIfPresent(ThemeColor.self, forKey: .green)) ?? fallback.green
        self.red = (try? c.decodeIfPresent(ThemeColor.self, forKey: .red)) ?? fallback.red
        self.raised = try? c.decodeIfPresent(ThemeColor.self, forKey: .raised)
        self.sheet = try? c.decodeIfPresent(ThemeColor.self, forKey: .sheet)
        self.text2 = try? c.decodeIfPresent(ThemeColor.self, forKey: .text2)
        self.text3 = try? c.decodeIfPresent(ThemeColor.self, forKey: .text3)
        self.terminal = try? c.decodeIfPresent(ThemeColor.self, forKey: .terminal)
        self.terminalText = try? c.decodeIfPresent(ThemeColor.self, forKey: .terminalText)
        self.onAccent = try? c.decodeIfPresent(ThemeColor.self, forKey: .onAccent)
        self.pane = try? c.decodeIfPresent(ThemeColor.self, forKey: .pane)
        self.link = try? c.decodeIfPresent(ThemeColor.self, forKey: .link)
        self.diffAddBg = try? c.decodeIfPresent(ThemeColor.self, forKey: .diffAddBg)
        self.diffRemoveBg = try? c.decodeIfPresent(ThemeColor.self, forKey: .diffRemoveBg)
        self.inputTop = try? c.decodeIfPresent(ThemeColor.self, forKey: .inputTop)
        self.inputBottom = try? c.decodeIfPresent(ThemeColor.self, forKey: .inputBottom)
        self.usageTrack = try? c.decodeIfPresent(ThemeColor.self, forKey: .usageTrack)
        self.usageFill = try? c.decodeIfPresent(ThemeColor.self, forKey: .usageFill)
        if let stops = try? c.decodeIfPresent([ThemeColor].self, forKey: .numericStops), stops.count == 4 {
            self.numericStops = stops
        } else {
            self.numericStops = nil
        }
        self.chromeInk = try? c.decodeIfPresent(ThemeColor.self, forKey: .chromeInk)
        self.startAnimation = try? c.decodeIfPresent(StartAnimationConfig.self, forKey: .startAnimation)
    }

    public var effectiveStartAnimation: StartAnimationConfig {
        startAnimation ?? .default
    }

    // MARK: Derived Values (used both by ResolvedPalette and the Theme Editor's "Auto" readouts)

    public func effectiveRaised(isDark: Bool) -> ThemeColor {
        if let raised { return raised }
        return isDark
            ? window.mixed(with: ThemeColor(0xFFFFFF), amount: 0.055)
            : window.mixed(with: ThemeColor(0x000000), amount: 0.04)
    }

    public func effectiveSheet(isDark: Bool) -> ThemeColor {
        if let sheet { return sheet }
        return isDark
            ? window.mixed(with: ThemeColor(0xFFFFFF), amount: 0.038)
            : window.mixed(with: ThemeColor(0xFFFFFF), amount: 0.72)
    }

    public func effectivePane(isDark: Bool) -> ThemeColor {
        if let pane { return pane }
        return isDark
            ? window.mixed(with: ThemeColor(0xFFFFFF), amount: 0.022)
            : window.mixed(with: ThemeColor(0x000000), amount: 0.05)
    }

    public func effectiveText2(isDark: Bool) -> ThemeColor {
        if let text2 { return text2 }
        return text.mixed(with: window, amount: isDark ? 0.30 : 0.25)
            .adjustedForContrast(against: effectiveRaised(isDark: isDark), minRatio: 6.0)
    }

    public func effectiveText3(isDark: Bool) -> ThemeColor {
        if let text3 { return text3 }
        let worstSurface = isDark ? effectiveRaised(isDark: true) : code
        return text.mixed(with: window, amount: isDark ? 0.43 : 0.38)
            .adjustedForContrast(against: worstSurface, minRatio: 4.55)
    }

    public func effectiveTerminal(isDark: Bool) -> ThemeColor {
        if let terminal { return terminal }
        return isDark
            ? code.mixed(with: ThemeColor(0x000000), amount: 0.22)
            : code.mixed(with: ThemeColor(0x000000), amount: 0.03)
    }

    public func effectiveTerminalText(isDark: Bool) -> ThemeColor {
        if let terminalText { return terminalText }
        let termBg = effectiveTerminal(isDark: isDark)
        return text.mixed(with: termBg, amount: isDark ? 0.16 : 0.08)
            .adjustedForContrast(against: termBg, minRatio: 7.5)
    }

    public func effectiveOnAccent() -> ThemeColor {
        if let onAccent { return onAccent }
        let darkInk = ThemeColor(0x111113)
        let lightInk = ThemeColor(0xFAFAFB)
        return darkInk.contrastRatio(against: accent) >= lightInk.contrastRatio(against: accent) ? darkInk : lightInk
    }

    /// Key WCAG contrast checks surfaced in the Theme Editor and validated on save.
    public struct ContrastCheck: Equatable, Sendable, Identifiable {
        public var id: String { "\(foregroundRole)->\(backgroundRole)" }
        public let foregroundRole: String
        public let backgroundRole: String
        public let ratio: Double
        public let required: Double

        public var passesAA: Bool { ratio >= required }
        public var isCritical: Bool { ratio < 3.0 }
    }

    /// Returns a copy with uneditable hidden micro-tokens cleared to `nil` so they derive
    /// dynamically from the user's edited core colors in custom themes.
    public func strippingDerivedMicroTokens() -> ThemePalette {
        ThemePalette(
            window: window, sidebar: sidebar, text: text, accent: accent,
            code: code, amber: amber, green: green, red: red,
            raised: raised, sheet: sheet, text2: text2, text3: text3,
            terminal: terminal, terminalText: terminalText, onAccent: onAccent,
            startAnimation: startAnimation
        )
    }

    public func contrastChecks(isDark: Bool) -> [ContrastCheck] {
        contrastChecks(resolved: ResolvedPalette(palette: self, polarity: isDark ? .dark : .light))
    }

    /// Evaluates WCAG AA contrast checks against an already-resolved palette (avoids redundant `ResolvedPalette` construction).
    public func contrastChecks(resolved: ResolvedPalette) -> [ContrastCheck] {
        [
            ContrastCheck(
                foregroundRole: "Primary text", backgroundRole: "Background",
                ratio: resolved.textColor.contrastRatio(against: resolved.windowColor), required: 4.5),
            ContrastCheck(
                foregroundRole: "Primary text", backgroundRole: "Sidebar",
                ratio: resolved.textColor.contrastRatio(against: resolved.sidebarColor), required: 4.5),
            ContrastCheck(
                foregroundRole: "Primary text", backgroundRole: "Elevated surface",
                ratio: resolved.textColor.contrastRatio(against: resolved.raisedColor), required: 4.5),
            ContrastCheck(
                foregroundRole: "Primary text", backgroundRole: "Sheet",
                ratio: resolved.textColor.contrastRatio(against: resolved.sheetColor), required: 4.5),
            ContrastCheck(
                foregroundRole: "Primary text", backgroundRole: "Code",
                ratio: resolved.textColor.contrastRatio(against: resolved.codeColor), required: 4.5),
            ContrastCheck(
                foregroundRole: "Secondary text", backgroundRole: "Background",
                ratio: resolved.text2Color.contrastRatio(against: resolved.windowColor), required: 4.5),
            ContrastCheck(
                foregroundRole: "Muted text", backgroundRole: "Background",
                ratio: resolved.text3Color.contrastRatio(against: resolved.windowColor), required: 4.5),
            ContrastCheck(
                foregroundRole: "Terminal text", backgroundRole: "Terminal",
                ratio: resolved.terminalTextColor.contrastRatio(against: resolved.terminalColor), required: 4.5),
            ContrastCheck(
                foregroundRole: "On accent", backgroundRole: "Accent",
                ratio: resolved.onAccentColor.contrastRatio(against: resolved.accentColor), required: 4.5),
            ContrastCheck(
                foregroundRole: "Added", backgroundRole: "Diff addition",
                ratio: resolved.greenColor.contrastRatio(against: resolved.diffAddBgColor), required: 4.5),
            ContrastCheck(
                foregroundRole: "Removed", backgroundRole: "Diff deletion",
                ratio: resolved.redColor.contrastRatio(against: resolved.diffRemoveBgColor), required: 4.5),
            ContrastCheck(
                foregroundRole: "Attention", backgroundRole: "Background",
                ratio: resolved.amberColor.contrastRatio(against: resolved.windowColor), required: 4.5),
        ]
    }
}

// MARK: - Curated Built-in Palettes (6 Dual-Polarity Families = 12 Handcrafted Palettes)

extension ThemePalette {
    /// The app's original dark look.
    public static let defaultDark = ThemePalette(
        window: ThemeColor(0x111113), sidebar: ThemeColor(0x0C0C0E),
        text: ThemeColor(0xD8D8DC), accent: ThemeColor(0xF4F4F5),
        code: ThemeColor(0x0E0E10), amber: ThemeColor(0xE9A23B),
        green: ThemeColor(0x4CB782), red: ThemeColor(0xE5636A),
        raised: ThemeColor(0x1C1C1F), sheet: ThemeColor(0x19191C),
        text2: ThemeColor(0x9C9CA3), text3: ThemeColor(0x83838A),
        terminal: ThemeColor(0x0B0B0D), terminalText: ThemeColor(0xB4B4BA),
        onAccent: ThemeColor(0x111113), pane: ThemeColor(0x151517),
        link: ThemeColor(0xEDEDED), diffAddBg: ThemeColor(0x141D1A),
        diffRemoveBg: ThemeColor(0x211618), inputTop: ThemeColor(0x131316),
        inputBottom: ThemeColor(0x101013), usageTrack: ThemeColor(0x2C2C33),
        usageFill: ThemeColor(0xD4D4D8),
        numericStops: [ThemeColor(0x3A3A3F), ThemeColor(0x6E6E75), ThemeColor(0x9C9CA3), ThemeColor(0xD8D8DC)],
        chromeInk: ThemeColor(0xFFFFFF)
    )

    public static let defaultLight = ThemePalette(
        window: ThemeColor(0xF8F8FA), sidebar: ThemeColor(0xF0F0F4),
        text: ThemeColor(0x18181B), accent: ThemeColor(0x18181B),
        code: ThemeColor(0xF2F2F6), amber: ThemeColor(0x8C5003),
        green: ThemeColor(0x116E42), red: ThemeColor(0xB8252E),
        raised: ThemeColor(0xEFEFF4), sheet: ThemeColor(0xFFFFFF),
        text2: ThemeColor(0x46464F), text3: ThemeColor(0x5E5E68),
        terminal: ThemeColor(0xEBEBF0), terminalText: ThemeColor(0x232329),
        onAccent: ThemeColor(0xFAFAFB), pane: ThemeColor(0xECECF1),
        link: ThemeColor(0x18181B), diffAddBg: ThemeColor(0xE4F3EB),
        diffRemoveBg: ThemeColor(0xF9E5E7), inputTop: ThemeColor(0xFFFFFF),
        inputBottom: ThemeColor(0xFAFAFC), usageTrack: ThemeColor(0xDCDCE3),
        usageFill: ThemeColor(0x27272E),
        numericStops: [ThemeColor(0xC8C8D0), ThemeColor(0x9E9EA8), ThemeColor(0x6E6E78), ThemeColor(0x3F3F48)],
        chromeInk: ThemeColor(0x121218)
    )

    public static let monochromeDark = ThemePalette(
        window: ThemeColor(0x0A0A0A), sidebar: ThemeColor(0x050505),
        text: ThemeColor(0xE5E5E5), accent: ThemeColor(0xFFFFFF),
        code: ThemeColor(0x070707), amber: ThemeColor(0xDF9F42),
        green: ThemeColor(0x52B788), red: ThemeColor(0xEB7272),
        raised: ThemeColor(0x171717), sheet: ThemeColor(0x141414),
        text2: ThemeColor(0xA0A0A0), text3: ThemeColor(0x828282),
        terminal: ThemeColor(0x000000), terminalText: ThemeColor(0xC4C4C4),
        onAccent: ThemeColor(0x0A0A0A), pane: ThemeColor(0x101010),
        link: ThemeColor(0xF2F2F2), diffAddBg: ThemeColor(0x0E1713),
        diffRemoveBg: ThemeColor(0x1B1010), inputTop: ThemeColor(0x0E0E0E),
        inputBottom: ThemeColor(0x0A0A0A), usageTrack: ThemeColor(0x2A2A2A),
        usageFill: ThemeColor(0xE0E0E0),
        numericStops: [ThemeColor(0x333333), ThemeColor(0x666666), ThemeColor(0x999999), ThemeColor(0xDCDCDC)],
        chromeInk: ThemeColor(0xFFFFFF),
        startAnimation: StartAnimationConfig(style: .dots, motion: .normal, intensity: .normal)
    )

    /// High-contrast architectural gallery white + graphite sidebar + stark ink (distinct from Default Light's soft neutral).
    public static let monochromeLight = ThemePalette(
        window: ThemeColor(0xFFFFFF), sidebar: ThemeColor(0xE4E4E7),
        text: ThemeColor(0x09090B), accent: ThemeColor(0x000000),
        code: ThemeColor(0xEBEBEE), amber: ThemeColor(0x7D4800),
        green: ThemeColor(0x105D37), red: ThemeColor(0xA31D24),
        raised: ThemeColor(0xF0F0F2), sheet: ThemeColor(0xFFFFFF),
        text2: ThemeColor(0x3A3A40), text3: ThemeColor(0x54545C),
        terminal: ThemeColor(0xE2E2E6), terminalText: ThemeColor(0x0F0F12),
        onAccent: ThemeColor(0xFFFFFF), pane: ThemeColor(0xE6E6EA),
        link: ThemeColor(0x000000), diffAddBg: ThemeColor(0xE2F2E9),
        diffRemoveBg: ThemeColor(0xFAE2E4), inputTop: ThemeColor(0xFFFFFF),
        inputBottom: ThemeColor(0xF7F7F8), usageTrack: ThemeColor(0xD0D0D6),
        usageFill: ThemeColor(0x09090B),
        numericStops: [ThemeColor(0xC4C4CA), ThemeColor(0x94949C), ThemeColor(0x63636B), ThemeColor(0x27272A)],
        chromeInk: ThemeColor(0x000000),
        startAnimation: StartAnimationConfig(style: .dots, motion: .normal, intensity: .normal)
    )

    public static let paperDark = ThemePalette(
        window: ThemeColor(0x161412), sidebar: ThemeColor(0x100E0C),
        text: ThemeColor(0xE4DFD7), accent: ThemeColor(0xD99164),
        code: ThemeColor(0x12100E), amber: ThemeColor(0xE5A94C),
        green: ThemeColor(0x6BB381), red: ThemeColor(0xEB7972),
        raised: ThemeColor(0x221F1B), sheet: ThemeColor(0x1F1C18),
        text2: ThemeColor(0xABA398), text3: ThemeColor(0x8E867B),
        terminal: ThemeColor(0x0D0B0A), terminalText: ThemeColor(0xC7BFB3),
        onAccent: ThemeColor(0x161412), pane: ThemeColor(0x1B1815),
        link: ThemeColor(0xE0A077), diffAddBg: ThemeColor(0x1B201A),
        diffRemoveBg: ThemeColor(0x271917), inputTop: ThemeColor(0x191614),
        inputBottom: ThemeColor(0x141210), usageTrack: ThemeColor(0x342F29),
        usageFill: ThemeColor(0xD9CFC2),
        numericStops: [ThemeColor(0x433D36), ThemeColor(0x776E64), ThemeColor(0xA79E92), ThemeColor(0xDFD9D0)],
        chromeInk: ThemeColor(0xFFFFFF),
        startAnimation: StartAnimationConfig(style: .contour, motion: .calm, intensity: .normal)
    )

    public static let paperLight = ThemePalette(
        window: ThemeColor(0xF7F4EE), sidebar: ThemeColor(0xEFEAE1),
        text: ThemeColor(0x231F1B), accent: ThemeColor(0x823C19),
        code: ThemeColor(0xEFEAE0), amber: ThemeColor(0x8C5306),
        green: ThemeColor(0x1E6B40), red: ThemeColor(0xAE2D27),
        raised: ThemeColor(0xEEE8DE), sheet: ThemeColor(0xFCFBF8),
        text2: ThemeColor(0x4A4239), text3: ThemeColor(0x5E554B),
        terminal: ThemeColor(0xE8E2D6), terminalText: ThemeColor(0x2B251F),
        onAccent: ThemeColor(0xFCFBF8), pane: ThemeColor(0xEAE4D9),
        link: ThemeColor(0x7D3917), diffAddBg: ThemeColor(0xE4EFE3),
        diffRemoveBg: ThemeColor(0xF6E2DD), inputTop: ThemeColor(0xFCFBF8),
        inputBottom: ThemeColor(0xF8F5EF), usageTrack: ThemeColor(0xDDD6C9),
        usageFill: ThemeColor(0x3A332B),
        numericStops: [ThemeColor(0xCEC6B9), ThemeColor(0xA69D8E), ThemeColor(0x776E61), ThemeColor(0x474036)],
        chromeInk: ThemeColor(0x1E1710),
        startAnimation: StartAnimationConfig(style: .contour, motion: .calm, intensity: .normal)
    )

    public static let nordicDark = ThemePalette(
        window: ThemeColor(0x141921), sidebar: ThemeColor(0x0F131A),
        text: ThemeColor(0xDBE2EC), accent: ThemeColor(0x7FAFD8),
        code: ThemeColor(0x11151C), amber: ThemeColor(0xE6AB52),
        green: ThemeColor(0x66B88D), red: ThemeColor(0xEE7B83),
        raised: ThemeColor(0x1F2632), sheet: ThemeColor(0x1C222D),
        text2: ThemeColor(0xA0AEBF), text3: ThemeColor(0x8291A5),
        terminal: ThemeColor(0x0C1016), terminalText: ThemeColor(0xBAC6D6),
        onAccent: ThemeColor(0x0E141C), pane: ThemeColor(0x191F29),
        link: ThemeColor(0x8EBCE3), diffAddBg: ThemeColor(0x1A2527),
        diffRemoveBg: ThemeColor(0x261E25), inputTop: ThemeColor(0x171D26),
        inputBottom: ThemeColor(0x131820), usageTrack: ThemeColor(0x2C3545),
        usageFill: ThemeColor(0xCAD5E3),
        numericStops: [ThemeColor(0x344359), ThemeColor(0x527091), ThemeColor(0x749FC7), ThemeColor(0xA4CFF2)],
        chromeInk: ThemeColor(0xFFFFFF),
        startAnimation: StartAnimationConfig(style: .aurora, motion: .calm, intensity: .normal)
    )

    public static let nordicLight = ThemePalette(
        window: ThemeColor(0xF4F7FA), sidebar: ThemeColor(0xEBF0F5),
        text: ThemeColor(0x18212C), accent: ThemeColor(0x245382),
        code: ThemeColor(0xECF1F6), amber: ThemeColor(0x8C5206),
        green: ThemeColor(0x156B45), red: ThemeColor(0xB02A34),
        raised: ThemeColor(0xEAF0F6), sheet: ThemeColor(0xFBFDFE),
        text2: ThemeColor(0x3A495A), text3: ThemeColor(0x516072),
        terminal: ThemeColor(0xE5ECF3), terminalText: ThemeColor(0x202B38),
        onAccent: ThemeColor(0xF8FBFE), pane: ThemeColor(0xE6ECF3),
        link: ThemeColor(0x22507D), diffAddBg: ThemeColor(0xE0F0EC),
        diffRemoveBg: ThemeColor(0xF7E4E8), inputTop: ThemeColor(0xFBFDFE),
        inputBottom: ThemeColor(0xF5F8FB), usageTrack: ThemeColor(0xD4DEE8),
        usageFill: ThemeColor(0x283747),
        numericStops: [ThemeColor(0xB8C7D8), ThemeColor(0x829EB8), ThemeColor(0x4A7399), ThemeColor(0x1F4F7D)],
        chromeInk: ThemeColor(0x0D1B2A),
        startAnimation: StartAnimationConfig(style: .aurora, motion: .calm, intensity: .normal)
    )

    public static let midnightDark = ThemePalette(
        window: ThemeColor(0x090A10), sidebar: ThemeColor(0x05060A),
        text: ThemeColor(0xDCE0F0), accent: ThemeColor(0x8E99F5),
        code: ThemeColor(0x07080D), amber: ThemeColor(0xECA948),
        green: ThemeColor(0x50BC8B), red: ThemeColor(0xEA6A7A),
        raised: ThemeColor(0x141724), sheet: ThemeColor(0x11131E),
        text2: ThemeColor(0x9E9FBC), text3: ThemeColor(0x8185A0),
        terminal: ThemeColor(0x040508), terminalText: ThemeColor(0xB9BED4),
        onAccent: ThemeColor(0x090A10), pane: ThemeColor(0x0E1018),
        link: ThemeColor(0x9EA7F8), diffAddBg: ThemeColor(0x0E1A1A),
        diffRemoveBg: ThemeColor(0x1E1218), inputTop: ThemeColor(0x0D0E16),
        inputBottom: ThemeColor(0x090A10), usageTrack: ThemeColor(0x22263A),
        usageFill: ThemeColor(0xCFD4EB),
        numericStops: [ThemeColor(0x2B2F45), ThemeColor(0x5A6080), ThemeColor(0x8E94B5), ThemeColor(0xAAB3FA)],
        chromeInk: ThemeColor(0xFFFFFF),
        startAnimation: StartAnimationConfig(style: .starfield, motion: .normal, intensity: .normal)
    )

    public static let midnightLight = ThemePalette(
        window: ThemeColor(0xF6F7FB), sidebar: ThemeColor(0xEDEFF7),
        text: ThemeColor(0x161829), accent: ThemeColor(0x3A43A8),
        code: ThemeColor(0xEEF0F8), amber: ThemeColor(0x905304),
        green: ThemeColor(0x136D45), red: ThemeColor(0xB8283B),
        raised: ThemeColor(0xECEFF7), sheet: ThemeColor(0xFDFDFF),
        text2: ThemeColor(0x3E425C), text3: ThemeColor(0x575B78),
        terminal: ThemeColor(0xE7EAF5), terminalText: ThemeColor(0x1E2036),
        onAccent: ThemeColor(0xFAFAFF), pane: ThemeColor(0xE7EAF4),
        link: ThemeColor(0x363FA3), diffAddBg: ThemeColor(0xE2F2EE),
        diffRemoveBg: ThemeColor(0xF8E3E9), inputTop: ThemeColor(0xFDFDFF),
        inputBottom: ThemeColor(0xF7F8FC), usageTrack: ThemeColor(0xD6DAEA),
        usageFill: ThemeColor(0x262945),
        numericStops: [ThemeColor(0xC4C8DB), ThemeColor(0x959AB5), ThemeColor(0x626A9E), ThemeColor(0x3A43A8)],
        chromeInk: ThemeColor(0x10132A),
        startAnimation: StartAnimationConfig(style: .starfield, motion: .normal, intensity: .normal)
    )

    public static let mossDark = ThemePalette(
        window: ThemeColor(0x111614), sidebar: ThemeColor(0x0C100E),
        text: ThemeColor(0xD8E1DB), accent: ThemeColor(0x6CB891),
        code: ThemeColor(0x0E1311), amber: ThemeColor(0xE5AA4D),
        green: ThemeColor(0x65BE89), red: ThemeColor(0xEC7979),
        raised: ThemeColor(0x1C2420), sheet: ThemeColor(0x19201D),
        text2: ThemeColor(0x9EAEA3), text3: ThemeColor(0x819287),
        terminal: ThemeColor(0x090D0B), terminalText: ThemeColor(0xB6C4BB),
        onAccent: ThemeColor(0x0C120F), pane: ThemeColor(0x161C19),
        link: ThemeColor(0x7EC4A0), diffAddBg: ThemeColor(0x17241D),
        diffRemoveBg: ThemeColor(0x231C1A), inputTop: ThemeColor(0x141A17),
        inputBottom: ThemeColor(0x101513), usageTrack: ThemeColor(0x28342E),
        usageFill: ThemeColor(0xC7D6CD),
        numericStops: [ThemeColor(0x324039), ThemeColor(0x557564), ThemeColor(0x7CA890), ThemeColor(0x6CB891)],
        chromeInk: ThemeColor(0xFFFFFF),
        startAnimation: StartAnimationConfig(style: .rain, motion: .calm, intensity: .normal)
    )

    public static let mossLight = ThemePalette(
        window: ThemeColor(0xF5F7F5), sidebar: ThemeColor(0xECF0EC),
        text: ThemeColor(0x19231D), accent: ThemeColor(0x205E41),
        code: ThemeColor(0xEDF1ED), amber: ThemeColor(0x8C5306),
        green: ThemeColor(0x196A40), red: ThemeColor(0xAF2B2B),
        raised: ThemeColor(0xEBF0EB), sheet: ThemeColor(0xFCFDFA),
        text2: ThemeColor(0x3A4A40), text3: ThemeColor(0x526358),
        terminal: ThemeColor(0xE6ECE6), terminalText: ThemeColor(0x212E26),
        onAccent: ThemeColor(0xF7FBF8), pane: ThemeColor(0xE7ECE7),
        link: ThemeColor(0x1E5A3E), diffAddBg: ThemeColor(0xE0F1E6),
        diffRemoveBg: ThemeColor(0xF8E5E4), inputTop: ThemeColor(0xFCFDFA),
        inputBottom: ThemeColor(0xF6F8F6), usageTrack: ThemeColor(0xD5DFD8),
        usageFill: ThemeColor(0x27382E),
        numericStops: [ThemeColor(0xC2CEC5), ThemeColor(0x8AA694), ThemeColor(0x4E7D63), ThemeColor(0x205E41)],
        chromeInk: ThemeColor(0x0D1C14),
        startAnimation: StartAnimationConfig(style: .rain, motion: .calm, intensity: .normal)
    )
}

/// One unified theme model for both built-in dual-polarity families and user custom themes.
public struct AppTheme: Codable, Hashable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var light: ThemePalette?
    public var dark: ThemePalette?

    public init(id: String, name: String, light: ThemePalette?, dark: ThemePalette?) {
        self.id = id
        self.name = Self.sanitizedName(name)
        self.light = light
        self.dark = dark
    }

    public static let maxNameLength = 60

    public static func sanitizedName(_ raw: String) -> String {
        let stripped = raw
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if stripped.count <= maxNameLength { return stripped }
        return String(stripped.prefix(maxNameLength)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var supportsBoth: Bool { light != nil && dark != nil }

    public var isBuiltIn: Bool { Self.builtInIDs.contains(id) }

    public var primaryPolarity: ThemePolarity {
        dark != nil ? .dark : .light
    }

    public func hasPalette(for polarity: ThemePolarity) -> Bool {
        polarity == .dark ? dark != nil : light != nil
    }

    public func palette(for polarity: ThemePolarity) -> ThemePalette {
        switch polarity {
        case .dark: dark ?? light ?? .defaultDark
        case .light: light ?? dark ?? .defaultLight
        }
    }

    /// True polarity of the palette rendered when asked for `preferred`.
    public func resolvedPolarity(preferring preferred: ThemePolarity) -> ThemePolarity {
        switch preferred {
        case .dark: dark != nil ? .dark : .light
        case .light: light != nil ? .light : .dark
        }
    }

    public func resolvedPalette(
        preferring preferred: ThemePolarity,
        increasedContrast: Bool = false
    ) -> ResolvedPalette {
        let polarity = resolvedPolarity(preferring: preferred)
        let palette = palette(for: polarity)
        let isLegacyDefaultDark = id == Self.defaultID && polarity == .dark
        return ResolvedPalette(
            palette: palette,
            polarity: polarity,
            isLegacyDefaultDark: isLegacyDefaultDark,
            increasedContrast: increasedContrast
        )
    }

    /// Creates a new unsaved custom copy starting from this theme, stripping hidden micro-tokens
    /// so derived surfaces cascade cleanly when core colors are edited.
    public func duplicatedAsCustom(
        preferredPolarity: ThemePolarity,
        dualPolarity: Bool = false,
        name: String? = nil
    ) -> AppTheme {
        let copyName = Self.sanitizedName(name ?? "\(self.name) Copy")
        if dualPolarity {
            return AppTheme(
                id: UUID().uuidString,
                name: copyName.isEmpty ? "Custom Theme" : copyName,
                light: (light ?? .defaultLight).strippingDerivedMicroTokens(),
                dark: (dark ?? .defaultDark).strippingDerivedMicroTokens()
            )
        }
        let actualPolarity = resolvedPolarity(preferring: preferredPolarity)
        let p = palette(for: actualPolarity).strippingDerivedMicroTokens()
        return AppTheme(
            id: UUID().uuidString,
            name: copyName.isEmpty ? "Custom Theme" : copyName,
            light: actualPolarity == .light ? p : nil,
            dark: actualPolarity == .dark ? p : nil
        )
    }

    public static let defaultID = "default"

    public static let defaultTheme = AppTheme(
        id: defaultID, name: "Default", light: .defaultLight, dark: .defaultDark)
    public static let monochrome = AppTheme(
        id: "monochrome", name: "Monochrome", light: .monochromeLight, dark: .monochromeDark)
    public static let paper = AppTheme(
        id: "paper", name: "Paper", light: .paperLight, dark: .paperDark)
    public static let nordic = AppTheme(
        id: "nordic", name: "Nordic", light: .nordicLight, dark: .nordicDark)
    public static let midnight = AppTheme(
        id: "midnight", name: "Midnight", light: .midnightLight, dark: .midnightDark)
    public static let moss = AppTheme(
        id: "moss", name: "Moss", light: .mossLight, dark: .mossDark)

    /// 6 curated dual-polarity families (12 handcrafted palettes) forming a symmetrical 2x3 gallery.
    public static let builtIn: [AppTheme] = [
        defaultTheme, monochrome, paper, nordic, midnight, moss,
    ]
    public static let builtInIDs: Set<String> = Set(builtIn.map(\.id))
}

/// Precomputed SwiftUI colors, polarity-aware chrome tokens, and 16-color ANSI palette.
/// Default Dark resolves to the app's original dark tokens.
public struct ResolvedPalette: Equatable, Sendable {
    public let polarity: ThemePolarity
    public let increasedContrast: Bool
    public let isLegacyDefaultDark: Bool

    public var isDark: Bool { polarity == .dark }

    // Underlying 24-bit ThemeColors (exposed for AppKit NSColor/CGColor & contrast assertions)
    public let windowColor: ThemeColor
    public let sidebarColor: ThemeColor
    public let paneColor: ThemeColor
    public let raisedColor: ThemeColor
    public let sheetColor: ThemeColor
    public let codeColor: ThemeColor
    public let terminalColor: ThemeColor
    public let textColor: ThemeColor
    public let text2Color: ThemeColor
    public let text3Color: ThemeColor
    public let terminalTextColor: ThemeColor
    public let accentColor: ThemeColor
    public let onAccentColor: ThemeColor
    public let linkColor: ThemeColor
    public let greenColor: ThemeColor
    public let redColor: ThemeColor
    public let amberColor: ThemeColor
    public let diffAddBgColor: ThemeColor
    public let diffRemoveBgColor: ThemeColor

    // SwiftUI Surfaces
    public let window: Color
    public let sidebar: Color
    public let pane: Color
    public let raised: Color
    public let sheet: Color
    public let code: Color
    public let terminal: Color
    public let terminalText: Color
    public let boxFill: Color
    public let codeGround: Color

    // SwiftUI Text
    public let text: Color
    public let text2: Color
    public let text3: Color

    // Actions & Meaning
    public let accent: Color
    public let onAccent: Color
    public let prominentFill: Color
    public let onProminent: Color
    public let submitFill: Color
    public let onSubmit: Color
    public let link: Color
    public let green: Color
    public let red: Color
    public let amber: Color
    public let diffAddBg: Color
    public let diffRemoveBg: Color

    // Polarity-aware Chrome, Borders, Hover & Overlays
    public let hairline: Color
    public let cardBorder: Color
    public let menuBorder: Color
    public let buttonFill: Color
    public let buttonFillActive: Color
    public let buttonBorder: Color
    public let strongRule: Color
    public let selected: Color
    public let selectedBorder: Color
    public let hover: Color
    /// A grouped card's ground: the chrome's ink at 2.5%, a shade off the window it sits on.
    public let cardGround: Color
    /// The quietest marks (chevrons): text3 two-thirds of the way to the sidebar.
    public let faint: Color
    public let overHoverVeil: Color
    public let disabledOpacity: Double

    // InputBox, Card, KeyCap, UsageRing, Search Highlight, Shadows, NumericGround, LaunchMark
    public let inputTop: Color
    public let inputBottom: Color
    public let inputBorder: Color
    public let inputSheen: Color
    public let inputRimStops: [Color]
    public let inputRimDropStops: [Color]
    public let inputDisabledSubmit: Color
    public let cardFill: Color
    public let cardMuted: Color
    public let usageTrack: Color
    public let usageFill: Color
    public let searchHighlight: Color
    public let needsYouFill: Color
    public let menuFieldFill: Color
    public let effortTrackFill: Color
    public let dropDashBorder: Color
    public let badgeBorder: Color
    public let guideLine: Color
    public let startedFill: Color
    public let keyCapOnProminentText: Color
    public let keyCapOnProminentFill: Color
    public let keyCapOnProminentBorder: Color
    public let keyCapRestFill: Color
    public let keyCapRestBorder: Color
    public let scrim: Color
    public let menuShadowColor: Color
    public let menuShadowRadius: CGFloat
    public let menuShadowY: CGFloat
    public let confirmShadowDeep: Color
    public let confirmShadowClose: Color
    public let boxShadowBacking: Color
    public let boxShadowDeepColor: Color
    public let boxShadowDeepRadius: CGFloat
    public let boxShadowDeepY: CGFloat
    public let boxShadowCloseColor: Color
    public let boxShadowCloseRadius: CGFloat
    public let boxShadowCloseY: CGFloat
    public let latestPillFill: Color
    public let latestPillShadow: Color
    public let numericStops: [ThemeColor]
    public let numericMaxAlpha: Double
    public let startAnimationStyle: StartAnimationStyle
    public let startAnimationMotion: StartAnimationMotion
    public let startAnimationIntensity: StartAnimationIntensity
    public let startAnimationColor: ThemeColor
    public let launchMarkFills: [ThemeColor]

    /// 16-color ANSI palette (indices 0...15) calibrated for terminal polarity & readability.
    public let ansi16: [ThemeColor]

    public init(
        palette raw: ThemePalette,
        polarity: ThemePolarity,
        isLegacyDefaultDark: Bool = false,
        increasedContrast: Bool = false
    ) {
        self.polarity = polarity
        self.increasedContrast = increasedContrast
        self.isLegacyDefaultDark = isLegacyDefaultDark && !increasedContrast

        let dark = polarity == .dark
        let baseWindow = raw.window
        let baseSidebar = raw.sidebar
        let basePane = raw.effectivePane(isDark: dark)
        let baseRaised = raw.effectiveRaised(isDark: dark)
        let baseSheet = raw.effectiveSheet(isDark: dark)
        let baseCode = raw.code
        let baseTerminal = raw.effectiveTerminal(isDark: dark)
        var baseText = raw.text
        var baseText2 = raw.effectiveText2(isDark: dark)
        var baseText3 = raw.effectiveText3(isDark: dark)
        var baseTerminalText = raw.effectiveTerminalText(isDark: dark)
        let baseAccent = raw.accent
        let baseOnAccent = raw.effectiveOnAccent()
        var baseGreen = raw.green
        var baseRed = raw.red
        var baseAmber = raw.amber
        let baseChromeInk = raw.chromeInk ?? (dark ? ThemeColor(0xFFFFFF) : baseText.mixed(with: ThemeColor(0x000000), amount: 0.35))

        let baseDiffAddBg: ThemeColor = raw.diffAddBg ?? (dark
            ? baseCode.mixed(with: baseGreen, amount: 0.10)
            : baseCode.mixed(with: baseGreen, amount: 0.12).mixed(with: ThemeColor(0xFFFFFF), amount: 0.55))
        let baseDiffRemoveBg: ThemeColor = raw.diffRemoveBg ?? (dark
            ? baseCode.mixed(with: baseRed, amount: 0.10)
            : baseCode.mixed(with: baseRed, amount: 0.12).mixed(with: ThemeColor(0xFFFFFF), amount: 0.55))

        if increasedContrast {
            let pole = ThemeColor(dark ? 0xFFFFFF : 0x000000)
            baseText = baseText.mixed(with: pole, amount: dark ? 0.45 : 0.50)
            baseText2 = baseText2.mixed(with: baseText, amount: 0.45)
            baseText3 = baseText3.mixed(with: baseText, amount: dark ? 0.42 : 0.38)
            baseTerminalText = baseTerminalText.mixed(with: pole, amount: dark ? 0.30 : 0.35)
            baseGreen = baseGreen.mixed(with: pole, amount: 0.18)
            baseRed = baseRed.mixed(with: pole, amount: 0.18)
            baseAmber = baseAmber.mixed(with: pole, amount: 0.18)
        }

        let baseLink: ThemeColor = raw.link ?? baseAccent.adjustedForContrast(against: baseWindow, minRatio: 4.55)

        self.windowColor = baseWindow
        self.sidebarColor = baseSidebar
        self.paneColor = basePane
        self.raisedColor = baseRaised
        self.sheetColor = baseSheet
        self.codeColor = baseCode
        self.terminalColor = baseTerminal
        self.textColor = baseText
        self.text2Color = baseText2
        self.text3Color = baseText3
        self.terminalTextColor = baseTerminalText
        self.accentColor = baseAccent
        self.onAccentColor = baseOnAccent
        self.linkColor = baseLink
        self.greenColor = baseGreen
        self.redColor = baseRed
        self.amberColor = baseAmber
        self.diffAddBgColor = baseDiffAddBg
        self.diffRemoveBgColor = baseDiffRemoveBg

        self.window = baseWindow.color
        self.sidebar = baseSidebar.color
        self.pane = basePane.color
        self.raised = baseRaised.color
        self.sheet = baseSheet.color
        self.code = baseCode.color
        self.terminal = baseTerminal.color
        self.terminalText = baseTerminalText.color
        self.boxFill = increasedContrast ? baseCode.color : baseCode.color(opacity: 0.5)
        self.codeGround = baseChromeInk.color(opacity: dark ? 0.075 : 0.065)

        self.text = baseText.color
        self.text2 = baseText2.color
        self.text3 = baseText3.color

        self.accent = baseAccent.color
        self.onAccent = baseOnAccent.color
        self.link = baseLink.color
        self.green = baseGreen.color
        self.red = baseRed.color
        self.amber = baseAmber.color
        self.diffAddBg = baseDiffAddBg.color
        self.diffRemoveBg = baseDiffRemoveBg.color

        let legacy = isLegacyDefaultDark && !increasedContrast
        if legacy {
            self.prominentFill = baseText.color // #D8D8DC
            self.onProminent = .black
            self.submitFill = ThemeColor(0xF4F4F5).color
            self.onSubmit = baseWindow.color // #111113
            self.cardFill = ThemeColor(0x141418).color
            self.cardMuted = ThemeColor(0x8A8A93).color
            self.keyCapOnProminentText = Color.black.opacity(0.6)
            self.keyCapOnProminentFill = Color.black.opacity(0.08)
            self.keyCapOnProminentBorder = Color.black.opacity(0.08)
        } else {
            self.prominentFill = baseAccent.color
            self.onProminent = baseOnAccent.color
            self.submitFill = baseAccent.color
            self.onSubmit = baseOnAccent.color
            self.cardFill = baseSheet.color
            self.cardMuted = baseText3.color
            self.keyCapOnProminentText = baseOnAccent.color(opacity: 0.92)
            self.keyCapOnProminentFill = baseOnAccent.color(opacity: dark ? 0.12 : 0.16)
            self.keyCapOnProminentBorder = baseOnAccent.color(opacity: dark ? 0.14 : 0.20)
        }

        self.hairline = baseChromeInk.color(opacity: increasedContrast ? (dark ? 0.24 : 0.32) : (dark ? 0.07 : 0.09))
        self.cardBorder = baseChromeInk.color(opacity: increasedContrast ? (dark ? 0.34 : 0.46) : (dark ? 0.09 : 0.11))
        self.menuBorder = baseChromeInk.color(opacity: increasedContrast ? (dark ? 0.34 : 0.46) : (dark ? 0.10 : 0.12))
        self.buttonFill = baseChromeInk.color(opacity: dark ? 0.08 : 0.055)
        self.buttonFillActive = baseChromeInk.color(opacity: dark ? 0.13 : 0.11)
        self.buttonBorder = baseChromeInk.color(opacity: increasedContrast ? (dark ? 0.34 : 0.46) : (dark ? 0.06 : 0.11))
        self.strongRule = baseChromeInk.color(opacity: increasedContrast ? (dark ? 0.34 : 0.46) : (dark ? 0.14 : 0.18))
        self.selected = baseChromeInk.color(opacity: increasedContrast ? 0.14 : (dark ? 0.075 : 0.085))
        self.selectedBorder = increasedContrast ? baseChromeInk.color(opacity: dark ? 0.34 : 0.46) : .clear
        self.hover = baseChromeInk.color(opacity: increasedContrast ? 0.08 : (dark ? 0.04 : 0.045))
        self.cardGround = baseChromeInk.color(opacity: increasedContrast ? 0.05 : 0.025)
        self.faint = increasedContrast ? baseText3.color : baseText3.mixed(with: baseSidebar, amount: 0.31).color
        self.overHoverVeil = dark ? Color.white.opacity(0.06) : ThemeColor(0x808080).color(opacity: 0.16)
        self.disabledOpacity = increasedContrast ? 0.58 : 0.45

        let resolvedInputTop = raw.inputTop ?? (dark
            ? baseWindow.mixed(with: baseRaised, amount: 0.20)
            : baseSheet)
        let resolvedInputBottom = raw.inputBottom ?? (dark
            ? baseWindow.mixed(with: baseCode, amount: 0.35)
            : baseSheet.mixed(with: baseWindow, amount: 0.35))
        self.inputTop = resolvedInputTop.color
        self.inputBottom = resolvedInputBottom.color
        self.inputBorder = increasedContrast
            ? baseChromeInk.color(opacity: dark ? 0.34 : 0.46)
            : baseChromeInk.color(opacity: dark ? 0.085 : 0.12)
        self.inputSheen = dark ? Color.white.opacity(0.06) : Color.white.opacity(0.85)
        if dark {
            let resting = increasedContrast ? [0.22, 0.08, 0.14] : [0.30, 0.05, 0.12]
            self.inputRimStops = resting.map { Color.white.opacity($0) }
            self.inputRimDropStops = [Color.white.opacity(0.70), Color.white.opacity(0.35), Color.white.opacity(0.50)]
        } else {
            let resting = increasedContrast ? [0.18, 0.08, 0.12] : [0.13, 0.045, 0.085]
            self.inputRimStops = resting.map { baseChromeInk.color(opacity: $0) }
            self.inputRimDropStops = [baseAccent.color(opacity: 0.65), baseAccent.color(opacity: 0.35), baseAccent.color(opacity: 0.50)]
        }
        self.inputDisabledSubmit = baseChromeInk.color(opacity: dark ? 0.06 : 0.07)

        let resolvedTrack = raw.usageTrack ?? baseWindow.mixed(with: baseChromeInk, amount: dark ? 0.13 : 0.12)
        let resolvedFill = raw.usageFill ?? baseText
        self.usageTrack = increasedContrast ? baseChromeInk.color(opacity: dark ? 0.32 : 0.38) : resolvedTrack.color
        self.usageFill = resolvedFill.color

        self.searchHighlight = dark ? baseAmber.color(opacity: 0.22) : ThemeColor(0xF59E0B).color(opacity: 0.24)
        self.needsYouFill = dark ? baseAmber.color(opacity: 0.14) : ThemeColor(0xF59E0B).color(opacity: 0.16)
        self.menuFieldFill = dark ? Color.white.opacity(0.04) : baseCode.color
        self.effortTrackFill = dark ? baseWindow.color(opacity: 0.6) : baseCode.color
        self.dropDashBorder = baseChromeInk.color(opacity: dark ? 0.22 : 0.24)
        self.badgeBorder = baseChromeInk.color(opacity: dark ? 0.18 : 0.16)
        self.guideLine = baseChromeInk.color(opacity: increasedContrast ? (dark ? 0.24 : 0.32) : (dark ? 0.12 : 0.16))
        self.startedFill = baseChromeInk.color(opacity: dark ? 0.03 : 0.035)

        self.keyCapRestFill = dark ? baseRaised.color : baseSheet.color
        self.keyCapRestBorder = dark
            ? self.hairline
            : baseChromeInk.color(opacity: increasedContrast ? 0.38 : 0.14)

        self.scrim = dark ? Color.black.opacity(0.60) : baseChromeInk.color(opacity: 0.24)
        self.menuShadowColor = dark ? Color.black.opacity(0.60) : baseChromeInk.color(opacity: 0.12)
        self.menuShadowRadius = dark ? 25 : 20
        self.menuShadowY = dark ? 18 : 10
        self.confirmShadowDeep = dark ? Color.black.opacity(0.55) : baseChromeInk.color(opacity: 0.16)
        self.confirmShadowClose = dark ? Color.black.opacity(0.30) : baseChromeInk.color(opacity: 0.07)
        self.boxShadowBacking = dark ? Color.black : baseSheet.color
        self.boxShadowDeepColor = dark ? Color.black.opacity(0.78) : baseChromeInk.color(opacity: 0.085)
        self.boxShadowDeepRadius = dark ? 30 : 24
        self.boxShadowDeepY = dark ? 24 : 14
        self.boxShadowCloseColor = dark ? Color.black.opacity(0.50) : baseChromeInk.color(opacity: 0.065)
        self.boxShadowCloseRadius = dark ? 8 : 5
        self.boxShadowCloseY = dark ? 4 : 2
        self.latestPillFill = dark ? baseRaised.color : baseSheet.color
        self.latestPillShadow = dark ? Color.black.opacity(0.50) : baseChromeInk.color(opacity: 0.10)

        let anim = raw.effectiveStartAnimation
        self.startAnimationStyle = anim.style
        self.startAnimationMotion = anim.motion
        self.startAnimationIntensity = anim.intensity
        if let customTint = anim.color {
            self.numericStops = [
                baseWindow.mixed(with: customTint, amount: 0.25),
                baseWindow.mixed(with: customTint, amount: 0.50),
                baseWindow.mixed(with: customTint, amount: 0.75),
                customTint,
            ]
            self.startAnimationColor = customTint
        } else if let authoredStops = raw.numericStops, authoredStops.count == 4 {
            self.numericStops = authoredStops
            self.startAnimationColor = authoredStops[3]
        } else {
            let peak = (anim.style == .aurora || anim.style == .starfield || anim.style == .rain)
                ? baseText.mixed(with: baseAccent, amount: 0.55)
                : baseText
            self.numericStops = [
                baseWindow.mixed(with: peak, amount: 0.22),
                baseWindow.mixed(with: peak, amount: 0.46),
                baseWindow.mixed(with: peak, amount: 0.72),
                peak,
            ]
            self.startAnimationColor = peak
        }
        let baseAlpha = increasedContrast ? (dark ? 0.30 : 0.20) : (dark ? 0.62 : 0.42)
        self.numericMaxAlpha = min(0.88, baseAlpha * anim.intensity.alphaMultiplier)

        self.launchMarkFills = dark
            ? [ThemeColor(0xADB2BB), ThemeColor(0x767B85), ThemeColor(0x4E525A)]
            : [ThemeColor(0x3A3D45), ThemeColor(0x6A6F7A), ThemeColor(0x9DA2AD)]

        self.ansi16 = Self.makeANSI16(
            isDark: dark,
            terminal: baseTerminal,
            text: baseTerminalText,
            green: baseGreen,
            red: baseRed,
            amber: baseAmber
        )
    }

    private static func makeANSI16(
        isDark: Bool,
        terminal: ThemeColor,
        text: ThemeColor,
        green: ThemeColor,
        red: ThemeColor,
        amber: ThemeColor
    ) -> [ThemeColor] {
        if isDark {
            return [
                terminal.mixed(with: ThemeColor(0xFFFFFF), amount: 0.14), // 0 black
                red,                                                     // 1 red
                green,                                                   // 2 green
                amber,                                                   // 3 yellow
                ThemeColor(0x5B9CF6),                                    // 4 blue
                ThemeColor(0xC792EA),                                    // 5 magenta
                ThemeColor(0x56B6C2),                                    // 6 cyan
                text,                                                    // 7 white
                terminal.mixed(with: ThemeColor(0xFFFFFF), amount: 0.46).adjustedForContrast(against: terminal, minRatio: 4.6), // 8 bright black
                red.mixed(with: ThemeColor(0xFFFFFF), amount: 0.18),     // 9 bright red
                green.mixed(with: ThemeColor(0xFFFFFF), amount: 0.18),   // 10 bright green
                amber.mixed(with: ThemeColor(0xFFFFFF), amount: 0.20),   // 11 bright yellow
                ThemeColor(0x7BB2FA),                                    // 12 bright blue
                ThemeColor(0xD6AAEE),                                    // 13 bright magenta
                ThemeColor(0x72CBD6),                                    // 14 bright cyan
                text.mixed(with: ThemeColor(0xFFFFFF), amount: 0.45),    // 15 bright white
            ]
        } else {
            return [
                text,                                                    // 0 black
                red.adjustedForContrast(against: terminal, minRatio: 4.6),
                green.adjustedForContrast(against: terminal, minRatio: 4.6),
                amber.adjustedForContrast(against: terminal, minRatio: 4.6),
                ThemeColor(0x1F57BA).adjustedForContrast(against: terminal, minRatio: 4.6),
                ThemeColor(0x7E2CA8).adjustedForContrast(against: terminal, minRatio: 4.6),
                ThemeColor(0x0E6B74).adjustedForContrast(against: terminal, minRatio: 4.6),
                text.mixed(with: terminal, amount: 0.28).adjustedForContrast(against: terminal, minRatio: 4.6),
                text.mixed(with: terminal, amount: 0.34).adjustedForContrast(against: terminal, minRatio: 4.6),
                red.mixed(with: ThemeColor(0x000000), amount: 0.08).adjustedForContrast(against: terminal, minRatio: 4.6),
                green.mixed(with: ThemeColor(0x000000), amount: 0.08).adjustedForContrast(against: terminal, minRatio: 4.6),
                amber.mixed(with: ThemeColor(0x000000), amount: 0.08).adjustedForContrast(against: terminal, minRatio: 4.6),
                ThemeColor(0x2563CC).adjustedForContrast(against: terminal, minRatio: 4.6),
                ThemeColor(0x8D35BA).adjustedForContrast(against: terminal, minRatio: 4.6),
                ThemeColor(0x0D7079).adjustedForContrast(against: terminal, minRatio: 4.6),
                text.mixed(with: ThemeColor(0x000000), amount: 0.30).adjustedForContrast(against: terminal, minRatio: 4.6),
            ]
        }
    }
}
