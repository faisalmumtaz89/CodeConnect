import AppKit
import CodeConnectKit
import CoreText
import SwiftUI

/// The Mac window's live look, backed by `AppearanceStore.shared`.
///
/// Reading any color token accesses `AppearanceStore.shared.activePalette`; reading any font
/// token accesses `AppearanceStore.shared.activeTypography`. SwiftUI Observation tracks those
/// keypaths independently so color-only switches never invalidate typography layout caches.
@MainActor
enum Theme {
    static var palette: ResolvedPalette { AppearanceStore.shared.activePalette }
    static var typography: TypographyPreferences { AppearanceStore.shared.activeTypography }

    /// Interface size: every size in the window is its Release 7 value at 100% times this. Read on the main thread,
    /// where every view and its environment's defaults are made.
    nonisolated static var scale: CGFloat {
        MainActor.assumeIsolated { CGFloat(AppearanceStore.shared.interfaceScale) }
    }

    /// A size at the chosen interface size: `x` at 100%.
    nonisolated static func size(_ x: CGFloat) -> CGFloat { x * scale }

    // MARK: Surfaces
    static var window: Color { palette.window }
    static var sidebar: Color { palette.sidebar }
    static var pane: Color { palette.pane }
    static var raised: Color { palette.raised }
    static var sheet: Color { palette.sheet }
    static var code: Color { palette.code }
    static var terminal: Color { palette.terminal }
    static var codeGround: Color { palette.codeGround }
    static var boxFill: Color { palette.boxFill }

    // MARK: Chrome, Borders & Interaction States
    static var hairline: Color { palette.hairline }
    static var cardBorder: Color { palette.cardBorder }
    static var menuBorder: Color { palette.menuBorder }
    static var buttonFill: Color { palette.buttonFill }
    static var buttonFillActive: Color { palette.buttonFillActive }
    static var buttonBorder: Color { palette.buttonBorder }
    static var strongRule: Color { palette.strongRule }
    static var switchTrack: Color { palette.switchTrack }
    static var selected: Color { palette.selected }
    static var selectedBorder: Color { palette.selectedBorder }
    static var tagFill: Color { palette.tagFill }
    static var hover: Color { palette.hover }
    static var cardGround: Color { palette.cardGround }
    static var faint: Color { palette.faint }
    static var overHoverVeil: Color { palette.overHoverVeil }
    static var disabledOpacity: Double { palette.disabledOpacity }

    // MARK: Text, Accent & Semantics
    static var text: Color { palette.text }
    static var text2: Color { palette.text2 }
    static var text3: Color { palette.text3 }
    /// A name at rest, neither running nor offline (a list row's title, the computer chooser's "All computers", a
    /// Settings section in its list, the Appearance preview's finished row): the brightest ink in the default dark
    /// look, the middle one elsewhere. `p`, the window's palette unless a preview draws another.
    static func restingTitle(in p: ResolvedPalette = Theme.palette) -> Color {
        p.isLegacyDefaultDark ? p.text : p.text2
    }
    /// A place line's computer while it is reached (the open session's header, a message box's): in the default dark
    /// look the quiet ink, as the rest of the line, else the middle one.
    static var liveComputer: Color { palette.isLegacyDefaultDark ? text3 : text2 }
    /// The list's disclosures (its word-buttons "N more", "Show fewer" and choosing's Done; a parent's gutter chevron
    /// and, folded, its "↳ N"): the middle ink in the default dark look, the quiet one elsewhere.
    static var disclosure: Color { palette.isLegacyDefaultDark ? text2 : text3 }
    /// The word-buttons' size at 100%: a title's in the default dark look, where they keep to one line and fade where
    /// it is cut, else 12.
    static var disclosureSize: CGFloat { palette.isLegacyDefaultDark ? 13 : 12 }
    static var disclosuresFade: Bool { palette.isLegacyDefaultDark }
    /// The chevron after "N more" and the computer chooser's: the middle ink in the default dark look, else faint.
    static var chevron: Color { palette.isLegacyDefaultDark ? text2 : faint }
    /// The list's unfolding chevrons' side at 100% (after "N more", a parent's in its gutter): 10 in the default dark
    /// look, else 8. The computer chooser's stays 8.
    static var chevronSize: CGFloat { palette.isLegacyDefaultDark ? 10 : 8 }
    static var accent: Color { palette.accent }
    static var prominentFill: Color { palette.prominentFill }
    static var onProminent: Color { palette.onProminent }
    static var submitFill: Color { palette.submitFill }
    static var onSubmit: Color { palette.onSubmit }
    static var link: Color { palette.link }
    static var green: Color { palette.green }
    static var red: Color { palette.red }
    static var amber: Color { palette.amber }
    static var diffAddBg: Color { palette.diffAddBg }
    static var diffRemoveBg: Color { palette.diffRemoveBg }

    // MARK: Geometry Constants (nonisolated)
    nonisolated static var promptRadius: CGFloat { size(8) }
    nonisolated static var promptStroke: CGFloat { size(1) }
    nonisolated static var promptHorizontalInset: CGFloat { size(12) + promptStroke }
    nonisolated static var promptVerticalInset: CGFloat { size(9) + promptStroke }
    nonisolated static var boxRadius: CGFloat { Theme.size(7) }
    nonisolated static var rowInset: CGFloat { Theme.size(10) }
    nonisolated static let hoverLift = 0.04
    nonisolated static let segmentLift = 0.15
    nonisolated static var panelGap: CGFloat { Theme.size(6) }
    /// The main area's one card: inset on every side from the window's edge, its corners, over the pane's strip.
    nonisolated static var mainCardInset: CGFloat { Theme.size(10) }
    nonisolated static var mainCardRadius: CGFloat { Theme.size(12) }
    /// The list's and Settings' title row: the window's buttons and, at its end, the list's toggle.
    nonisolated static var titleRowHeight: CGFloat { Theme.size(52) }
    nonisolated static var conversationColumn: CGFloat { Theme.size(640 + 2 * 28) }

    /// The words' face: Inter Variable, bundled in Resources/Fonts.
    nonisolated static let wordsFace = CCFace.words
    /// Default code face: Menlo.
    nonisolated static let codeFace = CCFace.code

    // MARK: Fonts (with bounded NSFont cache)

    private struct UIFontKey: Hashable {
        let size: CGFloat
        let weight: CGFloat
    }

    private struct MonoFontKey: Hashable {
        let font: CodeFont
        let size: CGFloat
    }

    private static var uiFontCache: [UIFontKey: NSFont] = [:]
    private static var monoFontCache: [MonoFontKey: NSFont] = [:]
    private static var verifiedMonoNameCache: [String: String?] = [:]

    // AppKit reads its smoothing level when NSApplication starts. Register an app-local default.
    static func configureTextRendering() {
        UserDefaults.standard.register(defaults: ["AppleFontSmoothing": 0])
    }

    // The board’s Inter faces use the text optical master (OpenType “opsz” 14) at every size.
    private static let textOpticalSize = [NSNumber(value: 0x6F70737A): 14]

    /// Regular stays unweighted so `.bold().italic()` resolves Inter Variable 700 italic cleanly.
    static func ui(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        let face = Font(uiFont(size) as CTFont)
        return weight == .regular ? face : face.weight(weight)
    }

    /// Conversation reading prose face, offset by the user's Reading text size preference.
    static func reading(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        ui(max(10, size + typography.readingDelta), weight)
    }

    /// Unscaled monospace font for fixed-height chrome (adopts user's chosen monospace family).
    static func mono(_ size: CGFloat) -> Font {
        mono(size, family: typography.codeFont)
    }

    /// Fixed Menlo font for pixel-grid decorative surfaces (`NumericGround`).
    static func fixedMenlo(_ size: CGFloat) -> Font {
        .custom(codeFace, fixedSize: Self.size(size))
    }

    /// Scaled monospace font for code blocks, diffs, inline code, and commands.
    static func code(_ base: CGFloat = 12) -> Font {
        mono(max(9, base + typography.codeDelta), family: typography.codeFont)
    }

    static func mono(_ size: CGFloat, family: CodeFont) -> Font {
        let size = Self.size(size)
        switch family {
        case .menlo:
            return .custom(codeFace, fixedSize: size)
        case .sfMono:
            return .system(size: size, design: .monospaced)
        case .custom(let name):
            if let resolved = resolvedCustomMonoPostScriptName(name) {
                return .custom(resolved, fixedSize: size)
            }
            return .custom(codeFace, fixedSize: size)
        }
    }

    /// AppKit measurement face matching `Theme.ui`.
    static func uiFont(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont {
        let size = Self.size(size)
        let key = UIFontKey(size: size, weight: weight.rawValue)
        if let cached = uiFontCache[key] { return cached }
        let descriptor = NSFont(name: wordsFace, size: size)?.familyName.map {
            NSFontDescriptor(fontAttributes: [
                .family: $0, .traits: [NSFontDescriptor.TraitKey.weight: weight], .variation: textOpticalSize,
            ])
        }
        let font = descriptor.flatMap { NSFont(descriptor: $0, size: size) } ?? .systemFont(ofSize: size, weight: weight)
        if uiFontCache.count >= 32 { uiFontCache.removeAll(keepingCapacity: true) }
        uiFontCache[key] = font
        return font
    }

    /// AppKit monospace face matching `Theme.mono` 1:1 (for `TableBlock.width`, `ShellView`, `checkFaces`).
    static func monoFont(_ size: CGFloat, family: CodeFont? = nil) -> NSFont {
        let size = Self.size(size)
        let chosen = family ?? typography.codeFont
        let key = MonoFontKey(font: chosen, size: size)
        if let cached = monoFontCache[key] { return cached }
        let font: NSFont
        switch chosen {
        case .menlo:
            font = NSFont(name: codeFace, size: size) ?? .monospacedSystemFont(ofSize: size, weight: .regular)
        case .sfMono:
            font = .monospacedSystemFont(ofSize: size, weight: .regular)
        case .custom(let name):
            if let resolved = resolvedCustomMonoPostScriptName(name), let found = NSFont(name: resolved, size: size) {
                font = found
            } else {
                font = NSFont(name: codeFace, size: size) ?? .monospacedSystemFont(ofSize: size, weight: .regular)
            }
        }
        if monoFontCache.count >= 32 { monoFontCache.removeAll(keepingCapacity: true) }
        monoFontCache[key] = font
        return font
    }

    /// Terminal `NSFont` sized from `activeTypography.terminalSize`.
    static func terminalNSFont() -> NSFont {
        monoFont(CGFloat(typography.terminalSize))
    }

    /// Whether a saved `.custom(name)` font is currently installed on this Mac.
    static func isCustomMonoInstalled(_ name: String) -> Bool {
        resolvedCustomMonoPostScriptName(name) != nil
    }

    static func clearFontValidationCache() {
        verifiedMonoNameCache.removeAll(keepingCapacity: true)
        monoFontCache.removeAll(keepingCapacity: true)
    }

    /// Seeds the main-actor font validation cache from off-thread `MonospaceFonts` discovery results,
    /// avoiding synchronous main-thread CoreText matching when rendering the Code font picker menu.
    static func registerDiscoveredMonoFonts(_ entries: [MonospaceFonts.Entry]) {
        for entry in entries {
            if case .custom(let family) = entry.font, let psName = entry.postScriptName {
                if verifiedMonoNameCache.count >= 64 { verifiedMonoNameCache.removeAll(keepingCapacity: true) }
                verifiedMonoNameCache[family] = psName
            }
        }
    }

    /// Resolves either a PostScript name or family name to an upright Regular monospace PostScript name.
    /// Rejects proportional faces even when matched by exact PostScript name, and returns `nil` when
    /// uninstalled so SwiftUI never silently falls back to Helvetica/SF Pro.
    private static func resolvedCustomMonoPostScriptName(_ name: String) -> String? {
        if let cached = verifiedMonoNameCache[name] { return cached }
        let resolved: String? = {
            if let exact = NSFont(name: name, size: 12),
               CTFontGetSymbolicTraits(exact as CTFont).contains(.traitMonoSpace)
            {
                return exact.fontName
            }
            let desc = NSFontDescriptor(fontAttributes: [.family: name])
            let matches = CTFontDescriptorCreateMatchingFontDescriptors(desc, nil) as? [CTFontDescriptor] ?? []
            let upright = matches.filter { descriptor in
                let traits = CTFontDescriptorCopyAttribute(descriptor, kCTFontTraitsAttribute) as? [CFString: Any]
                let sym = CTFontSymbolicTraits(rawValue: (traits?[kCTFontSymbolicTrait] as? UInt32) ?? 0)
                return sym.contains(.traitMonoSpace)
                    && !sym.contains(.traitItalic)
                    && !sym.contains(.traitColorGlyphs)
                    && !sym.contains(.traitVertical)
            }
            let best = upright.min { lhs, rhs in
                func weightScore(_ d: CTFontDescriptor) -> Double {
                    let traits = CTFontDescriptorCopyAttribute(d, kCTFontTraitsAttribute) as? [CFString: Any]
                    return abs((traits?[kCTFontWeightTrait] as? Double) ?? 0)
                }
                return weightScore(lhs) < weightScore(rhs)
            }
            return best.flatMap { CTFontDescriptorCopyAttribute($0, kCTFontNameAttribute) as? String }
        }()
        if verifiedMonoNameCache.count >= 64 { verifiedMonoNameCache.removeAll(keepingCapacity: true) }
        verifiedMonoNameCache[name] = resolved
        return resolved
    }

    /// Concrete sRGB `NSColor` from a `ThemeColor` (zero Display P3 / calibratedRGB shift).
    nonisolated static func nsColor(_ color: ThemeColor, alpha: Double = 1) -> NSColor {
        NSColor(srgbRed: color.red, green: color.green, blue: color.blue, alpha: alpha)
    }

    /// Matches a polarity + increased-contrast state to the exact AppKit `NSAppearance.Name`.
    nonisolated static func appearanceName(isDark: Bool, increasedContrast: Bool) -> NSAppearance.Name {
        if increasedContrast {
            return isDark ? .accessibilityHighContrastDarkAqua : .accessibilityHighContrastAqua
        }
        return isDark ? .darkAqua : .aqua
    }
}

/// Lazy off-main-thread CoreText discovery of installed monospace coding fonts.
/// Automatically refreshes when the user installs or removes fonts via Font Book or Homebrew.
@MainActor
@Observable
final class MonospaceFonts {
    static let shared = MonospaceFonts()

    struct Entry: Identifiable, Hashable, Sendable {
        var id: String { font.storageValue }
        let font: CodeFont
        let displayName: String
        let postScriptName: String?
    }

    private(set) var entries: [Entry] = MonospaceFonts.builtInEntries
    private(set) var loaded = false
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var loading = false
    @ObservationIgnored private var observer: NSObjectProtocol?

    private static let builtInEntries: [Entry] = [
        Entry(font: .menlo, displayName: "Menlo", postScriptName: Theme.codeFace),
        Entry(font: .sfMono, displayName: "SF Mono", postScriptName: nil),
    ]

    private init() {
        observer = NotificationCenter.default.addObserver(
            forName: kCTFontManagerRegisteredFontsChangedNotification as Notification.Name,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                Theme.clearFontValidationCache()
                self.generation &+= 1
                self.loaded = false
                self.loadIfNeeded()
            }
        }
    }

    func loadIfNeeded() {
        guard !loaded, !loading else { return }
        loading = true
        let expectedGen = generation
        Task.detached(priority: .userInitiated) {
            let discovered = Self.discoverInstalledMonospaceFamilies()
            await MainActor.run {
                self.loading = false
                guard self.generation == expectedGen else {
                    self.loadIfNeeded()
                    return
                }
                Theme.registerDiscoveredMonoFonts(discovered)
                self.entries = Self.builtInEntries + discovered
                self.loaded = true
            }
        }
    }

    private nonisolated static func discoverInstalledMonospaceFamilies() -> [Entry] {
        let attributes: [CFString: Any] = [
            kCTFontTraitsAttribute: [
                kCTFontSymbolicTrait: CTFontSymbolicTraits.traitMonoSpace.rawValue
            ]
        ]
        let query = CTFontDescriptorCreateWithAttributes(attributes as CFDictionary)
        let mandatory = Set([kCTFontTraitsAttribute]) as CFSet
        guard let matches = CTFontDescriptorCreateMatchingFontDescriptors(query, mandatory) as? [CTFontDescriptor] else {
            return []
        }

        // Pick one upright Regular face per family, filtering private/symbol/emoji/broken faces.
        var bestByFamily: [String: (psName: String, weightDist: Double)] = [:]
        let excludedFamilies: Set<String> = ["Menlo", "SF Mono", "LastResort"]

        for descriptor in matches {
            guard let family = CTFontDescriptorCopyAttribute(descriptor, kCTFontFamilyNameAttribute) as? String,
                  let psName = CTFontDescriptorCopyAttribute(descriptor, kCTFontNameAttribute) as? String,
                  !family.isEmpty, !family.hasPrefix("."), !excludedFamilies.contains(family)
            else { continue }

            let traits = CTFontDescriptorCopyAttribute(descriptor, kCTFontTraitsAttribute) as? [CFString: Any]
            let sym = CTFontSymbolicTraits(rawValue: (traits?[kCTFontSymbolicTrait] as? UInt32) ?? 0)
            guard sym.contains(.traitMonoSpace),
                  !sym.contains(.traitItalic),
                  !sym.contains(.traitColorGlyphs),
                  !sym.contains(.traitVertical)
            else { continue }

            let weightDist = abs((traits?[kCTFontWeightTrait] as? Double) ?? 0)
            if let existing = bestByFamily[family], existing.weightDist <= weightDist { continue }

            // Verify ASCII coding glyph coverage and equal horizontal advances.
            let ctFont = CTFontCreateWithFontDescriptor(descriptor, 13, nil)
            guard Self.isValidCodingMonospace(ctFont) else { continue }
            bestByFamily[family] = (psName, weightDist)
        }

        return bestByFamily.keys.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }.map { family in
            let info = bestByFamily[family]!
            return Entry(font: .custom(family), displayName: family, postScriptName: info.psName)
        }
    }

    private nonisolated static func isValidCodingMonospace(_ font: CTFont) -> Bool {
        let sample: [UniChar] = Array("0123456789AaMmIiWw{}[]()-+=>".utf16)
        var glyphs = [CGGlyph](repeating: 0, count: sample.count)
        guard CTFontGetGlyphsForCharacters(font, sample, &glyphs, sample.count) else { return false }

        let probe: [UniChar] = Array("iMW01".utf16)
        var probeGlyphs = [CGGlyph](repeating: 0, count: probe.count)
        guard CTFontGetGlyphsForCharacters(font, probe, &probeGlyphs, probe.count) else { return false }

        var advances = [CGSize](repeating: .zero, count: probe.count)
        CTFontGetAdvancesForGlyphs(font, .horizontal, probeGlyphs, &advances, probe.count)
        let widths = advances.map(\.width)
        guard let minW = widths.min(), let maxW = widths.max(), minW > 2 else { return false }
        return (maxW - minW) <= 0.5
    }
}

/// The root of every SwiftUI hierarchy the app hosts (its window, sheets, and AppKit-hosted rows
/// and tables): sets Inter 13 pt, primary text token, and active accent tint.
struct ThemeRoot<Content: View>: View {
    let content: Content

    var body: some View {
        content
            .font(Theme.ui(13))
            .foregroundStyle(Theme.text)
            .tint(Theme.accent)
    }
}

/// A key as a hint prints it: a small raised cap, or on a prominent accent/button face (`onLight`)
/// a subtle translucent cap keyed to `Theme.palette.onProminent`.
struct KeyCap: View {
    let key: String
    let onLight: Bool

    init(_ key: String, onLight: Bool = false) {
        self.key = key
        self.onLight = onLight
    }

    var body: some View {
        let p = Theme.palette
        let shape = RoundedRectangle(cornerRadius: Theme.size(3.5), style: .circular)
        Text(key)
            .font(Theme.ui(10.5, .medium))
            .foregroundStyle(onLight ? p.keyCapOnProminentText : Theme.text2)
            .padding(.horizontal, Theme.size(5)) // Four points of inset inside the one-point border.
            .frame(minWidth: Theme.size(16))
            .frame(height: Theme.size(16))
            .background(onLight ? p.keyCapOnProminentFill : p.keyCapRestFill, in: shape)
            .overlay(shape.strokeBorder(onLight ? p.keyCapOnProminentBorder : p.keyCapRestBorder, lineWidth: Theme.size(1)))
    }
}

/// Takes the window's title bar out of the way, keeps `window.backgroundColor` synced to the live
/// theme, and syncs `window.appearance` when a fixed-polarity theme differs from macOS appearance.
struct WindowChrome: NSViewRepresentable {
    var background: ThemeColor = Theme.palette.windowColor
    var forcedAppearance: NSAppearance.Name? = nil

    func makeNSView(context: Context) -> ChromeView {
        let view = ChromeView()
        view.background = background
        view.forcedAppearance = forcedAppearance
        return view
    }

    func updateNSView(_ view: ChromeView, context: Context) {
        view.background = background
        view.forcedAppearance = forcedAppearance
        view.syncWindow()
    }

    final class ChromeView: NSView {
        var background: ThemeColor = ThemePalette.defaultDark.window
        var forcedAppearance: NSAppearance.Name?
        private var configured = false
        private var appliedHex: UInt32?
        private var appliedAppearance: NSAppearance.Name??

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            DispatchQueue.main.async { [weak self] in self?.syncWindow() }
        }

        func syncWindow() {
            guard let window else { return }
            if !configured {
                configured = true
                window.titlebarAppearsTransparent = true
                window.titleVisibility = .hidden
                window.styleMask.insert(.fullSizeContentView)
                window.titlebarSeparatorStyle = .none
                if window.toolbar == nil { window.toolbar = NSToolbar(identifier: "main") }
                window.toolbarStyle = .unified
            }
            if appliedHex != background.hex {
                appliedHex = background.hex
                window.backgroundColor = Theme.nsColor(background)
            }
            if appliedAppearance != .some(forcedAppearance) {
                appliedAppearance = .some(forcedAppearance)
                window.appearance = forcedAppearance.flatMap(NSAppearance.init(named:))
            }
        }
    }
}
