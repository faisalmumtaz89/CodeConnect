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

    func testDefaultDarkPaletteAndReadingSize() {
        let store = AppearanceStore(defaults: nil, systemIsDark: false) // Even on macOS Light Mode!
        XCTAssertEqual(store.preferences.mode, .dark)
        XCTAssertEqual(store.activeTheme.id, AppTheme.defaultID)
        XCTAssertTrue(store.activePalette.isDark)
        XCTAssertTrue(store.activePalette.isLegacyDefaultDark)

        let p = store.activePalette
        XCTAssertEqual(p.windowColor.hex, 0x111113)
        XCTAssertEqual(p.sidebarColor.hex, 0x09090A)
        XCTAssertEqual(p.paneColor.hex, 0x151517)
        XCTAssertEqual(p.raisedColor.hex, 0x1C1C1F)
        XCTAssertEqual(p.sheetColor.hex, 0x19191C)
        XCTAssertEqual(p.codeColor.hex, 0x0E0E10)
        XCTAssertEqual(p.terminalColor.hex, 0x0B0B0D)
        XCTAssertEqual(p.textColor.hex, 0xD8D8DC)
        XCTAssertEqual(p.text2Color.hex, 0x9C9CA3)
        XCTAssertEqual(p.text3Color.hex, 0x83838A)
        XCTAssertEqual(p.terminalTextColor.hex, 0xB4B4BA)
        XCTAssertEqual(p.accentColor.hex, 0xEDEDED)
        XCTAssertEqual(p.onAccentColor.hex, 0x000000)
        XCTAssertEqual(p.hairline, ThemeColor(0xFFFFFF).color(opacity: 0.07))
        XCTAssertEqual(p.controlBorder, ThemeColor(0xFFFFFF).color(opacity: 0.08))
        XCTAssertEqual(p.fileBadgeFill, ThemeColor(0x2E2E33).color)
        XCTAssertEqual(p.usageTrack, ThemeColor(0xFFFFFF).color(opacity: 0.10))
        XCTAssertEqual(p.usageFill, p.text2)
        XCTAssertEqual(p.prominentFill, p.accent)
        XCTAssertEqual(store.activeTypography.readingSize, 13)
        XCTAssertEqual(p.linkColor.hex, 0xEDEDED)
        XCTAssertEqual(p.greenColor.hex, 0x4CB782)
        XCTAssertEqual(p.redColor.hex, 0xE5636A)
        XCTAssertEqual(p.amberColor.hex, 0xE9A23B)
        XCTAssertEqual(p.diffAddTextColor.hex, 0x8FD4B0)
        XCTAssertEqual(p.diffRemoveTextColor.hex, 0xEBA3A7)
        XCTAssertEqual(p.diffAddBgColor.hex, 0x091610)
        XCTAssertEqual(p.diffRemoveBgColor.hex, 0x1B0C0D)
        XCTAssertEqual(p.numericStops.last?.hex, 0xD8D8DC)
    }

    func testSavedDefaultReadingStepFollowsDefaultWithoutResettingCodeSize() throws {
        let saved = Data(#"{"readingSize":13.5,"codeSize":14}"#.utf8)
        let typography = try JSONDecoder().decode(TypographyPreferences.self, from: saved)
        XCTAssertEqual(typography.readingSize, 13)
        XCTAssertEqual(typography.codeSize, 14)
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

    /// Interface size: 100% by default, one of the five steps or nothing, kept on this Mac, and a change re-measures.
    func testInterfaceSizeIsAStepKeptOnThisMac() throws {
        let (defaults, suite) = freshDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = AppearanceStore(defaults: defaults, systemIsDark: true)
        XCTAssertEqual(store.interfaceScale, 1)
        let before = store.metricsVersion
        store.setInterfaceScale(1.25)
        XCTAssertEqual(store.interfaceScale, 1.25)
        XCTAssertGreaterThan(store.metricsVersion, before)
        store.setInterfaceScale(1.5)
        XCTAssertEqual(store.interfaceScale, 1.25, "only the five steps are taken")
        XCTAssertEqual(AppearanceStore(defaults: defaults, systemIsDark: true).interfaceScale, 1.25)

        let odd = try JSONDecoder().decode(AppearancePreferences.self, from: Data(#"{"interfaceScale":3}"#.utf8))
        XCTAssertEqual(odd.interfaceScale, 1)
        let none = try JSONDecoder().decode(AppearancePreferences.self, from: Data("{}".utf8))
        XCTAssertEqual(none.interfaceScale, 1)
    }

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

    // MARK: - Contrast fixes, copies and slots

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
        XCTAssertNil(custom.light?.pane)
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
        XCTAssertEqual(typo.readingSize, TypographyPreferences.defaultReadingSize)
        XCTAssertEqual(typo.codeSize, 12.0)
    }

    // MARK: - Start Screen

    func testStartScreenIsTheAppsOwnChoiceAndNoThemesPart() throws {
        XCTAssertEqual(AppearancePreferences.default.startScreen, StartAnimationConfig(style: .digits, motion: .moving, intensity: .medium))

        // A theme saved before 0.19.44 carried its own background; it still decodes, and the field is ignored.
        let oldTheme = ##"{"id":"old","name":"Old","dark":{"window":"#111113","startAnimation":{"style":"rain","motion":"lively"},"numericStops":["#000001","#000002","#000003","#000004"]}}"##
        let decoded = try JSONDecoder().decode(AppTheme.self, from: Data(oldTheme.utf8))
        XCTAssertEqual(decoded.id, "old")
        XCTAssertNotNil(decoded.dark)

        var prefs = AppearancePreferences.default
        prefs.startScreen = StartAnimationConfig(style: .glow, motion: .still, intensity: .strong)
        let roundTrip = try JSONDecoder().decode(AppearancePreferences.self, from: JSONEncoder().encode(prefs))
        XCTAssertEqual(roundTrip.startScreen, prefs.startScreen)

        // Saved before the start screen was its own choice: the custom theme in use had its background off and still.
        let upgraded = ##"{"mode":"dark","darkThemeID":"mine","customThemes":[{"id":"mine","name":"Mine","dark":{"window":"#111113","startAnimation":{"style":"none","motion":"still"}}}]}"##
        let carried = try JSONDecoder().decode(AppearancePreferences.self, from: Data(upgraded.utf8))
        XCTAssertEqual(carried.startScreen, StartAnimationConfig(style: .off, motion: .still, intensity: .medium))
        // Any other old background starts as the default.
        let other = ##"{"mode":"dark","darkThemeID":"mine","customThemes":[{"id":"mine","name":"Mine","dark":{"window":"#111113","startAnimation":{"style":"rain","motion":"lively"}}}]}"##
        XCTAssertEqual(try JSONDecoder().decode(AppearancePreferences.self, from: Data(other.utf8)).startScreen, .default)

        // Values this version doesn't know (today's retired styles among them) fall back to the default.
        let retired = #"{"style":"aurora","motion":"calm","intensity":"vivid"}"#
        XCTAssertEqual(try JSONDecoder().decode(StartAnimationConfig.self, from: Data(retired.utf8)), .default)
    }

    func testStartScreenGreysAreEachThemesTextOverItsWindow() {
        for theme in AppTheme.builtIn {
            for polarity in [ThemePolarity.light, .dark] {
                let p = theme.resolvedPalette(preferring: polarity)
                XCTAssertEqual(
                    p.numericStops,
                    [0.22, 0.46, 0.72].map { p.windowColor.mixed(with: p.textColor, amount: $0) } + [p.textColor],
                    "\(theme.name) \(polarity.label)")
            }
        }
    }

    func testStrengthScalesTheGreyAroundMedium() {
        XCTAssertEqual(StartAnimationIntensity.medium.alphaMultiplier, 1)
        XCTAssertLessThan(StartAnimationIntensity.subtle.alphaMultiplier, 1)
        XCTAssertGreaterThan(StartAnimationIntensity.strong.alphaMultiplier, 1)
    }

    func testDotsAndLinesStayCalmAroundTheBoxAndGlowHasTwoLights() {
        let size = CGSize(width: 900, height: 640)
        let box = CGRect(x: 250, y: 260, width: 400, height: 120)
        let cache = StartField.GridCache()
        let still = NumericField.moment(at: Date(timeIntervalSinceReferenceDate: 12), still: true, hover: nil, ripples: [])

        for style in [StartAnimationStyle.dots, .lines] {
            let elements = StartField.elements(style: style, size: size, clear: box, cache: cache, moment: still)
            XCTAssertFalse(elements.isEmpty, "\(style.rawValue) draws outside the calm zone")
            for el in elements {
                XCTAssertFalse(box.contains(el.point), "\(style.rawValue) drew inside the box at \(el.point)")
                XCTAssertTrue((0...3).contains(el.stop))
                XCTAssertGreaterThan(el.opacity, 0)
            }
            let preview = StartField.elements(
                style: style, size: CGSize(width: 200, height: 126), clear: CGRect(x: 70, y: 52, width: 60, height: 22),
                cache: StartField.GridCache(), moment: still, compact: true)
            XCTAssertGreaterThan(preview.count, 40, "\(style.rawValue)'s preview draws visibly")
        }
        for style in [StartAnimationStyle.digits, .glow, .off] {
            XCTAssertTrue(StartField.elements(style: style, size: size, clear: box, cache: cache, moment: still).isEmpty)
        }

        let lights = StartField.lights(moment: still)
        XCTAssertEqual(lights.count, 2)
        for light in lights {
            XCTAssertTrue((0...1).contains(light.center.x) && (0...1).contains(light.center.y))
            XCTAssertGreaterThan(light.opacity, 0)
        }
    }
}
