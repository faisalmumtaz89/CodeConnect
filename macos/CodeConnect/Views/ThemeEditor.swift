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
/// All edits live in `@State private var draft` and render live inside the pinned
/// `AppearancePreviewStage`. `AppearanceStore` is untouched until Save, so unreadable colours never reach the rest
/// of the app.
struct ThemeEditor: View {
    let session: ThemeEditorSession
    @Binding var pendingNavigation: SettingsNavigationTarget?
    let onClose: () -> Void
    let onSave: (AppTheme) -> Void
    let onNavigate: (SettingsNavigationTarget) -> Void

    private enum ActiveModal: Hashable {
        case discard, reset, removeVariant, lowContrast
    }

    @Environment(AppearanceStore.self) private var store
    @Environment(ConfirmationQueue.self) private var asks
    @State private var draft: AppTheme
    @State private var polarity: ThemePolarity
    @State private var previewMode: AppearancePreviewMode = .workspace
    @State private var showAdvanced = false
    @State private var activeModal: ActiveModal?
    @State private var deferredNavigation: SettingsNavigationTarget?
    @State private var contrastAnnounceTask: Task<Void, Never>?
    @State private var focusedHexRow: String?
    @State private var activePopoverRow: String?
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
            _previewMode = State(initialValue: RenderWindow.opensStartPreview ? .startScreen : .workspace)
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

    private var allChecks: [ThemePalette.ContrastCheck] {
        var checks: [ThemePalette.ContrastCheck] = []
        if let dark = draft.dark { checks += dark.contrastChecks(isDark: true) }
        if let light = draft.light { checks += light.contrastChecks(isDark: false) }
        return checks
    }

    private var criticalFailuresAcrossAllPolarities: [ThemePalette.ContrastCheck] {
        allChecks.filter(\.isCritical)
    }

    private var editorOwnsEscape: Bool {
        !asks.isAsking && !nameFocused && focusedHexRow == nil && activePopoverRow == nil
    }

    var body: some View {
        let p = currentPalette
        let resolved = ResolvedPalette(palette: p, polarity: polarity, isLegacyDefaultDark: false)
        let failingChecks = p.contrastChecks(resolved: resolved).filter { !$0.passesAA }

        withEditorConfirmations(editorContent(palette: p, resolved: resolved, failingChecks: failingChecks))
    }

    @ViewBuilder
    private func editorContent(
        palette p: ThemePalette,
        resolved: ResolvedPalette,
        failingChecks: [ThemePalette.ContrastCheck]
    ) -> some View {
        VStack(spacing: 0) {
            // Pinned top bar + live preview stage (+ compact contrast alert bar when failing):
            // stays visible while scrolling through Core and Advanced color rows.
            VStack(alignment: .leading, spacing: 14) {
                headerBar(palette: p)

                AppearancePreviewStage(
                    palette: store.effectiveIncreasedContrast
                        ? ResolvedPalette(palette: p, polarity: polarity, isLegacyDefaultDark: false, increasedContrast: true)
                        : resolved,
                    typography: store.activeTypography,
                    themeName: AppTheme.sanitizedName(draft.name).isEmpty ? "Untitled Theme" : draft.name,
                    mode: previewMode
                )

                if !failingChecks.isEmpty {
                    contrastWarningBanner(count: failingChecks.count)
                }
            }
            .frame(maxWidth: 640, alignment: .leading)
            .padding(.horizontal, 32)
            .padding(.top, 60)
            .padding(.bottom, 16)
            .frame(maxWidth: .infinity)

            Rectangle().fill(Theme.hairline).frame(height: 1)

            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        nameAndPolarityRow

                        coreSurfaceGroup(palette: p)
                            .id("core-surface-\(polarity.rawValue)")

                        coreCodeAndSignalGroup(palette: p, resolved: resolved)
                            .id("core-code-\(polarity.rawValue)")

                        startScreenAnimationGroup(palette: p, resolved: resolved)
                            .id("start-animation-\(polarity.rawValue)")

                        advancedSection(palette: p, resolved: resolved)
                            .id("advanced-\(polarity.rawValue)")
                    }
                    .frame(maxWidth: 640, alignment: .leading)
                    .padding(.horizontal, 32)
                    .padding(.top, 16)
                    .padding(.bottom, 32)
                    .frame(maxWidth: .infinity)
                }
                #if DEBUG
                    .onAppear {
                        if RenderWindow.scrollsToAnimation {
                            proxy.scrollTo("start-animation-\(polarity.rawValue)", anchor: .center)
                        }
                    }
                #endif
            }
        }
        // Hold Esc while the editor is open so MainWindow never closes Settings underneath us.
        .focusedSceneValue(\.settingsHoldsEscape, true)
        .background {
            if editorOwnsEscape {
                Button("Cancel Theme Editor") { requestClose() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("settings.appearance.editor.esc")
                    .opacity(0)
                    .allowsHitTesting(false)
            }
        }
        .onChange(of: polarity) { _, _ in
            focusedHexRow = nil
            activePopoverRow = nil
        }
        .onChange(of: pendingNavigation) { _, requested in
            guard let requested else { return }
            pendingNavigation = nil
            if isDirty {
                deferredNavigation = requested
                activeModal = .discard
            } else {
                onNavigate(requested)
            }
        }
        .onChange(of: failingChecks.count) { oldCount, newCount in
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
    }

    private func withEditorConfirmations<Content: View>(_ content: Content) -> some View {
        content.confirmation($activeModal) { modal in
            confirmationModel(for: modal)
        }
    }

    private func confirmationModel(for modal: ActiveModal) -> Confirmation {
        switch modal {
        case .discard:
            return Confirmation(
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
        case .reset:
            return Confirmation(
                title: "Reset \(polarity.label) colors and animation?",
                message: "Every customized color and the Start Screen animation in this \(polarity.label.lowercased()) palette return to their starting values.",
                answers: [
                    .init(title: "Cancel", kind: .cancel, id: "settings.appearance.editor.reset.cancel"),
                    .init(title: "Reset", kind: .destructive, id: "settings.appearance.editor.reset.confirm") {
                        focusedHexRow = nil
                        mutateCurrentPalette { $0 = basePalette }
                    },
                ]
            )
        case .removeVariant:
            let remaining: ThemePolarity = polarity == .dark ? .light : .dark
            return Confirmation(
                title: "Remove \(polarity.label) variant?",
                message: "This theme will become a \(remaining.label.lowercased())-only theme. Your \(polarity.label.lowercased()) palette edits will be removed.",
                answers: [
                    .init(title: "Cancel", kind: .cancel, id: "settings.appearance.editor.removeVariant.cancel"),
                    .init(title: "Remove", kind: .destructive, id: "settings.appearance.editor.removeVariant.confirm") {
                        removeCurrentPolarityVariant()
                    },
                ]
            )
        case .lowContrast:
            return Confirmation(
                title: "Low contrast may be hard to read",
                message: "Some text or surfaces have less than 3:1 contrast. Fix contrast automatically, or save anyway?",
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

    private func headerBar(palette: ThemePalette) -> some View {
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
                .contentShape(Rectangle())
            }
            .buttonStyle(.hover(bare: true, flush: .leading, id: "settings.appearance.editor.back"))
            .accessibilityLabel("Back to Appearance")
            .accessibilityIdentifier("settings.appearance.editor.back")

            PreviewModePicker(mode: $previewMode, idPrefix: "settings.appearance.editor.previewMode")

            Spacer()

            if palette != basePalette {
                ActionButton(title: "Reset", key: nil, prominent: false, id: "settings.appearance.editor.reset") {
                    activeModal = .reset
                }
            }

            ActionButton(title: "Cancel", key: "Esc", prominent: false, id: "settings.appearance.editor.cancel") {
                requestClose()
            }

            ActionButton(title: "Save", key: "⌘S", prominent: true, id: "settings.appearance.editor.save") {
                attemptSave()
            }
            .keyboardShortcut("s", modifiers: .command)
            .disabled(!canSave || asks.isAsking)
        }
    }

    private var nameAndPolarityRow: some View {
        HStack(spacing: 12) {
            TextField("", text: $draft.name, prompt: Text("Theme name").foregroundStyle(Theme.text3))
                .accessibilityLabel("Theme name")
                .accessibilityIdentifier("settings.appearance.editor.name")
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

                    Button("Remove \(polarity.label)…") {
                        activeModal = .removeVariant
                    }
                    .buttonStyle(.hover(bare: true, flush: [.leading, .trailing], id: "settings.appearance.editor.removeVariant"))
                    .font(Theme.ui(11.5))
                    .foregroundStyle(Theme.text3)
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

    private func coreSurfaceGroup(palette p: ThemePalette) -> some View {
        let base = basePalette
        return SettingsGroup(title: "Surfaces & Text") {
            ColorTokenRow(
                id: "window",
                title: "Background",
                subtitle: "Window and conversation background.",
                value: p.window,
                isModified: p.window != base.window,
                contrastRatio: p.text.contrastRatio(against: p.window),
                contrastRole: "Primary text on Background",
                focusedHexRow: $focusedHexRow,
                activePopoverRow: $activePopoverRow,
                onChange: { color in
                    mutateCurrentPalette { pal in
                        pal.window = color
                        // In a new theme, unedited derived surfaces and text tiers follow; a saved theme keeps its own.
                        if session.isNew, pal.raised == base.raised { pal.raised = nil }
                        if session.isNew, pal.sheet == base.sheet { pal.sheet = nil }
                        if session.isNew, pal.text2 == base.text2 { pal.text2 = nil }
                        if session.isNew, pal.text3 == base.text3 { pal.text3 = nil }
                    }
                },
                onReset: {
                    mutateCurrentPalette { pal in
                        pal.window = base.window
                        if session.isNew, pal.raised == nil { pal.raised = base.raised }
                        if session.isNew, pal.sheet == nil { pal.sheet = base.sheet }
                        if session.isNew, pal.text2 == nil { pal.text2 = base.text2 }
                        if session.isNew, pal.text3 == nil { pal.text3 = base.text3 }
                    }
                },
                onFixContrast: { fixWindowAndText() }
            )
            ColorTokenRow(
                id: "sidebar",
                title: "Sidebar",
                subtitle: "Session list and the Settings sidebar.",
                value: p.sidebar,
                isModified: p.sidebar != base.sidebar,
                contrastRatio: p.text.contrastRatio(against: p.sidebar),
                contrastRole: "Primary text on Sidebar",
                focusedHexRow: $focusedHexRow,
                activePopoverRow: $activePopoverRow,
                onChange: { color in mutateCurrentPalette { $0.sidebar = color } },
                onReset: { mutateCurrentPalette { $0.sidebar = base.sidebar } },
                onFixContrast: { fixSurface(\.sidebar) }
            )
            ColorTokenRow(
                id: "text",
                title: "Primary text",
                subtitle: "Conversation prose, headings, and labels.",
                value: p.text,
                isModified: p.text != base.text,
                contrastRatio: p.text.contrastRatio(against: p.window),
                contrastRole: "Primary text on Background",
                focusedHexRow: $focusedHexRow,
                activePopoverRow: $activePopoverRow,
                onChange: { color in
                    mutateCurrentPalette { pal in
                        pal.text = color
                        if session.isNew, pal.text2 == base.text2 { pal.text2 = nil }
                        if session.isNew, pal.text3 == base.text3 { pal.text3 = nil }
                        if session.isNew, pal.terminalText == base.terminalText { pal.terminalText = nil }
                    }
                },
                onReset: {
                    mutateCurrentPalette { pal in
                        pal.text = base.text
                        if session.isNew, pal.text2 == nil { pal.text2 = base.text2 }
                        if session.isNew, pal.text3 == nil { pal.text3 = base.text3 }
                        if session.isNew, pal.terminalText == nil { pal.terminalText = base.terminalText }
                    }
                },
                onFixContrast: { fixWindowAndText() }
            )
            ColorTokenRow(
                id: "accent",
                title: "Accent",
                subtitle: "Main buttons, Send, links, and selected outlines.",
                value: p.accent,
                isModified: p.accent != base.accent,
                contrastRatio: p.effectiveOnAccent().contrastRatio(against: p.accent),
                contrastRole: "Button label on Accent",
                focusedHexRow: $focusedHexRow,
                activePopoverRow: $activePopoverRow,
                onChange: { color in
                    mutateCurrentPalette { pal in
                        pal.accent = color
                        pal.link = nil
                        if session.isNew, pal.onAccent == base.onAccent { pal.onAccent = nil }
                    }
                },
                onReset: {
                    mutateCurrentPalette { pal in
                        pal.accent = base.accent
                        pal.link = base.link
                        if session.isNew, pal.onAccent == nil { pal.onAccent = base.onAccent }
                    }
                },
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

    private func coreCodeAndSignalGroup(palette p: ThemePalette, resolved res: ResolvedPalette) -> some View {
        let base = basePalette
        return SettingsGroup(title: "Code & Meaning") {
            ColorTokenRow(
                id: "code",
                title: "Code & terminal",
                subtitle: "Code blocks, diffs, fields, and the terminal background.",
                value: p.code,
                isModified: p.code != base.code,
                contrastRatio: p.text.contrastRatio(against: p.code),
                contrastRole: "Primary text on Code",
                focusedHexRow: $focusedHexRow,
                activePopoverRow: $activePopoverRow,
                onChange: { color in
                    mutateCurrentPalette { pal in
                        pal.code = color
                        pal.diffAddBg = nil
                        pal.diffRemoveBg = nil
                        if session.isNew, pal.terminal == base.terminal { pal.terminal = nil }
                    }
                },
                onReset: {
                    mutateCurrentPalette { pal in
                        pal.code = base.code
                        pal.diffAddBg = base.diffAddBg
                        pal.diffRemoveBg = base.diffRemoveBg
                        if session.isNew, pal.terminal == nil { pal.terminal = base.terminal }
                    }
                },
                onFixContrast: { fixSurface(\.code) }
            )
            ColorTokenRow(
                id: "amber",
                title: "Attention",
                subtitle: "Pending approvals, warnings, and sessions that need you.",
                value: p.amber,
                isModified: p.amber != base.amber,
                contrastRatio: p.amber.contrastRatio(against: p.window),
                contrastRole: "Attention on Background",
                focusedHexRow: $focusedHexRow,
                activePopoverRow: $activePopoverRow,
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
                focusedHexRow: $focusedHexRow,
                activePopoverRow: $activePopoverRow,
                onChange: { color in mutateCurrentPalette { $0.green = color; $0.diffAddBg = nil } },
                onReset: { mutateCurrentPalette { $0.green = base.green; $0.diffAddBg = base.diffAddBg } },
                onFixContrast: { fixDiffSignal(\.green, isAdd: true) }
            )
            ColorTokenRow(
                id: "red",
                title: "Removed & error",
                subtitle: "Removed diff lines, failures, and destructive actions.",
                value: p.red,
                isModified: p.red != base.red,
                contrastRatio: p.red.contrastRatio(against: res.diffRemoveBgColor),
                contrastRole: "Removed text on diff tint",
                focusedHexRow: $focusedHexRow,
                activePopoverRow: $activePopoverRow,
                onChange: { color in mutateCurrentPalette { $0.red = color; $0.diffRemoveBg = nil } },
                onReset: { mutateCurrentPalette { $0.red = base.red; $0.diffRemoveBg = base.diffRemoveBg } },
                onFixContrast: { fixDiffSignal(\.red, isAdd: false) }
            )
        }
    }

    // MARK: - Start Screen Background Animation

    private func startScreenAnimationGroup(palette p: ThemePalette, resolved res: ResolvedPalette) -> some View {
        let anim = p.effectiveStartAnimation
        let baseAnim = basePalette.effectiveStartAnimation
        return SettingsGroup(title: "Start Screen") {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Background animation")
                            .font(Theme.ui(13))
                            .foregroundStyle(Theme.text)
                        Text(anim.style.summary)
                            .font(Theme.ui(11.5))
                            .foregroundStyle(Theme.text3)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    if anim != baseAnim {
                        Button("Reset") {
                            previewMode = .startScreen
                            mutateCurrentPalette { $0.startAnimation = basePalette.startAnimation }
                        }
                        .buttonStyle(.hover(bare: true, flush: .trailing, id: "settings.appearance.editor.animation.reset"))
                        .font(Theme.ui(11.5))
                        .foregroundStyle(Theme.text3)
                        .accessibilityIdentifier("settings.appearance.editor.animation.reset")
                    }
                }

                HStack(spacing: 6) {
                    ForEach(StartAnimationStyle.allCases) { style in
                        let chosen = anim.style == style
                        let id = "settings.appearance.editor.animation.style.\(style.rawValue)"
                        Button {
                            previewMode = .startScreen
                            mutateCurrentPalette { pal in
                                var next = pal.effectiveStartAnimation
                                next.style = style
                                pal.startAnimation = next
                            }
                        } label: {
                            Text(style.label)
                                .font(Theme.ui(12, chosen ? .medium : .regular))
                                .foregroundStyle(chosen ? Theme.text : Theme.text2)
                                .frame(maxWidth: .infinity)
                                .frame(height: 26)
                                .background(
                                    chosen ? Theme.selected : Theme.buttonFill,
                                    in: RoundedRectangle(cornerRadius: 6)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6)
                                        .strokeBorder(chosen ? Theme.accent : Theme.buttonBorder, lineWidth: chosen ? 1.25 : 1)
                                )
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.hover(radius: 6, choosable: !(chosen && previewMode == .startScreen), id: id))
                        .accessibilityLabel("\(style.label) start screen animation")
                        .accessibilityAddTraits(chosen ? .isSelected : [])
                        .accessibilityIdentifier(id)
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            if anim.style != .none {
                SettingsRow(
                    title: "Motion",
                    line: "Drift speed on the Start screen. macOS Reduce Motion always stays still."
                ) {
                    SegmentedTrack(
                        options: StartAnimationMotion.allCases,
                        chosen: anim.motion,
                        fill: Theme.window,
                        id: { "settings.appearance.editor.animation.motion.\($0.rawValue)" },
                        choose: { motion in
                            previewMode = .startScreen
                            mutateCurrentPalette { pal in
                                var next = pal.effectiveStartAnimation
                                next.motion = motion
                                pal.startAnimation = next
                            }
                        }
                    ) { option, chosen in
                        Text(option.label)
                            .font(Theme.ui(12, chosen ? .medium : .regular))
                            .foregroundStyle(chosen ? Theme.text : Theme.text3)
                            .padding(.horizontal, 8)
                            .frame(height: 24)
                    }
                    .fixedSize()
                }

                SettingsRow(
                    title: "Intensity",
                    line: "How prominently the start-screen animation appears."
                ) {
                    SegmentedTrack(
                        options: StartAnimationIntensity.allCases,
                        chosen: anim.intensity,
                        fill: Theme.window,
                        id: { "settings.appearance.editor.animation.intensity.\($0.rawValue)" },
                        choose: { intensity in
                            previewMode = .startScreen
                            mutateCurrentPalette { pal in
                                var next = pal.effectiveStartAnimation
                                next.intensity = intensity
                                pal.startAnimation = next
                            }
                        }
                    ) { option, chosen in
                        Text(option.label)
                            .font(Theme.ui(12, chosen ? .medium : .regular))
                            .foregroundStyle(chosen ? Theme.text : Theme.text3)
                            .padding(.horizontal, 9)
                            .frame(height: 24)
                    }
                    .fixedSize()
                }

                ColorTokenRow(
                    id: "startAnimationColor",
                    title: "Animation color",
                    subtitle: "Peak tint for the start-screen animation ramp.",
                    value: res.startAnimationColor,
                    isAuto: anim.color == nil,
                    isModified: anim.color != baseAnim.color || anim.color != nil,
                    resetTooltip: anim.color != baseAnim.color ? "Reset Animation color" : "Switch Animation color to Auto",
                    contrastRatio: nil,
                    contrastRole: "",
                    focusedHexRow: $focusedHexRow,
                    activePopoverRow: $activePopoverRow,
                    onChange: { color in
                        previewMode = .startScreen
                        mutateCurrentPalette { pal in
                            var next = pal.effectiveStartAnimation
                            next.color = color
                            pal.startAnimation = next
                        }
                    },
                    onReset: {
                        previewMode = .startScreen
                        mutateCurrentPalette { pal in
                            var next = pal.effectiveStartAnimation
                            next.color = (next.color != baseAnim.color) ? baseAnim.color : nil
                            pal.startAnimation = next
                        }
                    },
                    onFixContrast: {}
                )
            }
        }
    }

    // MARK: - Tier 2 Advanced Disclosure (7 Live Optional Overrides)

    private func advancedSection(palette p: ThemePalette, resolved res: ResolvedPalette) -> some View {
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
            .buttonStyle(.hover(radius: 6, id: "settings.appearance.editor.advanced"))
            .accessibilityValue(showAdvanced ? "open" : "closed")
            .accessibilityIdentifier("settings.appearance.editor.advanced")

            if showAdvanced {
                let base = basePalette
                SettingsGroup {
                    ColorTokenRow(
                        id: "raised",
                        title: "Elevated surface",
                        subtitle: "Your message bubbles, chips, and attachment tiles.",
                        value: res.raisedColor,
                        isAuto: p.raised == nil,
                        isModified: p.raised != base.raised || p.raised != nil,
                        resetTooltip: p.raised != base.raised ? "Reset Elevated surface" : "Switch Elevated surface to Auto",
                        contrastRatio: res.textColor.contrastRatio(against: res.raisedColor),
                        contrastRole: "Primary text on Elevated surface",
                        focusedHexRow: $focusedHexRow,
                        activePopoverRow: $activePopoverRow,
                        onChange: { color in mutateCurrentPalette { $0.raised = color } },
                        onReset: { mutateCurrentPalette { $0.raised = ($0.raised != base.raised) ? base.raised : nil } },
                        onFixContrast: {
                            mutateCurrentPalette { pal in
                                pal.raised = pal.effectiveRaised(isDark: dark)
                                    .adjustedSurfaceForContrast(against: pal.text, minRatio: 4.6, preferDark: dark)
                            }
                        }
                    )
                    ColorTokenRow(
                        id: "sheet",
                        title: "Popover & sheet",
                        subtitle: "Dropdown menus, dialogs, and Add Computer sheet.",
                        value: res.sheetColor,
                        isAuto: p.sheet == nil,
                        isModified: p.sheet != base.sheet || p.sheet != nil,
                        resetTooltip: p.sheet != base.sheet ? "Reset Popover & sheet" : "Switch Popover & sheet to Auto",
                        contrastRatio: res.textColor.contrastRatio(against: res.sheetColor),
                        contrastRole: "Primary text on Popover & sheet",
                        focusedHexRow: $focusedHexRow,
                        activePopoverRow: $activePopoverRow,
                        onChange: { color in mutateCurrentPalette { $0.sheet = color } },
                        onReset: { mutateCurrentPalette { $0.sheet = ($0.sheet != base.sheet) ? base.sheet : nil } },
                        onFixContrast: {
                            mutateCurrentPalette { pal in
                                pal.sheet = pal.effectiveSheet(isDark: dark)
                                    .adjustedSurfaceForContrast(against: pal.text, minRatio: 4.6, preferDark: dark)
                            }
                        }
                    )
                    ColorTokenRow(
                        id: "text2",
                        title: "Secondary text",
                        subtitle: "Supporting labels, diff context, and timestamps.",
                        value: res.text2Color,
                        isAuto: p.text2 == nil,
                        isModified: p.text2 != base.text2 || p.text2 != nil,
                        resetTooltip: p.text2 != base.text2 ? "Reset Secondary text" : "Switch Secondary text to Auto",
                        contrastRatio: res.text2Color.contrastRatio(against: res.windowColor),
                        contrastRole: "Secondary text on Background",
                        focusedHexRow: $focusedHexRow,
                        activePopoverRow: $activePopoverRow,
                        onChange: { color in mutateCurrentPalette { $0.text2 = color } },
                        onReset: { mutateCurrentPalette { $0.text2 = ($0.text2 != base.text2) ? base.text2 : nil } },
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
                        value: res.text3Color,
                        isAuto: p.text3 == nil,
                        isModified: p.text3 != base.text3 || p.text3 != nil,
                        resetTooltip: p.text3 != base.text3 ? "Reset Muted text" : "Switch Muted text to Auto",
                        contrastRatio: res.text3Color.contrastRatio(against: res.windowColor),
                        contrastRole: "Muted text on Background",
                        focusedHexRow: $focusedHexRow,
                        activePopoverRow: $activePopoverRow,
                        onChange: { color in mutateCurrentPalette { $0.text3 = color } },
                        onReset: { mutateCurrentPalette { $0.text3 = ($0.text3 != base.text3) ? base.text3 : nil } },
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
                        value: res.terminalColor,
                        isAuto: p.terminal == nil,
                        isModified: p.terminal != base.terminal || p.terminal != nil,
                        resetTooltip: p.terminal != base.terminal ? "Reset Terminal background" : "Switch Terminal background to Auto",
                        contrastRatio: res.terminalTextColor.contrastRatio(against: res.terminalColor),
                        contrastRole: "Terminal text on Terminal background",
                        focusedHexRow: $focusedHexRow,
                        activePopoverRow: $activePopoverRow,
                        onChange: { color in mutateCurrentPalette { $0.terminal = color } },
                        onReset: { mutateCurrentPalette { $0.terminal = ($0.terminal != base.terminal) ? base.terminal : nil } },
                        onFixContrast: { fixTerminalContrast() }
                    )
                    ColorTokenRow(
                        id: "terminalText",
                        title: "Terminal text",
                        subtitle: "Default shell foreground and caret.",
                        value: res.terminalTextColor,
                        isAuto: p.terminalText == nil,
                        isModified: p.terminalText != base.terminalText || p.terminalText != nil,
                        resetTooltip: p.terminalText != base.terminalText ? "Reset Terminal text" : "Switch Terminal text to Auto",
                        contrastRatio: res.terminalTextColor.contrastRatio(against: res.terminalColor),
                        contrastRole: "Terminal text on Terminal background",
                        focusedHexRow: $focusedHexRow,
                        activePopoverRow: $activePopoverRow,
                        onChange: { color in mutateCurrentPalette { $0.terminalText = color } },
                        onReset: { mutateCurrentPalette { $0.terminalText = ($0.terminalText != base.terminalText) ? base.terminalText : nil } },
                        onFixContrast: { fixTerminalContrast() }
                    )
                    ColorTokenRow(
                        id: "onAccent",
                        title: "On accent text",
                        subtitle: "Label color drawn over prominent Accent buttons.",
                        value: res.onAccentColor,
                        isAuto: p.onAccent == nil,
                        isModified: p.onAccent != base.onAccent || p.onAccent != nil,
                        resetTooltip: p.onAccent != base.onAccent ? "Reset On accent text" : "Switch On accent text to Auto",
                        contrastRatio: res.onAccentColor.contrastRatio(against: res.accentColor),
                        contrastRole: "On accent text on Accent",
                        focusedHexRow: $focusedHexRow,
                        activePopoverRow: $activePopoverRow,
                        onChange: { color in mutateCurrentPalette { $0.onAccent = color } },
                        onReset: { mutateCurrentPalette { $0.onAccent = ($0.onAccent != base.onAccent) ? base.onAccent : nil } },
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

    private func contrastWarningBanner(count: Int) -> some View {
        let noun = count == 1 ? "color pair is" : "color pairs are"
        return HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 11.5))
                .foregroundStyle(Theme.amber)
                .accessibilityHidden(true)
            Text("\(count) \(noun) hard to read.")
                .font(Theme.ui(12))
                .foregroundStyle(Theme.amber)
            Spacer()
            ActionButton(title: "Fix All", key: nil, prominent: false, small: true, id: "settings.appearance.editor.fixAll") {
                focusedHexRow = nil
                autoFix(polarity: polarity)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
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
        focusedHexRow = nil
        activePopoverRow = nil
        if polarity == .dark {
            draft.dark = nil
            polarity = .light
        } else {
            draft.light = nil
            polarity = .dark
        }
    }

    private func fixWindowAndText() {
        let dark = polarity == .dark
        mutateCurrentPalette { pal in
            let fixed = ThemeColor.guaranteeContrast(
                foreground: pal.text, background: pal.window,
                minRatio: 4.6, preferDarkSurface: dark
            )
            pal.text = fixed.foreground
            pal.window = fixed.background
        }
    }

    private func fixSurface(_ keyPath: WritableKeyPath<ThemePalette, ThemeColor>) {
        let dark = polarity == .dark
        mutateCurrentPalette { pal in
            pal[keyPath: keyPath] = pal[keyPath: keyPath]
                .adjustedSurfaceForContrast(against: pal.text, minRatio: 4.6, preferDark: dark)
        }
    }

    private func fixDiffSignal(_ keyPath: WritableKeyPath<ThemePalette, ThemeColor>, isAdd: Bool) {
        let dark = polarity == .dark
        mutateCurrentPalette { pal in
            if isAdd { pal.diffAddBg = nil } else { pal.diffRemoveBg = nil }
            // Two passes account for the feedback shift when `diffAddBg`/`diffRemoveBg` derives from `code.mixed(with: signal)`.
            for _ in 0..<2 {
                let res = ResolvedPalette(palette: pal, polarity: polarity)
                let bg = isAdd ? res.diffAddBgColor : res.diffRemoveBgColor
                pal[keyPath: keyPath] = pal[keyPath: keyPath].adjustedForContrast(against: bg, minRatio: 4.7)
            }
            // If `code` itself is near mid-grey, nudge `code` slightly toward the polarity pole so diff text always clears AA.
            let checkRes = ResolvedPalette(palette: pal, polarity: polarity)
            let bg = isAdd ? checkRes.diffAddBgColor : checkRes.diffRemoveBgColor
            if pal[keyPath: keyPath].contrastRatio(against: bg) < 4.5 {
                pal.code = pal.code.adjustedSurfaceForContrast(against: pal.text, minRatio: 5.5, preferDark: dark)
                let res2 = ResolvedPalette(palette: pal, polarity: polarity)
                let bg2 = isAdd ? res2.diffAddBgColor : res2.diffRemoveBgColor
                pal[keyPath: keyPath] = pal[keyPath: keyPath].adjustedForContrast(against: bg2, minRatio: 4.7)
            }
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

        // 1. Anchor Background to polarity pole if near mid-grey, then guarantee Primary text vs Background.
        let idealText = ThemeColor(dark ? 0xE2E2E6 : 0x161619)
        if idealText.contrastRatio(against: pal.window) < 4.6 {
            pal.window = pal.window.adjustedSurfaceForContrast(against: idealText, minRatio: 5.0, preferDark: dark)
        }
        let textWin = ThemeColor.guaranteeContrast(
            foreground: pal.text, background: pal.window, minRatio: 4.6, preferDarkSurface: dark)
        pal.text = textWin.foreground
        pal.window = textWin.background

        // 2. Move every secondary surface toward its polarity pole against fixed `pal.text` (never breaks window contrast).
        pal.sidebar = pal.sidebar.adjustedSurfaceForContrast(against: pal.text, minRatio: 4.6, preferDark: dark)
        pal.code = pal.code.adjustedSurfaceForContrast(against: pal.text, minRatio: 4.6, preferDark: dark)

        let effRaised = pal.effectiveRaised(isDark: dark)
        if pal.text.contrastRatio(against: effRaised) < 4.5 {
            pal.raised = effRaised.adjustedSurfaceForContrast(against: pal.text, minRatio: 4.6, preferDark: dark)
        }
        let effSheet = pal.effectiveSheet(isDark: dark)
        if pal.text.contrastRatio(against: effSheet) < 4.5 {
            pal.sheet = effSheet.adjustedSurfaceForContrast(against: pal.text, minRatio: 4.6, preferDark: dark)
        }

        // 3. Secondary / muted text against Background.
        let effT2 = pal.effectiveText2(isDark: dark)
        if effT2.contrastRatio(against: pal.window) < 4.5 {
            pal.text2 = effT2.adjustedForContrast(against: pal.window, minRatio: 4.6)
        }
        let effT3 = pal.effectiveText3(isDark: dark)
        if effT3.contrastRatio(against: pal.window) < 4.5 {
            pal.text3 = effT3.adjustedForContrast(against: pal.window, minRatio: 4.6)
        }

        // 4. Terminal text vs Terminal background.
        let effTermBg = pal.effectiveTerminal(isDark: dark)
        let effTermFg = pal.effectiveTerminalText(isDark: dark)
        if effTermFg.contrastRatio(against: effTermBg) < 4.5 {
            let term = ThemeColor.guaranteeContrast(
                foreground: effTermFg, background: effTermBg, minRatio: 4.6, preferDarkSurface: dark)
            pal.terminalText = term.foreground
            pal.terminal = term.background
        }

        // 5. OnAccent vs Accent.
        let onAcc = ThemeColor.guaranteeContrast(
            foreground: pal.effectiveOnAccent(), background: pal.accent, minRatio: 4.6, preferDarkSurface: !dark)
        pal.onAccent = onAcc.foreground
        pal.accent = onAcc.background
        pal.link = nil

        // 6. Semantic signals (Attention, Added, Removed) with 2-pass diff-tint convergence.
        pal.amber = pal.amber.adjustedForContrast(against: pal.window, minRatio: 4.6)
        pal.diffAddBg = nil
        pal.diffRemoveBg = nil
        for _ in 0..<2 {
            let res = ResolvedPalette(palette: pal, polarity: target)
            pal.green = pal.green.adjustedForContrast(against: res.diffAddBgColor, minRatio: 4.7)
            pal.red = pal.red.adjustedForContrast(against: res.diffRemoveBgColor, minRatio: 4.7)
        }

        if dark { draft.dark = pal } else { draft.light = pal }
    }

    private func autoFixAllPolarities() {
        if draft.dark != nil { autoFix(polarity: .dark) }
        if draft.light != nil { autoFix(polarity: .light) }
    }

    private func requestClose() {
        if isDirty {
            activeModal = .discard
        } else {
            onClose()
        }
    }

    private func attemptSave() {
        guard canSave, !asks.isAsking else { return }
        if !criticalFailuresAcrossAllPolarities.isEmpty {
            activeModal = .lowContrast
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
                ? "Every color pair is now easy to read."
                : "\(newCount) color \(newCount == 1 ? "pair is" : "pairs are") hard to read."
            let target: Any = NSApp.mainWindow ?? NSApp as Any
            NSAccessibility.post(
                element: target,
                notification: .announcementRequested,
                userInfo: [
                    .announcement: message,
                    .priority: NSAccessibilityPriorityLevel.medium.rawValue,
                ]
            )
        }
    }
}

// MARK: - Single Color Token Row + Native SwiftUI `.popover` sRGB Color Picker + Eyedropper

private struct ColorTokenRow: View {
    let id: String
    let title: String
    let subtitle: String
    let value: ThemeColor
    var isAuto = false
    let isModified: Bool
    var resetTooltip: String? = nil
    let contrastRatio: Double?
    let contrastRole: String
    @Binding var focusedHexRow: String?
    @Binding var activePopoverRow: String?
    let onChange: (ThemeColor) -> Void
    let onReset: () -> Void
    let onFixContrast: () -> Void

    @State private var hexInput: String
    @State private var pickerOpen = false
    @State private var hovered = false
    @FocusState private var hexFocused: Bool

    init(
        id: String, title: String, subtitle: String, value: ThemeColor,
        isAuto: Bool = false, isModified: Bool, resetTooltip: String? = nil,
        contrastRatio: Double?, contrastRole: String,
        focusedHexRow: Binding<String?>, activePopoverRow: Binding<String?>,
        onChange: @escaping (ThemeColor) -> Void, onReset: @escaping () -> Void, onFixContrast: @escaping () -> Void
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.value = value
        self.isAuto = isAuto
        self.isModified = isModified
        self.resetTooltip = resetTooltip
        self.contrastRatio = contrastRatio
        self.contrastRole = contrastRole
        _focusedHexRow = focusedHexRow
        _activePopoverRow = activePopoverRow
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

            // Reset button sits to the left of the hex field so every swatch aligns flush with the 14 pt card margin.
            if isModified {
                Button(action: {
                    hexFocused = false
                    onReset()
                }) {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Theme.text3)
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.hover(radius: 5, id: "\(controlID).reset"))
                .help(resetTooltip ?? "Reset \(title)")
                .accessibilityLabel(resetTooltip ?? "Reset \(title)")
                .accessibilityIdentifier("\(controlID).reset")
            }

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
                .onChange(of: hexInput) { _, typed in
                    guard hexFocused else { return }
                    let trimmed = typed.trimmingCharacters(in: .whitespacesAndNewlines)
                    let stripped = trimmed.hasPrefix("#") ? String(trimmed.dropFirst()) : trimmed
                    // Commit valid 6-digit hex live so draft, preview, isDirty, and Save/⌘S stay synced immediately.
                    if stripped.count == 6, let parsed = ThemeColor(hexString: stripped), parsed != value {
                        onChange(parsed)
                    }
                }
                .onChange(of: hexFocused) { _, focused in
                    if focused {
                        focusedHexRow = id
                    } else {
                        if focusedHexRow == id { focusedHexRow = nil }
                        // Six digits were committed as typed and Return commits the rest; leaving shows the colour
                        // as it now is, which a Fix or Reset pressed meanwhile may have changed.
                        hexInput = value.hexString
                    }
                }
                .onChange(of: focusedHexRow) { _, active in
                    if active != id && hexFocused {
                        hexFocused = false
                    }
                }
                .onChange(of: value) { _, next in
                    if ThemeColor(hexString: hexInput) != next { hexInput = next.hexString }
                }

            Button {
                hexFocused = false
                pickerOpen.toggle()
            } label: {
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
            .onChange(of: pickerOpen) { _, open in
                if open {
                    activePopoverRow = id
                } else if activePopoverRow == id {
                    activePopoverRow = nil
                }
            }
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
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .onHover { hovered = $0 }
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
                    Button {
                        hexFocused = false
                        onFixContrast()
                    } label: {
                        Text("Fix")
                            .font(Theme.ui(10.5, .semibold))
                            .padding(.horizontal, 5)
                            .frame(height: 18)
                            .background(tone.opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.hover(radius: 4, id: "\(controlID).fix"))
                    .accessibilityLabel("Fix contrast for \(title)")
                    .accessibilityIdentifier("\(controlID).fix")
                }
                .foregroundStyle(tone)
                .help("\(contrastRole) is hard to read: \(String(format: "%.1f:1", ratio)), and 4.5:1 or more reads well")
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Low contrast: \(contrastRole) is \(String(format: "%.1f", ratio)) to 1")
            } else if hovered {
                Text(String(format: "%.1f:1", ratio))
                    .font(Theme.mono(10.5).monospacedDigit())
                    .foregroundStyle(Theme.text3)
                    .help("\(contrastRole) reads well: \(String(format: "%.1f:1", ratio))")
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

/// Self-contained sRGB color popover presented natively via SwiftUI `.popover`.
/// Includes 2D Saturation/Brightness canvas, Hue slider, curated quick-swatches, native macOS
/// `NSColorSampler` eyedropper, and accessible HSB slider representations for VoiceOver/keyboard users.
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

            // 2D Saturation × Brightness pad (with accessible Slider representation for VoiceOver & keyboard)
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
            .accessibilityRepresentation {
                VStack {
                    Slider(
                        value: Binding(get: { saturation }, set: { saturation = $0; emitHSB() }),
                        in: 0...1
                    ) { Text("Saturation") }
                    .accessibilityLabel("Saturation")
                    .accessibilityValue("\(Int((saturation * 100).rounded()))%")
                    .accessibilityIdentifier("settings.appearance.popover.saturation")
                    Slider(
                        value: Binding(get: { brightness }, set: { brightness = $0; emitHSB() }),
                        in: 0...1
                    ) { Text("Brightness") }
                    .accessibilityLabel("Brightness")
                    .accessibilityValue("\(Int((brightness * 100).rounded()))%")
                    .accessibilityIdentifier("settings.appearance.popover.brightness")
                }
            }

            // Hue slider strip (with accessible Slider representation)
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
            .accessibilityRepresentation {
                Slider(
                    value: Binding(get: { hue }, set: { hue = $0; emitHSB() }),
                    in: 0...0.999
                ) { Text("Hue") }
                .accessibilityLabel("Hue")
                .accessibilityValue("\(Int((hue * 360).rounded())) degrees")
                .accessibilityIdentifier("settings.appearance.popover.hue")
            }

            // Quick swatches
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 5), count: 6), spacing: 5) {
                ForEach(Self.quickSwatches, id: \.hex) { swatch in
                    let swatchID = "settings.appearance.popover.swatch.\(swatch.hexString)"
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
                    .buttonStyle(.hover(radius: 4, over: true, choosable: swatch != color, id: swatchID))
                    .accessibilityLabel("Color \(swatch.hexString)")
                    .accessibilityAddTraits(swatch == color ? .isSelected : [])
                    .accessibilityIdentifier(swatchID)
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
            Task { @MainActor in
                applyColor(picked)
            }
        }
    }
}
