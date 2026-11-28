import AppKit
import CodeConnectKit
import SwiftUI

/// In-memory session state for editing a custom theme without touching `AppearanceStore` until Save.
struct ThemeEditorSession: Identifiable, Equatable {
    let id = UUID()
    let initial: AppTheme
    let basePaletteLight: ThemePalette
    let basePaletteDark: ThemePalette
    let editingPolarity: ThemePolarity
    let isNew: Bool
}

/// In-place custom theme editor inside Settings › Appearance.
///
/// All edits live strictly in `@State private var draft` and render live at 120 Hz inside the pinned
/// `AppearancePreviewStage`. Global `AppearanceStore` is untouched until explicit Save, eliminating
/// hidden-workspace drag overhead and preventing self-lockout if a user picks unreadable colors.
struct ThemeEditor: View {
    let session: ThemeEditorSession
    @Binding var pendingNavigation: SettingsNavigationTarget?
    let onClose: () -> Void
    let onSave: (AppTheme) -> Void
    let onNavigate: (SettingsNavigationTarget) -> Void

    @Environment(AppearanceStore.self) private var store
    @State private var draft: AppTheme
    @State private var polarity: ThemePolarity
    @State private var showAdvanced = false
    @State private var confirmingDiscard = false
    @State private var deferredNavigation: SettingsNavigationTarget?
    @State private var confirmingReset = false
    @State private var confirmingLowContrast = false
    @State private var contrastAnnounceTask: Task<Void, Never>?
    @FocusState private var nameFocused: Bool

    init(
        session: ThemeEditorSession,
        pendingNavigation: Binding<SettingsNavigationTarget?>,
        onClose: @escaping () -> Void,
        onSave: @escaping (AppTheme) -> Void,
        onNavigate: @escaping (SettingsNavigationTarget) -> Void
    ) {
        self.session = session
        _pendingNavigation = pendingNavigation
        self.onClose = onClose
        self.onSave = onSave
        self.onNavigate = onNavigate
        _draft = State(initialValue: session.initial)
        _polarity = State(initialValue: session.editingPolarity)
        #if DEBUG
            _showAdvanced = State(initialValue: RenderWindow.opensThemeEditorAdvanced)
        #endif
    }

    private var isDirty: Bool { draft != session.initial }

    private var canSave: Bool {
        !AppTheme.sanitizedName(draft.name).isEmpty && (session.isNew || isDirty)
    }

    private var currentPalette: ThemePalette {
        draft.palette(for: polarity)
    }

    private var basePalette: ThemePalette {
        polarity == .dark ? session.basePaletteDark : session.basePaletteLight
    }

    private var previewResolved: ResolvedPalette {
        ResolvedPalette(
            palette: currentPalette,
            polarity: polarity,
            isLegacyDefaultDark: false,
            increasedContrast: store.effectiveIncreasedContrast
        )
    }

    private var allChecks: [ThemePalette.ContrastCheck] {
        var checks: [ThemePalette.ContrastCheck] = []
        if let dark = draft.dark { checks += dark.contrastChecks(isDark: true) }
        if let light = draft.light { checks += light.contrastChecks(isDark: false) }
        return checks
    }

    private var currentChecks: [ThemePalette.ContrastCheck] {
        currentPalette.contrastChecks(isDark: polarity == .dark)
    }

    private var currentFailingChecks: [ThemePalette.ContrastCheck] {
        currentChecks.filter { !$0.passesAA }
    }

    private var criticalFailuresAcrossAllPolarities: [ThemePalette.ContrastCheck] {
        allChecks.filter(\.isCritical)
    }

    var body: some View {
        VStack(spacing: 0) {
            // Pinned top bar + live preview stage: stays visible while scrolling through Core and Advanced colors.
            VStack(alignment: .leading, spacing: 16) {
                headerBar

                AppearancePreviewStage(
                    palette: previewResolved,
                    typography: store.activeTypography,
                    themeName: AppTheme.sanitizedName(draft.name).isEmpty ? "Untitled Theme" : draft.name
                )
            }
            .frame(maxWidth: 640, alignment: .leading)
            .padding(.horizontal, 32)
            .padding(.top, 60)
            .padding(.bottom, 16)
            .frame(maxWidth: .infinity)

            Rectangle().fill(Theme.hairline).frame(height: 1)

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    nameAndPolarityRow

                    coreSurfaceGroup

                    coreCodeAndSignalGroup

                    advancedSection

                    if !currentFailingChecks.isEmpty {
                        contrastWarningFooter
                    }
                }
                .frame(maxWidth: 640, alignment: .leading)
                .padding(.horizontal, 32)
                .padding(.top, 16)
                .padding(.bottom, 32)
                .frame(maxWidth: .infinity)
            }
        }
        // Hold Esc while the editor is open so MainWindow never closes Settings underneath us.
        .focusedSceneValue(\.settingsHoldsEscape, true)
        .background {
            Button("Cancel Theme Editor") { requestClose() }
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("settings.appearance.editor.esc")
                .opacity(0)
                .allowsHitTesting(false)
        }
        .onChange(of: pendingNavigation) { _, requested in
            guard let requested else { return }
            pendingNavigation = nil
            if isDirty {
                deferredNavigation = requested
                confirmingDiscard = true
            } else {
                onNavigate(requested)
            }
        }
        .onChange(of: currentFailingChecks.count) { oldCount, newCount in
            scheduleContrastAnnouncement(oldCount: oldCount, newCount: newCount)
        }
        .onDisappear {
            contrastAnnounceTask?.cancel()
        }
        #if DEBUG
            .onAppear {
                if RenderWindow.forcesLowContrastDemo {
                    mutateCurrentPalette { $0.text = ThemeColor(0x35353A) }
                }
            }
        #endif
        .confirmation(Binding(get: { confirmingDiscard ? true : nil }, set: { confirmingDiscard = $0 != nil })) { _ in
            Confirmation(
                title: "Discard changes to “\(displayName)”?",
                message: "Your unsaved color edits will be lost.",
                answers: [
                    .init(title: "Keep Editing", kind: .cancel, id: "settings.appearance.editor.discard.cancel") {
                        deferredNavigation = nil
                    },
                    .init(title: "Discard", kind: .destructive, id: "settings.appearance.editor.discard.confirm") {
                        if let nav = deferredNavigation {
                            deferredNavigation = nil
                            onNavigate(nav)
                        } else {
                            onClose()
                        }
                    },
                ]
            )
        }
        .confirmation(Binding(get: { confirmingReset ? true : nil }, set: { confirmingReset = $0 != nil })) { _ in
            Confirmation(
                title: "Reset \(polarity.label) colors?",
                message: "Every customized color in this \(polarity.label.lowercased()) palette returns to its starting value.",
                answers: [
                    .init(title: "Cancel", kind: .cancel, id: "settings.appearance.editor.reset.cancel"),
                    .init(title: "Reset", kind: .destructive, id: "settings.appearance.editor.reset.confirm") {
                        mutateCurrentPalette { $0 = basePalette }
                    },
                ]
            )
        }
        .confirmation(Binding(get: { confirmingLowContrast ? true : nil }, set: { confirmingLowContrast = $0 != nil })) { _ in
            Confirmation(
                title: "Low contrast may be hard to read",
                message: "Some text colors have less than 3:1 contrast against their background. Fix contrast automatically, or save anyway?",
                answers: [
                    .init(title: "Cancel", kind: .cancel, id: "settings.appearance.editor.lowContrast.cancel"),
                    .init(title: "Save Anyway", kind: .destructive, id: "settings.appearance.editor.lowContrast.saveAnyway") {
                        onSave(draft)
                    },
                    .init(title: "Fix & Save", kind: .plain, id: "settings.appearance.editor.lowContrast.fixAndSave") {
                        autoFixAllPolarities()
                        onSave(draft)
                    },
                ]
            )
        }
    }

    private var displayName: String {
        let cleaned = AppTheme.sanitizedName(draft.name)
        return cleaned.isEmpty ? "Custom Theme" : cleaned.displaySafe
    }

    // MARK: - Header & Metadata

    private var headerBar: some View {
        HStack(spacing: 10) {
            Button(action: requestClose) {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 10.5, weight: .semibold))
                        .accessibilityHidden(true)
                    Text("Appearance")
                        .font(Theme.ui(13, .medium))
                }
                .foregroundStyle(Theme.text2)
                .padding(.horizontal, 6)
                .frame(height: 26)
                .contentShape(Rectangle())
            }
            .buttonStyle(.hover(radius: 6, id: "settings.appearance.editor.back"))
            .accessibilityLabel("Back to Appearance")
            .accessibilityIdentifier("settings.appearance.editor.back")

            Spacer()

            if currentPalette != basePalette {
                ActionButton(title: "Reset", key: nil, prominent: false, id: "settings.appearance.editor.reset") {
                    confirmingReset = true
                }
            }

            ActionButton(title: "Cancel", key: "Esc", prominent: false, id: "settings.appearance.editor.cancel") {
                requestClose()
            }

            ActionButton(title: "Save", key: "⌘S", prominent: true, id: "settings.appearance.editor.save") {
                attemptSave()
            }
            .keyboardShortcut("s", modifiers: .command)
            .disabled(!canSave)
        }
    }

    private var nameAndPolarityRow: some View {
        HStack(spacing: 12) {
            TextField("", text: $draft.name, prompt: Text("Theme name").foregroundStyle(Theme.text3))
                .textFieldStyle(.plain)
                .font(Theme.ui(13, .medium))
                .foregroundStyle(Theme.text)
                .focused($nameFocused)
                .padding(.horizontal, 10)
                .frame(height: 30)
                .frame(maxWidth: 240)
                .background(Theme.code, in: RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Theme.hairline))
                .onExitCommand { nameFocused = false }
                .accessibilityLabel("Theme name")
                .accessibilityIdentifier("settings.appearance.editor.name")

            Spacer()

            if draft.supportsBoth {
                HStack(spacing: 8) {
                    SegmentedTrack(
                        options: [ThemePolarity.light, .dark],
                        chosen: polarity,
                        fill: Theme.boxFill,
                        id: { "settings.appearance.editor.polarity.\($0.rawValue)" },
                        choose: { polarity = $0 }
                    ) { option, chosen in
                        HStack(spacing: 5) {
                            Image(systemName: option == .light ? "sun.max" : "moon")
                                .font(.system(size: 10))
                                .accessibilityHidden(true)
                            Text(option.label)
                                .font(Theme.ui(12, chosen ? .medium : .regular))
                        }
                        .foregroundStyle(chosen ? Theme.text : Theme.text3)
                        .padding(.horizontal, 10)
                        .frame(height: 24)
                    }
                    .fixedSize()

                    Button {
                        removeCurrentPolarityVariant()
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.text3)
                            .frame(width: 26, height: 26)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.hover(radius: 6, id: "settings.appearance.editor.removeVariant"))
                    .help("Remove \(polarity.label) variant")
                    .accessibilityLabel("Remove \(polarity.label) variant")
                    .accessibilityIdentifier("settings.appearance.editor.removeVariant")
                }
            } else {
                let missing: ThemePolarity = draft.dark == nil ? .dark : .light
                HStack(spacing: 8) {
                    Text("\(polarity.label) theme")
                        .font(Theme.ui(12))
                        .foregroundStyle(Theme.text3)
                    ActionButton(
                        title: "Add \(missing.label) Variant",
                        key: nil,
                        prominent: false,
                        id: "settings.appearance.editor.addVariant"
                    ) {
                        if missing == .dark {
                            draft.dark = session.basePaletteDark
                        } else {
                            draft.light = session.basePaletteLight
                        }
                        polarity = missing
                    }
                }
            }
        }
    }

    // MARK: - Tier 1 Core Color Groups (8 Understandable Roles)

    private var coreSurfaceGroup: some View {
        let p = currentPalette
        let base = basePalette
        return SettingsGroup(title: "Surfaces & Text") {
            ColorTokenRow(
                id: "window",
                title: "Background",
                subtitle: "Window canvas and conversation ground.",
                value: p.window,
                isModified: p.window != base.window,
                contrastRatio: p.text.contrastRatio(against: p.window),
                contrastRole: "Primary text on Background",
                onChange: { color in mutateCurrentPalette { $0.window = color } },
                onReset: { mutateCurrentPalette { $0.window = base.window } },
                onFixContrast: { fixTextVsSurface(\.window) }
            )
            ColorTokenRow(
                id: "sidebar",
                title: "Sidebar",
                subtitle: "Session list and Settings navigation rail.",
                value: p.sidebar,
                isModified: p.sidebar != base.sidebar,
                contrastRatio: p.text.contrastRatio(against: p.sidebar),
                contrastRole: "Primary text on Sidebar",
                onChange: { color in mutateCurrentPalette { $0.sidebar = color } },
                onReset: { mutateCurrentPalette { $0.sidebar = base.sidebar } },
                onFixContrast: { fixTextVsSurface(\.sidebar) }
            )
            ColorTokenRow(
                id: "text",
                title: "Primary text",
                subtitle: "Conversation prose, headings, and labels.",
                value: p.text,
                isModified: p.text != base.text,
                contrastRatio: p.text.contrastRatio(against: p.window),
                contrastRole: "Primary text on Background",
                onChange: { color in mutateCurrentPalette { $0.text = color } },
                onReset: { mutateCurrentPalette { $0.text = base.text } },
                onFixContrast: { fixTextVsSurface(\.window) }
            )
            ColorTokenRow(
                id: "accent",
                title: "Accent",
                subtitle: "Primary actions, Submit button, links, and active borders.",
                value: p.accent,
                isModified: p.accent != base.accent,
                contrastRatio: p.effectiveOnAccent().contrastRatio(against: p.accent),
                contrastRole: "Button label on Accent",
                onChange: { color in mutateCurrentPalette { $0.accent = color; $0.link = nil } },
                onReset: { mutateCurrentPalette { $0.accent = base.accent; $0.link = base.link } },
                onFixContrast: {
                    mutateCurrentPalette { pal in
                        let fixed = ThemeColor.guaranteeContrast(
                            foreground: pal.effectiveOnAccent(), background: pal.accent,
                            minRatio: 4.6, preferDarkSurface: polarity == .light
                        )
                        pal.onAccent = fixed.foreground
                        pal.accent = fixed.background
                    }
                }
            )
        }
    }

    private var coreCodeAndSignalGroup: some View {
        let p = currentPalette
        let base = basePalette
        let res = previewResolved
        return SettingsGroup(title: "Code & Meaning") {
            ColorTokenRow(
                id: "code",
                title: "Code & terminal",
                subtitle: "Code blocks, diffs, fields, and derived terminal ground.",
                value: p.code,
                isModified: p.code != base.code,
                contrastRatio: p.text.contrastRatio(against: p.code),
                contrastRole: "Primary text on Code",
                onChange: { color in mutateCurrentPalette { $0.code = color; $0.diffAddBg = nil; $0.diffRemoveBg = nil } },
                onReset: { mutateCurrentPalette { $0.code = base.code; $0.diffAddBg = base.diffAddBg; $0.diffRemoveBg = base.diffRemoveBg } },
                onFixContrast: { fixTextVsSurface(\.code) }
            )
            ColorTokenRow(
                id: "amber",
                title: "Attention",
                subtitle: "Pending approvals, warnings, and sessions that need you.",
                value: p.amber,
                isModified: p.amber != base.amber,
                contrastRatio: p.amber.contrastRatio(against: p.window),
                contrastRole: "Attention on Background",
                onChange: { color in mutateCurrentPalette { $0.amber = color } },
                onReset: { mutateCurrentPalette { $0.amber = base.amber } },
                onFixContrast: {
                    mutateCurrentPalette { $0.amber = $0.amber.adjustedForContrast(against: $0.window, minRatio: 4.6) }
                }
            )
            ColorTokenRow(
                id: "green",
                title: "Added & success",
                subtitle: "Added diff lines and passed checks.",
                value: p.green,
                isModified: p.green != base.green,
                contrastRatio: p.green.contrastRatio(against: res.diffAddBgColor),
                contrastRole: "Added text on diff tint",
                onChange: { color in mutateCurrentPalette { $0.green = color; $0.diffAddBg = nil } },
                onReset: { mutateCurrentPalette { $0.green = base.green; $0.diffAddBg = base.diffAddBg } },
                onFixContrast: {
                    mutateCurrentPalette {
                        let bg = ResolvedPalette(palette: $0, polarity: polarity).diffAddBgColor
                        $0.green = $0.green.adjustedForContrast(against: bg, minRatio: 4.6)
                    }
                }
            )
            ColorTokenRow(
                id: "red",
                title: "Removed & error",
                subtitle: "Removed diff lines, failures, and destructive actions.",
                value: p.red,
                isModified: p.red != base.red,
                contrastRatio: p.red.contrastRatio(against: res.diffRemoveBgColor),
                contrastRole: "Removed text on diff tint",
                onChange: { color in mutateCurrentPalette { $0.red = color; $0.diffRemoveBg = nil } },
                onReset: { mutateCurrentPalette { $0.red = base.red; $0.diffRemoveBg = base.diffRemoveBg } },
                onFixContrast: {
                    mutateCurrentPalette {
                        let bg = ResolvedPalette(palette: $0, polarity: polarity).diffRemoveBgColor
                        $0.red = $0.red.adjustedForContrast(against: bg, minRatio: 4.6)
                    }
                }
            )
        }
    }

    // MARK: - Tier 2 Advanced Disclosure (7 Live Optional Overrides)

    private var advancedSection: some View {
        let p = currentPalette
        let dark = polarity == .dark
        return VStack(alignment: .leading, spacing: 10) {
            Button {
                showAdvanced.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: showAdvanced ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Theme.text3)
                        .frame(width: 12)
                        .accessibilityHidden(true)
                    Text("Advanced colors")
                        .font(Theme.ui(12, .semibold))
                        .foregroundStyle(Theme.text2)
                    Text("Optional overrides for elevated surfaces, muted text, and terminal")
                        .font(Theme.ui(11.5))
                        .foregroundStyle(Theme.text3)
                        .lineLimit(1)
                    Spacer()
                }
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.hover(bare: true, id: "settings.appearance.editor.advanced"))
            .accessibilityIdentifier("settings.appearance.editor.advanced")

            if showAdvanced {
                let base = basePalette
                SettingsGroup {
                    ColorTokenRow(
                        id: "raised",
                        title: "Elevated surface",
                        subtitle: "Your message bubbles, chips, and attachment tiles.",
                        value: p.effectiveRaised(isDark: dark),
                        isAuto: p.raised == nil,
                        isModified: p.raised != base.raised,
                        contrastRatio: p.text.contrastRatio(against: p.effectiveRaised(isDark: dark)),
                        contrastRole: "Primary text on Elevated surface",
                        onChange: { color in mutateCurrentPalette { $0.raised = color } },
                        onReset: { mutateCurrentPalette { $0.raised = base.raised } },
                        onFixContrast: {
                            mutateCurrentPalette { pal in
                                let fixed = ThemeColor.guaranteeContrast(
                                    foreground: pal.text, background: pal.effectiveRaised(isDark: dark),
                                    minRatio: 4.6, preferDarkSurface: dark
                                )
                                pal.raised = fixed.background
                            }
                        }
                    )
                    ColorTokenRow(
                        id: "sheet",
                        title: "Popover & sheet",
                        subtitle: "Dropdown menus, dialogs, and Add Computer sheet.",
                        value: p.effectiveSheet(isDark: dark),
                        isAuto: p.sheet == nil,
                        isModified: p.sheet != base.sheet,
                        contrastRatio: p.text.contrastRatio(against: p.effectiveSheet(isDark: dark)),
                        contrastRole: "Primary text on Popover & sheet",
                        onChange: { color in mutateCurrentPalette { $0.sheet = color } },
                        onReset: { mutateCurrentPalette { $0.sheet = base.sheet } },
                        onFixContrast: {
                            mutateCurrentPalette { pal in
                                let fixed = ThemeColor.guaranteeContrast(
                                    foreground: pal.text, background: pal.effectiveSheet(isDark: dark),
                                    minRatio: 4.6, preferDarkSurface: dark
                                )
                                pal.sheet = fixed.background
                            }
                        }
                    )
                    ColorTokenRow(
                        id: "text2",
                        title: "Secondary text",
                        subtitle: "Supporting labels, diffs context, and timestamps.",
                        value: p.effectiveText2(isDark: dark),
                        isAuto: p.text2 == nil,
                        isModified: p.text2 != base.text2,
                        contrastRatio: p.effectiveText2(isDark: dark).contrastRatio(against: p.window),
                        contrastRole: "Secondary text on Background",
                        onChange: { color in mutateCurrentPalette { $0.text2 = color } },
                        onReset: { mutateCurrentPalette { $0.text2 = base.text2 } },
                        onFixContrast: {
                            mutateCurrentPalette {
                                $0.text2 = $0.effectiveText2(isDark: dark).adjustedForContrast(against: $0.window, minRatio: 4.6)
                            }
                        }
                    )
                    ColorTokenRow(
                        id: "text3",
                        title: "Muted text",
                        subtitle: "Section headings, line numbers, and quiet metadata.",
                        value: p.effectiveText3(isDark: dark),
                        isAuto: p.text3 == nil,
                        isModified: p.text3 != base.text3,
                        contrastRatio: p.effectiveText3(isDark: dark).contrastRatio(against: p.window),
                        contrastRole: "Muted text on Background",
                        onChange: { color in mutateCurrentPalette { $0.text3 = color } },
                        onReset: { mutateCurrentPalette { $0.text3 = base.text3 } },
                        onFixContrast: {
                            mutateCurrentPalette {
                                $0.text3 = $0.effectiveText3(isDark: dark).adjustedForContrast(against: $0.window, minRatio: 4.6)
                            }
                        }
                    )
                    ColorTokenRow(
                        id: "terminal",
                        title: "Terminal background",
                        subtitle: "Embedded shell surface.",
                        value: p.effectiveTerminal(isDark: dark),
                        isAuto: p.terminal == nil,
                        isModified: p.terminal != base.terminal,
                        contrastRatio: p.effectiveTerminalText(isDark: dark).contrastRatio(against: p.effectiveTerminal(isDark: dark)),
                        contrastRole: "Terminal text on Terminal background",
                        onChange: { color in mutateCurrentPalette { $0.terminal = color } },
                        onReset: { mutateCurrentPalette { $0.terminal = base.terminal } },
                        onFixContrast: { fixTerminalContrast() }
                    )
                    ColorTokenRow(
                        id: "terminalText",
                        title: "Terminal text",
                        subtitle: "Default shell foreground and caret.",
                        value: p.effectiveTerminalText(isDark: dark),
                        isAuto: p.terminalText == nil,
                        isModified: p.terminalText != base.terminalText,
                        contrastRatio: p.effectiveTerminalText(isDark: dark).contrastRatio(against: p.effectiveTerminal(isDark: dark)),
                        contrastRole: "Terminal text on Terminal background",
                        onChange: { color in mutateCurrentPalette { $0.terminalText = color } },
                        onReset: { mutateCurrentPalette { $0.terminalText = base.terminalText } },
                        onFixContrast: { fixTerminalContrast() }
                    )
                    ColorTokenRow(
                        id: "onAccent",
                        title: "On accent text",
                        subtitle: "Label color drawn over prominent Accent buttons.",
                        value: p.effectiveOnAccent(),
                        isAuto: p.onAccent == nil,
                        isModified: p.onAccent != base.onAccent,
                        contrastRatio: p.effectiveOnAccent().contrastRatio(against: p.accent),
                        contrastRole: "On accent text on Accent",
                        onChange: { color in mutateCurrentPalette { $0.onAccent = color } },
                        onReset: { mutateCurrentPalette { $0.onAccent = base.onAccent } },
                        onFixContrast: {
                            mutateCurrentPalette {
                                $0.onAccent = $0.effectiveOnAccent().adjustedForContrast(against: $0.accent, minRatio: 4.6)
                            }
                        }
                    )
                }
            }
        }
    }

    private var contrastWarningFooter: some View {
        let count = currentFailingChecks.count
        let noun = count == 1 ? "color pair is" : "color pairs are"
        return HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 12))
                .foregroundStyle(Theme.amber)
                .accessibilityHidden(true)
            Text("\(count) \(noun) below WCAG AA contrast (4.5:1).")
                .font(Theme.ui(12))
                .foregroundStyle(Theme.amber)
            Spacer()
            ActionButton(title: "Fix All", key: nil, prominent: false, small: true, id: "settings.appearance.editor.fixAll") {
                autoFix(polarity: polarity)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Theme.boxFill, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.amber.opacity(0.35)))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.appearance.editor.contrastFooter")
    }

    // MARK: - Helpers

    private func mutateCurrentPalette(_ mutate: (inout ThemePalette) -> Void) {
        var pal = currentPalette
        mutate(&pal)
        if polarity == .dark {
            draft.dark = pal
        } else {
            draft.light = pal
        }
    }

    private func removeCurrentPolarityVariant() {
        guard draft.supportsBoth else { return }
        if polarity == .dark {
            draft.dark = nil
            polarity = .light
        } else {
            draft.light = nil
            polarity = .dark
        }
    }

    private func fixTextVsSurface(_ keyPath: WritableKeyPath<ThemePalette, ThemeColor>) {
        let dark = polarity == .dark
        mutateCurrentPalette { pal in
            let fixed = ThemeColor.guaranteeContrast(
                foreground: pal.text, background: pal[keyPath: keyPath],
                minRatio: 4.6, preferDarkSurface: dark
            )
            pal.text = fixed.foreground
            pal[keyPath: keyPath] = fixed.background
        }
    }

    private func fixTerminalContrast() {
        let dark = polarity == .dark
        mutateCurrentPalette { pal in
            let fixed = ThemeColor.guaranteeContrast(
                foreground: pal.effectiveTerminalText(isDark: dark),
                background: pal.effectiveTerminal(isDark: dark),
                minRatio: 4.6, preferDarkSurface: dark
            )
            pal.terminalText = fixed.foreground
            pal.terminal = fixed.background
        }
    }

    private func autoFix(polarity target: ThemePolarity) {
        let dark = target == .dark
        guard var pal = (dark ? draft.dark : draft.light) else { return }
        let textWin = ThemeColor.guaranteeContrast(
            foreground: pal.text, background: pal.window, minRatio: 4.6, preferDarkSurface: dark)
        pal.text = textWin.foreground
        pal.window = textWin.background

        let textSide = ThemeColor.guaranteeContrast(
            foreground: pal.text, background: pal.sidebar, minRatio: 4.6, preferDarkSurface: dark)
        pal.sidebar = textSide.background

        let textCode = ThemeColor.guaranteeContrast(
            foreground: pal.text, background: pal.code, minRatio: 4.6, preferDarkSurface: dark)
        pal.code = textCode.background

        if let raised = pal.raised {
            pal.raised = ThemeColor.guaranteeContrast(
                foreground: pal.text, background: raised, minRatio: 4.6, preferDarkSurface: dark).background
        }
        if let sheet = pal.sheet {
            pal.sheet = ThemeColor.guaranteeContrast(
                foreground: pal.text, background: sheet, minRatio: 4.6, preferDarkSurface: dark).background
        }
        if let t2 = pal.text2 {
            pal.text2 = t2.adjustedForContrast(against: pal.window, minRatio: 4.6)
        }
        if let t3 = pal.text3 {
            pal.text3 = t3.adjustedForContrast(against: pal.window, minRatio: 4.6)
        }
        let term = ThemeColor.guaranteeContrast(
            foreground: pal.effectiveTerminalText(isDark: dark),
            background: pal.effectiveTerminal(isDark: dark),
            minRatio: 4.6, preferDarkSurface: dark)
        if pal.terminal != nil || pal.terminalText != nil || pal.effectiveTerminalText(isDark: dark).contrastRatio(against: pal.effectiveTerminal(isDark: dark)) < 4.5 {
            pal.terminalText = term.foreground
            pal.terminal = term.background
        }
        let onAcc = ThemeColor.guaranteeContrast(
            foreground: pal.effectiveOnAccent(), background: pal.accent, minRatio: 4.6, preferDarkSurface: !dark)
        pal.onAccent = onAcc.foreground
        pal.accent = onAcc.background
        pal.link = nil

        pal.amber = pal.amber.adjustedForContrast(against: pal.window, minRatio: 4.6)
        let res = ResolvedPalette(palette: pal, polarity: target)
        pal.green = pal.green.adjustedForContrast(against: res.diffAddBgColor, minRatio: 4.6)
        pal.red = pal.red.adjustedForContrast(against: res.diffRemoveBgColor, minRatio: 4.6)

        if dark { draft.dark = pal } else { draft.light = pal }
    }

    private func autoFixAllPolarities() {
        if draft.dark != nil { autoFix(polarity: .dark) }
        if draft.light != nil { autoFix(polarity: .light) }
    }

    private func requestClose() {
        if isDirty {
            confirmingDiscard = true
        } else {
            onClose()
        }
    }

    private func attemptSave() {
        guard canSave else { return }
        if !criticalFailuresAcrossAllPolarities.isEmpty {
            confirmingLowContrast = true
        } else {
            onSave(draft)
        }
    }

    private func scheduleContrastAnnouncement(oldCount: Int, newCount: Int) {
        guard oldCount != newCount else { return }
        contrastAnnounceTask?.cancel()
        contrastAnnounceTask = Task {
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            let message = newCount == 0
                ? "All color pairs now meet WCAG AA contrast."
                : "\(newCount) color \(newCount == 1 ? "pair is" : "pairs are") below WCAG AA contrast."
            NSAccessibility.post(
                element: NSApp.mainWindow as Any,
                notification: .announcementRequested,
                userInfo: [
                    .announcement: message,
                    .priority: NSAccessibilityPriorityLevel.medium,
                ]
            )
        }
    }
}

// MARK: - Single Color Token Row + Native `closesPanel` sRGB Color Popover + Eyedropper

private struct ColorTokenRow: View {
    let id: String
    let title: String
    let subtitle: String
    let value: ThemeColor
    var isAuto = false
    let isModified: Bool
    let contrastRatio: Double?
    let contrastRole: String
    let onChange: (ThemeColor) -> Void
    let onReset: () -> Void
    let onFixContrast: () -> Void

    @State private var hexInput: String
    @State private var pickerOpen = false
    @State private var hovered = false
    @FocusState private var hexFocused: Bool

    init(
        id: String, title: String, subtitle: String, value: ThemeColor,
        isAuto: Bool = false, isModified: Bool, contrastRatio: Double?, contrastRole: String,
        onChange: @escaping (ThemeColor) -> Void, onReset: @escaping () -> Void, onFixContrast: @escaping () -> Void
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.value = value
        self.isAuto = isAuto
        self.isModified = isModified
        self.contrastRatio = contrastRatio
        self.contrastRole = contrastRole
        self.onChange = onChange
        self.onReset = onReset
        self.onFixContrast = onFixContrast
        _hexInput = State(initialValue: value.hexString)
    }

    private var controlID: String { "settings.appearance.editor.color.\(id)" }

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(title)
                        .font(Theme.ui(13))
                        .foregroundStyle(Theme.text)
                    if isAuto {
                        Text("Auto")
                            .font(Theme.ui(10, .medium))
                            .foregroundStyle(Theme.text3)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Theme.buttonFill, in: Capsule())
                    }
                }
                Text(subtitle)
                    .font(Theme.ui(11.5))
                    .foregroundStyle(Theme.text3)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 8)

            contrastIndicator

            TextField("", text: $hexInput, prompt: Text("#000000").foregroundStyle(Theme.text3))
                .accessibilityLabel("\(title) hex value")
                .accessibilityIdentifier("\(controlID).hex")
                .textFieldStyle(.plain)
                .font(Theme.mono(11.5))
                .foregroundStyle(Theme.text)
                .focused($hexFocused)
                .padding(.horizontal, 7)
                .frame(width: 74, height: 26)
                .background(Theme.code, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.hairline))
                .onSubmit { commitHex() }
                .onExitCommand {
                    hexInput = value.hexString
                    hexFocused = false
                }
                .onChange(of: hexFocused) { _, focused in
                    if !focused { commitHex() }
                }
                .onChange(of: value) { _, next in
                    if !hexFocused { hexInput = next.hexString }
                }

            Button { pickerOpen.toggle() } label: {
                RoundedRectangle(cornerRadius: 6)
                    .fill(value.color)
                    .frame(width: 26, height: 26)
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.gray.opacity(0.32), lineWidth: 1))
                    .overlay(RoundedRectangle(cornerRadius: 6).inset(by: -1).strokeBorder(Theme.hairline, lineWidth: 1))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.hover(radius: 6, over: true, id: "\(controlID).swatch"))
            .accessibilityLabel("\(title) color")
            .accessibilityValue(value.hexString)
            .accessibilityHint("Opens color picker")
            .accessibilityIdentifier("\(controlID).swatch")
            .popover(isPresented: $pickerOpen, arrowEdge: .trailing) {
                ThemeRoot(
                    content: ColorPopover(
                        title: title,
                        color: value,
                        onChange: { next in
                            hexInput = next.hexString
                            onChange(next)
                        }
                    )
                )
                .environment(AppearanceStore.shared)
                .preferredColorScheme(AppearanceStore.shared.preferredColorScheme)
                .presentationBackground(Theme.sheet)
            }

            ZStack {
                if isModified {
                    Button(action: onReset) {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(Theme.text3)
                            .frame(width: 20, height: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.hover(radius: 5, id: "\(controlID).reset"))
                    .help(isAuto ? "Auto" : "Reset \(title)")
                    .accessibilityLabel("Reset \(title)")
                    .accessibilityIdentifier("\(controlID).reset")
                }
            }
            .frame(width: 20, height: 20)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .onHover { hovered = $0 }
        .zIndex(pickerOpen ? 20 : 0)
    }

    @ViewBuilder
    private var contrastIndicator: some View {
        if let ratio = contrastRatio {
            if ratio < 4.5 {
                let critical = ratio < 3.0
                let tone = critical ? Theme.red : Theme.amber
                HStack(spacing: 4) {
                    Image(systemName: critical ? "exclamationmark.circle" : "exclamationmark.triangle")
                        .font(.system(size: 10))
                        .accessibilityHidden(true)
                    Text(String(format: "%.1f:1", ratio))
                        .font(Theme.mono(10.5).monospacedDigit())
                    Button("Fix", action: onFixContrast)
                        .buttonStyle(.hover(radius: 4, id: "\(controlID).fix"))
                        .font(Theme.ui(10.5, .semibold))
                        .padding(.horizontal, 5)
                        .frame(height: 18)
                        .background(tone.opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
                        .accessibilityLabel("Fix contrast for \(title)")
                        .accessibilityIdentifier("\(controlID).fix")
                }
                .foregroundStyle(tone)
                .help("\(contrastRole): \(String(format: "%.1f:1", ratio)) — WCAG AA recommends 4.5:1")
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Low contrast: \(contrastRole) is \(String(format: "%.1f", ratio)) to 1")
            } else if hovered {
                Text(String(format: "%.1f:1", ratio))
                    .font(Theme.mono(10.5).monospacedDigit())
                    .foregroundStyle(Theme.text3)
                    .help("\(contrastRole): \(String(format: "%.1f:1", ratio)) (WCAG AA pass)")
            }
        }
    }

    private func commitHex() {
        if let parsed = ThemeColor(hexString: hexInput) {
            hexInput = parsed.hexString
            if parsed != value { onChange(parsed) }
        } else {
            hexInput = value.hexString
        }
    }
}

/// Self-contained sRGB color popover built on CodeConnect's `menuCard()` + `closesPanel` infrastructure.
/// Includes 2D Saturation/Brightness canvas, Hue slider, curated quick-swatches, and native macOS
/// `NSColorSampler` eyedropper — zero floating `NSColorPanel` window leaks and pure sRGB math.
private struct ColorPopover: View {
    let title: String
    let color: ThemeColor
    let onChange: (ThemeColor) -> Void

    @State private var hue: Double
    @State private var saturation: Double
    @State private var brightness: Double

    private static let quickSwatches: [ThemeColor] = [
        ThemeColor(0x0C0C0E), ThemeColor(0x111113), ThemeColor(0x1C1C1F),
        ThemeColor(0xF8F8FA), ThemeColor(0xF7F4EE), ThemeColor(0xD8D8DC),
        ThemeColor(0x7FAFD8), ThemeColor(0x8E99F5), ThemeColor(0x6CB891),
        ThemeColor(0xD99164), ThemeColor(0xE9A23B), ThemeColor(0xE5636A),
    ]

    init(title: String, color: ThemeColor, onChange: @escaping (ThemeColor) -> Void) {
        self.title = title
        self.color = color
        self.onChange = onChange
        let hsb = color.hsb
        _hue = State(initialValue: hsb.hue)
        _saturation = State(initialValue: hsb.saturation)
        _brightness = State(initialValue: hsb.brightness)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(title)
                    .font(Theme.ui(11.5, .semibold))
                    .foregroundStyle(Theme.text2)
                Spacer()
                Text(color.hexString)
                    .font(Theme.mono(11))
                    .foregroundStyle(Theme.text3)
                Button(action: pickWithEyedropper) {
                    Image(systemName: "eyedropper")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.text2)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.hover(radius: 5, id: "settings.appearance.popover.eyedropper"))
                .help("Sample color from screen")
                .accessibilityLabel("Sample color from screen")
                .accessibilityIdentifier("settings.appearance.popover.eyedropper")
            }

            // 2D Saturation × Brightness pad
            GeometryReader { geo in
                let pureHue = ThemeColor(hue: hue, saturation: 1, brightness: 1).color
                ZStack {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(LinearGradient(colors: [.white, pureHue], startPoint: .leading, endPoint: .trailing))
                    RoundedRectangle(cornerRadius: 6)
                        .fill(LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom))
                    Circle()
                        .strokeBorder(.white, lineWidth: 1.5)
                        .background(Circle().fill(color.color))
                        .frame(width: 12, height: 12)
                        .shadow(color: .black.opacity(0.45), radius: 2, y: 1)
                        .position(
                            x: max(6, min(geo.size.width - 6, saturation * geo.size.width)),
                            y: max(6, min(geo.size.height - 6, (1 - brightness) * geo.size.height))
                        )
                }
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.hairline))
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { drag in
                            let s = min(max(drag.location.x / max(geo.size.width, 1), 0), 1)
                            let b = min(max(1 - drag.location.y / max(geo.size.height, 1), 0), 1)
                            saturation = s
                            brightness = b
                            emitHSB()
                        }
                )
            }
            .frame(height: 112)

            // Hue slider strip
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 5)
                        .fill(
                            LinearGradient(
                                colors: (0...6).map { ThemeColor(hue: Double($0) / 6.0, saturation: 1, brightness: 1).color },
                                startPoint: .leading, endPoint: .trailing
                            )
                        )
                        .frame(height: 10)
                        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Theme.hairline))
                    Circle()
                        .fill(.white)
                        .frame(width: 12, height: 12)
                        .overlay(Circle().strokeBorder(Color.black.opacity(0.3), lineWidth: 0.75))
                        .position(x: max(6, min(geo.size.width - 6, hue * geo.size.width)), y: geo.size.height / 2)
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { drag in
                            hue = min(max(drag.location.x / max(geo.size.width, 1), 0), 0.999)
                            emitHSB()
                        }
                )
            }
            .frame(height: 14)

            // Quick swatches
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 5), count: 6), spacing: 5) {
                ForEach(Self.quickSwatches, id: \.hex) { swatch in
                    Button {
                        applyColor(swatch)
                    } label: {
                        RoundedRectangle(cornerRadius: 4)
                            .fill(swatch.color)
                            .frame(height: 18)
                            .overlay(
                                RoundedRectangle(cornerRadius: 4)
                                    .strokeBorder(swatch == color ? Theme.accent : Theme.hairline, lineWidth: swatch == color ? 1.5 : 1)
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Color \(swatch.hexString)")
                    .accessibilityIdentifier("settings.appearance.popover.swatch.\(swatch.hexString)")
                }
            }
        }
        .padding(12)
        .frame(width: 224)
        .background(Theme.sheet)
        .onChange(of: color) { _, next in
            let nextHSB = next.hsb
            if ThemeColor(hue: hue, saturation: saturation, brightness: brightness) != next {
                hue = nextHSB.hue
                saturation = nextHSB.saturation
                brightness = nextHSB.brightness
            }
        }
    }

    private func emitHSB() {
        onChange(ThemeColor(hue: hue, saturation: saturation, brightness: brightness))
    }

    private func applyColor(_ next: ThemeColor) {
        let hsb = next.hsb
        hue = hsb.hue
        saturation = hsb.saturation
        brightness = hsb.brightness
        onChange(next)
    }

    private func pickWithEyedropper() {
        NSColorSampler().show { sampled in
            guard let srgb = sampled?.usingColorSpace(.sRGB) else { return }
            let picked = ThemeColor(
                red: Double(srgb.redComponent),
                green: Double(srgb.greenComponent),
                blue: Double(srgb.blueComponent)
            )
            applyColor(picked)
        }
    }
}
