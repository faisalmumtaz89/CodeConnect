import Foundation
import XCTest
@testable import CodeConnectKit

@MainActor
final class MacAppearanceTests: XCTestCase {
    private func freshDefaults() -> (UserDefaults, String) {
        let suite = "sh.codeconnect.tests.appearance.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    // MARK: - Default Dark Exact Legacy Parity

    func testDefaultDarkMatchesLegacyHexValuesBitForBit() {
        let store = AppearanceStore(defaults: nil, systemIsDark: false) // Even on macOS Light Mode!
        XCTAssertEqual(store.preferences.mode, .dark)
        XCTAssertEqual(store.activeTheme.id, AppTheme.defaultID)
        XCTAssertTrue(store.activePalette.isDark)
        XCTAssertTrue(store.activePalette.isLegacyDefaultDark)

        let p = store.activePalette
        XCTAssertEqual(p.windowColor.hex, 0x111113)
        XCTAssertEqual(p.sidebarColor.hex, 0x0C0C0E)
        XCTAssertEqual(p.paneColor.hex, 0x151517)
        XCTAssertEqual(p.raisedColor.hex, 0x1C1C1F)
        XCTAssertEqual(p.sheetColor.hex, 0x19191C)
        XCTAssertEqual(p.codeColor.hex, 0x0E0E10)
        XCTAssertEqual(p.terminalColor.hex, 0x0B0B0D)
        XCTAssertEqual(p.textColor.hex, 0xD8D8DC)
        XCTAssertEqual(p.text2Color.hex, 0x9C9CA3)
        XCTAssertEqual(p.text3Color.hex, 0x83838A)
        XCTAssertEqual(p.terminalTextColor.hex, 0xB4B4BA)
        XCTAssertEqual(p.linkColor.hex, 0xEDEDED)
        XCTAssertEqual(p.greenColor.hex, 0x4CB782)
        XCTAssertEqual(p.redColor.hex, 0xE5636A)
        XCTAssertEqual(p.amberColor.hex, 0xE9A23B)
        XCTAssertEqual(p.diffAddBgColor.hex, 0x141D1A)
        XCTAssertEqual(p.diffRemoveBgColor.hex, 0x211618)
        XCTAssertEqual(p.numericStops.map(\.hex), [0x3A3A3F, 0x6E6E75, 0x9C9CA3, 0xD8D8DC])
    }

    // MARK: - Curated Palette WCAG AA Contrast Matrix (All 12 Built-in Palettes + Increased Contrast)

    func testAllBuiltInPalettesClearWCAGAAEverywhere() {
        XCTAssertEqual(AppTheme.builtIn.count, 6)
        for theme in AppTheme.builtIn {
            XCTAssertTrue(theme.supportsBoth, "\(theme.name) must ship both Light and Dark palettes")
            for polarity in ThemePolarity.allCases {
                let p = theme.resolvedPalette(preferring: polarity, increasedContrast: false)
                let surfaces: [(String, ThemeColor)] = [
                    ("window", p.windowColor), ("sidebar", p.sidebarColor),
                    ("pane", p.paneColor), ("raised", p.raisedColor),
                    ("sheet", p.sheetColor), ("code", p.codeColor),
                    ("diffAddBg", p.diffAddBgColor), ("diffRemoveBg", p.diffRemoveBgColor),
                ]
                for (name, bg) in surfaces {
                    XCTAssertGreaterThanOrEqual(
                        p.textColor.contrastRatio(against: bg), 11.0,
                        "\(theme.name) \(polarity) text on \(name)")
                    XCTAssertGreaterThanOrEqual(
                        p.text2Color.contrastRatio(against: bg), 6.0,
                        "\(theme.name) \(polarity) text2 on \(name)")
                    XCTAssertGreaterThanOrEqual(
                        p.text3Color.contrastRatio(against: bg), 4.50,
                        "\(theme.name) \(polarity) text3 on \(name)")
                }
                XCTAssertGreaterThanOrEqual(
                    p.onAccentColor.contrastRatio(against: p.accentColor), 7.0,
                    "\(theme.name) \(polarity) onAccent on accent")
                XCTAssertGreaterThanOrEqual(
                    p.terminalTextColor.contrastRatio(against: p.terminalColor), 9.0,
                    "\(theme.name) \(polarity) terminalText on terminal")
                XCTAssertGreaterThanOrEqual(
                    p.greenColor.contrastRatio(against: p.diffAddBgColor), 4.50,
                    "\(theme.name) \(polarity) green on diffAddBg")
                XCTAssertGreaterThanOrEqual(
                    p.redColor.contrastRatio(against: p.diffRemoveBgColor), 4.50,
                    "\(theme.name) \(polarity) red on diffRemoveBg")
                XCTAssertGreaterThanOrEqual(
                    p.amberColor.contrastRatio(against: p.windowColor), 4.50,
                    "\(theme.name) \(polarity) amber on window")
                XCTAssertGreaterThanOrEqual(
                    p.linkColor.contrastRatio(against: p.windowColor), 4.50,
                    "\(theme.name) \(polarity) link on window")

                // Light ANSI 16 palette must clear AA on terminal ground.
                XCTAssertEqual(p.ansi16.count, 16)
                if !p.isDark {
                    for (idx, ansi) in p.ansi16.enumerated() {
                        XCTAssertGreaterThanOrEqual(
                            ansi.contrastRatio(against: p.terminalColor), 4.50,
                            "\(theme.name) light ANSI[\(idx)] on terminal")
                    }
                }

                // Increased contrast must lift text3 to AAA (>= 7.0) on window.
                let hc = theme.resolvedPalette(preferring: polarity, increasedContrast: true)
                XCTAssertGreaterThanOrEqual(
                    hc.text3Color.contrastRatio(against: hc.windowColor), 7.0,
                    "\(theme.name) \(polarity) increasedContrast text3 on window")
            }
        }
    }

    // MARK: - Contrast Fix Math & Hex Parsing

    func testHexParsingAndContrastFixConvergenceOnMidGrey() {
        XCTAssertEqual(ThemeColor(hexString: "#111113")?.hex, 0x111113)
        XCTAssertEqual(ThemeColor(hexString: "abc")?.hex, 0xAABBCC)
        XCTAssertNil(ThemeColor(hexString: ""))
        XCTAssertNil(ThemeColor(hexString: "#GGG000"))
        XCTAssertNil(ThemeColor(hexString: "#11223344"))
        XCTAssertNil(ThemeColor(hexString: "#12345"))

        // Mid-grey trap: white on #808080 is only 3.95:1 (< 4.5). guaranteeContrast must converge >= 4.5!
        let midGrey = ThemeColor(0x808080)
        let (fgDark, bgDark) = ThemeColor.guaranteeContrast(
            foreground: midGrey, background: midGrey, minRatio: 4.6, preferDarkSurface: true)
        XCTAssertGreaterThanOrEqual(fgDark.contrastRatio(against: bgDark), 4.5)

        let (fgLight, bgLight) = ThemeColor.guaranteeContrast(
            foreground: midGrey, background: midGrey, minRatio: 4.6, preferDarkSurface: false)
        XCTAssertGreaterThanOrEqual(fgLight.contrastRatio(against: bgLight), 4.5)
    }

    // MARK: - Mode, System Switching, and Single-Polarity Custom Themes

    func testSystemModeFollowsOSAndDualSlotsWorkCleanly() {
        let (defaults, suite) = freshDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = AppearanceStore(defaults: defaults, systemIsDark: true)
        store.setMode(.system)
        store.selectTheme(id: "nordic")
        XCTAssertEqual(store.activePalette.windowColor.hex, ThemePalette.nordicDark.window.hex)
        XCTAssertNil(store.preferredColorScheme)

        store.systemIsDark = false
        XCTAssertEqual(store.activePalette.windowColor.hex, ThemePalette.nordicLight.window.hex)
        XCTAssertNil(store.preferredColorScheme)

        // Separate light and dark themes
        store.setSeparateLightDark(true)
        store.selectTheme(id: "paper", forSlot: .light)
        XCTAssertEqual(store.activePalette.windowColor.hex, ThemePalette.paperLight.window.hex)
        store.systemIsDark = true
        XCTAssertEqual(store.activePalette.windowColor.hex, ThemePalette.nordicDark.window.hex)
    }

    func testSelectingOppositePolarityCustomThemeNeverProducesDeadClick() {
        let (defaults, suite) = freshDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = AppearanceStore(defaults: defaults, systemIsDark: false)
        store.setMode(.dark)
        let lightCustom = AppTheme(id: "custom-light", name: "Warm Daylight", light: .paperLight, dark: nil)
        let saved = store.saveCustomTheme(lightCustom, select: true)
        XCTAssertNotNil(saved)
        XCTAssertEqual(store.preferences.mode, .light)
        XCTAssertEqual(store.activePalette.polarity, .light)
        XCTAssertEqual(store.activeTheme.id, "custom-light")
    }

    // MARK: - Persistence, Delete Active Fallback, Lossy Corruption Recovery & Isolation

    func testPersistenceRoundTripAndDeleteActiveFallback() {
        let (defaults, suite) = freshDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store1 = AppearanceStore(defaults: defaults, systemIsDark: true)
        let custom = AppTheme(id: "custom-1", name: "My Midnight", light: nil, dark: .midnightDark)
        store1.saveCustomTheme(custom, select: true)
        store1.updateTypography {
            $0.readingSize = 15.0
            $0.codeFont = .sfMono
            $0.codeSize = 14.0
            $0.terminalSize = 13.0
        }
        store1.setIncreaseContrast(true)

        // Reload in fresh store instance (simulates app restart)
        let store2 = AppearanceStore(defaults: defaults, systemIsDark: true)
        XCTAssertEqual(store2.activeTheme.id, "custom-1")
        XCTAssertEqual(store2.activeTypography.readingSize, 15.0)
        XCTAssertEqual(store2.activeTypography.codeFont, .sfMono)
        XCTAssertEqual(store2.activeTypography.codeSize, 14.0)
        XCTAssertEqual(store2.activeTypography.terminalSize, 13.0)
        XCTAssertTrue(store2.preferences.increaseContrast)

        // Delete active custom theme -> cleanly falls back to Default
        store2.deleteCustomTheme(id: "custom-1")
        XCTAssertEqual(store2.activeTheme.id, AppTheme.defaultID)
        XCTAssertTrue(store2.preferences.customThemes.isEmpty)

        // Persisted after deletion
        let store3 = AppearanceStore(defaults: defaults, systemIsDark: true)
        XCTAssertEqual(store3.activeTheme.id, AppTheme.defaultID)
    }

    func testCorruptJSONFallsBackGracefullyAndLossyArrayPreservesValidCustomThemes() {
        let (defaults, suite) = freshDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        // 1. Totally truncated JSON
        defaults.set(Data("{not valid".utf8), forKey: AppearanceStore.storageKey)
        let recovered = AppearanceStore(defaults: defaults, systemIsDark: true)
        XCTAssertEqual(recovered.preferences, .default)

        // 2. Partial corruption: one bad custom theme + one valid + built-in ID collision + out-of-range sizes
        let json = """
        {
          "schemaVersion": 1,
          "mode": "light",
          "darkThemeID": "deleted-uuid",
          "lightThemeID": "valid-custom",
          "typography": { "readingSize": 999, "codeSize": -5, "terminalSize": 25, "codeFont": "sf-mono" },
          "customThemes": [
            { "id": "default", "name": "Spoofed BuiltIn", "dark": { "window": "#000000" } },
            { "id": "corrupt-hex", "name": "Bad", "dark": { "window": "#ZZZZZZ" } },
            { "id": "empty-palettes", "name": "Empty" },
            { "id": "valid-custom", "name": "  Good\\nTheme  ", "light": { "window": "#F7F4EE", "sidebar": "#EFEAE1", "text": "#231F1B", "accent": "#823C19", "code": "#EFEAE0", "amber": "#8C5306", "green": "#1E6B40", "red": "#AE2D27" } }
          ]
        }
        """
        defaults.set(Data(json.utf8), forKey: AppearanceStore.storageKey)
        let store = AppearanceStore(defaults: defaults, systemIsDark: false)
        XCTAssertEqual(store.preferences.customThemes.count, 1)
        XCTAssertEqual(store.preferences.customThemes[0].id, "valid-custom")
        XCTAssertEqual(store.preferences.customThemes[0].name, "Good Theme")
        XCTAssertEqual(store.activeTheme.id, "valid-custom")
        XCTAssertEqual(store.activeTypography.readingSize, TypographyPreferences.readingSizeRange.upperBound)
        XCTAssertEqual(store.activeTypography.codeSize, TypographyPreferences.codeSizeRange.lowerBound)
        XCTAssertEqual(store.activeTypography.terminalSize, TypographyPreferences.terminalSizeRange.upperBound)

        // Switching to dark with dangling darkThemeID falls back cleanly to Default Dark
        store.setMode(.dark)
        XCTAssertEqual(store.activeTheme.id, AppTheme.defaultID)
    }

    func testColorOnlySwitchNeverIncrementsMetricsVersion() {
        let store = AppearanceStore(defaults: nil, systemIsDark: true)
        let initialVersion = store.metricsVersion

        store.selectTheme(id: "nordic")
        store.setMode(.light)
        store.setIncreaseContrast(true)
        XCTAssertEqual(store.metricsVersion, initialVersion)

        store.updateTypography { $0.codeSize = 14 }
        XCTAssertEqual(store.metricsVersion, initialVersion + 1)

        // No-op typography update does not bump metricsVersion
        store.updateTypography { $0.codeSize = 14 }
        XCTAssertEqual(store.metricsVersion, initialVersion + 1)
    }

    func testThrowawayIsolationDoesNotMutateUserDefaults() {
        let (defaults, suite) = freshDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let userStore = AppearanceStore(defaults: defaults, systemIsDark: true)
        userStore.selectTheme(id: "moss")
        userStore.setMode(.light)

        let throwaway = AppearanceStore(defaults: nil, systemIsDark: true)
        throwaway.configure(defaults: nil, override: .default)
        throwaway.selectTheme(id: "paper")

        let reloaded = AppearanceStore(defaults: defaults, systemIsDark: true)
        XCTAssertEqual(reloaded.preferences.mode, .light)
        XCTAssertEqual(reloaded.preferences.lightThemeID, "moss")
    }

    // MARK: - Phase VIII Adversarial Regression Tests

    func testContrastChecksCoverRaisedSecondaryAndMutedTextAndSurfaceFixConverges() {
        var dark = ThemePalette.defaultDark
        dark.raised = dark.text // 1.0:1 unreadable bubble
        dark.text2 = dark.window // 1.0:1 unreadable secondary
        dark.text3 = dark.window // 1.0:1 unreadable muted

        let failing = dark.contrastChecks(isDark: true).filter { !$0.passesAA }
        let roles = Set(failing.map { "\($0.foregroundRole)->\($0.backgroundRole)" })
        XCTAssertTrue(roles.contains("Primary text->Elevated surface"))
        XCTAssertTrue(roles.contains("Secondary text->Background"))
        XCTAssertTrue(roles.contains("Muted text->Background"))

        // Surface adjustment moves the surface toward dark pole while keeping text intact.
        let fixedSidebar = ThemeColor(0xD8D8DC).adjustedSurfaceForContrast(against: dark.text, minRatio: 4.6, preferDark: true)
        XCTAssertGreaterThanOrEqual(dark.text.contrastRatio(against: fixedSidebar), 4.5)
        XCTAssertLessThan(fixedSidebar.relativeLuminance, 0.25)

        let fixedLightSurface = ThemeColor(0x18181B).adjustedSurfaceForContrast(against: ThemePalette.defaultLight.text, minRatio: 4.6, preferDark: false)
        XCTAssertGreaterThanOrEqual(ThemePalette.defaultLight.text.contrastRatio(against: fixedLightSurface), 4.5)
        XCTAssertGreaterThan(fixedLightSurface.relativeLuminance, 0.20)
    }

    func testDuplicatedCustomThemeStripsHiddenMicroTokens() {
        let custom = AppTheme.nordic.duplicatedAsCustom(preferredPolarity: .dark, dualPolarity: true, name: "My Nordic")
        XCTAssertNil(custom.dark?.pane)
        XCTAssertNil(custom.dark?.link)
        XCTAssertNil(custom.dark?.diffAddBg)
        XCTAssertNil(custom.dark?.inputTop)
        XCTAssertNil(custom.dark?.numericStops)
        XCTAssertNil(custom.light?.pane)
        XCTAssertNil(custom.light?.numericStops)
        // Core colors preserved
        XCTAssertEqual(custom.dark?.window, ThemePalette.nordicDark.window)
        XCTAssertEqual(custom.light?.accent, ThemePalette.nordicLight.accent)
    }

    func testSystemSeparateSlotsGuardSinglePolarityAndSaveSlotRouting() {
        let store = AppearanceStore(defaults: nil, systemIsDark: true)
        store.setMode(.system)
        store.setSeparateLightDark(true)
        store.selectTheme(id: "nordic", forSlot: .dark)
        store.selectTheme(id: "paper", forSlot: .light)

        // Single-polarity dark theme cannot be assigned into the Light slot
        let darkOnly = AppTheme(id: "dark-only", name: "Dusk", light: nil, dark: .midnightDark)
        store.saveCustomTheme(darkOnly, select: false)
        store.selectTheme(id: "dark-only", forSlot: .light)
        XCTAssertEqual(store.preferences.lightThemeID, "paper")

        // Saving a Light custom theme into the Light slot while macOS is Dark preserves System mode & dark slot
        let lightCustom = AppTheme(id: "light-custom", name: "Warm Light", light: .paperLight, dark: nil)
        store.saveCustomTheme(lightCustom, select: true, forSlot: .light)
        XCTAssertEqual(store.preferences.mode, .system)
        XCTAssertEqual(store.preferences.darkThemeID, "nordic")
        XCTAssertEqual(store.preferences.lightThemeID, "light-custom")

        // Removing a variant from an active dual-polarity custom theme resets the orphaned slot to Default
        let dual = AppTheme(id: "dual-custom", name: "Dual", light: .mossLight, dark: .mossDark)
        store.saveCustomTheme(dual, select: false)
        store.selectTheme(id: "dual-custom", forSlot: .dark)
        store.selectTheme(id: "dual-custom", forSlot: .light)
        let darkOnlyEdited = AppTheme(id: "dual-custom", name: "Dual", light: nil, dark: .mossDark)
        store.saveCustomTheme(darkOnlyEdited, select: true, forSlot: .dark)
        XCTAssertEqual(store.preferences.darkThemeID, "dual-custom")
        XCTAssertEqual(store.preferences.lightThemeID, AppTheme.defaultID)

        // Disabling separateLightDark leaves zero hidden divergence
        store.setSeparateLightDark(false)
        XCTAssertEqual(store.preferences.darkThemeID, "dual-custom")
        XCTAssertEqual(store.preferences.lightThemeID, AppTheme.defaultID)
    }

    func testUniqueCopyNameHandlesMaxLengthNamesAndStepSync() {
        let store = AppearanceStore(defaults: nil, systemIsDark: true)
        let longName = String(repeating: "A", count: AppTheme.maxNameLength)
        let base = AppTheme(id: "long-1", name: longName, light: nil, dark: .defaultDark)
        store.saveCustomTheme(base, select: false)
        let copy1 = store.duplicateTheme(id: "long-1")
        let copy2 = store.duplicateTheme(id: "long-1")
        XCTAssertNotNil(copy1)
        XCTAssertNotNil(copy2)
        XCTAssertNotEqual(copy1?.name, copy2?.name)
        XCTAssertLessThanOrEqual(copy1?.name.count ?? 999, AppTheme.maxNameLength)
        XCTAssertLessThanOrEqual(copy2?.name.count ?? 999, AppTheme.maxNameLength)

        // Stepping larger past readingSize cap does not skew codeSize
        var typo = TypographyPreferences.default
        for _ in 0..<6 { typo.stepLarger() }
        let atMaxCode = typo.codeSize
        XCTAssertEqual(typo.readingSize, 16.5)
        XCTAssertEqual(atMaxCode, 14.0)
        for _ in 0..<2 { typo.stepSmaller() }
        XCTAssertEqual(typo.readingSize, 13.5)
        XCTAssertEqual(typo.codeSize, 12.0)
    }

    // MARK: - Start Screen Animation Tests

    func testCuratedThemesPairWithDistinctStartAnimationsAndDefaultRemainsNumeric() {
        XCTAssertEqual(AppTheme.defaultTheme.resolvedPalette(preferring: .dark).startAnimationStyle, .numeric)
        XCTAssertEqual(AppTheme.defaultTheme.resolvedPalette(preferring: .light).startAnimationStyle, .numeric)
        XCTAssertEqual(AppTheme.monochrome.resolvedPalette(preferring: .dark).startAnimationStyle, .dots)
        XCTAssertEqual(AppTheme.paper.resolvedPalette(preferring: .dark).startAnimationStyle, .contour)
        XCTAssertEqual(AppTheme.nordic.resolvedPalette(preferring: .dark).startAnimationStyle, .aurora)
        XCTAssertEqual(AppTheme.midnight.resolvedPalette(preferring: .dark).startAnimationStyle, .starfield)
        XCTAssertEqual(AppTheme.moss.resolvedPalette(preferring: .dark).startAnimationStyle, .rain)

        // All 6 curated families have unique start screen animation styles
        let styles = Set(AppTheme.builtIn.map { $0.resolvedPalette(preferring: .dark).startAnimationStyle })
        XCTAssertEqual(styles.count, 6)
    }

    func testStartFieldPatternsRespectCalmZoneHoverRipplesAndPersistence() throws {
        let size = CGSize(width: 900, height: 640)
        let box = CGRect(x: 250, y: 260, width: 400, height: 120)
        let cache = StartField.GridCache()
        let stillMoment = NumericField.moment(at: Date(timeIntervalSinceReferenceDate: 12), still: true, hover: nil, ripples: [])

        for style in [StartAnimationStyle.dots, .contour, .aurora, .starfield, .rain] {
            let elements = StartField.elements(style: style, size: size, clear: box, cache: cache, moment: stillMoment, speed: 1.0)
            XCTAssertFalse(elements.isEmpty, "\(style.rawValue) should generate elements outside calm zone")
            for el in elements {
                XCTAssertFalse(box.contains(el.point), "\(style.rawValue) drew inside calm box at \(el.point)")
                XCTAssertTrue((0...3).contains(el.stop))
                XCTAssertGreaterThan(el.opacity, 0)
            }
        }
        XCTAssertTrue(StartField.elements(style: .none, size: size, clear: box, cache: cache, moment: stillMoment).isEmpty)

        // Compact preview geometry generates visible marks/elements around the miniature composer box
        let previewSize = CGSize(width: 780, height: 270)
        let previewBox = CGRect(x: 200, y: 92, width: 380, height: 86)
        let numCache = NumericField.Cache()
        let compactMarks = NumericField.marks(size: previewSize, clear: previewBox, cache: numCache, moment: stillMoment, compact: true)
        XCTAssertGreaterThan(compactMarks.count, 100)
        for mark in compactMarks { XCTAssertFalse(previewBox.contains(mark.point)) }
        for style in [StartAnimationStyle.dots, .contour, .aurora, .starfield, .rain] {
            let previewEls = StartField.elements(style: style, size: previewSize, clear: previewBox, cache: cache, moment: stillMoment, compact: true)
            XCTAssertGreaterThan(previewEls.count, 40, "compact preview for \(style.rawValue) should draw visibly")
            for el in previewEls { XCTAssertFalse(previewBox.contains(el.point)) }
        }

        // Scaled ambient drift speeds must keep interactive click ripple timing on wall-clock time
        let clickPoint = CGPoint(x: 120, y: 120)
        let t0: TimeInterval = 500_000_000
        let ripples = NumericField.ring(at: clickPoint, time: t0, adding: [], clear: box, still: false)
        let calmBase = NumericField.moment(at: Date(timeIntervalSinceReferenceDate: t0 + 0.12), still: false, hover: nil, ripples: [])
        let calmRipple = NumericField.moment(at: Date(timeIntervalSinceReferenceDate: t0 + 0.12), still: false, hover: nil, ripples: ripples)
        let baseMarks = NumericField.marks(size: size, clear: box, cache: numCache, moment: calmBase, speed: 0.55)
        let rippledMarks = NumericField.marks(size: size, clear: box, cache: numCache, moment: calmRipple, speed: 0.55)
        XCTAssertNotEqual(baseMarks, rippledMarks, "Calm speed must still activate click ripples on NumericField")

        // Custom color ramp + intensity scaling + JSON persistence round-trip
        var customPal = ThemePalette.nordicDark.strippingDerivedMicroTokens()
        customPal.startAnimation = StartAnimationConfig(
            style: .starfield,
            motion: .lively,
            intensity: .vivid,
            color: ThemeColor(0xF59E0B)
        )
        let resolved = ResolvedPalette(palette: customPal, polarity: .dark)
        XCTAssertEqual(resolved.startAnimationStyle, .starfield)
        XCTAssertEqual(resolved.startAnimationMotion, .lively)
        XCTAssertEqual(resolved.startAnimationIntensity, .vivid)
        XCTAssertEqual(resolved.startAnimationColor, ThemeColor(0xF59E0B))
        XCTAssertEqual(resolved.numericStops.last, ThemeColor(0xF59E0B))
        XCTAssertGreaterThan(resolved.numericMaxAlpha, 0.62)

        let theme = AppTheme(id: "anim-custom", name: "Starry Amber", light: nil, dark: customPal)
        let encoded = try JSONEncoder().encode(theme)
        let decoded = try JSONDecoder().decode(AppTheme.self, from: encoded)
        XCTAssertEqual(decoded.dark?.startAnimation, customPal.startAnimation)

        // Unknown animation enum values fall back gracefully without corrupting theme
        let corruptAnimJSON = #"{"style":"unknown_future_fx","motion":"warp","intensity":"ultra"}"#
        let fallback = try JSONDecoder().decode(StartAnimationConfig.self, from: Data(corruptAnimJSON.utf8))
        XCTAssertEqual(fallback.style, .numeric)
        XCTAssertEqual(fallback.motion, .normal)
        XCTAssertEqual(fallback.intensity, .normal)
    }
}
