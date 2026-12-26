import AppKit
import CodeConnectKit
import SwiftUI

/// Which surface the Theme Editor's `AppearancePreviewStage` shows.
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

/// Equal-width preview columns that wrap as the page narrows. Keep fractional row heights when the interface scales.
private struct PreviewGrid: Layout {
    let minimumWidth: CGFloat
    let gap: CGFloat

    private func columns(in width: CGFloat, count: Int) -> Int {
        max(1, Int(min(CGFloat(count), (width + gap) / (minimumWidth + gap))))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard !subviews.isEmpty else { return .zero }
        let idealWidth = CGFloat(subviews.count) * (minimumWidth + gap) - gap
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? idealWidth
        let columns = columns(in: width, count: subviews.count)
        let cell = ProposedViewSize(width: (width + gap) / CGFloat(columns) - gap, height: nil)
        let height = subviews.map { $0.sizeThatFits(cell).height }.max() ?? 0
        let rows = (subviews.count + columns - 1) / columns
        return CGSize(width: width, height: CGFloat(rows) * height + CGFloat(rows - 1) * Theme.size(16))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard !subviews.isEmpty else { return }
        let columns = columns(in: bounds.width, count: subviews.count)
        let stride = (bounds.width + gap) / CGFloat(columns)
        let cell = ProposedViewSize(width: stride - gap, height: nil)
        let rows = (subviews.count + columns - 1) / columns
        let rowStride = (bounds.height + Theme.size(16)) / CGFloat(rows)
        for (index, tile) in subviews.enumerated() {
            let x = bounds.minX + CGFloat(index % columns) * stride + (stride - gap) / 2
            let y = bounds.minY + CGFloat(index / columns) * rowStride
            tile.place(at: CGPoint(x: x, y: y), anchor: .top, proposal: cell)
        }
    }
}

/// Settings › Appearance: Mode (System, Light, Dark), the theme (six built-ins, then custom themes, each a tiny window
/// in its own colours), contrast, the start screen's background, interface size, and typography.
struct AppearanceSettings: View {
    @Binding var editorActive: Bool
    @Binding var pendingNavigation: SettingsNavigationTarget?
    let onNavigate: (SettingsNavigationTarget) -> Void

    @Environment(AppearanceStore.self) private var store
    @State private var fonts = MonospaceFonts.shared
    /// Which polarity slot is being browsed when `mode == .system && separateLightDark`.
    @State private var inspectedSlot: ThemePolarity?
    /// Active in-place Theme Editor session (replaces overview cleanly while keeping SettingsList live).
    @State private var editorSession: ThemeEditorSession?
    /// Custom theme currently being renamed via `Confirmation.Field`.
    @State private var renaming: AppTheme?
    @State private var renameText = ""
    /// Custom theme pending deletion via `Confirmation`.
    @State private var deleting: AppTheme?
    /// Whether the monospace font dropdown popover is open.
    @State private var fontMenuOpen = false
    /// Where the Interface size row's middle is in the page's visible part, as the anchor that puts it back there.
    @State private var interfaceSizePlace = UnitPoint.top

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
                ScrollViewReader { reader in
                    ScrollView {
                        SettingsColumn(title: "Appearance", intro: "How CodeConnect looks on this Mac.", bottomInset: 90) {
                            modeGroup
                            themeGroup
                            startScreenGroup
                            typographyGroup
                        }
                    }
                    #if DEBUG
                        .defaultScrollAnchor(RenderWindow.scrollsToEnd ? .bottom : .top)
                    #endif
                    // A new interface size resizes the whole page; its row goes back where it was, under the pointer,
                    // once the page is laid out at the new size.
                    .onChange(of: store.interfaceScale) {
                        let place = interfaceSizePlace
                        DispatchQueue.main.async { reader.scrollTo(Self.interfaceSizeRow, anchor: place) }
                    }
                }
            }
        }
        .onAppear {
            fonts.loadIfNeeded()
            editorActive = editorSession != nil
            #if DEBUG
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

    // MARK: - Mode

    private var modeGroup: some View {
        SettingsGroup {
            SettingsRow(title: "Mode", line: "System follows macOS: light by day, dark at night.") {
                SegmentedTrack(
                    options: AppearanceMode.allCases,
                    chosen: store.preferences.mode,
                    fill: Theme.hover,
                    id: { "settings.appearance.mode.\($0.rawValue)" },
                    choose: { mode in applyInstant { store.setMode(mode) } },
                    // The board draws Mode's taller track at 9 with segments at 7.
                    radius: Theme.size(9)
                ) { mode, chosen in
                    HStack(spacing: Theme.size(9)) {
                        ModePreview(
                            light: store.activeTheme(for: .light).resolvedPalette(
                                preferring: .light, increasedContrast: store.effectiveIncreasedContrast),
                            dark: store.activeTheme(for: .dark).resolvedPalette(
                                preferring: .dark, increasedContrast: store.effectiveIncreasedContrast),
                            mode: mode
                        )
                        .accessibilityHidden(true)
                        Text(mode.label)
                            .font(Theme.ui(13))
                            .foregroundStyle(chosen ? Theme.text : Theme.text2)
                    }
                    .padding(.leading, Theme.size(6))
                    .padding(.trailing, Theme.size(12))
                    .frame(height: Theme.size(36))
                }
                .fixedSize()
            }
        }
    }

    // MARK: - Theme

    private var themeGroup: some View {
        let chosenID = previewTheme.id
        let systemContrast = store.systemIncreasedContrast
        let themes = AppTheme.builtIn + store.preferences.customThemes
        return SettingsGroup(
            title: "Theme",
            line: "Colours for the whole app. Each has a light and a dark version; Mode picks which."
        ) {
            HStack(spacing: Theme.size(14)) {
                if isBrowsingSeparateSlots {
                    polaritySlotSwitcher
                }
                if !previewTheme.isBuiltIn {
                    Button("Reset to Default") {
                        applyInstant {
                            store.resetActiveThemeToDefault(
                                forSlot: store.preferences.separateLightDark ? previewPolarity : nil)
                        }
                    }
                    .buttonStyle(.hover(bare: true, id: "settings.appearance.resetTheme"))
                    .font(Theme.ui(13))
                    .foregroundStyle(Theme.text2)
                    .accessibilityIdentifier("settings.appearance.resetTheme")
                }
                if !atCustomThemeCap {
                    Button {
                        openCustomizer(for: previewTheme)
                    } label: {
                        HStack(spacing: Theme.size(6)) {
                            Image(systemName: "plus")
                                .font(.system(size: Theme.size(11), weight: .regular))
                                .foregroundStyle(Theme.text3)
                                .accessibilityHidden(true)
                            Text("New Custom Theme")
                                .font(Theme.ui(13))
                                .foregroundStyle(Theme.text2)
                        }
                    }
                    .buttonStyle(.hover(bare: true, id: "settings.appearance.newCustom"))
                    .accessibilityIdentifier("settings.appearance.newCustom")
                }
            }
        } rows: {
            // Six to a row at the page's full width; fewer when the window is narrower, so no ring overlaps another.
            PreviewGrid(minimumWidth: MiniWindow.size.width + Theme.size(7), gap: 0) {
                ForEach(themes) { theme in
                    let compatible = !isBrowsingSeparateSlots || theme.hasPalette(for: previewPolarity)
                    ThemeTile(
                        theme: theme,
                        palette: theme.resolvedPalette(
                            preferring: previewPolarity, increasedContrast: store.effectiveIncreasedContrast),
                        chosen: chosenID == theme.id,
                        active: store.activeTheme.id == theme.id,
                        compatible: compatible,
                        canCreateCopy: !atCustomThemeCap,
                        onSelect: { selectCard(theme) },
                        onCustomize: { theme.isBuiltIn ? openCustomizer(for: theme) : openEditorForExisting(theme) },
                        onDuplicate: { _ = store.duplicateTheme(id: theme.id) },
                        onRename: theme.isBuiltIn ? nil : {
                            renameText = theme.name
                            renaming = theme
                        },
                        onDelete: theme.isBuiltIn ? nil : { deleting = theme }
                    )
                }
            }
            .padding(.horizontal, Theme.size(13.5))
            .padding(.top, Theme.size(20))
            .padding(.bottom, Theme.size(16))

            SettingsRow(
                title: "Increase contrast",
                line: systemContrast
                    ? "On in macOS Accessibility: borders, secondary text and selection are stronger."
                    : "Stronger borders, secondary text and selection."
            ) {
                SettingsSwitch(
                    label: "Increase contrast",
                    id: "settings.appearance.increaseContrast",
                    isOn: Binding(
                        get: { store.effectiveIncreasedContrast },
                        set: { enabled in applyInstant { store.setIncreaseContrast(enabled) } }
                    )
                )
                .disabled(systemContrast)
            }

            if store.preferences.mode == .system {
                SettingsRow(
                    title: "Separate light and dark themes",
                    line: "Choose a different theme for macOS's light and dark appearance."
                ) {
                    SettingsSwitch(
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
                if isBrowsingSeparateSlots {
                    HStack(alignment: .top, spacing: Theme.size(32)) {
                        ForEach(ThemePolarity.allCases, id: \.self) { slot in
                            VStack(alignment: .leading, spacing: Theme.size(3)) {
                                Text("\(slot.label) theme").font(Theme.ui(12)).foregroundStyle(Theme.text3)
                                SettingsItemName(active: true) {
                                    Text(store.activeTheme(for: slot).name.displaySafe)
                                        .font(Theme.ui(13)).foregroundStyle(Theme.text).fadingLine()
                                }
                            }
                            .frame(minWidth: Theme.size(105), alignment: .leading)
                            .accessibilityElement(children: .combine)
                        }
                    }
                    .padding(.horizontal, Theme.size(16))
                    .padding(.vertical, Theme.size(11))
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private var polaritySlotSwitcher: some View {
        SettingsSegmented(
            options: [ThemePolarity.light, .dark],
            chosen: previewPolarity,
            title: { $0.label },
            spoken: { slot in
                "\(slot.label) theme, \(store.activeTheme(for: slot).name.displaySafe)"
            },
            id: { "settings.appearance.slot.\($0.rawValue)" },
            choose: { slot in inspectedSlot = slot }
        )
    }

    // MARK: - Start screen

    private var startScreenGroup: some View {
        let start = store.preferences.startScreen
        let palette = previewPalette
        return SettingsGroup(
            title: "Start screen",
            line: "A background behind the input field, on the home screen only. Optional, and any one goes with any theme."
        ) {
            // Five to a row at the page's full width; fewer when the window is narrower, so none spills off the card.
            PreviewGrid(minimumWidth: StartPreview.size.width + Theme.size(7), gap: Theme.size(12)) {
                ForEach(StartAnimationStyle.allCases) { style in
                    let chosen = start.style == style
                    let id = "settings.appearance.start.\(style.rawValue)"
                    Button {
                        var next = start
                        next.style = style
                        applyInstant { store.setStartScreen(next) }
                    } label: {
                        VStack(alignment: .leading, spacing: Theme.size(9)) {
                            PreviewRing(chosen: chosen, radius: Theme.size(9)) {
                                StartPreview(palette: palette, start: StartAnimationConfig(
                                    style: style, motion: .still, intensity: start.intensity, color: start.color))
                            }
                            HStack(spacing: Theme.size(6)) {
                                Text(style.label)
                                    .font(Theme.ui(13)).modifier(SettingsLineBox(fontSize: 13))
                                    .foregroundStyle(chosen ? Theme.text : Theme.text2)
                                Spacer(minLength: 0)
                                if chosen {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: Theme.size(10), weight: .semibold))
                                        .foregroundStyle(Theme.text2)
                                        .accessibilityHidden(true)
                                }
                            }
                            .padding(.horizontal, Theme.size(2))
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .pointerStyle(chosen ? .default : .link)
                    .accessibilityLabel("\(style.label) start screen background")
                    .accessibilityAddTraits(chosen ? .isSelected : [])
                    .accessibilityIdentifier(id)
                }
            }
            .padding(.horizontal, Theme.size(16))
            .padding(.top, Theme.size(18))
            .padding(.bottom, Theme.size(20))

            if start.style != .off {
                SettingsRow(title: "Speed", line: "How fast it moves. It stays still while Reduce Motion is on in macOS.") {
                    SettingsSegmented(
                        options: StartAnimationMotion.allCases,
                        chosen: start.motion,
                        title: { $0.label },
                        id: { "settings.appearance.start.motion.\($0.rawValue)" },
                        choose: { motion in
                            var next = start
                            next.motion = motion
                            store.setStartScreen(next)
                        }
                    )
                }

                SettingsRow(title: "Color", line: "The theme’s gray, or one color.") {
                    SegmentedTrack(
                        options: StartAnimationColor.allCases,
                        chosen: start.color,
                        fill: Theme.hover,
                        id: { "settings.appearance.start.color.\($0.rawValue)" },
                        choose: { color in
                            var next = start
                            next.color = color
                            store.setStartScreen(next)
                        },
                        radius: SettingsSegmented<StartAnimationColor>.radius
                    ) { color, _ in
                        Circle()
                            .fill((color.tint(dark: palette.isDark) ?? palette.numericStops[2]).color)
                            .frame(width: Theme.size(13), height: Theme.size(13))
                            .padding(.horizontal, Theme.size(9))
                            .frame(height: Theme.size(26))
                            .accessibilityLabel(color.label)
                    }
                    .fixedSize()
                }

                SettingsRow(title: "Strength", line: "How much it stands out from the page.") {
                    SettingsSegmented(
                        options: StartAnimationIntensity.allCases,
                        chosen: start.intensity,
                        title: { $0.label },
                        id: { "settings.appearance.start.strength.\($0.rawValue)" },
                        choose: { intensity in
                            var next = start
                            next.intensity = intensity
                            store.setStartScreen(next)
                        }
                    )
                }
            }
        }
    }

    // MARK: - Size and type

    private static let interfaceSizeRow = "settings.appearance.interfaceSize"

    private var typographyGroup: some View {
        let typo = store.activeTypography
        return SettingsGroup(title: "Size and type") {
            SettingsRow(title: "Interface size", line: "The whole window: sidebar, icons, text and spacing together.") {
                SettingsSegmented(
                    options: AppearancePreferences.interfaceScales,
                    chosen: store.interfaceScale,
                    title: { "\(Int(($0 * 100).rounded()))%" },
                    id: { "settings.appearance.interfaceSize.\(Int(($0 * 100).rounded()))" },
                    choose: { scale in store.setInterfaceScale(scale) }
                )
            }
            // A point at the row's middle, which `scrollTo` puts back where it is in the visible part, whatever height
            // the row takes at the new size.
            .overlay {
                Color.clear.frame(width: 0, height: 0)
                    .id(Self.interfaceSizeRow)
                    .onGeometryChange(for: UnitPoint.self) { proxy in
                        guard let visible = proxy.bounds(of: .scrollView), visible.height > 0 else { return .top }
                        return UnitPoint(x: 0, y: min(max(-visible.minY / visible.height, 0), 1))
                    } action: { interfaceSizePlace = $0 }
            }

            SettingsRow(
                title: "Reading text",
                line: "Prose, lists and tables. ⌘+ and ⌘− scale code too; ⌘0 resets."
            ) {
                SettingsSegmented(
                    options: TypographyPreferences.readingSizeSteps,
                    chosen: Self.closestReadingStep(typo.readingSize),
                    title: { Self.readingStepLabel($0) },
                    id: { "settings.appearance.reading.\(Self.readingStepID($0))" },
                    choose: { size in store.updateTypography { $0.readingSize = size } }
                )
            }

            SettingsRow(title: "Code font", line: codeFontSubtitle(typo.codeFont)) {
                codeFontPicker(current: typo.codeFont)
            }

            SettingsRow(title: "Code size", line: "Code blocks, inline code, diffs and commands.") {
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

            SettingsRow(title: "Terminal size", line: "The shell panel at the foot of a session.") {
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
            return "“\(family)” is not installed, so Menlo is used."
        }
        return "For code blocks, diffs and the terminal."
    }

    private func codeFontPicker(current: CodeFont) -> some View {
        Button {
            fonts.loadIfNeeded()
            fontMenuOpen.toggle()
        } label: {
            HStack(spacing: Theme.size(6)) {
                Text(current.displayName)
                    .font(Theme.ui(13))
                    .foregroundStyle(Theme.text)
                    .fadingLine()
                Image(systemName: "chevron.down")
                    .font(.system(size: Theme.size(8), weight: .semibold))
                    .foregroundStyle(Theme.text3)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, Theme.size(11))
            .frame(height: Theme.size(28))
            .background(fontMenuOpen ? Theme.buttonFillActive : Theme.selected, in: RoundedRectangle(cornerRadius: Theme.size(7)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.hover(radius: Theme.size(7), id: "settings.appearance.codeFont"))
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
                                .fadingLine()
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
        .frame(width: Theme.size(224))
        .frame(maxHeight: Theme.size(260))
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
        let formatted = value.truncatingRemainder(dividingBy: 1) == 0
            ? "\(Int(value)) pt"
            : String(format: "%.1f pt", value)
        return HStack(spacing: Theme.size(4)) {
            SettingsButton(title: "−", id: "\(idPrefix).decrease") {
                update(max(range.lowerBound, value - step))
            }
            .disabled(value <= range.lowerBound)
            .accessibilityLabel("Decrease \(label)")

            Text(formatted)
                .font(Theme.mono(12).monospacedDigit())
                .foregroundStyle(Theme.text)
                .fadingLine()
                .frame(width: Theme.size(62), alignment: .center)
                .accessibilityIdentifier("\(idPrefix).value")

            SettingsButton(title: "+", id: "\(idPrefix).increase") {
                update(min(range.upperBound, value + step))
            }
            .disabled(value >= range.upperBound)
            .accessibilityLabel("Increase \(label)")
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
        TypographyPreferences.readingSizeSteps.min { abs($0 - size) < abs($1 - size) } ?? TypographyPreferences.defaultReadingSize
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

/// The Theme Editor's compact `Workspace | Start screen` preview toggle.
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
            HStack(spacing: Theme.size(4.5)) {
                Image(systemName: option.symbol)
                    .font(.system(size: Theme.size(9.5)))
                    .accessibilityHidden(true)
                Text(option.label)
                    .font(Theme.ui(11.5, chosen ? .medium : .regular))
            }
            .foregroundStyle(chosen ? Theme.text : Theme.text3)
            .padding(.horizontal, Theme.size(8))
            .frame(height: Theme.size(22))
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
    /// The start screen's background, which is the app's own choice and no theme's.
    var start: StartAnimationConfig = .default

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
        .frame(height: Theme.size(176))
        .clipShape(RoundedRectangle(cornerRadius: Theme.size(10), style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.size(10), style: .continuous)
                .strokeBorder(Theme.cardBorder)
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            mode == .startScreen
                ? "Start screen preview of \(themeName) with the \(start.style.label) background in \(palette.polarity.label) mode"
                : "Workspace preview of \(themeName) in \(palette.polarity.label) mode"
        )
        .accessibilityIdentifier("settings.appearance.preview")
    }

    private func miniStartScreen(p: ResolvedPalette) -> some View {
        let styleCaption = start.style == .off ? "No background" : "\(start.style.label) · \(start.motion.label)"
        return GeometryReader { geo in
            let inset = Theme.size(5)
            let panelW = max(Theme.size(120), geo.size.width - inset * 2)
            let panelH = max(Theme.size(80), geo.size.height - inset * 2)
            let boxW = min(236, max(168, panelW * 0.49))
            let boxH = Theme.size(54)
            let clearRect = CGRect(
                x: (panelW - boxW) * 0.5,
                y: (panelH - boxH) * 0.5,
                width: boxW,
                height: boxH
            )

            ZStack {
                RoundedRectangle(cornerRadius: Theme.size(8), style: .continuous)
                    .fill(p.window)

                NumericGround(clear: clearRect, previewPalette: p, previewStart: start, scale: 0.62)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.size(8), style: .continuous))

                // Centered miniature StartForm composer box
                VStack(alignment: .leading, spacing: Theme.size(8)) {
                    Text("What do you want to work on?")
                        .font(Theme.ui(10.5))
                        .foregroundStyle(p.text3)
                        .fadingLine()
                    HStack(spacing: Theme.size(5)) {
                        HStack(spacing: Theme.size(3)) {
                            Image(systemName: "desktopcomputer")
                                .font(.system(size: Theme.size(7.5)))
                                .foregroundStyle(p.text2)
                            Text("Mac Studio")
                                .font(Theme.ui(8.5, .medium))
                                .foregroundStyle(p.text2)
                        }
                        .padding(.horizontal, Theme.size(5))
                        .frame(height: Theme.size(16))
                        .background(p.selected, in: RoundedRectangle(cornerRadius: Theme.size(4)))

                        HStack(spacing: Theme.size(3)) {
                            Image(systemName: "folder")
                                .font(.system(size: Theme.size(7.5)))
                                .foregroundStyle(p.text2)
                            Text("codeconnect")
                                .font(Theme.ui(8.5, .medium))
                                .foregroundStyle(p.text2)
                        }
                        .padding(.horizontal, Theme.size(5))
                        .frame(height: Theme.size(16))
                        .background(p.buttonFill, in: RoundedRectangle(cornerRadius: Theme.size(4)))
                        .overlay(RoundedRectangle(cornerRadius: Theme.size(4)).strokeBorder(p.hairline))

                        Spacer(minLength: Theme.size(4))

                        Image(systemName: "arrow.up")
                            .font(.system(size: Theme.size(8), weight: .bold))
                            .foregroundStyle(p.onSubmit)
                            .frame(width: Theme.size(17), height: Theme.size(17))
                            .background(p.submitFill, in: RoundedRectangle(cornerRadius: Theme.size(4.5)))
                    }
                }
                .padding(.horizontal, Theme.size(10))
                .padding(.vertical, Theme.size(8))
                .frame(width: boxW, height: boxH)
                .background(
                    LinearGradient(colors: [p.inputTop, p.inputBottom], startPoint: .top, endPoint: .bottom),
                    in: RoundedRectangle(cornerRadius: Theme.size(9), style: .continuous)
                )
                .overlay(RoundedRectangle(cornerRadius: Theme.size(9), style: .continuous).strokeBorder(p.inputBorder))

                // Quiet animation style caption in bottom-right corner
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        Text(styleCaption)
                            .font(Theme.ui(9.5, .medium))
                            .foregroundStyle(p.text2)
                            .padding(.horizontal, Theme.size(7))
                            .padding(.vertical, Theme.size(2.5))
                            .background(p.sheet.opacity(0.88), in: Capsule())
                            .overlay(Capsule().strokeBorder(p.hairline))
                            .padding(Theme.size(7))
                    }
                }
                .allowsHitTesting(false)
            }
            .overlay(RoundedRectangle(cornerRadius: Theme.size(8), style: .continuous).strokeBorder(p.hairline))
            .padding(inset)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(p.pane)
    }

    private func miniSidebar(p: ResolvedPalette) -> some View {
        VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: Theme.size(4)) {
                    ForEach(0..<3, id: \.self) { _ in
                        Circle().fill(p.text3.opacity(0.35)).frame(width: Theme.size(6), height: Theme.size(6))
                    }
                    Spacer()
                }
                .padding(.horizontal, Theme.size(10))
                .frame(height: Theme.size(24))

                VStack(alignment: .leading, spacing: Theme.size(2)) {
                    Text("codeconnect")
                        .font(Theme.ui(9.5, .semibold))
                        .foregroundStyle(p.text3)
                        .padding(.horizontal, Theme.size(6))
                        .padding(.bottom, Theme.size(2))

                    // Active selected row
                    HStack(spacing: Theme.size(5)) {
                        ZStack {
                            Circle().strokeBorder(p.amber, lineWidth: 1.2)
                            Circle().fill(p.amber).frame(width: Theme.size(3.5), height: Theme.size(3.5))
                        }
                        .frame(width: Theme.size(9), height: Theme.size(9))
                        Text("fix/auth-token")
                            .font(Theme.ui(10.5, .medium))
                            .foregroundStyle(p.text)
                            .fadingLine()
                        Spacer(minLength: Theme.size(2))
                        Text("1m")
                            .font(Theme.ui(9.5))
                            .foregroundStyle(p.text3)
                    }
                    .padding(.horizontal, Theme.size(6))
                    .frame(height: Theme.size(22))
                    .background(p.selected, in: RoundedRectangle(cornerRadius: Theme.size(4.5)))
                    .overlay(RoundedRectangle(cornerRadius: Theme.size(4.5)).strokeBorder(p.selectedBorder))

                    // Running row
                    HStack(spacing: Theme.size(5)) {
                        Circle().strokeBorder(p.text3.opacity(0.6), lineWidth: 1.2).frame(width: Theme.size(9), height: Theme.size(9))
                        Text("review-diff")
                            .font(Theme.ui(10.5))
                            .foregroundStyle(p.text2)
                            .fadingLine()
                        Spacer(minLength: Theme.size(2))
                        Text("3m")
                            .font(Theme.ui(9.5))
                            .foregroundStyle(p.text3)
                    }
                    .padding(.horizontal, Theme.size(6))
                    .frame(height: Theme.size(22))

                    // Done row
                    HStack(spacing: Theme.size(5)) {
                        Circle().fill(p.text3).frame(width: Theme.size(9), height: Theme.size(9))
                        Text("docs-sync")
                            .font(Theme.ui(10.5))
                            .foregroundStyle(Theme.restingTitle(in: p))
                            .fadingLine()
                        Spacer(minLength: Theme.size(2))
                        Text("12m")
                            .font(Theme.ui(9.5))
                            .foregroundStyle(p.text3)
                    }
                    .padding(.horizontal, Theme.size(6))
                    .frame(height: Theme.size(22))
                }
                .padding(.horizontal, Theme.size(6))

                Spacer(minLength: 0)

                Rectangle().fill(p.hairline).frame(height: 1)
                HStack {
                    Text(themeName.displaySafe)
                        .font(Theme.ui(9.5))
                        .foregroundStyle(p.text3)
                        .fadingLine()
                    Spacer()
                    Image("nut").resizable().frame(width: Theme.size(9) * 1.25, height: Theme.size(9) * 1.25)
                        .foregroundStyle(p.text3)
                }
                .padding(.horizontal, Theme.size(10))
                .frame(height: Theme.size(22))
            }
            .frame(width: Theme.size(140))
            .background(p.sidebar)
    }

    @ViewBuilder
    private func miniWorkspace(p: ResolvedPalette, proseSize: CGFloat, codeSize: CGFloat, termSize: CGFloat) -> some View {
            // Zone 2: Mini Conversation + InputBox (300 pt)
            VStack(alignment: .leading, spacing: Theme.size(7)) {
                // Header
                HStack(spacing: Theme.size(6)) {
                    Text("fix/auth-token")
                        .font(Theme.ui(10.5, .semibold))
                        .foregroundStyle(p.text)
                    Spacer()
                    HStack(spacing: Theme.size(4)) {
                        Text("+12").foregroundStyle(p.green)
                        Text("−3").foregroundStyle(p.red)
                    }
                    .font(Theme.mono(9, family: typography.codeFont))
                    .padding(.horizontal, Theme.size(5))
                    .frame(height: Theme.size(16))
                    .background(p.buttonFill, in: RoundedRectangle(cornerRadius: Theme.size(4)))
                    .overlay(RoundedRectangle(cornerRadius: Theme.size(4)).strokeBorder(p.buttonBorder))
                }
                .padding(.horizontal, Theme.size(12))
                .frame(height: Theme.size(26))
                .overlay(alignment: .bottom) { Rectangle().fill(p.hairline).frame(height: 1) }

                VStack(alignment: .leading, spacing: Theme.size(6)) {
                    // User prompt bubble
                    Text("Refresh expired tokens before retrying.")
                        .font(Theme.ui(proseSize))
                        .foregroundStyle(p.text)
                        .fadingLine()
                        .padding(.horizontal, Theme.size(8))
                        .padding(.vertical, Theme.size(5))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(p.raised, in: RoundedRectangle(cornerRadius: Theme.size(6)))
                        .overlay(RoundedRectangle(cornerRadius: Theme.size(6)).strokeBorder(p.hairline))

                    // Agent prose with inline code and link
                    HStack(spacing: Theme.size(4)) {
                        Text("Updated")
                            .font(Theme.ui(proseSize))
                            .foregroundStyle(p.text)
                        Text("AuthClient.swift")
                            .font(Theme.mono(codeSize, family: typography.codeFont))
                            .foregroundStyle(p.text)
                            .padding(.horizontal, Theme.size(4))
                            .padding(.vertical, Theme.size(1))
                            .background(p.codeGround, in: RoundedRectangle(cornerRadius: Theme.size(3)))
                        Text("see details")
                            .font(Theme.ui(proseSize))
                            .foregroundStyle(p.link)
                            .underline()
                    }
                    .fadingLine()

                    // Fenced CodeBlock
                    Text("let token = try await session.refresh()")
                        .font(Theme.mono(codeSize, family: typography.codeFont))
                        .foregroundStyle(p.text)
                        .fadingLine()
                        .padding(.horizontal, Theme.size(8))
                        .padding(.vertical, Theme.size(5))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(p.code, in: RoundedRectangle(cornerRadius: Theme.size(5)))
                        .overlay(RoundedRectangle(cornerRadius: Theme.size(5)).strokeBorder(p.hairline))

                    Spacer(minLength: 0)

                    // Mini InputBox + Actions
                    HStack(spacing: Theme.size(6)) {
                        // The buttons keep their words; the placeholder takes what room is left.
                        Text("Reply to Claude")
                            .font(Theme.ui(10))
                            .foregroundStyle(p.text3)
                            .fadingLine()
                        Spacer()
                        Text("Deny")
                            .font(Theme.ui(9.5, .medium))
                            .fixedSize()
                            .foregroundStyle(p.text)
                            .padding(.horizontal, Theme.size(7))
                            .frame(height: Theme.size(18))
                            .background(p.buttonFill, in: RoundedRectangle(cornerRadius: Theme.size(4.5)))
                            .overlay(RoundedRectangle(cornerRadius: Theme.size(4.5)).strokeBorder(p.buttonBorder))
                        Text("Allow")
                            .font(Theme.ui(9.5, .medium))
                            .fixedSize()
                            .foregroundStyle(p.onProminent)
                            .padding(.horizontal, Theme.size(7))
                            .frame(height: Theme.size(18))
                            .background(p.prominentFill, in: RoundedRectangle(cornerRadius: Theme.size(4.5)))
                        Image(systemName: "arrow.up")
                            .font(.system(size: Theme.size(8.5), weight: .bold))
                            .foregroundStyle(p.onSubmit)
                            .frame(width: Theme.size(18), height: Theme.size(18))
                            .background(p.submitFill, in: RoundedRectangle(cornerRadius: Theme.size(5)))
                    }
                    .padding(.horizontal, Theme.size(8))
                    .frame(height: Theme.size(28))
                    .background(
                        LinearGradient(colors: [p.inputTop, p.inputBottom], startPoint: .top, endPoint: .bottom),
                        in: RoundedRectangle(cornerRadius: Theme.size(8))
                    )
                    .overlay(RoundedRectangle(cornerRadius: Theme.size(8)).strokeBorder(p.inputBorder))
                }
                .padding(.horizontal, Theme.size(12))
                .padding(.bottom, Theme.size(10))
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
                            .fadingLine()
                        Spacer()
                        Text("+1 −1")
                            .font(Theme.mono(9, family: typography.codeFont))
                            .foregroundStyle(p.text3)
                    }
                    .padding(.horizontal, Theme.size(8))
                    .frame(height: Theme.size(22))
                    .overlay(alignment: .bottom) { Rectangle().fill(p.hairline).frame(height: 1) }

                    VStack(alignment: .leading, spacing: Theme.size(1)) {
                        previewDiffRow("14", " ", "func send() async {", color: p.text2, bg: .clear, size: codeSize)
                        previewDiffRow("15", "−", "  return token", color: p.diffRemoveTextColor.color, bg: p.diffRemoveBg, size: codeSize)
                        previewDiffRow("15", "+", "  return refresh()", color: p.diffAddTextColor.color, bg: p.diffAddBg, size: codeSize)
                        previewDiffRow("16", " ", "}", color: p.text2, bg: .clear, size: codeSize)
                    }
                    .padding(.vertical, Theme.size(5))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(p.code)

                Rectangle().fill(p.hairline).frame(height: 1)

                // Terminal bar + output
                HStack(spacing: Theme.size(4)) {
                    Text("Terminal")
                        .font(Theme.ui(9.5, .medium))
                        .foregroundStyle(p.text)
                    Text("~/app")
                        .font(Theme.mono(8.5, family: typography.codeFont))
                        .foregroundStyle(p.text3)
                    Spacer()
                }
                .padding(.horizontal, Theme.size(8))
                .frame(height: Theme.size(20))
                .background(p.window)

                VStack(alignment: .leading, spacing: Theme.size(2)) {
                    HStack(spacing: Theme.size(4)) {
                        Text("$").foregroundStyle(p.ansi16[4].color)
                        Text("swift test").foregroundStyle(p.terminalText)
                    }
                    HStack(spacing: Theme.size(4)) {
                        Text("PASS").foregroundStyle(p.ansi16[2].color)
                        Text("9 tests in 0.04s").foregroundStyle(p.terminalText)
                    }
                }
                .font(Theme.mono(termSize, family: typography.codeFont))
                .fadingLine()
                .padding(.horizontal, Theme.size(8))
                .padding(.vertical, Theme.size(6))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(p.terminal)
            }
            .frame(width: Theme.size(198))
    }

    private func previewDiffRow(
        _ num: String, _ mark: String, _ text: String, color: Color, bg: Color, size: CGFloat
    ) -> some View {
        HStack(spacing: Theme.size(4)) {
            Text(num).foregroundStyle(palette.text3).frame(width: Theme.size(14), alignment: .trailing)
            Text(mark).foregroundStyle(color).frame(width: Theme.size(7), alignment: .leading)
            Text(text).foregroundStyle(color).fadingLine()
        }
        .font(Theme.mono(size, family: typography.codeFont))
        .padding(.horizontal, Theme.size(6))
        .padding(.vertical, Theme.size(1))
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(bg)
    }
}

// MARK: - Theme tile (98 × 64)

/// One theme in Appearance's row: its tiny window in its own colours and its name below; the chosen one has the silver
/// ring and its name in t1. A right click opens its actions: Customize as Copy and Duplicate for a built-in theme,
/// and Edit, Duplicate, Rename and Delete for a custom one.
struct ThemeTile: View {
    let theme: AppTheme
    let palette: ResolvedPalette
    let chosen: Bool
    let active: Bool
    let compatible: Bool
    let canCreateCopy: Bool
    let onSelect: () -> Void
    let onCustomize: () -> Void
    let onDuplicate: () -> Void
    let onRename: (() -> Void)?
    let onDelete: (() -> Void)?

    @Environment(RowMenu.self) private var rowMenu

    private var tileID: String { "settings.appearance.theme.\(theme.id)" }

    private var polarityDescription: String {
        theme.supportsBoth ? "\(palette.polarity.label) theme" : "\(theme.primaryPolarity.label)-only theme"
    }

    var body: some View {
        Button(action: onSelect) {
            VStack(spacing: Theme.size(7)) {
                PreviewRing(chosen: chosen, radius: Theme.size(7)) {
                    MiniWindow(palette: palette)
                }
                .opacity(compatible ? 1 : Theme.disabledOpacity)
                SettingsItemName(active: active) {
                    Text(theme.name.displaySafe)
                        .font(Theme.ui(12.5)).modifier(SettingsLineBox(fontSize: 12.5))
                        .foregroundStyle(chosen ? Theme.text : Theme.text2)
                        .fadingLine()
                        .opacity(compatible ? 1 : Theme.disabledOpacity)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .pointerStyle(chosen || !compatible ? .default : .link)
        .disabled(!compatible)
        .help(compatible ? "" : "A \(theme.primaryPolarity.label.lowercased())-only theme: switch to the \(theme.primaryPolarity.label) slot to use it.")
        .accessibilityLabel([theme.name, polarityDescription, active ? "Active" : nil].compactMap { $0 }.joined(separator: ", "))
        .accessibilityValue(theme.isBuiltIn ? "" : "Custom")
        .accessibilityAddTraits(chosen ? .isSelected : [])
        .accessibilityIdentifier(tileID)
        .accessibilityActions {
            ForEach(menuItems(), id: \.id) { item in
                Button(item.title) { item.perform() }
                    .accessibilityIdentifier("\(item.id)Action")
            }
        }
        .onRightClick { point in
            let items = menuItems()
            guard !items.isEmpty else { return }
            rowMenu.toggle(CGRect(origin: point, size: .zero), owner: tileID, items: items)
        }
    }

    private func menuItems() -> [RowMenu.Item] {
        var items: [RowMenu.Item] = []
        if !theme.isBuiltIn || canCreateCopy {
            items.append(
                RowMenu.Item(
                    id: "\(tileID).edit", title: theme.isBuiltIn ? "Customize as Copy" : "Edit",
                    symbol: "slider.horizontal.3", destructive: false, perform: onCustomize))
        }
        if canCreateCopy {
            items.append(
                RowMenu.Item(
                    id: "\(tileID).duplicate", title: "Duplicate", symbol: PanelSymbol.copy, destructive: false,
                    perform: onDuplicate))
        }
        if let onRename {
            items.append(
                RowMenu.Item(
                    id: "\(tileID).rename", title: "Rename", symbol: "pencil", destructive: false, perform: onRename))
        }
        if let onDelete {
            items.append(
                RowMenu.Item(
                    id: "\(tileID).delete", title: "Delete", symbol: PanelSymbol.remove, destructive: true,
                    perform: onDelete))
        }
        return items
    }
}
