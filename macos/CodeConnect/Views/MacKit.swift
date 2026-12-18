import AppKit
import CodeConnectKit
import SwiftUI

extension AttributedString {
    /// Markdown as the Mac draws it. A `code` run names a command, and a command reads as one
    /// unit, so its spaces do not break: the whole command wraps to the next line together. A link
    /// is underlined in the active link colour, so it reads as one whatever colour its text is set in; a
    /// click opens it.
    @MainActor
    init(macMarkdown source: String) {
        let unbroken = source.replacing(/`[^`]*`/) { $0.output.replacingOccurrences(of: " ", with: "\u{00A0}") }
        self = (try? AttributedString(markdown: unbroken)) ?? AttributedString(source)
        for range in runs.filter({ $0[AttributeScopes.FoundationAttributes.LinkAttribute.self] != nil }).map(\.range) {
            self[range][AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = Theme.link
            self[range][AttributeScopes.SwiftUIAttributes.UnderlineStyleAttribute.self] = .single
        }
    }
}

extension DaemonEndpoint {
    /// The address as a person types it into the code form: `host:port`, an IPv6 host in brackets.
    var typedAddress: String { host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)" }
}

/// A line that says how long ago `since` was, kept true while it is on screen: Kit's `AgeTick` wakes it when its
/// printed age changes, as a fleet row's age is kept. With no `since` there is no age, and it never wakes.
struct AgeText: View {
    let since: Date?
    let text: (Date) -> String
    @State private var lastTick = Date()

    var body: some View {
        Text(text(AgeTick.renderTime(lastTick: lastTick)))
            .task(id: since.map { AgeClock(since: $0, scale: .age) }) {
                guard let since else { return }
                await AgeTick.follow(AgeClock(since: since, scale: .age)) { lastTick = $0 }
            }
    }
}

/// Every button that draws its own look: its label as given, with a faint fill and pointing hand while the pointer is
/// on it, so anything clickable reads as clickable before it is clicked. The rule: a label with padding of its own is
/// its fill's shape; a bare label standing alone (a link, a disclosure, a tool's row: `bare`) has its fill stand
/// `bareBleed` off it, 8 pt sideways and 4 pt above and below, past its layout, so no neighbour moves; and a bare label
/// in a tab bar or right beside another button, or one with an opaque face of its own (`over`), lightens instead and
/// takes no fill, so neither a fill nor a click can reach its neighbour. What lights and takes the pointing hand is
/// what a click takes. The fill goes behind the label, so a label that marks itself selected keeps its own fill on top.
/// `id` is the button's accessibility identifier, which a test launch names to draw it hovered.
struct HoverButtonStyle: ButtonStyle {
    var radius: CGFloat = Theme.size(6)
    /// Asymmetric corner radii (a split button's rounded outer corners, a diff card's top header): overrides `radius`.
    var corners: RectangleCornerRadii? = nil
    /// Lightens instead of taking a fill: a label with an opaque face of its own (a raised chip, a filled button), a tab,
    /// which its underline marks, a word right beside another button in a row (a sheet's Cancel, a folder's Forget), or
    /// a segment of a track whose chosen segment carries the plate, so a track never shows two plates at once. A row of
    /// a list (the sidebar's) takes the ordinary fill, weaker than its selected row's plate.
    var over = false
    /// How much an `over` label lightens.
    var lift = Theme.hoverLift
    /// A label with no padding of its own, such as a word alone: the fill stands `bareBleed` off it.
    var bare = false
    /// The sides of a bare label that sit on its column's edge: there its fill ends on the label, bleeding only
    /// inward, so no fill crosses the edge the column's fields and text keep.
    var flush: Edge.Set = []
    /// Fades while disabled; a label that draws its own off face (the input box's send) keeps it as drawn.
    var fades = true
    /// Whether clicking this button acts right now: false for an already-chosen segment, radio option, or active row
    /// whose click is a no-op, so it shows neither hover light nor pointing hand without dimming as disabled.
    var choosable = true
    var id: String?

    /// A test launch's `-CC_HOVER` names `id`: what has it draws as if the pointer were on it, a row's "…" included.
    static func forced(_ id: String) -> Bool {
        #if DEBUG
            RenderWindow.hovered.contains(id)
        #else
            false
        #endif
    }

    /// A test launch's `-CC_FORCE` names `id` in `state` ("pressed" or "disabled").
    static func forcedState(_ id: String, _ state: String) -> Bool {
        #if DEBUG
            RenderWindow.forced[id] == state
        #else
            false
        #endif
    }

    /// How far a bare label's fill stands off it: sideways, and above and below.
    static var bareBleed: CGSize { CGSize(width: Theme.size(8), height: Theme.size(4)) }

    func makeBody(configuration: Configuration) -> some View {
        Hovered(
            configuration: configuration, radius: radius, corners: corners, over: over, lift: lift,
            bleed: bare ? Self.bareBleed : .zero, flush: flush, fades: fades, choosable: choosable, id: id)
    }

    private struct Hovered: View {
        let configuration: Configuration
        let radius: CGFloat
        let corners: RectangleCornerRadii?
        let over: Bool
        let lift: Double
        let bleed: CGSize
        let flush: Edge.Set
        let fades: Bool
        let choosable: Bool
        let id: String?
        @State private var hovering = false
        @Environment(\.isEnabled) private var enabled

        var body: some View {
            let off = !enabled || forcedState("disabled")
            let active = !off && choosable
            let lit = (hovering || forced) && active
            let isDark = Theme.palette.isDark
            configuration.label
                .disabled(forcedState("disabled"))
                .background(lit && !over ? Theme.hover : .clear, in: plate)
                .overlay {
                    if lit && over && !isDark {
                        plate.fill(Theme.overHoverVeil).allowsHitTesting(false)
                    }
                }
                .brightness(lit && over && isDark ? lift : 0)
                .opacity(
                    off
                        ? (fades ? Theme.disabledOpacity : 1)
                        : (active && (configuration.isPressed || forcedState("pressed")) ? 0.7 : 1)
                )
                // What lights is what a click takes: the button's whole frame, its rounded-off corners included, so a
                // corner that lit never leaves a click to whatever lies under it. A bare label's fill reaches past its
                // frame, which takes no click, so it does not light there either.
                .contentShape(Rectangle())
                // The keyboard's focus ring takes the hover's shape too: square on a row that fills its list edge to
                // edge, never a rounded pill against the list's straight sides.
                .contentShape(.focusEffect, plate)
                .onHover { hovering = $0 }
                .pointerStyle(active ? .link : .default)
        }

        private var plate: Plate { Plate(radius: radius, corners: corners, bleed: bleed, flush: flush) }

        private var forced: Bool { id.map(HoverButtonStyle.forced) ?? false }

        /// A test launch's `-CC_FORCE` names this button in `state`.
        private func forcedState(_ state: String) -> Bool {
            id.map { HoverButtonStyle.forcedState($0, state) } ?? false
        }
    }
}

/// A hover fill: the label's frame grown by `bleed`, but not past a `flush` side, its corners rounded by `corners` or
/// `radius`.
private struct Plate: Shape {
    let radius: CGFloat
    let corners: RectangleCornerRadii?
    let bleed: CGSize
    let flush: Edge.Set

    func path(in rect: CGRect) -> Path {
        let leading = flush.contains(.leading) ? 0 : bleed.width
        let trailing = flush.contains(.trailing) ? 0 : bleed.width
        let box = CGRect(
            x: rect.minX - leading, y: rect.minY - bleed.height,
            width: rect.width + leading + trailing, height: rect.height + 2 * bleed.height)
        if let corners {
            return UnevenRoundedRectangle(cornerRadii: corners).path(in: box)
        }
        return RoundedRectangle(cornerRadius: radius).path(in: box)
    }
}

extension ButtonStyle where Self == HoverButtonStyle {
    /// `HoverButtonStyle`.
    static func hover(
        radius: CGFloat = Theme.size(6), corners: RectangleCornerRadii? = nil, over: Bool = false, lift: Double = Theme.hoverLift,
        bare: Bool = false, flush: Edge.Set = [], fades: Bool = true, choosable: Bool = true, id: String? = nil
    ) -> HoverButtonStyle {
        HoverButtonStyle(
            radius: radius, corners: corners, over: over, lift: lift, bare: bare, flush: flush, fades: fades,
            choosable: choosable, id: id)
    }
}

/// One exclusive choice among a few options in one rounded track: the chosen segment carries the only plate, and
/// hovering another lightens its label. The segments' corners are the track's less its inset, so the two are concentric.
/// `segment` draws an option's label, given whether it is the chosen one.
struct SegmentedTrack<Option: Equatable, Segment: View>: View {
    let options: [Option]
    let chosen: Option?
    /// The track's own fill, under its segments.
    let fill: Color
    /// In a panel, the first segment's row there (`panelRow`): the segments are its rows from it, left to right, the
    /// chosen one never lit, and the panel's light stands for the pointer's lightening.
    var firstPanelRow: Int? = nil
    let id: (Option) -> String
    /// Whether clicking an option chooses it: any but the chosen one, unless the caller offers that too (an effort
    /// marked as the model's default, which choosing makes the person's own).
    var offers: ((Option) -> Bool)? = nil
    let choose: (Option) -> Void
    /// The track's corners; a segment's are this less the track's inset.
    var radius: CGFloat = trackRadius
    var spacing: CGFloat = trackInset
    var border: Color? = Theme.hairline
    @ViewBuilder let segment: (Option, Bool) -> Segment

    var body: some View {
        HStack(spacing: spacing) {
            ForEach(Array(options.enumerated()), id: \.offset) { offset, option in
                let isChosen = option == chosen
                let offered = offers?(option) ?? !isChosen
                Button {
                    if offered { choose(option) }
                } label: {
                    // As wide as its chosen look whatever is chosen, so choosing moves no segment's label.
                    ZStack {
                        segment(option, true).hidden()
                        segment(option, isChosen)
                    }
                        .background(isChosen ? Theme.selected : .clear, in: RoundedRectangle(cornerRadius: radius - trackInset))
                        .overlay(
                            RoundedRectangle(cornerRadius: radius - trackInset)
                                .strokeBorder(isChosen ? Theme.selectedBorder : .clear, lineWidth: border == nil ? 0.5 : 1)
                        )
                        .contentShape(Rectangle())
                }
                .accessibilityIdentifier(id(option))
                .accessibilityAddTraits(isChosen ? .isSelected : [])
                .modifier(
                    SegmentLight(
                        panelRow: firstPanelRow.map { $0 + offset }, id: id(option), chosen: isChosen, offered: offered,
                        radius: radius - trackInset, choose: { choose(option) }))
            }
        }
        .padding(trackInset)
        .background(fill, in: RoundedRectangle(cornerRadius: radius))
        .overlay {
            if let border { RoundedRectangle(cornerRadius: radius).strokeBorder(border) }
        }
    }
}

/// A track segment's light: in a panel, the panel's (`panelRow`, at `panelRow`); else the pointer's own lightening, as
/// a dim unchosen label needs more lift than a bright one to show it is under it. An unoffered chosen segment never
/// lights or takes the pointing hand.
private struct SegmentLight: ViewModifier {
    let panelRow: Int?
    let id: String
    let chosen: Bool
    let offered: Bool
    /// The segment's corners.
    let radius: CGFloat
    let choose: () -> Void

    func body(content: Content) -> some View {
        if let panelRow {
            content.buttonStyle(.panelRow).panelRow(panelRow, id: id, choosable: offered, lifts: true, choose: choose)
        } else {
            content.buttonStyle(.hover(radius: radius, over: true, lift: Theme.segmentLift, choosable: offered, id: id))
        }
    }
}

private var trackRadius: CGFloat { Theme.size(7) }
private var trackInset: CGFloat { Theme.size(2) }

extension EnvironmentValues {
    /// Raised each time Return in the run list asks for the open run's reply box.
    @Entry var replyFocusRequest = 0
    /// How far from the window's edges a pane's header starts and ends: clear of the window's own controls.
    @Entry var headerClearance = EdgeInsets()
}

extension FocusedValues {
    /// The composer is using Esc itself: its commands list is open or its field has focus.
    @Entry var composerHoldsEscape: Bool?
    /// A field of the run's changes (a hunk's comment) has the keyboard: what waits on you takes no keys meanwhile.
    @Entry var changesFieldFocused: Bool?
    /// An inline Settings editor or field holds Esc before `MainWindow` closes Settings.
    @Entry var settingsHoldsEscape: Bool?
}

/// Where a panel stands across its bounds, every panel's one rule: as wide as `widest` where the bounds have the room,
/// never past either of their sides, and its leading edge on its control's (`leading`), moved only as far as it must to
/// stay inside.
enum PanelPlace {
    /// The least a panel keeps from the pane's top and bottom.
    static var margin: CGFloat { Theme.size(8) }

    /// A panel `widest` wide that would start at `leading`: as wide as the bounds allow, at `leading` where it fits,
    /// else moved toward their leading side just enough to end at their trailing side.
    static func place(widest: CGFloat, leading: CGFloat, box: CGRect) -> (x: CGFloat, width: CGFloat) {
        // Before the bounds are measured, the panel as it is drawn.
        guard box.width > 0 else { return (leading, widest) }
        let width = min(widest, box.width)
        return (min(max(leading, box.minX), box.maxX - width), width)
    }
}

extension View {
    /// A control that opens a panel, and toggles it itself. While the panel is open, a click anywhere in the window
    /// outside the control and the panel closes it, and the click still does what it does there (another control's
    /// opens that control's panel); Esc closes it and goes no further, so a second Esc does what Esc did before; a
    /// scroll or a window's resize closes it too. While a field of the panel's own (`panelField`) has the keyboard,
    /// every key is the field's.
    func closesPanel(_ open: Binding<Bool>) -> some View { modifier(ClosesPanel(open: open, measuresControl: true)) }

    /// A panel drawn by a view around its control rather than by the control, where something between them would clip
    /// it (a scroll view): `control` is the control's frame in the window (`.global`), which a click on toggles the panel
    /// as the control does, and `bounds` where the panel is placed. Otherwise as `closesPanel(_:)`.
    func closesPanel(_ open: Binding<Bool>, control: CGRect, within bounds: CGRect) -> some View {
        modifier(ControlRect(rect: control, window: bounds)).modifier(ClosesPanel(open: open, measuresControl: false))
    }

    /// The panel a `closesPanel` control opens: a click on it keeps it open.
    func openPanel() -> some View { modifier(OpenPanel()) }

    /// A field of an open panel that takes the panel's keys while `focused`: Esc, Return and the arrows are its own,
    /// not the panel's light's or its closing's. Every other panel's keys are as `closesPanel` says.
    func panelField(_ focused: FocusState<Bool>.Binding) -> some View { modifier(PanelField(focused: focused)) }

    /// A field that appears because of a choice just made takes the keyboard as it appears, so what is typed next
    /// goes into it and not into the field that had the keyboard before.
    func takesKeyboardWhenShown() -> some View { modifier(TakesKeyboardWhenShown()) }

    /// The same, for a field that reads its own focus: it takes the keyboard through `focused`, a turn after it
    /// appears. The choice that showed it closed a panel in the same update, and AppKit settles the keyboard after that
    /// close (on the field that had it, or the window's first control), over a focus set before.
    func takesKeyboardWhenShown(_ focused: FocusState<Bool>.Binding) -> some View {
        self.focused(focused).onAppear { DispatchQueue.main.async { focused.wrappedValue = true } }
    }
}

/// Where a control and its open panel are, in the window's coordinates (top-left origin).
final class PanelFrames {
    var control: CGRect = .zero
    var panel: CGRect = .zero
}

extension EnvironmentValues {
    @Entry var panelFrames: PanelFrames?
    /// The agents (the run list, a run) are on screen: false while Settings covers them, kept as they were.
    @Entry var agentsShown = true
}

private struct ClosesPanel: ViewModifier {
    @Binding var open: Bool
    /// A panel closes when Settings covers the agents it opened over.
    @Environment(\.agentsShown) private var agentsShown
    /// The view it modifies is the control; else the panel says where its control is (the window's row menu).
    let measuresControl: Bool
    @State private var frames = PanelFrames()
    @State private var light = PanelLight()
    @State private var monitor: Any?
    @State private var resizing: NSObjectProtocol?
    /// The window's asks: while one is up (a name asked for from inside a panel), the clicks and keys are the ask's,
    /// and the panel waits behind it.
    @Environment(ConfirmationQueue.self) private var asks: ConfirmationQueue?

    func body(content: Content) -> some View {
        content
            .environment(\.panelFrames, frames)
            .environment(\.panelLight, light)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
                if measuresControl { frames.control = $0 }
            }
            .onChange(of: open, initial: true) { _, isOpen in
                stop()
                if isOpen { start() }
            }
            .onChange(of: agentsShown) { _, shown in if !shown { open = false } }
            .onDisappear(perform: stop)
    }

    private func start() {
        let frames = frames
        let close = $open
        let light = light
        let asks = asks
        light.opened()
        // The window the panel opened in, which had the keyboard: keys typed in another window are that window's.
        let window = NSApp.keyWindow
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown, .scrollWheel]) {
            event in
            if MainActor.assumeIsolated({ asks?.isAsking == true }) { return event }
            // A scroll elsewhere closes it: an open panel never moves with, or hides behind, what scrolls under it. A
            // scroll over the panel scrolls the panel.
            if event.type == .scrollWheel {
                if let view = event.window?.contentView {
                    let point = view.convert(event.locationInWindow, from: nil)
                    let top = CGPoint(x: point.x, y: view.isFlipped ? point.y : view.bounds.height - point.y)
                    if frames.panel.contains(top) { return event }
                }
                close.wrappedValue = false
                return event
            }
            if event.type == .keyDown {
                guard event.window === window else { return event }
                // While a field of the panel's own (`panelField`) has the keyboard, every key is the field's.
                if MainActor.assumeIsolated({ light.fieldHasKeyboard }) { return event }
                if event.keyCode == 53 {  // Esc
                    close.wrappedValue = false
                    return nil
                }
                // ↓ ↑ Return move and choose the panel's light (`PanelLight`); held with ⌘, ⌃, ⇧ or ⌥ (Kit's
                // `MenuLight.key`), or over a panel whose rows take no keys here, they go on as before.
                let held = event.modifierFlags
                guard let key = MenuLight.key(
                        code: event.keyCode, command: held.contains(.command), control: held.contains(.control),
                        shift: held.contains(.shift), option: held.contains(.option)),
                    let outcome = MainActor.assumeIsolated({ light.press(key) })
                else { return event }
                if outcome == .close { close.wrappedValue = false }
                return nil
            }
            if let view = event.window?.contentView {
                let point = view.convert(event.locationInWindow, from: nil)
                let top = CGPoint(x: point.x, y: view.isFlipped ? point.y : view.bounds.height - point.y)
                if !frames.control.contains(top), !frames.panel.contains(top) { close.wrappedValue = false }
            }
            return event
        }
        // A resize of a window of the app's own closes it too: a panel never outlives the geometry it was placed from.
        // Not the system's helper windows, which a text field that takes the keyboard shows and sizes (its input
        // and suggestion bubbles): those can't become main.
        resizing = NotificationCenter.default.addObserver(
            forName: NSWindow.didResizeNotification, object: nil, queue: .main
        ) { note in
            let resized = (note.object as? NSWindow).map(ObjectIdentifier.init)
            MainActor.assumeIsolated {
                guard NSApp.windows.first(where: { ObjectIdentifier($0) == resized })?.canBecomeMain == true else { return }
                close.wrappedValue = false
            }
        }
    }

    private func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        resizing.map(NotificationCenter.default.removeObserver)
        resizing = nil
    }
}

private struct PanelField: ViewModifier {
    let focused: FocusState<Bool>.Binding
    @Environment(\.panelLight) private var light

    func body(content: Content) -> some View {
        content
            .onChange(of: focused.wrappedValue, initial: true) { _, has in light?.fieldHasKeyboard = has }
            .onDisappear { light?.fieldHasKeyboard = false }
    }
}

private struct TakesKeyboardWhenShown: ViewModifier {
    @FocusState private var focused: Bool

    func body(content: Content) -> some View { content.takesKeyboardWhenShown($focused) }
}

private struct OpenPanel: ViewModifier {
    @Environment(\.panelFrames) private var frames

    func body(content: Content) -> some View {
        content.onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frames?.panel = $0 }
            #if DEBUG
                // A panel outside the view its `closesPanel` wraps can't say where it is, so every click on it reads
                // as outside and closes it before it lands. Said, and a render of it fails.
                .onAppear {
                    if frames == nil {
                        RenderWindow.fault("a panel is drawn outside the closesPanel that closes it: clicks on it close it")
                    }
                }
            #endif
    }
}

extension EnvironmentValues {
    /// The open panel's light, which its `closesPanel` keeps.
    @Entry var panelLight: PanelLight?
}

/// An open panel's one lit row (Kit's `MenuLight`): the pointer entering a row lights it, ↓ ↑ move the light, Return
/// chooses the lit row. Each row of the panel says where it stands and whether it can be chosen (`panelRow`).
@Observable @MainActor final class PanelLight {
    /// A lit row's plate, in every panel.
    static var fill: Color { Theme.selected }

    private(set) var light = MenuLight()
    /// The row the keys last lit, which a panel that scrolls brings into sight (`PanelScroll`).
    private(set) var keyed: Int?
    @ObservationIgnored private var rows: [Int: Row] = [:]
    /// A field of the panel's own (`panelField`) has the keyboard.
    @ObservationIgnored var fieldHasKeyboard = false

    private struct Row {
        let id: String
        let enabled: Bool
        let choose: () -> Void
    }

    /// The panel opened: nothing is lit, and no field of it has the keyboard.
    func opened() {
        unlight()
        fieldHasKeyboard = false
    }

    /// No row is lit.
    func unlight() {
        light = MenuLight()
        keyed = nil
    }

    func register(_ index: Int, id: String, enabled: Bool, choose: @escaping () -> Void) {
        rows[index] = Row(id: id, enabled: enabled, choose: choose)
    }

    /// Row `index` went away, and its light with it: the panel changed (a run's Model panel for its Mode panel).
    func remove(_ index: Int, id: String) {
        if rows[index]?.id == id { rows[index] = nil }
        if light.lit == index { opened() }
    }

    func enter(_ index: Int) { light.enter(index, enabled: enabled) }

    /// `key`, pressed while the panel is open; nil when no row of it takes keys here (the slash panel's are the reply
    /// box's), so the key goes on.
    func press(_ key: MenuLight.Key) -> MenuLight.Outcome? {
        guard !rows.isEmpty else { return nil }
        let outcome = light.press(key, enabled: enabled)
        switch outcome {
        case .moved: keyed = light.lit
        case .choose(let row): rows[row]?.choose()
        case .close: break
        }
        return outcome
    }

    private var enabled: [Bool] {
        (0..<((rows.keys.max() ?? -1) + 1)).map { rows[$0]?.enabled ?? false }
    }
}

extension View {
    /// Row `index` of an open panel, in reading order, which `choose` chooses as a click does: lit when it is the panel's
    /// light, its `MenuRow` filled or, on a track's segment, by lightening (`lifts`). A disabled row, or one `choosable` says
    /// isn't, never lights. A test launch's `-CC_HOVER id` lights it as the pointer does.
    func panelRow(
        _ index: Int, id: String, choosable: Bool = true, lifts: Bool = false, gap: CGFloat = MenuMetrics.rowGap,
        choose: @escaping () -> Void
    ) -> some View {
        modifier(PanelRow(index: index, id: id, choosable: choosable, lifts: lifts, gap: gap, choose: choose))
    }
}

private struct PanelRow: ViewModifier {
    let index: Int
    let id: String
    let choosable: Bool
    let lifts: Bool
    let gap: CGFloat
    let choose: () -> Void
    @Environment(\.panelLight) private var light
    @Environment(\.isEnabled) private var isEnabled

    func body(content: Content) -> some View {
        let forcedDisabled = HoverButtonStyle.forcedState(id, "disabled")
        let forcedPressed = HoverButtonStyle.forcedState(id, "pressed")
        let active = choosable && isEnabled && !forcedDisabled
        let lit = light?.light.lit == index && active
        let isDark = Theme.palette.isDark
        content
            // A menu's row draws its own light inside its gap (`MenuRow`); a track's segment lifts polarity-safely.
            .environment(\.menuRowLit, lit && !lifts)
            .environment(\.menuRowExternalGap, !lifts)
            .environment(\.panelRowChoosable, choosable)
            .environment(\.panelRowForcedDisabled, forcedDisabled)
            .environment(\.panelRowForcedPressed, forcedPressed)
            .overlay {
                if lit && lifts && !isDark {
                    RoundedRectangle(cornerRadius: trackRadius - trackInset)
                        .fill(Theme.overHoverVeil)
                        .allowsHitTesting(false)
                }
            }
            .brightness(lit && lifts && isDark ? Theme.segmentLift : 0)
            .onHover { if $0 && active { light?.enter(index) } }
            .padding(.top, lifts ? 0 : gap)
            .onAppear {
                register()
                if active && HoverButtonStyle.forced(id) { light?.enter(index) }
            }
            .onChange(of: Registration(index: index, id: id, active: active)) { old, _ in
                if old.index != index { light?.remove(old.index, id: old.id) }
                register()
            }
            .onDisappear { light?.remove(index, id: id) }
            .id(index)
    }

    /// What `register` records: a row keeps its view while a list is filtered under it, so a change of any of these
    /// registers it again.
    private struct Registration: Equatable {
        let index: Int
        let id: String
        let active: Bool
    }

    private func register() {
        let active = choosable && isEnabled && !HoverButtonStyle.forcedState(id, "disabled")
        light?.register(index, id: id, enabled: active, choose: choose)
    }
}

/// A computer's mark, wherever the app names a computer (a run's header, the run list's filter, Settings): a Mac's
/// screen, or a Linux server's stacked racks, as the daemon says its system is (`os`, "macos" or "linux"); a computer
/// that hasn't said draws as a Mac. A sandbox (`os` "sandbox") draws a cloud. The words beside it name it; the mark itself is not read out.
struct ComputerMark: View {
    let os: String?
    var size: CGFloat = 11

    var body: some View {
        Group {
            if os == "sandbox" {
                Image(systemName: "cloud").resizable().scaledToFit().padding(.vertical, Theme.size(size * 0.1))
            } else {
                Image(os == "linux" ? .settingsServer : .settingsComputers).resizable().scaledToFit()
            }
        }
        .frame(width: Theme.size(size), height: Theme.size(size))
        .accessibilityHidden(true)
    }
}

/// The one menu's measures: its card's inset and corners, and its rows' heights, gap and lit corners.
enum MenuMetrics {
    /// The card's padding round its rows.
    static var inset: CGFloat { Theme.size(5) }
    static var borderedInset: CGFloat { inset + 1 }
    static var cardRadius: CGFloat { Theme.size(9) }
    /// A row of one line; one with a second line under it.
    static var rowHeight: CGFloat { Theme.size(28) }
    static var twoLineHeight: CGFloat { Theme.size(40) }
    /// Between a row and the one above it, so two lit rows never touch.
    static var rowGap: CGFloat { Theme.size(2) }
    static var rowRadius: CGFloat { Theme.size(5) }
}

extension View {
    /// Every menu's card, whatever it holds: the sheet's fill, a fine border, corners of 9, its rows 5 pt in, and one
    /// polarity-calibrated shadow.
    @MainActor
    func menuCard(inset: CGFloat = MenuMetrics.inset) -> some View {
        let p = Theme.palette
        return padding(inset)
            .background {
                RoundedRectangle(cornerRadius: MenuMetrics.cardRadius).fill(Theme.sheet)
                    .shadow(color: p.menuShadowColor, radius: p.menuShadowRadius, y: p.menuShadowY)
            }
            .overlay(RoundedRectangle(cornerRadius: MenuMetrics.cardRadius).strokeBorder(Theme.menuBorder))
    }
}

/// A menu card's section heading: 11 pt medium in the third text colour, 8 pt above it, 10 in, 4 below; an agent's
/// section leads with the agent's mark.
struct MenuHeader: View {
    let text: String
    var agent: AgentKind? = nil

    var body: some View {
        // A mark in the rows' check column, the name on their names.
        HStack(spacing: Theme.size(8)) {
            if let agent { AgentIcon(agent, size: Theme.size(12)) }
            Text(text).font(Theme.ui(11, .medium))
        }
        .foregroundStyle(Theme.text3)
        .padding(.top, Theme.size(8))
        .padding(.horizontal, Theme.size(10))
        .padding(.bottom, Theme.size(4))
    }
}

/// A menu card's divider: a fine white line, 4 pt in from the card's sides.
struct MenuDivider: View {
    var color = Theme.hairline

    var body: some View { Rectangle().fill(color).frame(height: 1).padding(.horizontal, Theme.size(4)) }
}

extension View {
    /// A field in a menu card, to filter or name: 32 pt tall, 10 pt in, a faint fill and border, corners of 8.
    @MainActor
    func menuField() -> some View {
        padding(.horizontal, Theme.size(10))
            .frame(height: Theme.size(32))
            .background(Theme.palette.menuFieldFill, in: RoundedRectangle(cornerRadius: Theme.size(8)))
            .overlay(RoundedRectangle(cornerRadius: Theme.size(8)).strokeBorder(Theme.hairline))
    }
}

/// The one menu's row: what it says on one line, and under it, where the row has one, a second line in 11.5 pt, muted
/// (a row that leads with a mark sets it past the mark, under the name); 28 pt tall, 40 with the second line, 10 pt in at
/// its sides, 2 pt below the row above. In a menu that chooses
/// (`chosen` given) a check slot leads every row, on its first line, checked on the chosen one; what is chosen is never
/// filled. Where the row has one, a trailing view stands at its trailing edge, centred on a row of one line and on the
/// name's line, by its baseline, of a row of two. The row the pointer or keys light
/// (`panelRow`) is filled, at corners of 5.
struct MenuRow<Content: View, Second: View, Trailing: View>: View {
    var chosen: Bool?
    let content: Content
    let second: Second
    let trailing: Trailing
    private let twoLines: Bool
    private let checkWidth: CGFloat
    @Environment(\.menuRowLit) private var lit
    @Environment(\.menuRowExternalGap) private var externalGap

    init(
        chosen: Bool? = nil, @ViewBuilder content: () -> Content, @ViewBuilder second: () -> Second,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.init(chosen: chosen, twoLines: true, content: content(), second: second(), trailing: trailing())
    }

    private init(chosen: Bool?, checkWidth: CGFloat = 12, twoLines: Bool, content: Content, second: Second, trailing: Trailing) {
        self.checkWidth = checkWidth
        self.chosen = chosen
        self.twoLines = twoLines
        self.content = content
        self.second = second
        self.trailing = trailing
    }

    var body: some View {
        HStack(alignment: twoLines ? .firstTextBaseline : .center, spacing: Theme.size(8)) {
            VStack(alignment: .leading, spacing: Theme.size(2)) {
                // The check marks the name's line, not the middle of two.
                HStack(spacing: Theme.size(8)) {
                    if let chosen {
                        PanelGlyph("checkmark", size: 11).foregroundStyle(Theme.text)
                            .frame(width: Theme.size(checkWidth))
                            .opacity(chosen ? 1 : 0)
                            .accessibilityHidden(true)
                    }
                    content
                }
                if twoLines {
                    second.font(Theme.ui(11.5)).foregroundStyle(Theme.text3).fadingLine()
                        .padding(.leading, chosen == nil ? 0 : Theme.size(checkWidth + 8))
                }
            }
            Spacer(minLength: 0)
            trailing
        }
        .padding(.horizontal, Theme.size(10))
        .frame(minHeight: twoLines ? MenuMetrics.twoLineHeight : MenuMetrics.rowHeight)
        .background(lit ? PanelLight.fill : .clear, in: RoundedRectangle(cornerRadius: MenuMetrics.rowRadius))
        .contentShape(Rectangle())
        .padding(.top, externalGap ? 0 : MenuMetrics.rowGap)
    }
}

extension MenuRow where Trailing == EmptyView {
    init(chosen: Bool? = nil, @ViewBuilder content: () -> Content, @ViewBuilder second: () -> Second) {
        self.init(chosen: chosen, twoLines: true, content: content(), second: second(), trailing: EmptyView())
    }
}

extension MenuRow where Second == EmptyView {
    init(chosen: Bool? = nil, checkWidth: CGFloat = 12, @ViewBuilder content: () -> Content, @ViewBuilder trailing: () -> Trailing) {
        self.init(chosen: chosen, checkWidth: checkWidth, twoLines: false, content: content(), second: EmptyView(), trailing: trailing())
    }
}

extension MenuRow where Second == EmptyView, Trailing == EmptyView {
    init(chosen: Bool? = nil, @ViewBuilder content: () -> Content) {
        self.init(chosen: chosen, twoLines: false, content: content(), second: EmptyView(), trailing: EmptyView())
    }
}

extension EnvironmentValues {
    /// The `MenuRow` under it is its panel's lit row (`panelRow`).
    @Entry var menuRowLit = false
    /// The `MenuRow`'s top gap is applied outside its button so the 2 pt gap takes neither hover nor click.
    @Entry var menuRowExternalGap = false
    /// Whether the enclosing `panelRow` accepts a click right now (false for an already-chosen row or segment).
    @Entry var panelRowChoosable = true
    /// A test launch's `-CC_FORCE <id>=disabled` on the enclosing `panelRow`.
    @Entry var panelRowForcedDisabled = false
    /// A test launch's `-CC_FORCE <id>=pressed` on the enclosing `panelRow`.
    @Entry var panelRowForcedPressed = false
}

/// A panel row's button: the panel's light is its only plate (`panelRow`); disabled it dims, pressed it fades, and an
/// active row takes the pointing hand.
struct PanelRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Label(configuration: configuration) }

    private struct Label: View {
        let configuration: Configuration
        @Environment(\.isEnabled) private var enabled
        @Environment(\.panelRowChoosable) private var choosable
        @Environment(\.panelRowForcedDisabled) private var forcedDisabled
        @Environment(\.panelRowForcedPressed) private var forcedPressed

        var body: some View {
            let off = !enabled || forcedDisabled
            let active = !off && choosable
            configuration.label
                .disabled(forcedDisabled)
                .opacity(off ? Theme.disabledOpacity : (active && (configuration.isPressed || forcedPressed) ? 0.7 : 1))
                .contentShape(Rectangle())
                .pointerStyle(active ? .link : .default)
        }
    }
}

extension ButtonStyle where Self == PanelRowStyle {
    /// `PanelRowStyle`.
    static var panelRow: PanelRowStyle { PanelRowStyle() }
}

/// A menu row's button in a list whose keys move its choice, not a light (Start's folders, the Folder box): the
/// pointer lights its `MenuRow` as a panel's light does and takes the pointing hand, and a test launch's `-CC_HOVER id`
/// does too; disabled it dims, pressed it fades.
struct MenuRowButtonStyle: ButtonStyle {
    let id: String

    func makeBody(configuration: Configuration) -> some View { Label(configuration: configuration, id: id) }

    private struct Label: View {
        let configuration: Configuration
        let id: String
        @State private var hovering = false
        @Environment(\.isEnabled) private var enabled

        var body: some View {
            let off = !enabled || HoverButtonStyle.forcedState(id, "disabled")
            let lit = (hovering || HoverButtonStyle.forced(id)) && !off
            configuration.label
                .disabled(HoverButtonStyle.forcedState(id, "disabled"))
                .environment(\.menuRowLit, lit)
                .environment(\.menuRowExternalGap, true)
                .opacity(
                    off
                        ? Theme.disabledOpacity
                        : (configuration.isPressed || HoverButtonStyle.forcedState(id, "pressed") ? 0.7 : 1)
                )
                .contentShape(Rectangle())
                .contentShape(.focusEffect, RoundedRectangle(cornerRadius: MenuMetrics.rowRadius))
                .onHover { hovering = $0 }
                .pointerStyle(off ? .default : .link)
                .padding(.top, MenuMetrics.rowGap)
        }
    }
}

extension ButtonStyle where Self == MenuRowButtonStyle {
    /// `MenuRowButtonStyle`.
    static func menuRow(id: String) -> MenuRowButtonStyle { MenuRowButtonStyle(id: id) }
}

/// A panel's rows that scroll: the row the keys light comes into sight.
struct PanelScroll<Content: View>: View {
    @ViewBuilder let content: Content
    @Environment(\.panelLight) private var light

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                content.background {
                    GeometryReader { Color.clear.preference(key: PanelContentHeight.self, value: $0.size.height) }
                }
            }
            .onChange(of: light?.keyed) { _, row in if let row { proxy.scrollTo(row) } }
        }
    }
}

/// How tall a scrolling panel's content is, uncut by the room it scrolls in.
struct PanelContentHeight: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// Vector marks used by the Changes panel and its action menus.
struct PanelGlyph: View {
    let symbol: String
    let size: CGFloat

    init(_ symbol: String, size: CGFloat) {
        self.symbol = symbol
        self.size = size
    }

    private static let artwork: [String: ImageResource] = [
        "arrow.triangle.branch": .panelBranch, "chevron.down": .panelDown, "chevron.right": .panelRight,
        "checkmark.circle": .panelPassed, "xmark.circle": .panelFailed, "checkmark": .panelCheck,
        "doc": .panelFile, "ellipsis": .panelMore, "desktopcomputer": .panelDesktop, "server.rack": .panelServer,
        PanelSymbol.comment: .panelComment, PanelSymbol.copy: .panelCopy, "pencil": .panelEdit,
    ]

    var body: some View {
        if let image = Self.artwork[symbol] {
            Image(image).renderingMode(.template).resizable().scaledToFit()
                .frame(width: Theme.size(size), height: Theme.size(size))
        } else {
            Image(systemName: symbol).font(.system(size: Theme.size(size)))
        }
    }
}

/// Each "…" panel act's one symbol, chosen once for both apps: the iPhone's menus draw the same act with the Phosphor
/// icon named beside it.
enum PanelSymbol {
    /// iPhone: `power`.
    static let endRun = "power"
    /// iPhone: `trash`.
    static let remove = "trash"
    /// iPhone: `arrows-in`.
    static let compact = "list.bullet"
    /// iPhone: `eraser`.
    static let clear = "eraser"
    /// iPhone: `chat-text`.
    static let comment = "text.bubble"
    /// iPhone: `copy`.
    static let copy = "doc.on.doc"
    /// iPhone: `sign-in`.
    static let signIn = "person.badge.key"
}

/// One act in a "…" panel, on the Model and Mode panels' row: an 11 pt mark in a 14 pt slot and the 12.5 pt label in a
/// `MenuRow`, lit as every panel's row is (`panelRow`, row `index`). A destructive act's mark and label are red.
struct PanelItem: View {
    let index: Int
    var gap = MenuMetrics.rowGap
    let title: String
    let symbol: String
    var destructive = false
    var enabled = true
    var opensPage = false
    /// A second line under the title.
    var detail: String?
    let id: String
    let perform: () -> Void

    var body: some View {
        Button(action: perform) { row }
        // A checked item (its mark is the check) says so to VoiceOver as well.
        .accessibilityValue(symbol == "checkmark" ? "Checked" : "")
        .buttonStyle(.panelRow)
        .panelRow(index, id: id, choosable: enabled, gap: gap, choose: perform)
        .disabled(!enabled)
        .accessibilityIdentifier(id)
    }

    @ViewBuilder private var row: some View {
        if let detail {
            MenuRow {
                mark
                name
            } second: {
                // Under the name, past the mark.
                Text(detail).padding(.leading, Theme.size(22))
            } trailing: {
                page
            }
        } else {
            MenuRow {
                mark
                name
            } trailing: {
                page
            }
        }
    }

    // An item with no mark keeps its slot, so the words of a menu that marks one choice line up.
    private var mark: some View {
        Group {
            if !symbol.isEmpty { PanelGlyph(symbol, size: symbol == "pencil" ? 13 : 11) }
        }
        .foregroundStyle(destructive ? Theme.red : Theme.text3)
        .frame(width: Theme.size(14))
        .accessibilityHidden(true)
    }

    private var name: some View {
        Text(title).font(Theme.ui(12.5)).foregroundStyle(destructive ? Theme.red : Theme.text).fadingLine()
    }

    @ViewBuilder private var page: some View {
        if opensPage {
            Image(systemName: "arrow.up.right").font(.system(size: Theme.size(9))).foregroundStyle(Theme.text3)
                .accessibilityHidden(true)
        }
    }
}

/// A menu row that only says something: its mark, its title and a second line, with no action and no light.
struct PanelInfo: View {
    let title: String
    let symbol: String
    let detail: String?
    let id: String

    var body: some View {
        MenuRow {
            PanelGlyph(symbol, size: 9.5).foregroundStyle(Theme.text3).frame(width: Theme.size(14)).accessibilityHidden(true)
            Text(title).font(Theme.ui(12.5)).foregroundStyle(Theme.text).fadingLine()
        } second: {
            // Under the title, past the mark.
            Text(detail ?? "").padding(.leading, Theme.size(22))
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(id)
    }
}

extension View {
    /// A box that sends to an agent (the reply box, a card's reason, a hunk's comment): Return sends; ⇧Return and
    /// ⌥Return add a line where the caret is (`ComposeProse.returnAddsLine`).
    func sendsOnReturn(_ send: @escaping () -> Void) -> some View {
        onKeyPress(.return, phases: .down) { press in
            let held = press.modifiers
            guard ComposeProse.returnAddsLine(
                shift: held.contains(.shift), option: held.contains(.option), command: held.contains(.command),
                control: held.contains(.control))
            else { return .ignored }
            NSApp.sendAction(#selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)), to: nil, from: nil)
            return .handled
        }
        .onSubmit(send)
    }

    /// A right-click on this view, at the pointer's place in the window's coordinates (top-left origin), the coordinates
    /// `.global` frames use. Only the right button stops here: every other click, the hover and the keyboard reach the
    /// view as before, and nothing else draws a menu for it.
    func onRightClick(_ perform: @escaping (CGPoint) -> Void) -> some View {
        overlay(RightClick(perform: perform))
    }
}

private struct RightClick: NSViewRepresentable {
    let perform: (CGPoint) -> Void

    func makeNSView(context: Context) -> Catcher { Catcher(perform: perform) }
    func updateNSView(_ view: Catcher, context: Context) { view.perform = perform }

    final class Catcher: NSView {
        var perform: (CGPoint) -> Void

        init(perform: @escaping (CGPoint) -> Void) {
            self.perform = perform
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func hitTest(_ point: NSPoint) -> NSView? {
            NSApp.currentEvent?.type == .rightMouseDown ? super.hitTest(point) : nil
        }

        override func rightMouseDown(with event: NSEvent) {
            guard let content = window?.contentView else { return }
            let point = content.convert(event.locationInWindow, from: nil)
            perform(CGPoint(x: point.x, y: content.isFlipped ? point.y : content.bounds.height - point.y))
        }
    }
}

/// A menu button’s current bounds in the content view, including when it sits in a separately hosted table row.
struct MenuAnchor: NSViewRepresentable {
    @MainActor final class Position {
        fileprivate weak var view: NSView?

        var rect: CGRect? {
            guard let view, let content = view.window?.contentView else { return nil }
            var rect = content.convert(view.bounds, from: view)
            if !content.isFlipped { rect.origin.y = content.bounds.maxY - rect.maxY }
            return rect
        }
    }

    let position: Position

    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) { position.view = view }
}

/// The one "…" panel the main window shows for a row: where it was asked for, what it holds, and whose it is. A row
/// opens it at the click with what it knows (its "…"'s frame, or a point where a right-click landed) and the items it
/// builds over its own subject, so the panel never looks its row up.
@Observable @MainActor final class RowMenu {
    struct Item: Identifiable {
        let id: String
        let title: String
        let symbol: String
        let destructive: Bool
        /// Set apart from what comes before it by a divider.
        var apart = false
        var enabled = true
        /// The item opens a page outside the app: marked at its trailing end.
        var opensPage = false
        /// A second line under the title: what the item says, or why it is dimmed.
        var detail: String?
        /// Words only, no action: drawn as a row that is not a button.
        var info = false
        let perform: () -> Void
    }

    struct Shown {
        let owner: String
        let rect: CGRect
        let items: [Item]
        /// Its trailing edge on the rect's, where the leading edge would be.
        let trailing: Bool
        /// In place of items, a panel of its own, as wide as it makes itself and at most as tall as the room it is
        /// given: a start ask's row menus, opened from a conversation row that would clip them.
        var panel: ((CGFloat) -> AnyView)? = nil
        /// A panel that opens below its rect, as a menu does, rather than above it where it fits.
        var below = false
        var minimumWidth: CGFloat?
        /// A corner to attach the item card to while the button’s rect still owns dismissal and flipping.
        var attachment: CGPoint?
        var inset: CGFloat { minimumWidth == nil ? MenuMetrics.inset : MenuMetrics.borderedInset }
    }

    private(set) var shown: Shown?

    /// Opens `items` by `rect`, in the window's coordinates, ending at the rect's trailing edge when `trailing`; the same
    /// control asking again closes it.
    func toggle(
        _ rect: CGRect, owner: String, items: [Item], trailing: Bool = false, minimumWidth: CGFloat? = nil,
        attachment: CGPoint? = nil
    ) {
        shown = shown?.owner == owner && shown?.rect == rect
            ? nil : Shown(owner: owner, rect: rect, items: items, trailing: trailing, minimumWidth: minimumWidth, attachment: attachment)
    }

    /// Opens `panel`, made for the room it is given, by `rect`, in the window's coordinates, `below` it as a menu
    /// opens; the same owner asking again closes it.
    func toggle(_ rect: CGRect, owner: String, below: Bool = false, panel: @escaping (CGFloat) -> AnyView) {
        shown = shown?.owner == owner
            ? nil : Shown(owner: owner, rect: rect, items: [], trailing: false, panel: panel, below: below)
    }

    func close() { shown = nil }
}

extension View {
    /// The main window's row menu (`RowMenu`), drawn over everything in the window: its leading edge on the rect it was
    /// opened by, below it where it fits, above it where it would cross the window's bottom, never past the window's
    /// sides (`PanelPlace`). It closes as
    /// every panel does (`closesPanel`), the rect being its control.
    func rowMenuHost(_ menu: RowMenu) -> some View { modifier(RowMenuHost(menu: menu)) }
}

private struct RowMenuHost: ViewModifier {
    let menu: RowMenu
    /// At least this wide, and as wide as its longest item, so no item's words are cut.
    static var minWidth: CGFloat { Theme.size(180) }
    @State private var size: CGSize = CGSize(width: minWidth, height: 0)
    /// The open panel's own height, its content's uncut by its room (`PanelContentHeight`); 0 until it has measured.
    @State private var natural: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .environment(menu)
            .overlay(alignment: .topLeading) {
                GeometryReader { window in
                    if let shown = menu.shown {
                        let bounds = window.frame(in: .global)
                        let corner = place(shown, in: bounds)
                        Group {
                            if let panel = shown.panel {
                                panel(room(shown, in: bounds))
                                    .onPreferenceChange(PanelContentHeight.self) { natural = $0 }
                            } else {
                                VStack(alignment: .leading, spacing: 0) {
                                    ForEach(Array(shown.items.enumerated()), id: \.element.id) { index, item in
                                        // The red item stands apart from what comes before it, as does one set apart.
                                        if index > 0,
                                            item.apart || item.destructive && !shown.items[index - 1].destructive
                                        {
                                            MenuDivider().padding(.vertical, Theme.size(4))
                                        }
                                        if item.info {
                                            PanelInfo(title: item.title, symbol: item.symbol, detail: item.detail, id: item.id)
                                        } else {
                                            PanelItem(
                                                index: index, gap: index == 0 && shown.minimumWidth != nil ? 0 : MenuMetrics.rowGap,
                                                title: item.title, symbol: item.symbol, destructive: item.destructive,
                                                enabled: item.enabled, opensPage: item.opensPage, detail: item.detail, id: item.id
                                            ) {
                                                menu.close()
                                                item.perform()
                                            }
                                        }
                                    }
                                }
                                .frame(minWidth: (shown.minimumWidth ?? Self.minWidth) - 2 * shown.inset)
                            }
                        }
                        .fixedSize()
                        .menuCard(inset: shown.inset)
                        // The card takes every click inside it: one on a header or a gap does nothing, rather than
                        // reaching what is under it.
                        .contentShape(RoundedRectangle(cornerRadius: MenuMetrics.cardRadius))
                        .onTapGesture {}
                        .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
                        .modifier(ControlRect(rect: shown.rect, window: bounds))
                        .openPanel()
                        .offset(x: corner.x - bounds.minX, y: corner.y - bounds.minY)
                    }
                }
            }
            .onChange(of: menu.shown?.owner) { natural = 0 }
            .modifier(ClosesPanel(
                open: Binding(get: { menu.shown != nil }, set: { if !$0 { menu.close() } }), measuresControl: false))
    }

    /// Its top leading corner: its leading edge on the rect's (its trailing edge, for a `trailing` menu), below it where
    /// it fits, above it where it would cross the window's bottom, inside the window's sides. A right-click's point: its
    /// top leading corner there. A panel stands above its rect where it fits there whole, else on the side with more
    /// room, made to fit there (`room`).
    private func place(_ shown: RowMenu.Shown, in bounds: CGRect) -> CGPoint {
        let rect = shown.rect
        let point = rect.size == .zero
        let gap = point ? 0 : Theme.panelGap
        let below = shown.attachment?.y ?? (rect.maxY + gap)
        let above = rect.minY - gap - size.height
        let fitsBelow =
            shown.panel == nil
            ? below + size.height <= bounds.maxY || above < bounds.minY
            : shown.below || !panelAbove(rect, in: bounds)
        let y = fitsBelow ? below : above
        let leading = shown.trailing && !point ? (shown.attachment?.x ?? rect.maxX) - size.width : rect.minX
        return CGPoint(x: PanelPlace.place(widest: size.width, leading: leading, box: bounds).x, y: y)
    }
}

extension RowMenuHost {
    /// The most a panel's own content may take: up to 360 pt, on its side of `rect` (`panelAbove`).
    func room(_ shown: RowMenu.Shown, in bounds: CGRect) -> CGFloat {
        let above = !shown.below && panelAbove(shown.rect, in: bounds)
        return max(0, min(360, above ? roomAbove(shown.rect, in: bounds) : roomBelow(shown.rect, in: bounds)))
    }

    /// A panel opens above its rect (49b) where its own height fits there, else on the side with more room.
    func panelAbove(_ rect: CGRect, in bounds: CGRect) -> Bool {
        let above = roomAbove(rect, in: bounds)
        return above >= natural + 1 || above >= roomBelow(rect, in: bounds)
    }

    /// The window above and below `rect`, less the gap, the window's margin and the card's inset.
    private func roomAbove(_ rect: CGRect, in bounds: CGRect) -> CGFloat {
        rect.minY - bounds.minY - Theme.panelGap - PanelPlace.margin - 2 * MenuMetrics.inset
    }
    private func roomBelow(_ rect: CGRect, in bounds: CGRect) -> CGFloat {
        bounds.maxY - rect.maxY - Theme.panelGap - PanelPlace.margin - 2 * MenuMetrics.inset
    }
}

/// Tells the open panel's closing where its control is: the rect it was opened by.
private struct ControlRect: ViewModifier {
    let rect: CGRect
    let window: CGRect
    @Environment(\.panelFrames) private var frames

    func body(content: Content) -> some View {
        content
            .onAppear { frames?.control = rect }
            .onChange(of: rect) { _, rect in frames?.control = rect }
            #if DEBUG
                // For a render's check: once, where the panel stands beside its control and inside its window.
                .task(id: rect) {
                    guard RenderWindow.isRendering else { return }
                    try? await Task.sleep(for: .milliseconds(300))
                    guard let panel = frames?.panel else { return }
                    func text(_ r: CGRect) -> String { "\(Int(r.minX)) \(Int(r.minY)) \(Int(r.width)) \(Int(r.height))" }
                    print("panel: \(text(panel)); control: \(text(rect)); window: \(text(window))")
                }
            #endif
    }
}

/// `text` on the general pasteboard as plain text, in place of whatever it held: every Copy in the app.
@MainActor func copyToPasteboard(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
}

/// A block's Copy, as the iPhone's code block draws it: the glyph alone at the block's trailing edge, centred on the
/// whole block it copies, a check in green for a moment once it has. The block keeps `slot` clear at its trailing edge
/// for its whole height, so the end of a line, a command's above all, is never under it.
struct CopyButton: View {
    let text: String
    let id: String
    @State private var copied = false
    @State private var reset: Task<Void, Never>?

    /// The text's trailing room: the button, its inset from the block's edge, and a gap before the text.
    static var slot: CGFloat { size + inset + Theme.size(8) }
    private static var size: CGFloat { Theme.size(24) }
    private static var inset: CGFloat { Theme.size(4) }

    var body: some View {
        Button(action: copy) {
            PanelGlyph(copied ? "checkmark" : PanelSymbol.copy, size: 11)
                .foregroundStyle(copied ? Theme.green : Theme.text3)
                .frame(width: Self.size, height: Self.size)
                .contentShape(Rectangle())
        }
        .buttonStyle(.hover(radius: Theme.size(5), id: id))
        .padding(.trailing, Self.inset)
        .help("Copy")
        .accessibilityLabel("Copy")
        .accessibilityValue(copied ? "Copied" : "")
        .accessibilityIdentifier(id)
        #if DEBUG
            .onAppear { if RenderWindow.copied.contains(id) { copied = true } }
        #endif
    }

    private func copy() {
        copyToPasteboard(text)
        reset?.cancel()
        copied = true
        reset = Task {
            try? await Task.sleep(for: .seconds(CC.duration.toast))
            guard !Task.isCancelled else { return }
            copied = false
        }
    }
}

/// The keyboard given by code to a field that holds words: the caret goes at the end of them, a turn later, once AppKit's
/// select-all for a field made first responder by code is done, so the next key adds to the words and never replaces
/// them. Not where the caret was, which a vertical field does not report.
@MainActor
func giveKeyboard(_ focused: FocusState<Bool>.Binding) {
    focused.wrappedValue = true
    DispatchQueue.main.async { caretToEnd() }
}

/// The caret at the end of the words in the field that has the keyboard, set on its text view once. Never held in a
/// `TextField(selection:)` binding: a vertical field leaves the caret it once wrote there, and puts it back when it is
/// drawn again, as when a turn arrives, so the next key lands in the middle of the words.
@MainActor
func caretToEnd() {
    guard let field = NSApp.keyWindow?.firstResponder as? NSTextView else { return }
    field.setSelectedRange(NSRange(location: (field.string as NSString).length, length: 0))
}

extension NSApplication {
    /// The press being handled is a double click's second (or later) one: a button that changed under the first, Send
    /// turned Stop, ignores it.
    var isSecondClick: Bool {
        guard let event = currentEvent, [.leftMouseDown, .leftMouseUp].contains(event.type) else { return false }
        return event.clickCount > 1
    }
}

/// Text on one line that, when the line is too short for it, fades out over 24 pt, clear for the last 4 pt before
/// its edge, instead of ending in an ellipsis. `start` fades its start instead and keeps its end in view, for a path
/// or a branch. It takes no more room than it needs.
struct Fading<Label: View>: View {
    var start = false
    var clearEnd: CGFloat = 4
    @ViewBuilder let label: Label

    var body: some View {
        // What takes the room, what VoiceOver reads and what a drag selects: the label cut to the line at the end the
        // fade hides, so its letters lie under the drawn ones, never drawn itself. The whole line is drawn over it in a
        // canvas, outside the layout, so no frame reaches past what is drawn.
        UpToWhole { label.lineLimit(1).truncationMode(start ? .head : .tail).colorMultiply(.clear) }
            .overlay {
                Canvas { context, size in
                    guard let line = context.resolveSymbol(id: 0) else { return }
                    let cut = line.size.width > size.width + 0.5
                    let x = start && cut ? size.width - line.size.width : 0
                    let room = CGRect(origin: .zero, size: size)
                    context.clip(to: Path(room))
                    if cut {
                        context.clipToLayer { mask in
                            mask.fill(Path(room), with: .linearGradient(
                                Gradient(stops: fadeStops(room: size.width, clearEnd: clearEnd)),
                                startPoint: CGPoint(x: start ? size.width : 0, y: 0),
                                endPoint: CGPoint(x: start ? 0 : size.width, y: 0)))
                        }
                    }
                    context.draw(line, at: CGPoint(x: x, y: size.height / 2), anchor: .leading)
                } symbols: {
                    label.lineLimit(1).fixedSize().tag(0)
                }
                .accessibilityHidden(true)
            }
    }
}

/// Takes the width offered, up to its label's whole width, and lays the label out in it: a cut label claims only what
/// its ellipsis leaves, which would give the line's other parts the rest.
private struct UpToWhole: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let label = subviews.first else { return .zero }
        let whole = label.sizeThatFits(.unspecified)
        return CGSize(width: min(proposal.width ?? whole.width, whole.width), height: whole.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

/// The stops for a 24 pt fade followed by the clear space at the edge of the line.
func fadeStops(room: CGFloat, clearEnd: CGFloat = 4) -> [Gradient.Stop] {
    [
        .init(color: .black, location: 0),
        .init(color: .black, location: max(0, 1 - Theme.size(24 + clearEnd) / max(room, 1))),
        .init(color: .clear, location: max(0, 1 - Theme.size(clearEnd) / max(room, 1))),
        .init(color: .clear, location: 1),
    ]
}

/// Text over at most `limit` lines that, when there is more of it, fades out at the end of its last line as `Fading`
/// does instead of ending in an ellipsis.
struct FadingLines<Label: View>: View {
    let limit: Int
    @ViewBuilder let label: Label
    @State private var width: CGFloat = 0

    var body: some View {
        // As `Fading`: the label over its lines takes the room and is what VoiceOver reads; the whole text is drawn
        // over it in a canvas.
        label.lineLimit(limit).colorMultiply(.clear)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .overlay {
                Canvas { context, size in
                    guard let text = context.resolveSymbol(id: 0), let line = context.resolveSymbol(id: 1) else {
                        return
                    }
                    context.clip(to: Path(CGRect(origin: .zero, size: size)))
                    if text.size.height > size.height + 0.5 {
                        let last = max(0, size.height - line.size.height)
                        context.clipToLayer { mask in
                            mask.fill(Path(CGRect(x: 0, y: 0, width: size.width, height: last)), with: .color(.black))
                            mask.fill(
                                Path(CGRect(x: 0, y: last, width: size.width, height: size.height - last)),
                                with: .linearGradient(
                                    Gradient(stops: fadeStops(room: size.width)),
                                    startPoint: .zero, endPoint: CGPoint(x: size.width, y: 0)))
                        }
                    }
                    context.draw(text, at: .zero, anchor: .topLeading)
                } symbols: {
                    label.lineLimit(nil).frame(width: width, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true).tag(0)
                    label.lineLimit(1).fixedSize().tag(1)
                }
                .accessibilityHidden(true)
            }
    }
}

extension View {
    /// This view on one line, faded where it is cut (`Fading`).
    func fadingLine(start: Bool = false) -> some View { Fading(start: start) { self } }

    /// This text over at most `limit` lines, its last faded where it is cut (`FadingLines`).
    func fadingLines(_ limit: Int) -> some View { FadingLines(limit: limit) { self } }
}
