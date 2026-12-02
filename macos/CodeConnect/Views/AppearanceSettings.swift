import AppKit
import CodeConnectKit
import SwiftUI

/// Which surface `AppearancePreviewStage` and `ThemePreviewCard` showcase.
enum AppearancePreviewMode: String, CaseIterable, Equatable, Identifiable {
    case workspace
    case startScreen

    var id: String { rawValue }

    var label: String {
        switch self {
        case .workspace: "Workspace"
        case .startScreen: "Start screen"
        }
    }

    var symbol: String {
        switch self {
        case .workspace: "rectangle.split.3x1"
        case .startScreen: "sparkles"
        }
    }
}

/// Settings › Appearance: live preview stage (Workspace | Start screen), appearance mode
/// (`System | Light | Dark`), curated 2×3 dual-polarity theme gallery, custom theme management,
/// reading/code/terminal typography controls, and high-contrast toggle.
struct AppearanceSettings: View {
    @Binding var editorActive: Bool
    @Binding var pendingNavigation: SettingsNavigationTarget?
    let onNavigate: (SettingsNavigationTarget) -> Void

    @Environment(AppearanceStore.self) private var store
    @State private var fonts = MonospaceFonts.shared
    /// Which polarity slot is being browsed when `mode == .system && separateLightDark`.
    @State private var inspectedSlot: ThemePolarity?
    /// Whether previews showcase the 3-zone Workspace or the animated Start Screen ground.
    @State private var previewMode: AppearancePreviewMode = .workspace
    /// Active in-place Theme Editor session (replaces overview cleanly while keeping SettingsList live).
    @State private var editorSession: ThemeEditorSession?
    /// Custom theme currently being renamed via `Confirmation.Field`.
    @State private var renaming: AppTheme?
    @State private var renameText = ""
    /// Custom theme pending deletion via `Confirmation`.
    @State private var deleting: AppTheme?
    /// Whether the monospace font dropdown popover is open.
    @State private var fontMenuOpen = false

    private var atCustomThemeCap: Bool {
        store.preferences.customThemes.count >= AppearancePreferences.maxCustomThemes
    }

    private var isBrowsingSeparateSlots: Bool {
        store.preferences.mode == .system && store.preferences.separateLightDark
    }

    /// The polarity currently previewed on the Appearance page (live polarity, or inspected slot in System mode).
    private var previewPolarity: ThemePolarity {
        if isBrowsingSeparateSlots, let inspectedSlot {
            return inspectedSlot
        }
        return store.desiredPolarity
    }

    private var previewTheme: AppTheme {
        store.activeTheme(for: previewPolarity)
    }

    private var previewPalette: ResolvedPalette {
        previewTheme.resolvedPalette(
            preferring: previewPolarity,
            increasedContrast: store.effectiveIncreasedContrast
        )
    }

    var body: some View {
        Group {
            if let session = editorSession {
                ThemeEditor(
                    session: session,
                    pendingNavigation: $pendingNavigation,
                    onClose: {
                        editorSession = nil
                        editorActive = false
                    },
                    onSave: { saved in
                        let targetSlot: ThemePolarity? = isBrowsingSeparateSlots ? previewPolarity : nil
                        guard store.saveCustomTheme(saved, select: true, forSlot: targetSlot) != nil else { return }
                        editorSession = nil
                        editorActive = false
                    },
                    onNavigate: { target in
                        editorSession = nil
                        editorActive = false
                        onNavigate(target)
                    }
                )
                .id(session.id)
            } else {
                ScrollView {
                    overview
                        .frame(maxWidth: 640, alignment: .leading)
                        .padding(.horizontal, 32)
                        .padding(.top, 60)
                        .padding(.bottom, 32)
                        .frame(maxWidth: .infinity)
                }
            }
        }
        .onAppear {
            fonts.loadIfNeeded()
            editorActive = editorSession != nil
            #if DEBUG
                if RenderWindow.opensStartPreview {
                    previewMode = .startScreen
                }
                if RenderWindow.opensThemeEditor, editorSession == nil {
                    openCustomizer(for: store.activeTheme)
                }
            #endif
        }
        .onChange(of: editorSession != nil) { _, open in
            editorActive = open
        }
        .onDisappear {
            editorActive = false
            pendingNavigation = nil
        }
        .onChange(of: store.preferences.mode) { _, mode in
            if mode != .system { inspectedSlot = nil }
        }
        .onChange(of: store.preferences.separateLightDark) { _, separate in
            if !separate { inspectedSlot = nil }
        }
        .confirmation($renaming) { theme in
            Confirmation(
                title: "Rename “\(theme.name.displaySafe)”",
                message: "Give this custom theme a new name.",
                answers: [
                    .init(title: "Cancel", kind: .cancel, id: "settings.appearance.rename.cancel"),
                    .init(title: "Rename", kind: .plain, id: "settings.appearance.rename.confirm") {
                        store.renameCustomTheme(id: theme.id, to: renameText)
                    },
                ],
                field: .init(placeholder: "Theme name", text: $renameText)
            )
        }
        .confirmation($deleting) { theme in
            let isActive = store.preferences.darkThemeID == theme.id || store.preferences.lightThemeID == theme.id
            let note = isActive
                ? "This theme is currently active. CodeConnect will switch back to Default."
                : "This custom theme will be permanently removed."
            return Confirmation(
                title: "Delete “\(theme.name.displaySafe)”?",
                message: note,
                answers: [
                    .init(title: "Cancel", kind: .cancel, id: "settings.appearance.delete.cancel"),
                    .init(title: "Delete", kind: .destructive, id: "settings.appearance.delete.confirm") {
                        store.deleteCustomTheme(id: theme.id)
                    },
                ]
            )
        }
    }

    // MARK: - Overview Page

    private var overview: some View {
        VStack(alignment: .leading, spacing: 24) {
            HStack(alignment: .center, spacing: 10) {
                Text("Appearance")
                    .font(Theme.ui(15, .semibold))
                    .foregroundStyle(Theme.text)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if let badge = previewBadgeText {
                    Text(badge)
                        .font(Theme.ui(11.5, .medium))
                        .foregroundStyle(Theme.text2)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(Theme.boxFill, in: Capsule())
                        .overlay(Capsule().strokeBorder(Theme.hairline))
                        .accessibilityIdentifier("settings.appearance.previewSlotBadge")
                }
                PreviewModePicker(mode: $previewMode, idPrefix: "settings.appearance.previewMode")
            }

            AppearancePreviewStage(
                palette: previewPalette,
                typography: store.activeTypography,
                themeName: previewTheme.name,
                mode: previewMode
            )

            modeGroup

            themeGallerySection

            typographyGroup

            contrastGroup

            if store.hasNonDefaultSettings {
                HStack {
                    ActionButton(
                        title: "Restore Default Appearance",
                        key: nil,
                        prominent: false,
                        id: "settings.appearance.restoreDefaults"
                    ) {
                        applyInstant { store.restoreDefaultsPreservingCustomThemes() }
                        inspectedSlot = nil
                    }
                    Spacer()
                    Text("Custom themes are kept.")
                        .font(Theme.ui(11.5))
                        .foregroundStyle(Theme.text3)
                }
            }
        }
    }

    private var previewBadgeText: String? {
        guard store.preferences.mode == .system,
              store.preferences.separateLightDark,
              let inspectedSlot,
              inspectedSlot != store.desiredPolarity
        else { return nil }
        return "Showing the \(inspectedSlot.label.lowercased()) theme"
    }

    // MARK: - Mode Group

    private var modeGroup: some View {
        SettingsGroup(title: "Mode") {
            SettingsRow(
                title: "Color mode",
                line: modeSubtitle
            ) {
                SegmentedTrack(
                    options: AppearanceMode.allCases,
                    chosen: store.preferences.mode,
                    fill: Theme.window,
                    id: { "settings.appearance.mode.\($0.rawValue)" },
                    choose: { mode in
                        applyInstant { store.setMode(mode) }
                    }
                ) { mode, chosen in
                    HStack(spacing: 5) {
                        Image(systemName: Self.modeSymbol(mode))
                            .font(.system(size: 10.5))
                            .accessibilityHidden(true)
                        Text(mode.label)
                            .font(Theme.ui(12, chosen ? .medium : .regular))
                    }
                    .foregroundStyle(chosen ? Theme.text : Theme.text3)
                    .padding(.horizontal, 10)
                    .frame(height: 24)
                }
                .fixedSize()
            }

            if store.preferences.mode == .system {
                SettingsRow(
                    title: "Separate light and dark themes",
                    line: "Choose a different color theme for macOS light and dark appearance."
                ) {
                    ThemeSwitch(
                        label: "Separate light and dark themes",
                        id: "settings.appearance.separateLightDark",
                        isOn: Binding(
                            get: { store.preferences.separateLightDark },
                            set: { enabled in
                                applyInstant { store.setSeparateLightDark(enabled) }
                                if enabled { inspectedSlot = store.desiredPolarity }
                            }
                        )
                    )
                }
            }
        }
    }

    private var modeSubtitle: String {
        if store.preferences.mode == .system {
            let live = store.systemIsDark ? "Dark" : "Light"
            return "Matches macOS (currently \(live))."
        }
        return "Follow macOS, or stay in light or dark."
    }

    private static func modeSymbol(_ mode: AppearanceMode) -> String {
        switch mode {
        case .system: "circle.lefthalf.filled"
        case .light: "sun.max"
        case .dark: "moon"
        }
    }

    // MARK: - Theme Gallery

    private var themeGallerySection: some View {
        let activeID = previewTheme.id
        let activeIsCustom = !previewTheme.isBuiltIn
        let columns = [
            GridItem(.flexible(), spacing: 12),
            GridItem(.flexible(), spacing: 12),
            GridItem(.flexible(), spacing: 12),
        ]

        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text("Theme")
                    .font(Theme.ui(12, .semibold))
                    .foregroundStyle(Theme.text3)
                    .padding(.leading, 4)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if activeID != AppTheme.defaultID {
                    Button {
                        applyInstant {
                            store.resetActiveThemeToDefault(
                                forSlot: store.preferences.separateLightDark ? previewPolarity : nil
                            )
                        }
                    } label: {
                        Text("Reset to Default")
                    }
                    .buttonStyle(.hover(bare: true, flush: .trailing, id: "settings.appearance.resetTheme"))
                    .font(Theme.ui(11.5))
                    .foregroundStyle(Theme.text3)
                    .accessibilityIdentifier("settings.appearance.resetTheme")
                }
                if !store.preferences.customThemes.isEmpty {
                    let canOpenCustomize = activeIsCustom || !atCustomThemeCap
                    Button(activeIsCustom ? "Edit…" : "Customize…") {
                        if activeIsCustom {
                            openEditorForExisting(previewTheme)
                        } else {
                            openCustomizer(for: previewTheme)
                        }
                    }
                    .buttonStyle(.hover(bare: true, flush: .trailing, id: "settings.appearance.customize"))
                    .font(Theme.ui(11.5, .medium))
                    .foregroundStyle(Theme.text2)
                    .disabled(!canOpenCustomize)
                    .help(canOpenCustomize ? "" : "Maximum of \(AppearancePreferences.maxCustomThemes) custom themes reached.")
                    .accessibilityIdentifier("settings.appearance.customize")
                }
            }

            if isBrowsingSeparateSlots {
                polaritySlotSwitcher
            }

            LazyVGrid(columns: columns, spacing: 12) {
                ForEach(AppTheme.builtIn) { theme in
                    let p = theme.resolvedPalette(
                        preferring: previewPolarity,
                        increasedContrast: store.effectiveIncreasedContrast
                    )
                    ThemePreviewCard(
                        spec: ThemeCardSpec(
                            id: theme.id,
                            name: theme.name,
                            isBuiltIn: true,
                            supportsBoth: true,
                            primaryPolarity: theme.primaryPolarity,
                            selected: activeID == theme.id,
                            compatible: true,
                            canCreateCopy: !atCustomThemeCap,
                            previewMode: previewMode,
                            palette: p
                        ),
                        onSelect: { selectCard(theme) },
                        onCustomize: { openCustomizer(for: theme) },
                        onDuplicate: { _ = store.duplicateTheme(id: theme.id) },
                        onRename: nil,
                        onDelete: nil
                    )
                }
            }

            if store.preferences.customThemes.isEmpty {
                HStack(spacing: 10) {
                    ActionButton(
                        title: "New Custom Theme…",
                        key: nil,
                        prominent: false,
                        id: "settings.appearance.newCustom"
                    ) {
                        openCustomizer(for: previewTheme)
                    }
                    Text("Start from \(previewTheme.name) without modifying the original.")
                        .font(Theme.ui(11.5))
                        .foregroundStyle(Theme.text3)
                }
                .padding(.top, 2)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Custom")
                        .font(Theme.ui(12, .semibold))
                        .foregroundStyle(Theme.text3)
                        .padding(.leading, 4)
                        .padding(.top, 6)
                        .accessibilityAddTraits(.isHeader)

                    LazyVGrid(columns: columns, spacing: 12) {
                        ForEach(store.preferences.customThemes) { theme in
                            let compatible = !isBrowsingSeparateSlots || theme.hasPalette(for: previewPolarity)
                            let p = theme.resolvedPalette(
                                preferring: previewPolarity,
                                increasedContrast: store.effectiveIncreasedContrast
                            )
                            ThemePreviewCard(
                                spec: ThemeCardSpec(
                                    id: theme.id,
                                    name: theme.name,
                                    isBuiltIn: false,
                                    supportsBoth: theme.supportsBoth,
                                    primaryPolarity: theme.primaryPolarity,
                                    selected: activeID == theme.id,
                                    compatible: compatible,
                                    canCreateCopy: !atCustomThemeCap,
                                    previewMode: previewMode,
                                    palette: p
                                ),
                                onSelect: { selectCard(theme) },
                                onCustomize: { openEditorForExisting(theme) },
                                onDuplicate: { _ = store.duplicateTheme(id: theme.id) },
                                onRename: {
                                    renameText = theme.name
                                    renaming = theme
                                },
                                onDelete: { deleting = theme }
                            )
                        }

                        if !atCustomThemeCap {
                            newThemeTile
                        }
                    }
                }
            }
        }
    }

    private var polaritySlotSwitcher: some View {
        let lightName = store.activeTheme(for: .light).name.displaySafe
        let darkName = store.activeTheme(for: .dark).name.displaySafe
        return SegmentedTrack(
            options: [ThemePolarity.light, .dark],
            chosen: previewPolarity,
            fill: Theme.boxFill,
            id: { "settings.appearance.slot.\($0.rawValue)" },
            choose: { slot in inspectedSlot = slot }
        ) { slot, chosen in
            HStack(spacing: 6) {
                Image(systemName: slot == .light ? "sun.max" : "moon")
                    .font(.system(size: 10.5))
                    .accessibilityHidden(true)
                Text("\(slot.label) · \(slot == .light ? lightName : darkName)")
                    .font(Theme.ui(12, chosen ? .medium : .regular))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 180, alignment: .leading)
            }
            .foregroundStyle(chosen ? Theme.text : Theme.text3)
            .padding(.horizontal, 12)
            .frame(height: 26)
        }
        .fixedSize()
    }

    private var newThemeTile: some View {
        Button { openCustomizer(for: previewTheme) } label: {
            VStack(spacing: 6) {
                Image(systemName: "plus")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(Theme.text3)
                    .accessibilityHidden(true)
                Text("New Theme")
                    .font(Theme.ui(12, .medium))
                    .foregroundStyle(Theme.text2)
            }
            .frame(maxWidth: .infinity)
            .frame(height: ThemePreviewCard.cardHeight)
            .background(Theme.boxFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Theme.hairline, style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.hover(radius: 10, over: true, id: "settings.appearance.newThemeTile"))
        .accessibilityLabel("New Custom Theme")
        .accessibilityIdentifier("settings.appearance.newThemeTile")
    }

    // MARK: - Typography Group

    private var typographyGroup: some View {
        let typo = store.activeTypography
        return SettingsGroup(title: "Typography") {
            SettingsRow(
                title: "Reading text",
                line: "Conversation prose, lists, and tables. ⌘+ and ⌘− also scale code; ⌘0 resets."
            ) {
                SegmentedTrack(
                    options: TypographyPreferences.readingSizeSteps,
                    chosen: Self.closestReadingStep(typo.readingSize),
                    fill: Theme.window,
                    id: { "settings.appearance.reading.\(Self.readingStepID($0))" },
                    choose: { size in
                        store.updateTypography { $0.readingSize = size }
                    }
                ) { size, chosen in
                    Text(Self.readingStepLabel(size))
                        .font(Theme.ui(12, chosen ? .medium : .regular))
                        .foregroundStyle(chosen ? Theme.text : Theme.text3)
                        .padding(.horizontal, 9)
                        .frame(height: 24)
                }
                .fixedSize()
            }

            SettingsRow(
                title: "Code font",
                line: codeFontSubtitle(typo.codeFont)
            ) {
                codeFontPicker(current: typo.codeFont)
            }

            SettingsRow(
                title: "Code size",
                line: "Code blocks, inline code, diffs, and commands."
            ) {
                sizeStepper(
                    value: typo.codeSize,
                    range: TypographyPreferences.codeSizeRange,
                    step: 1.0,
                    idPrefix: "settings.appearance.codeSize",
                    label: "Code size"
                ) { next in
                    store.updateTypography { $0.codeSize = next }
                }
            }

            SettingsRow(
                title: "Terminal size",
                line: "Embedded shell panel at the foot of a session."
            ) {
                sizeStepper(
                    value: typo.terminalSize,
                    range: TypographyPreferences.terminalSizeRange,
                    step: 0.5,
                    idPrefix: "settings.appearance.terminalSize",
                    label: "Terminal size"
                ) { next in
                    store.updateTypography { $0.terminalSize = next }
                }
            }
        }
    }

    private func codeFontSubtitle(_ font: CodeFont) -> String {
        if case .custom(let family) = font, !Theme.isCustomMonoInstalled(family) {
            return "“\(family)” is not installed — using Menlo."
        }
        return "Monospace face for code blocks, diffs, and terminal."
    }

    private func codeFontPicker(current: CodeFont) -> some View {
        Button {
            fonts.loadIfNeeded()
            fontMenuOpen.toggle()
        } label: {
            HStack(spacing: 8) {
                Text(current.displayName)
                    .font(Theme.mono(12, family: current))
                    .foregroundStyle(Theme.text)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(Theme.text3)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 10)
            .frame(height: 26)
            .background(fontMenuOpen ? Theme.buttonFillActive : Theme.buttonFill, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.buttonBorder))
            .contentShape(Rectangle())
        }
        .buttonStyle(.hover(radius: 6, id: "settings.appearance.codeFont"))
        .accessibilityLabel("Code font, \(current.displayName)")
        .accessibilityValue(fontMenuOpen ? "open" : "closed")
        .accessibilityIdentifier("settings.appearance.codeFont")
        .popover(isPresented: $fontMenuOpen, arrowEdge: .bottom) {
            ThemeRoot(content: codeFontMenu(current: current))
                .environment(AppearanceStore.shared)
                .preferredColorScheme(AppearanceStore.shared.preferredColorScheme)
                .presentationBackground(Theme.sheet)
        }
    }

    private func codeFontMenu(current: CodeFont) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(fonts.entries) { entry in
                    let isChosen = entry.font == current
                    let rowID = "settings.appearance.codeFont.\(entry.id)"
                    Button {
                        store.updateTypography { $0.codeFont = entry.font }
                        fontMenuOpen = false
                    } label: {
                        MenuRow(chosen: isChosen) {
                            Text(entry.displayName)
                                .font(Theme.mono(12, family: entry.font))
                                .foregroundStyle(Theme.text)
                                .lineLimit(1)
                        } trailing: {
                            if entry.font == .menlo {
                                Text("Default")
                                    .font(Theme.ui(11))
                                    .foregroundStyle(Theme.text3)
                            }
                        }
                    }
                    .buttonStyle(.menuRow(id: rowID))
                    .accessibilityIdentifier(rowID)
                    .accessibilityAddTraits(isChosen ? .isSelected : [])
                }
            }
            .padding(MenuMetrics.inset)
        }
        .frame(width: 224)
        .frame(maxHeight: 260)
        .background(Theme.sheet)
    }

    private func sizeStepper(
        value: Double,
        range: ClosedRange<Double>,
        step: Double,
        idPrefix: String,
        label: String,
        update: @escaping (Double) -> Void
    ) -> some View {
        let canDec = value > range.lowerBound + 0.01
        let canInc = value < range.upperBound - 0.01
        let formatted = value.truncatingRemainder(dividingBy: 1) == 0
            ? "\(Int(value)) pt"
            : String(format: "%.1f pt", value)
        return HStack(spacing: 4) {
            Button {
                update(max(range.lowerBound, value - step))
            } label: {
                Image(systemName: "minus")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Theme.text)
                    .frame(width: 24, height: 24)
                    .background(Theme.buttonFill, in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.buttonBorder))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.hover(radius: 6, id: "\(idPrefix).decrease"))
            .disabled(!canDec)
            .accessibilityLabel("Decrease \(label)")
            .accessibilityIdentifier("\(idPrefix).decrease")

            Text(formatted)
                .font(Theme.mono(12).monospacedDigit())
                .foregroundStyle(Theme.text)
                .lineLimit(1)
                .frame(width: 62, alignment: .center)
                .accessibilityIdentifier("\(idPrefix).value")

            Button {
                update(min(range.upperBound, value + step))
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Theme.text)
                    .frame(width: 24, height: 24)
                    .background(Theme.buttonFill, in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.buttonBorder))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.hover(radius: 6, id: "\(idPrefix).increase"))
            .disabled(!canInc)
            .accessibilityLabel("Increase \(label)")
            .accessibilityIdentifier("\(idPrefix).increase")
        }
    }

    // MARK: - Contrast Group

    private var contrastGroup: some View {
        let systemOn = store.systemIncreasedContrast
        return SettingsGroup(title: "Contrast") {
            SettingsRow(
                title: "Increase contrast",
                line: systemOn
                    ? "On in macOS Accessibility. Borders, secondary text, and selection outlines are reinforced."
                    : "Sharper borders, higher text contrast, and clearer selection outlines."
            ) {
                ThemeSwitch(
                    label: "Increase contrast",
                    id: "settings.appearance.increaseContrast",
                    isOn: Binding(
                        get: { store.effectiveIncreasedContrast },
                        set: { enabled in
                            applyInstant { store.setIncreaseContrast(enabled) }
                        }
                    )
                )
                .disabled(systemOn)
            }
        }
    }

    // MARK: - Actions

    private func selectCard(_ theme: AppTheme) {
        if isBrowsingSeparateSlots && !theme.hasPalette(for: previewPolarity) { return }
        applyInstant {
            let slot: ThemePolarity? = isBrowsingSeparateSlots ? previewPolarity : nil
            store.selectTheme(id: theme.id, forSlot: slot)
        }
    }

    private func openCustomizer(for base: AppTheme) {
        guard !atCustomThemeCap else { return }
        let copy = base.duplicatedAsCustom(
            preferredPolarity: previewPolarity,
            dualPolarity: false,
            name: "\(base.name) Custom"
        )
        editorSession = ThemeEditorSession(
            initial: copy,
            basePaletteLight: (base.light ?? .defaultLight).strippingDerivedMicroTokens(),
            basePaletteDark: (base.dark ?? .defaultDark).strippingDerivedMicroTokens(),
            editingPolarity: copy.primaryPolarity,
            isNew: true
        )
    }

    private func openEditorForExisting(_ theme: AppTheme) {
        let polarity = theme.resolvedPolarity(preferring: previewPolarity)
        editorSession = ThemeEditorSession(
            initial: theme,
            basePaletteLight: theme.light ?? .defaultLight,
            basePaletteDark: theme.dark ?? .defaultDark,
            editingPolarity: polarity,
            isNew: false
        )
    }

    private func applyInstant(_ work: () -> Void) {
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) { work() }
    }

    private static func closestReadingStep(_ size: Double) -> Double {
        TypographyPreferences.readingSizeSteps.min { abs($0 - size) < abs($1 - size) } ?? 13.5
    }

    private static func readingStepLabel(_ size: Double) -> String {
        switch size {
        case ..<13.0: "Small"
        case 13.0..<14.2: "Default"
        case 14.2..<15.8: "Large"
        default: "Larger"
        }
    }

    private static func readingStepID(_ size: Double) -> String {
        readingStepLabel(size).lowercased()
    }
}

/// Compact `Workspace | Start screen` preview mode toggle shared by Appearance overview and ThemeEditor.
struct PreviewModePicker: View {
    @Binding var mode: AppearancePreviewMode
    let idPrefix: String

    var body: some View {
        SegmentedTrack(
            options: AppearancePreviewMode.allCases,
            chosen: mode,
            fill: Theme.boxFill,
            id: { "\(idPrefix).\($0.rawValue)" },
            choose: { mode = $0 }
        ) { option, chosen in
            HStack(spacing: 4.5) {
                Image(systemName: option.symbol)
                    .font(.system(size: 9.5))
                    .accessibilityHidden(true)
                Text(option.label)
                    .font(Theme.ui(11.5, chosen ? .medium : .regular))
            }
            .foregroundStyle(chosen ? Theme.text : Theme.text3)
            .padding(.horizontal, 8)
            .frame(height: 22)
        }
        .fixedSize()
    }
}

// MARK: - Live Preview Stage (640 × 176 pt, Workspace & Live Start Screen Animation)

/// Honest miniature slice of CodeConnect: either the 3-zone Workspace (Sidebar | Conversation + Code + Input |
/// Diff + Terminal) or the animated Start Screen (Sidebar | Live `NumericGround` + Start Prompt Box).
/// Driven purely by the passed `ResolvedPalette` and `TypographyPreferences` so the Theme Editor can
/// drive it live from a local draft without touching global state.
struct AppearancePreviewStage: View {
    let palette: ResolvedPalette
    let typography: TypographyPreferences
    let themeName: String
    var mode: AppearancePreviewMode = .workspace

    var body: some View {
        let p = palette
        let proseSize = max(9.5, CGFloat(typography.readingSize) * 0.78)
        let codeSize = max(8.5, CGFloat(typography.codeSize) * 0.80)
        let termSize = max(8.0, CGFloat(typography.terminalSize) * 0.78)

        HStack(spacing: 0) {
            // Zone 1: Mini Sidebar (140 pt)
            miniSidebar(p: p)

            Rectangle().fill(p.hairline).frame(width: 1)

            if mode == .startScreen {
                miniStartScreen(p: p)
            } else {
                miniWorkspace(p: p, proseSize: proseSize, codeSize: codeSize, termSize: termSize)
            }
        }
        .frame(height: 176)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Theme.cardBorder)
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            mode == .startScreen
                ? "Start screen preview of \(themeName) with \(p.startAnimationStyle.label) animation in \(palette.polarity.label) mode"
                : "Workspace preview of \(themeName) in \(palette.polarity.label) mode"
        )
        .accessibilityIdentifier("settings.appearance.preview")
    }

    private func miniStartScreen(p: ResolvedPalette) -> some View {
        let styleCaption = p.startAnimationStyle == .none
            ? "No animation"
            : "\(p.startAnimationStyle.label) · \(p.startAnimationMotion.label)"
        return GeometryReader { geo in
            let inset: CGFloat = 5
            let panelW = max(120, geo.size.width - inset * 2)
            let panelH = max(80, geo.size.height - inset * 2)
            let boxW = min(236, max(168, panelW * 0.49))
            let boxH: CGFloat = 54
            let clearRect = CGRect(
                x: (panelW - boxW) * 0.5,
                y: (panelH - boxH) * 0.5,
                width: boxW,
                height: boxH
            )

            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(p.window)

                NumericGround(clear: clearRect, previewPalette: p, scale: 0.62)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                // Centered miniature StartForm composer box
                VStack(alignment: .leading, spacing: 8) {
                    Text("What do you want to work on?")
                        .font(Theme.ui(10.5))
                        .foregroundStyle(p.text3)
                        .lineLimit(1)
                    HStack(spacing: 5) {
                        HStack(spacing: 3) {
                            Image(systemName: "desktopcomputer")
                                .font(.system(size: 7.5))
                                .foregroundStyle(p.text2)
                            Text("Mac Studio")
                                .font(Theme.ui(8.5, .medium))
                                .foregroundStyle(p.text2)
                        }
                        .padding(.horizontal, 5)
                        .frame(height: 16)
                        .background(p.selected, in: RoundedRectangle(cornerRadius: 4))

                        HStack(spacing: 3) {
                            Image(systemName: "folder")
                                .font(.system(size: 7.5))
                                .foregroundStyle(p.text2)
                            Text("codeconnect")
                                .font(Theme.ui(8.5, .medium))
                                .foregroundStyle(p.text2)
                        }
                        .padding(.horizontal, 5)
                        .frame(height: 16)
                        .background(p.buttonFill, in: RoundedRectangle(cornerRadius: 4))
                        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(p.hairline))

                        Spacer(minLength: 4)

                        Image(systemName: "arrow.up")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(p.onSubmit)
                            .frame(width: 17, height: 17)
                            .background(p.submitFill, in: RoundedRectangle(cornerRadius: 4.5))
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .frame(width: boxW, height: boxH)
                .background(
                    LinearGradient(colors: [p.inputTop, p.inputBottom], startPoint: .top, endPoint: .bottom),
                    in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                )
                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(p.inputBorder))

                // Quiet animation style caption in bottom-right corner
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        Text(styleCaption)
                            .font(Theme.ui(9.5, .medium))
                            .foregroundStyle(p.text2)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2.5)
                            .background(p.sheet.opacity(0.88), in: Capsule())
                            .overlay(Capsule().strokeBorder(p.hairline))
                            .padding(7)
                    }
                }
                .allowsHitTesting(false)
            }
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(p.hairline))
            .padding(inset)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(p.pane)
    }

    private func miniSidebar(p: ResolvedPalette) -> some View {
        VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 4) {
                    ForEach(0..<3, id: \.self) { _ in
                        Circle().fill(p.text3.opacity(0.35)).frame(width: 6, height: 6)
                    }
                    Spacer()
                }
                .padding(.horizontal, 10)
                .frame(height: 24)

                VStack(alignment: .leading, spacing: 2) {
                    Text("codeconnect")
                        .font(Theme.ui(9.5, .semibold))
                        .foregroundStyle(p.text3)
                        .padding(.horizontal, 6)
                        .padding(.bottom, 2)

                    // Active selected row
                    HStack(spacing: 5) {
                        ZStack {
                            Circle().strokeBorder(p.amber, lineWidth: 1.2)
                            Circle().fill(p.amber).frame(width: 3.5, height: 3.5)
                        }
                        .frame(width: 9, height: 9)
                        Text("fix/auth-token")
                            .font(Theme.ui(10.5, .medium))
                            .foregroundStyle(p.text)
                            .lineLimit(1)
                        Spacer(minLength: 2)
                        Text("1m")
                            .font(Theme.ui(9.5))
                            .foregroundStyle(p.text3)
                    }
                    .padding(.horizontal, 6)
                    .frame(height: 22)
                    .background(p.selected, in: RoundedRectangle(cornerRadius: 4.5))
                    .overlay(RoundedRectangle(cornerRadius: 4.5).strokeBorder(p.selectedBorder))

                    // Running row
                    HStack(spacing: 5) {
                        Circle().strokeBorder(p.text3.opacity(0.6), lineWidth: 1.2).frame(width: 9, height: 9)
                        Text("review-diff")
                            .font(Theme.ui(10.5))
                            .foregroundStyle(p.text2)
                            .lineLimit(1)
                        Spacer(minLength: 2)
                        Text("3m")
                            .font(Theme.ui(9.5))
                            .foregroundStyle(p.text3)
                    }
                    .padding(.horizontal, 6)
                    .frame(height: 22)

                    // Done row
                    HStack(spacing: 5) {
                        Circle().fill(p.text3).frame(width: 9, height: 9)
                        Text("docs-sync")
                            .font(Theme.ui(10.5))
                            .foregroundStyle(p.text2)
                            .lineLimit(1)
                        Spacer(minLength: 2)
                        Text("12m")
                            .font(Theme.ui(9.5))
                            .foregroundStyle(p.text3)
                    }
                    .padding(.horizontal, 6)
                    .frame(height: 22)
                }
                .padding(.horizontal, 6)

                Spacer(minLength: 0)

                Rectangle().fill(p.hairline).frame(height: 1)
                HStack {
                    Text(themeName.displaySafe)
                        .font(Theme.ui(9.5))
                        .foregroundStyle(p.text3)
                        .lineLimit(1)
                    Spacer()
                    Image(systemName: "gearshape.fill")
                        .font(.system(size: 9))
                        .foregroundStyle(p.text3)
                }
                .padding(.horizontal, 10)
                .frame(height: 22)
            }
            .frame(width: 140)
            .background(p.sidebar)
    }

    @ViewBuilder
    private func miniWorkspace(p: ResolvedPalette, proseSize: CGFloat, codeSize: CGFloat, termSize: CGFloat) -> some View {
            // Zone 2: Mini Conversation + InputBox (300 pt)
            VStack(alignment: .leading, spacing: 7) {
                // Header
                HStack(spacing: 6) {
                    Text("fix/auth-token")
                        .font(Theme.ui(10.5, .semibold))
                        .foregroundStyle(p.text)
                    Spacer()
                    HStack(spacing: 4) {
                        Text("+12").foregroundStyle(p.green)
                        Text("−3").foregroundStyle(p.red)
                    }
                    .font(Theme.mono(9, family: typography.codeFont))
                    .padding(.horizontal, 5)
                    .frame(height: 16)
                    .background(p.buttonFill, in: RoundedRectangle(cornerRadius: 4))
                    .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(p.buttonBorder))
                }
                .padding(.horizontal, 12)
                .frame(height: 26)
                .overlay(alignment: .bottom) { Rectangle().fill(p.hairline).frame(height: 1) }

                VStack(alignment: .leading, spacing: 6) {
                    // User prompt bubble
                    Text("Refresh expired tokens before retrying.")
                        .font(Theme.ui(proseSize))
                        .foregroundStyle(p.text)
                        .lineLimit(1)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(p.raised, in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(p.hairline))

                    // Agent prose with inline code and link
                    HStack(spacing: 4) {
                        Text("Updated")
                            .font(Theme.ui(proseSize))
                            .foregroundStyle(p.text)
                        Text("AuthClient.swift")
                            .font(Theme.mono(codeSize, family: typography.codeFont))
                            .foregroundStyle(p.text)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(p.codeGround, in: RoundedRectangle(cornerRadius: 3))
                        Text("see details")
                            .font(Theme.ui(proseSize))
                            .foregroundStyle(p.link)
                            .underline()
                    }
                    .lineLimit(1)

                    // Fenced CodeBlock
                    Text("let token = try await session.refresh()")
                        .font(Theme.mono(codeSize, family: typography.codeFont))
                        .foregroundStyle(p.text)
                        .lineLimit(1)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(p.code, in: RoundedRectangle(cornerRadius: 5))
                        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(p.hairline))

                    Spacer(minLength: 0)

                    // Mini InputBox + Actions
                    HStack(spacing: 6) {
                        Text("Reply to Claude…")
                            .font(Theme.ui(10))
                            .foregroundStyle(p.text3)
                        Spacer()
                        Text("Deny")
                            .font(Theme.ui(9.5, .medium))
                            .foregroundStyle(p.text)
                            .padding(.horizontal, 7)
                            .frame(height: 18)
                            .background(p.buttonFill, in: RoundedRectangle(cornerRadius: 4.5))
                            .overlay(RoundedRectangle(cornerRadius: 4.5).strokeBorder(p.buttonBorder))
                        Text("Allow")
                            .font(Theme.ui(9.5, .medium))
                            .foregroundStyle(p.onProminent)
                            .padding(.horizontal, 7)
                            .frame(height: 18)
                            .background(p.prominentFill, in: RoundedRectangle(cornerRadius: 4.5))
                        Image(systemName: "arrow.up")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(p.onSubmit)
                            .frame(width: 18, height: 18)
                            .background(p.submitFill, in: RoundedRectangle(cornerRadius: 5))
                    }
                    .padding(.horizontal, 8)
                    .frame(height: 28)
                    .background(
                        LinearGradient(colors: [p.inputTop, p.inputBottom], startPoint: .top, endPoint: .bottom),
                        in: RoundedRectangle(cornerRadius: 8)
                    )
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(p.inputBorder))
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 10)
            }
            .frame(maxWidth: .infinity)
            .background(p.window)

            Rectangle().fill(p.hairline).frame(width: 1)

            // Zone 3: Mini Diff + Embedded Terminal (198 pt)
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack {
                        Text("AuthClient.swift")
                            .font(Theme.mono(9.5, family: typography.codeFont))
                            .foregroundStyle(p.text2)
                            .lineLimit(1)
                        Spacer()
                        Text("+1 −1")
                            .font(Theme.mono(9, family: typography.codeFont))
                            .foregroundStyle(p.text3)
                    }
                    .padding(.horizontal, 8)
                    .frame(height: 22)
                    .overlay(alignment: .bottom) { Rectangle().fill(p.hairline).frame(height: 1) }

                    VStack(alignment: .leading, spacing: 1) {
                        previewDiffRow("14", " ", "func send() async {", color: p.text2, bg: .clear, size: codeSize)
                        previewDiffRow("15", "−", "  return token", color: p.red, bg: p.diffRemoveBg, size: codeSize)
                        previewDiffRow("15", "+", "  return refresh()", color: p.green, bg: p.diffAddBg, size: codeSize)
                        previewDiffRow("16", " ", "}", color: p.text2, bg: .clear, size: codeSize)
                    }
                    .padding(.vertical, 5)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(p.code)

                Rectangle().fill(p.hairline).frame(height: 1)

                // Terminal bar + output
                HStack(spacing: 4) {
                    Text("Terminal")
                        .font(Theme.ui(9.5, .medium))
                        .foregroundStyle(p.text)
                    Text("~/app")
                        .font(Theme.mono(8.5, family: typography.codeFont))
                        .foregroundStyle(p.text3)
                    Spacer()
                }
                .padding(.horizontal, 8)
                .frame(height: 20)
                .background(p.window)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text("$").foregroundStyle(p.ansi16[4].color)
                        Text("swift test").foregroundStyle(p.terminalText)
                    }
                    HStack(spacing: 4) {
                        Text("PASS").foregroundStyle(p.ansi16[2].color)
                        Text("9 tests in 0.04s").foregroundStyle(p.terminalText)
                    }
                }
                .font(Theme.mono(termSize, family: typography.codeFont))
                .lineLimit(1)
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(p.terminal)
            }
            .frame(width: 198)
    }

    private func previewDiffRow(
        _ num: String, _ mark: String, _ text: String, color: Color, bg: Color, size: CGFloat
    ) -> some View {
        HStack(spacing: 4) {
            Text(num).foregroundStyle(palette.text3).frame(width: 14, alignment: .trailing)
            Text(mark).foregroundStyle(color).frame(width: 7, alignment: .leading)
            Text(text).foregroundStyle(color).lineLimit(1)
        }
        .font(Theme.mono(size, family: typography.codeFont))
        .padding(.horizontal, 6)
        .padding(.vertical, 1)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(bg)
    }
}

// MARK: - Pure-Vector Theme Preview Card (205 × 136 pt, 0 shadows / 0 NSHostingView)

struct ThemeCardSpec: Equatable {
    let id: String
    let name: String
    let isBuiltIn: Bool
    let supportsBoth: Bool
    let primaryPolarity: ThemePolarity
    let selected: Bool
    let compatible: Bool
    let canCreateCopy: Bool
    let previewMode: AppearancePreviewMode
    let palette: ResolvedPalette
}

struct ThemePreviewCard: View {
    static let cardHeight: CGFloat = 136

    let spec: ThemeCardSpec
    let onSelect: () -> Void
    let onCustomize: () -> Void
    let onDuplicate: () -> Void
    let onRename: (() -> Void)?
    let onDelete: (() -> Void)?

    @Environment(RowMenu.self) private var rowMenu
    @State private var hovered = false
    @State private var moreFrame: CGRect = .zero

    private var cardID: String { "settings.appearance.theme.\(spec.id)" }
    private var moreID: String { "\(cardID).more" }
    private var menuOpen: Bool { rowMenu.shown?.owner == moreID }
    private var hasActions: Bool { !spec.isBuiltIn || spec.canCreateCopy || onRename != nil || onDelete != nil }
    private var showsMore: Bool {
        hasActions
            && (!spec.isBuiltIn || hovered || menuOpen || HoverButtonStyle.forced(moreID) || HoverButtonStyle.forced(cardID))
    }

    private var polarityDescription: String {
        if spec.supportsBoth { return "\(spec.palette.polarity.label) theme" }
        return "\(spec.primaryPolarity.label)-only theme"
    }

    var body: some View {
        let p = spec.palette
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        let borderColor = spec.selected ? Theme.accent : Theme.hairline

        Button(action: onSelect) {
            VStack(spacing: 0) {
                miniWindow(p)
                    .frame(height: 104)
                Rectangle().fill(Theme.hairline).frame(height: 1)
                footer(p)
                    .frame(height: 31)
            }
            .background(Theme.boxFill)
            .clipShape(shape)
            .overlay(shape.strokeBorder(borderColor, lineWidth: spec.selected ? 1.5 : 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.hover(radius: 10, over: true, choosable: !spec.selected, id: cardID))
        .disabled(!spec.compatible)
        .help(spec.compatible ? "" : "\(spec.primaryPolarity.label)-only theme — switch to the \(spec.primaryPolarity.label) slot to use it.")
        .accessibilityLabel("\(spec.name), \(polarityDescription)")
        .accessibilityValue(spec.isBuiltIn ? "" : "Custom")
        .accessibilityAddTraits(spec.selected ? .isSelected : [])
        .accessibilityIdentifier(cardID)
        .accessibilityActions {
            if !spec.isBuiltIn || spec.canCreateCopy {
                Button(spec.isBuiltIn ? "Customize as Copy" : "Edit") { onCustomize() }
                    .accessibilityIdentifier("\(cardID).editAction")
            }
            if spec.canCreateCopy {
                Button("Duplicate") { onDuplicate() }
                    .accessibilityIdentifier("\(cardID).duplicateAction")
            }
            if let onRename {
                Button("Rename") { onRename() }
                    .accessibilityIdentifier("\(cardID).renameAction")
            }
            if let onDelete {
                Button("Delete") { onDelete() }
                    .accessibilityIdentifier("\(cardID).deleteAction")
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if showsMore {
                moreButton
                    .opacity(
                        !spec.isBuiltIn && !hovered && !menuOpen
                            && !HoverButtonStyle.forced(moreID) && !HoverButtonStyle.forced(cardID) ? 0.55 : 1
                    )
                    .padding(.trailing, 5)
                    .padding(.bottom, 4.5)
            }
        }
        .onRightClick { point in
            showMenu(at: CGRect(origin: point, size: .zero))
        }
        .onHover { inside in
            hovered = inside
        }
    }

    private func miniWindow(_ p: ResolvedPalette) -> some View {
        HStack(spacing: 0) {
            // Miniature Sidebar (54 pt)
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 2.5) {
                    Circle().fill(p.text3.opacity(0.35)).frame(width: 3.5, height: 3.5)
                    Circle().fill(p.text3.opacity(0.35)).frame(width: 3.5, height: 3.5)
                    Circle().fill(p.text3.opacity(0.35)).frame(width: 3.5, height: 3.5)
                }
                .padding(.top, 7)
                .padding(.leading, 7)
                .padding(.bottom, 8)

                VStack(alignment: .leading, spacing: 2.5) {
                    // Selected + amber "Needs you" row
                    HStack(spacing: 4) {
                        ZStack {
                            Circle().strokeBorder(p.amber, lineWidth: 0.75)
                            Circle().fill(p.amber).frame(width: 2, height: 2)
                        }
                        .frame(width: 4.5, height: 4.5)
                        Capsule().fill(p.text).frame(width: 26, height: 2.5)
                    }
                    .padding(.horizontal, 4)
                    .frame(maxWidth: .infinity, minHeight: 11, alignment: .leading)
                    .background(p.selected, in: RoundedRectangle(cornerRadius: 3))

                    // Running row
                    HStack(spacing: 4) {
                        Circle().strokeBorder(p.text3.opacity(0.5), lineWidth: 0.75).frame(width: 4, height: 4)
                        Capsule().fill(p.text2).frame(width: 22, height: 2.5)
                    }
                    .padding(.horizontal, 4)
                    .frame(height: 10)

                    // Done row
                    HStack(spacing: 4) {
                        Circle().fill(p.text3).frame(width: 4, height: 4)
                        Capsule().fill(p.text2.opacity(0.8)).frame(width: 28, height: 2.5)
                    }
                    .padding(.horizontal, 4)
                    .frame(height: 10)

                    // Quiet row
                    HStack(spacing: 4) {
                        Circle().fill(p.text3.opacity(0.5)).frame(width: 4, height: 4)
                        Capsule().fill(p.text3).frame(width: 18, height: 2.5)
                    }
                    .padding(.horizontal, 4)
                    .frame(height: 10)
                }
                .padding(.horizontal, 4)

                Spacer(minLength: 0)

                Rectangle().fill(p.hairline).frame(height: 0.75)
                HStack {
                    Capsule().fill(p.text3.opacity(0.65)).frame(width: 18, height: 2)
                    Spacer()
                    Circle().fill(p.text2.opacity(0.65)).frame(width: 3.5, height: 3.5)
                }
                .padding(.horizontal, 6)
                .frame(height: 11)
            }
            .frame(width: 54)
            .background(p.sidebar)

            Rectangle().fill(p.hairline).frame(width: 1)

            if spec.previewMode == .startScreen {
                miniStartPane(p)
            } else {
                miniConversationPane(p)
            }
        }
        .accessibilityHidden(true)
    }

    /// A miniature Start Screen of each theme's background animation style, drawn from plain shapes (no `Canvas`).
    private func miniStartPane(_ p: ResolvedPalette) -> some View {
        let stops = p.numericStops.map(\.color)
        let alpha = min(0.95, p.numericMaxAlpha * 1.25)
        return ZStack {
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(p.window)

            miniStartPattern(style: p.startAnimationStyle, stops: stops, alpha: alpha)
                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))

            // Centered miniature Start prompt box sitting on calm ground
            VStack(alignment: .leading, spacing: 4) {
                Capsule().fill(p.text3.opacity(0.65)).frame(width: 48, height: 2)
                HStack(spacing: 3) {
                    RoundedRectangle(cornerRadius: 1.5).fill(p.selected).frame(width: 22, height: 6)
                    RoundedRectangle(cornerRadius: 1.5).fill(p.buttonFill).frame(width: 18, height: 6)
                    Spacer(minLength: 2)
                    RoundedRectangle(cornerRadius: 2)
                        .fill(p.submitFill)
                        .frame(width: 8, height: 8)
                        .overlay {
                            Image(systemName: "arrow.up")
                                .font(.system(size: 4, weight: .heavy))
                                .foregroundStyle(p.onSubmit)
                        }
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 5)
            .frame(width: 92, height: 26)
            .background(
                LinearGradient(colors: [p.inputTop, p.inputBottom], startPoint: .top, endPoint: .bottom),
                in: RoundedRectangle(cornerRadius: 5, style: .continuous)
            )
            .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(p.inputBorder, lineWidth: 0.6))
        }
        .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(p.hairline, lineWidth: 0.6))
        .padding(4)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(p.pane)
    }

    @ViewBuilder
    private func miniStartPattern(style: StartAnimationStyle, stops: [Color], alpha: Double) -> some View {
        let s1 = stops[min(1, stops.count - 1)].opacity(alpha * 0.72)
        let s2 = stops[min(2, stops.count - 1)].opacity(alpha * 0.90)
        let s3 = stops[min(3, stops.count - 1)].opacity(alpha)

        switch style {
        case .none:
            EmptyView()

        case .numeric:
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    Text("9 4 7 2 : . 0 3 8\n1 6 0 . 5 9 : 4 2")
                        .font(Theme.fixedMenlo(5.5).weight(.medium))
                        .foregroundStyle(s2)
                        .lineSpacing(1)
                    Spacer()
                    Text("4 8 1 : . 7 3\n2 0 9 5 . : 6")
                        .font(Theme.fixedMenlo(5.5).weight(.medium))
                        .foregroundStyle(s3)
                        .multilineTextAlignment(.trailing)
                        .lineSpacing(1)
                }
                Spacer()
                HStack(spacing: 0) {
                    Text(". : 3 8 4 1 7\n6 2 0 . 9 5 :")
                        .font(Theme.fixedMenlo(5.5).weight(.medium))
                        .foregroundStyle(s1)
                        .lineSpacing(1)
                    Spacer()
                    Text("7 1 5 . : 2 9 4\n0 3 8 6 : . 1 5")
                        .font(Theme.fixedMenlo(5.5).weight(.medium))
                        .foregroundStyle(s2)
                        .multilineTextAlignment(.trailing)
                        .lineSpacing(1)
                }
            }
            .padding(6)

        case .dots:
            VStack(spacing: 7) {
                ForEach(0..<8, id: \.self) { row in
                    HStack(spacing: 9) {
                        ForEach(0..<11, id: \.self) { col in
                            let inCenter = row >= 2 && row <= 5 && col >= 2 && col <= 8
                            let wave = (row + col * 2) % 4
                            let size: CGFloat = wave == 3 ? 3.2 : (wave == 2 ? 2.4 : 1.6)
                            Circle()
                                .fill(wave == 3 ? s3 : (wave == 2 ? s2 : s1))
                                .frame(width: size, height: size)
                                .opacity(inCenter ? 0 : 1)
                        }
                    }
                }
            }

        case .contour:
            VStack(spacing: 8) {
                ForEach(0..<7, id: \.self) { row in
                    HStack(spacing: 8) {
                        ForEach(0..<9, id: \.self) { col in
                            let inCenter = row >= 2 && row <= 4 && col >= 2 && col <= 6
                            let deg = Double((row * 17 + col * 23) % 70 - 35)
                            let bright = (row + col) % 3 == 0
                            Capsule()
                                .fill(bright ? s3 : s2)
                                .frame(width: bright ? 7.5 : 5.5, height: 1.2)
                                .rotationEffect(.degrees(deg))
                                .opacity(inCenter ? 0 : 1)
                        }
                    }
                }
            }

        case .aurora:
            VStack(spacing: 0) {
                HStack(alignment: .top, spacing: 5.5) {
                    ForEach(0..<16, id: \.self) { idx in
                        let h: CGFloat = CGFloat(8 + ((idx * 7 + 3) % 14))
                        let bright = idx % 3 == 1
                        Capsule()
                            .fill(bright ? s3 : s2)
                            .frame(width: 1.5, height: h)
                    }
                }
                Spacer()
                HStack(alignment: .bottom, spacing: 5.5) {
                    ForEach(0..<16, id: \.self) { idx in
                        let h: CGFloat = CGFloat(7 + ((idx * 11 + 5) % 13))
                        let bright = idx % 4 == 2
                        Capsule()
                            .fill(bright ? s3 : s1)
                            .frame(width: 1.5, height: h)
                    }
                }
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 5)

        case .starfield:
            GeometryReader { geo in
                let coords: [(CGFloat, CGFloat, CGFloat, Bool)] = [
                    (0.10, 0.14, 2.2, true), (0.24, 0.18, 1.5, false), (0.42, 0.12, 1.8, false),
                    (0.68, 0.15, 2.4, true), (0.86, 0.22, 1.6, false), (0.91, 0.44, 2.0, false),
                    (0.08, 0.48, 1.8, false), (0.12, 0.80, 2.2, true), (0.31, 0.86, 1.6, false),
                    (0.56, 0.88, 1.8, false), (0.78, 0.82, 2.4, true), (0.90, 0.74, 1.5, false),
                    (0.18, 0.28, 1.4, false), (0.82, 0.30, 1.5, false), (0.20, 0.74, 1.4, false),
                    (0.66, 0.80, 1.6, false),
                ]
                ZStack {
                    ForEach(0..<coords.count, id: \.self) { idx in
                        let pt = coords[idx]
                        let x = pt.0 * geo.size.width
                        let y = pt.1 * geo.size.height
                        Group {
                            if pt.3 {
                                ZStack {
                                    Capsule().fill(s3).frame(width: pt.2 * 2.8, height: 0.8)
                                    Capsule().fill(s3).frame(width: 0.8, height: pt.2 * 2.8)
                                    Circle().fill(s3).frame(width: pt.2, height: pt.2)
                                }
                            } else {
                                Circle().fill(idx % 2 == 0 ? s2 : s1).frame(width: pt.2, height: pt.2)
                            }
                        }
                        .position(x: x, y: y)
                    }
                }
            }

        case .rain:
            GeometryReader { geo in
                let streaks: [(CGFloat, CGFloat, CGFloat, Bool)] = [
                    (0.08, 0.18, 14, true), (0.16, 0.68, 12, false), (0.24, 0.20, 10, false),
                    (0.35, 0.14, 9, true), (0.50, 0.14, 11, false), (0.66, 0.16, 13, true),
                    (0.79, 0.22, 12, false), (0.89, 0.40, 16, true), (0.93, 0.76, 11, false),
                    (0.10, 0.78, 12, true), (0.28, 0.84, 10, false), (0.46, 0.86, 11, true),
                    (0.72, 0.82, 13, false), (0.84, 0.76, 14, true),
                ]
                ZStack {
                    ForEach(0..<streaks.count, id: \.self) { idx in
                        let st = streaks[idx]
                        VStack(spacing: 1) {
                            Capsule().fill(st.3 ? s2 : s1).frame(width: 1.2, height: st.2)
                            if st.3 {
                                Circle().fill(s3).frame(width: 2.2, height: 2.2)
                            }
                        }
                        .position(x: st.0 * geo.size.width, y: st.1 * geo.size.height)
                    }
                }
            }
        }
    }

    private func miniConversationPane(_ p: ResolvedPalette) -> some View {
            // Miniature Conversation + Diff + InputBox
            VStack(alignment: .leading, spacing: 0) {
                // Header band
                HStack(spacing: 4) {
                    VStack(alignment: .leading, spacing: 2) {
                        Capsule().fill(p.text).frame(width: 40, height: 2.5)
                        Capsule().fill(p.text3).frame(width: 26, height: 2)
                    }
                    Spacer()
                    HStack(spacing: 2.5) {
                        Capsule().fill(p.green).frame(width: 6, height: 2)
                        Capsule().fill(p.red).frame(width: 4.5, height: 2)
                    }
                    .padding(.horizontal, 3.5)
                    .frame(height: 9)
                    .background(p.selected, in: RoundedRectangle(cornerRadius: 2.5))
                }
                .padding(.horizontal, 8)
                .frame(height: 16)
                .overlay(alignment: .bottom) { Rectangle().fill(p.hairline).frame(height: 0.75) }

                VStack(alignment: .leading, spacing: 4.5) {
                    // User prompt bubble
                    HStack {
                        Capsule().fill(p.text.opacity(0.9)).frame(width: 58, height: 2.5)
                        Spacer()
                    }
                    .padding(.horizontal, 5)
                    .frame(height: 11)
                    .background(p.raised, in: RoundedRectangle(cornerRadius: 3))
                    .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(p.hairline, lineWidth: 0.5))

                    // Prose lines with inline code pill
                    VStack(alignment: .leading, spacing: 2.5) {
                        Capsule().fill(p.text.opacity(0.85)).frame(width: 86, height: 2.2)
                        HStack(spacing: 3) {
                            Capsule().fill(p.text.opacity(0.85)).frame(width: 32, height: 2.2)
                            RoundedRectangle(cornerRadius: 1.5).fill(p.codeGround).frame(width: 16, height: 4)
                            Capsule().fill(p.link).frame(width: 22, height: 2.2)
                        }
                    }

                    // Truthful Diff Card (context, removed, added)
                    VStack(alignment: .leading, spacing: 0) {
                        HStack(spacing: 4) {
                            Capsule().fill(p.text3.opacity(0.75)).frame(width: 7, height: 2)
                            Capsule().fill(p.text2).frame(width: 46, height: 2)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 4)
                        .frame(height: 6.5)

                        HStack(spacing: 4) {
                            Capsule().fill(p.text3).frame(width: 7, height: 2)
                            Capsule().fill(p.red).frame(width: 42, height: 2)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 4)
                        .frame(maxWidth: .infinity, minHeight: 7, alignment: .leading)
                        .background(p.diffRemoveBg)

                        HStack(spacing: 4) {
                            Capsule().fill(p.text3).frame(width: 7, height: 2)
                            Capsule().fill(p.green).frame(width: 56, height: 2)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 4)
                        .frame(maxWidth: .infinity, minHeight: 7, alignment: .leading)
                        .background(p.diffAddBg)
                    }
                    .padding(.vertical, 2)
                    .background(p.code, in: RoundedRectangle(cornerRadius: 3.5))
                    .overlay(RoundedRectangle(cornerRadius: 3.5).strokeBorder(p.hairline, lineWidth: 0.5))

                    Spacer(minLength: 0)

                    // Mini InputBox with prominent submit square
                    HStack {
                        Capsule().fill(p.text3.opacity(0.65)).frame(width: 42, height: 2)
                        Spacer()
                        RoundedRectangle(cornerRadius: 2.5)
                            .fill(p.submitFill)
                            .frame(width: 9, height: 9)
                            .overlay {
                                Image(systemName: "arrow.up")
                                    .font(.system(size: 4.5, weight: .heavy))
                                    .foregroundStyle(p.onSubmit)
                            }
                    }
                    .padding(.horizontal, 5)
                    .frame(height: 16)
                    .background(
                        LinearGradient(colors: [p.inputTop, p.inputBottom], startPoint: .top, endPoint: .bottom),
                        in: RoundedRectangle(cornerRadius: 4.5)
                    )
                    .overlay(RoundedRectangle(cornerRadius: 4.5).strokeBorder(p.inputBorder, lineWidth: 0.5))
                }
                .padding(.horizontal, 7)
                .padding(.top, 5)
                .padding(.bottom, 6)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(p.window)
    }

    private func footer(_ p: ResolvedPalette) -> some View {
        HStack(spacing: 6) {
            Text(spec.name.displaySafe)
                .font(Theme.ui(12, spec.selected ? .semibold : .medium))
                .foregroundStyle(spec.selected ? Theme.text : Theme.text2)
                .lineLimit(1)
                .truncationMode(.tail)
            if !spec.isBuiltIn && !spec.supportsBoth {
                Image(systemName: spec.primaryPolarity == .dark ? "moon" : "sun.max")
                    .font(.system(size: 9.5))
                    .foregroundStyle(Theme.text3)
                    .help("\(spec.primaryPolarity.label)-only custom theme")
                    .accessibilityHidden(true)
            }
            Spacer(minLength: 4)
            // Always reserve the trailing indicator / menu slot so long names never shift on hover.
            ZStack(alignment: .trailing) {
                if !showsMore {
                    if spec.selected {
                        Image(systemName: "checkmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(Theme.accent)
                            .accessibilityHidden(true)
                    } else {
                        HStack(spacing: 3) {
                            Circle()
                                .fill(p.window)
                                .frame(width: 7, height: 7)
                                .overlay(Circle().strokeBorder(Theme.text3.opacity(0.45), lineWidth: 0.5))
                            Circle()
                                .fill(p.accent)
                                .frame(width: 7, height: 7)
                                .overlay(Circle().strokeBorder(Theme.text3.opacity(0.45), lineWidth: 0.5))
                        }
                        .accessibilityHidden(true)
                    }
                }
            }
            .frame(width: 24, alignment: .trailing)
        }
        .padding(.horizontal, 10)
    }

    private var moreButton: some View {
        Button {
            showMenu(at: moreFrame)
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Theme.text2)
                .frame(width: 24, height: 22)
                .background(menuOpen ? Theme.selected : .clear, in: RoundedRectangle(cornerRadius: 5))
                .contentShape(Rectangle())
        }
        .buttonStyle(.hover(radius: 5, id: moreID))
        .help("Theme actions")
        .accessibilityLabel("Actions for \(spec.name)")
        .accessibilityIdentifier(moreID)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { moreFrame = $0 }
    }

    private func showMenu(at rect: CGRect) {
        var items: [RowMenu.Item] = []
        if !spec.isBuiltIn || spec.canCreateCopy {
            items.append(
                RowMenu.Item(
                    id: "\(cardID).edit",
                    title: spec.isBuiltIn ? "Customize as Copy…" : "Edit…",
                    symbol: "slider.horizontal.3",
                    destructive: false,
                    perform: onCustomize
                )
            )
        }
        if spec.canCreateCopy {
            items.append(
                RowMenu.Item(
                    id: "\(cardID).duplicate",
                    title: "Duplicate",
                    symbol: PanelSymbol.copy,
                    destructive: false,
                    perform: onDuplicate
                )
            )
        }
        if let onRename {
            items.append(
                RowMenu.Item(
                    id: "\(cardID).rename",
                    title: "Rename…",
                    symbol: "pencil",
                    destructive: false,
                    perform: onRename
                )
            )
        }
        if let onDelete {
            items.append(
                RowMenu.Item(
                    id: "\(cardID).delete",
                    title: "Delete…",
                    symbol: PanelSymbol.remove,
                    destructive: true,
                    perform: onDelete
                )
            )
        }
        guard !items.isEmpty else { return }
        rowMenu.toggle(rect, owner: moreID, items: items)
    }
}

/// A theme-coloured capsule switch with a toggle's accessibility, drawn in SwiftUI rather than AppKit's Metal-backed switch.
private struct ThemeSwitch: View {
    let label: String
    let id: String
    @Binding var isOn: Bool

    var body: some View {
        Button {
            isOn.toggle()
        } label: {
            ZStack(alignment: isOn ? .trailing : .leading) {
                Capsule()
                    .fill(isOn ? Theme.prominentFill : Theme.buttonFill)
                    .overlay(Capsule().strokeBorder(isOn ? Color.clear : Theme.buttonBorder))
                Circle()
                    .fill(isOn ? Theme.onProminent : Theme.text2)
                    .frame(width: 14, height: 14)
                    .padding(3)
            }
            .frame(width: 34, height: 20)
            .contentShape(Capsule())
        }
        .accessibilityLabel(label)
        .accessibilityValue(isOn ? "On" : "Off")
        .accessibilityAddTraits(.isToggle)
        .accessibilityIdentifier(id)
        .buttonStyle(.hover(radius: 10, over: isOn, id: id))
    }
}
