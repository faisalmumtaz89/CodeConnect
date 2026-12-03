import Foundation
import Observation
import OSLog
import SwiftUI

/// Persisted macOS appearance preferences.
/// Defaults to `.dark` + `"default"`: the app's dark look.
public struct AppearancePreferences: Codable, Hashable, Sendable {
    public static let currentSchemaVersion = 1
    public static let maxCustomThemes = 50

    public var schemaVersion: Int
    public var mode: AppearanceMode
    public var separateLightDark: Bool
    public var darkThemeID: String
    public var lightThemeID: String
    public var customThemes: [AppTheme]
    public var typography: TypographyPreferences
    public var increaseContrast: Bool
    /// The start screen's background: its own choice, not part of any theme.
    public var startScreen: StartAnimationConfig
    /// Interface size: one factor on every size in the window (type, icons, rows, spacing, radii), one of
    /// `interfaceScales`. Reading text, code and terminal sizes multiply on top of it.
    public var interfaceScale: Double

    /// The steps Settings offers, 80% to 125%.
    public static let interfaceScales: [Double] = [0.8, 0.9, 1.0, 1.1, 1.25]

    public init(
        schemaVersion: Int = currentSchemaVersion,
        mode: AppearanceMode = .dark,
        separateLightDark: Bool = false,
        darkThemeID: String = AppTheme.defaultID,
        lightThemeID: String = AppTheme.defaultID,
        customThemes: [AppTheme] = [],
        typography: TypographyPreferences = .default,
        increaseContrast: Bool = false,
        startScreen: StartAnimationConfig = .default,
        interfaceScale: Double = 1
    ) {
        self.schemaVersion = schemaVersion
        self.mode = mode
        self.separateLightDark = separateLightDark
        self.darkThemeID = darkThemeID
        self.lightThemeID = lightThemeID
        self.customThemes = customThemes
        self.typography = typography
        self.increaseContrast = increaseContrast
        self.startScreen = startScreen
        self.interfaceScale = Self.interfaceScales.contains(interfaceScale) ? interfaceScale : 1
    }

    public static let `default` = AppearancePreferences()

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, mode, separateLightDark, darkThemeID, lightThemeID
        case customThemes, typography, increaseContrast, startScreen, interfaceScale
    }

    /// Defensive, element-wise lossy decoding: one corrupted custom theme entry never wipes valid themes
    /// or other appearance preferences, and built-in ID collisions / empty palettes are rejected.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = (try? c.decodeIfPresent(Int.self, forKey: .schemaVersion)) ?? Self.currentSchemaVersion
        mode = (try? c.decodeIfPresent(AppearanceMode.self, forKey: .mode)) ?? .dark
        separateLightDark = (try? c.decodeIfPresent(Bool.self, forKey: .separateLightDark)) ?? false
        darkThemeID = (try? c.decodeIfPresent(String.self, forKey: .darkThemeID)) ?? AppTheme.defaultID
        lightThemeID = (try? c.decodeIfPresent(String.self, forKey: .lightThemeID)) ?? AppTheme.defaultID
        typography = (try? c.decodeIfPresent(TypographyPreferences.self, forKey: .typography)) ?? .default
        increaseContrast = (try? c.decodeIfPresent(Bool.self, forKey: .increaseContrast)) ?? false
        let scale = (try? c.decodeIfPresent(Double.self, forKey: .interfaceScale)) ?? 1
        interfaceScale = Self.interfaceScales.contains(scale) ? scale : 1
        if let saved = try? c.decodeIfPresent(StartAnimationConfig.self, forKey: .startScreen) {
            startScreen = saved
        } else {
            // Saved before the start screen was its own choice: a custom theme in use may have turned its background
            // off or kept it still. That choice carries over; every other background starts as Digits, Moving.
            let activeID = mode == .light ? lightThemeID : darkThemeID
            let legacy = ((try? c.decodeIfPresent([LegacyThemeStart].self, forKey: .customThemes)) ?? [])
                .first { $0.id == activeID }
            var carried = StartAnimationConfig.default
            if let old = mode == .light ? legacy?.light : legacy?.dark {
                if old.style == "none" { carried.style = .off }
                if old.motion == "still" { carried.motion = .still }
            }
            startScreen = carried
        }

        var decodedCustom: [AppTheme] = []
        let rawEntries = (try? c.decodeIfPresent([LossyAppTheme].self, forKey: .customThemes)) ?? []
        var seen = AppTheme.builtInIDs
        for wrapped in rawEntries where decodedCustom.count < Self.maxCustomThemes {
            guard let entry = wrapped.value,
                  !entry.id.isEmpty,
                  !seen.contains(entry.id),
                  entry.light != nil || entry.dark != nil
            else { continue }
            var cleaned = entry
            cleaned.name = AppTheme.sanitizedName(entry.name)
            if cleaned.name.isEmpty { cleaned.name = "Custom Theme" }
            seen.insert(cleaned.id)
            decodedCustom.append(cleaned)
        }
        customThemes = decodedCustom
    }

    /// A custom theme's start animation as 0.19.43 saved it, read only to carry an Off or Still choice over.
    private struct LegacyThemeStart: Decodable {
        struct Start: Decodable {
            let style: String?
            let motion: String?
        }
        private struct Side: Decodable {
            let startAnimation: Start?
        }
        let id: String?
        let dark: Start?
        let light: Start?

        private enum CodingKeys: String, CodingKey { case id, dark, light }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try? c.decodeIfPresent(String.self, forKey: .id)
            dark = (try? c.decodeIfPresent(Side.self, forKey: .dark))?.startAnimation
            light = (try? c.decodeIfPresent(Side.self, forKey: .light))?.startAnimation
        }
    }

    private struct LossyAppTheme: Decodable {
        let value: AppTheme?
        init(from decoder: Decoder) throws {
            self.value = try? AppTheme(from: decoder)
        }
    }
}

/// Single source of truth for macOS appearance state.
///
/// Split `@Observable` outputs (`activePalette` vs. `activeTypography` / `metricsVersion`) ensure
/// color-only theme switches never trigger `ConversationTable` typography re-measurement or
/// `ShellView` font reflow. Live custom theme editing stays local to the editor's draft buffer until Save.
@MainActor
@Observable
public final class AppearanceStore {
    public static let shared = AppearanceStore(defaults: nil)
    public static let storageKey = "codeconnect.mac.appearance"

    private static let logger = Logger(subsystem: "sh.codeconnect.mac", category: "Appearance")

    public private(set) var preferences: AppearancePreferences

    /// Live macOS system polarity (fed by AppKit `NSApp.effectiveAppearance` KVO).
    public var systemIsDark: Bool {
        didSet {
            if systemIsDark != oldValue { recomputePalette() }
        }
    }

    /// Live macOS Accessibility Increase Contrast state (fed by `NSWorkspace`).
    public var systemIncreasedContrast: Bool {
        didSet {
            if systemIncreasedContrast != oldValue { recomputePalette() }
        }
    }

    // Split observable outputs (stored so changes to unrelated fields of `preferences` do not trigger invalidations):
    public private(set) var activePalette: ResolvedPalette
    public private(set) var activeIsDark: Bool
    public private(set) var effectiveIncreasedContrast: Bool
    public private(set) var preferredColorScheme: ColorScheme?
    public private(set) var keepsAppAppearanceSystem: Bool
    public private(set) var activeTypography: TypographyPreferences
    /// `preferences.interfaceScale`, observed on its own so only sizes, not colors, follow it.
    public private(set) var interfaceScale: Double
    public private(set) var metricsVersion: UInt64 = 0

    @ObservationIgnored private var defaults: UserDefaults?

    public init(
        defaults: UserDefaults? = nil,
        initial: AppearancePreferences? = nil,
        systemIsDark: Bool = true,
        systemIncreasedContrast: Bool = false
    ) {
        self.defaults = defaults
        self.systemIsDark = systemIsDark
        self.systemIncreasedContrast = systemIncreasedContrast
        let loaded = initial ?? Self.load(from: defaults)
        self.preferences = loaded
        self.activeTypography = loaded.typography
        self.interfaceScale = loaded.interfaceScale
        let resolved = Self.resolve(
            preferences: loaded,
            systemIsDark: systemIsDark,
            systemIncreasedContrast: systemIncreasedContrast
        )
        self.activePalette = resolved
        self.activeIsDark = resolved.isDark
        self.effectiveIncreasedContrast = loaded.increaseContrast || systemIncreasedContrast
        self.preferredColorScheme = Self.computeColorScheme(
            mode: loaded.mode,
            palette: resolved,
            systemIsDark: systemIsDark
        )
        self.keepsAppAppearanceSystem = loaded.mode == .system
    }

    /// Configures persistence once at launch (after `RenderWindow.isolateTestLaunch()`).
    /// Passing `defaults: nil` isolates throwaway/render launches from user defaults in both directions.
    public func configure(
        defaults: UserDefaults?,
        override: AppearancePreferences? = nil,
        systemIsDark: Bool? = nil,
        systemIncreasedContrast: Bool? = nil
    ) {
        self.defaults = defaults
        if let systemIsDark { self.systemIsDark = systemIsDark }
        if let systemIncreasedContrast { self.systemIncreasedContrast = systemIncreasedContrast }
        let loaded = override ?? Self.load(from: defaults)
        self.preferences = loaded
        applyTypography(loaded.typography)
        applyInterfaceScale(loaded.interfaceScale)
        recomputePalette()
    }

    // MARK: Queries

    public var allThemes: [AppTheme] { AppTheme.builtIn + preferences.customThemes }

    public func theme(id: String) -> AppTheme? {
        allThemes.first { $0.id == id }
    }

    /// The target polarity requested by `mode` (and macOS when `.system`).
    public var desiredPolarity: ThemePolarity {
        switch preferences.mode {
        case .system: systemIsDark ? .dark : .light
        case .light: .light
        case .dark: .dark
        }
    }

    /// The active theme for `polarity` (falling back safely to Default if missing or polarity-incompatible).
    public func activeTheme(for polarity: ThemePolarity) -> AppTheme {
        let wantedID = polarity == .dark ? preferences.darkThemeID : preferences.lightThemeID
        if let found = theme(id: wantedID) {
            if found.hasPalette(for: polarity) || !preferences.separateLightDark {
                return found
            }
        }
        return .defaultTheme
    }

    /// Currently displayed theme on screen.
    public var activeTheme: AppTheme {
        activeTheme(for: desiredPolarity)
    }

    // MARK: Mutations

    public func setMode(_ mode: AppearanceMode) {
        guard preferences.mode != mode else { return }
        preferences.mode = mode
        recomputePalette()
        persist()
    }

    public func setSeparateLightDark(_ enabled: Bool) {
        guard preferences.separateLightDark != enabled else { return }
        preferences.separateLightDark = enabled
        if !enabled {
            let current = activeTheme
            if current.supportsBoth {
                preferences.darkThemeID = current.id
                preferences.lightThemeID = current.id
            } else if current.primaryPolarity == .dark {
                preferences.darkThemeID = current.id
                preferences.lightThemeID = AppTheme.defaultID
            } else {
                preferences.lightThemeID = current.id
                preferences.darkThemeID = AppTheme.defaultID
            }
        }
        recomputePalette()
        persist()
    }

    /// Selects `id` for `targetSlot` (or the current polarity if `nil`).
    /// A single-polarity theme always shows once chosen (the mode or slot follows it), and is never assigned to an
    /// incompatible slot when `separateLightDark` is active.
    public func selectTheme(id: String, forSlot targetSlot: ThemePolarity? = nil) {
        guard let chosen = theme(id: id) else { return }

        if let slot = targetSlot, preferences.mode == .system, preferences.separateLightDark {
            guard chosen.hasPalette(for: slot) else { return }
            if slot == .dark {
                preferences.darkThemeID = chosen.id
            } else {
                preferences.lightThemeID = chosen.id
            }
            recomputePalette()
            persist()
            return
        }

        if chosen.supportsBoth {
            if preferences.separateLightDark {
                if desiredPolarity == .dark {
                    preferences.darkThemeID = chosen.id
                } else {
                    preferences.lightThemeID = chosen.id
                }
            } else {
                preferences.darkThemeID = chosen.id
                preferences.lightThemeID = chosen.id
            }
        } else {
            let polarity = chosen.primaryPolarity
            if polarity == .dark {
                preferences.darkThemeID = chosen.id
            } else {
                preferences.lightThemeID = chosen.id
            }
            switch preferences.mode {
            case .dark where polarity == .light:
                preferences.mode = .light
            case .light where polarity == .dark:
                preferences.mode = .dark
            case .system:
                // If macOS is currently the opposite polarity, switch mode so the chosen theme appears immediately
                // without silently mutating `separateLightDark`.
                if (systemIsDark ? ThemePolarity.dark : .light) != polarity {
                    preferences.mode = polarity == .dark ? .dark : .light
                } else {
                    preferences.separateLightDark = true
                }
            default:
                break
            }
        }
        recomputePalette()
        persist()
    }

    public func resetActiveThemeToDefault(forSlot slot: ThemePolarity? = nil) {
        if let slot, preferences.separateLightDark {
            if slot == .dark {
                preferences.darkThemeID = AppTheme.defaultID
            } else {
                preferences.lightThemeID = AppTheme.defaultID
            }
            if preferences.darkThemeID == AppTheme.defaultID && preferences.lightThemeID == AppTheme.defaultID {
                preferences.separateLightDark = false
            }
        } else {
            preferences.darkThemeID = AppTheme.defaultID
            preferences.lightThemeID = AppTheme.defaultID
            preferences.separateLightDark = false
        }
        recomputePalette()
        persist()
    }

    public func setIncreaseContrast(_ enabled: Bool) {
        guard preferences.increaseContrast != enabled else { return }
        preferences.increaseContrast = enabled
        recomputePalette()
        persist()
    }

    public func setStartScreen(_ startScreen: StartAnimationConfig) {
        guard preferences.startScreen != startScreen else { return }
        preferences.startScreen = startScreen
        persist()
    }

    public func setInterfaceScale(_ scale: Double) {
        guard AppearancePreferences.interfaceScales.contains(scale), preferences.interfaceScale != scale else { return }
        preferences.interfaceScale = scale
        applyInterfaceScale(scale)
        persist()
    }

    public func updateTypography(_ mutate: (inout TypographyPreferences) -> Void) {
        var next = preferences.typography
        mutate(&next)
        // Re-clamp defensively via init.
        let clamped = TypographyPreferences(
            readingSize: next.readingSize,
            codeFont: next.codeFont,
            codeSize: next.codeSize,
            terminalSize: next.terminalSize
        )
        guard clamped != preferences.typography else { return }
        preferences.typography = clamped
        applyTypography(clamped)
        persist()
    }

    /// Saves a new or edited custom theme, rejecting built-in ID collisions and empty palettes.
    /// Clears any orphaned slot reference if a previously dual-polarity theme had one variant removed.
    @discardableResult
    public func saveCustomTheme(_ incoming: AppTheme, select: Bool = true, forSlot targetSlot: ThemePolarity? = nil) -> AppTheme? {
        guard incoming.light != nil || incoming.dark != nil else { return nil }
        var theme = incoming
        if theme.id.isEmpty || AppTheme.builtInIDs.contains(theme.id) {
            theme.id = UUID().uuidString
        }
        theme.name = AppTheme.sanitizedName(theme.name)
        if theme.name.isEmpty { theme.name = "Custom Theme" }

        if let index = preferences.customThemes.firstIndex(where: { $0.id == theme.id }) {
            preferences.customThemes[index] = theme
            if theme.dark == nil && preferences.darkThemeID == theme.id {
                preferences.darkThemeID = AppTheme.defaultID
            }
            if theme.light == nil && preferences.lightThemeID == theme.id {
                preferences.lightThemeID = AppTheme.defaultID
            }
        } else {
            guard preferences.customThemes.count < AppearancePreferences.maxCustomThemes else { return nil }
            preferences.customThemes.append(theme)
        }

        if select {
            let effectiveSlot = targetSlot.flatMap { theme.hasPalette(for: $0) ? $0 : nil }
            selectTheme(id: theme.id, forSlot: effectiveSlot)
        } else {
            recomputePalette()
            persist()
        }
        return theme
    }

    public func renameCustomTheme(id: String, to newName: String) {
        let cleaned = AppTheme.sanitizedName(newName)
        guard !cleaned.isEmpty,
              let index = preferences.customThemes.firstIndex(where: { $0.id == id })
        else { return }
        preferences.customThemes[index].name = cleaned
        persist()
    }

    @discardableResult
    public func duplicateTheme(id: String) -> AppTheme? {
        guard let source = theme(id: id),
              preferences.customThemes.count < AppearancePreferences.maxCustomThemes
        else { return nil }
        let baseName = uniqueCopyName(basedOn: source.name)
        let copy = AppTheme(
            id: UUID().uuidString,
            name: baseName,
            light: source.light?.strippingDerivedMicroTokens(),
            dark: source.dark?.strippingDerivedMicroTokens()
        )
        preferences.customThemes.append(copy)
        persist()
        return copy
    }

    public func deleteCustomTheme(id: String) {
        guard !AppTheme.builtInIDs.contains(id) else { return }
        preferences.customThemes.removeAll { $0.id == id }
        if preferences.darkThemeID == id { preferences.darkThemeID = AppTheme.defaultID }
        if preferences.lightThemeID == id { preferences.lightThemeID = AppTheme.defaultID }
        if preferences.darkThemeID == AppTheme.defaultID && preferences.lightThemeID == AppTheme.defaultID {
            preferences.separateLightDark = false
        }
        recomputePalette()
        persist()
    }

    // MARK: Internals

    private func uniqueCopyName(basedOn name: String) -> String {
        let existing = Set(allThemes.map(\.name))
        func withSuffix(_ suffix: String) -> String {
            let maxPrefix = max(1, AppTheme.maxNameLength - suffix.count)
            let trimmed = String(AppTheme.sanitizedName(name).prefix(maxPrefix))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return AppTheme.sanitizedName("\(trimmed.isEmpty ? "Custom Theme" : trimmed)\(suffix)")
        }
        let first = withSuffix(" Copy")
        if !existing.contains(first) { return first }
        for n in 2...99 {
            let candidate = withSuffix(" Copy \(n)")
            if !existing.contains(candidate) { return candidate }
        }
        return first
    }

    private func applyTypography(_ next: TypographyPreferences) {
        guard next != activeTypography else { return }
        activeTypography = next
        metricsVersion &+= 1
    }

    private func applyInterfaceScale(_ next: Double) {
        guard next != interfaceScale else { return }
        interfaceScale = next
        metricsVersion &+= 1
    }

    private func recomputePalette() {
        let next = Self.resolve(
            preferences: preferences,
            systemIsDark: systemIsDark,
            systemIncreasedContrast: systemIncreasedContrast
        )
        if next != activePalette {
            activePalette = next
        }
        if activeIsDark != next.isDark {
            activeIsDark = next.isDark
        }
        let nextContrast = preferences.increaseContrast || systemIncreasedContrast
        if effectiveIncreasedContrast != nextContrast {
            effectiveIncreasedContrast = nextContrast
        }
        let nextScheme = Self.computeColorScheme(
            mode: preferences.mode,
            palette: next,
            systemIsDark: systemIsDark
        )
        if preferredColorScheme != nextScheme {
            preferredColorScheme = nextScheme
        }
        let nextKeepsSystem = preferences.mode == .system
        if keepsAppAppearanceSystem != nextKeepsSystem {
            keepsAppAppearanceSystem = nextKeepsSystem
        }
    }

    private static func computeColorScheme(
        mode: AppearanceMode,
        palette: ResolvedPalette,
        systemIsDark: Bool
    ) -> ColorScheme? {
        if mode == .system, palette.polarity == (systemIsDark ? .dark : .light) {
            return nil
        }
        return palette.isDark ? .dark : .light
    }

    private static func resolve(
        preferences: AppearancePreferences,
        systemIsDark: Bool,
        systemIncreasedContrast: Bool
    ) -> ResolvedPalette {
        let desired: ThemePolarity = switch preferences.mode {
        case .system: systemIsDark ? .dark : .light
        case .light: .light
        case .dark: .dark
        }
        let wantedID = desired == .dark ? preferences.darkThemeID : preferences.lightThemeID
        let all = AppTheme.builtIn + preferences.customThemes
        let chosen = all.first(where: { $0.id == wantedID }) ?? .defaultTheme
        let contrast = preferences.increaseContrast || systemIncreasedContrast
        return chosen.resolvedPalette(preferring: desired, increasedContrast: contrast)
    }

    private static func load(from defaults: UserDefaults?) -> AppearancePreferences {
        guard let defaults, let data = defaults.data(forKey: storageKey) else {
            return .default
        }
        do {
            return try JSONDecoder().decode(AppearancePreferences.self, from: data)
        } catch {
            logger.error("Failed to decode appearance preferences, falling back to defaults: \(error.localizedDescription)")
            return .default
        }
    }

    private func persist() {
        guard let defaults else { return }
        do {
            let data = try JSONEncoder().encode(preferences)
            defaults.set(data, forKey: Self.storageKey)
        } catch {
            Self.logger.error("Failed to encode appearance preferences: \(error.localizedDescription)")
        }
    }
}
