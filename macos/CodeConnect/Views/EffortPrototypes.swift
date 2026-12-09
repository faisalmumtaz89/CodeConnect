#if DEBUG
    import CodeConnectKit
    import SwiftUI

    /// **Five prototypes of the model card's effort control** (never shipped): `-CC_EFFORT_OPTION 1…5` draws one of them
    /// under the model list, in a run's reply box and on the Start form's model menu; 0, absent or out of range is
    /// today's row of segments (`HostedSettingsButton.efforts`). `-CC_EFFORT_OPEN YES` opens option 2's pull-down with the
    /// card, and `-CC_EFFORT_SET <value>` seeds the Start menu's own effort (the Start form has none to send).
    enum EffortOption {
        static var current: Int {
            let option = UserDefaults.standard.integer(forKey: "CC_EFFORT_OPTION")
            return (0...5).contains(option) ? option : 0
        }
        static var opensPullDown: Bool { UserDefaults.standard.bool(forKey: "CC_EFFORT_OPEN") }
        static var seed: String? { UserDefaults.standard.string(forKey: "CC_EFFORT_SET") }
    }

    /// One level of a model's effort scale.
    struct EffortLevel: Hashable {
        let value: String
        let label: String

        /// The name as the agent sent it, its first letter a capital where it sent a bare word ("none", "minimal").
        init(value: String, label: String) {
            self.value = value
            self.label = label.prefix(1).uppercased() + label.dropFirst()
        }

        /// Weakest first, in the order Orca ranks the names it knows (`refs/orca/src/shared/agent-session/options/view/
        /// effort-level-order.ts:1-11`); nil for a name no rank holds.
        var rank: Int? { Self.order.firstIndex(of: value) }
        private static let order = ["none", "off", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"]

        /// The word a narrow place has room for.
        var short: String {
            switch value {
            case "medium": "Med"
            case "xhigh": "XHigh"
            case "minimal": "Min"
            case "max": "Max"
            default: label
            }
        }
    }

    /// A model's levels as a scale: the strengths weakest first, and the agent's own "default" level, which is no
    /// strength, apart.
    struct EffortScale {
        let steps: [EffortLevel]
        let auto: EffortLevel?

        init(_ levels: [EffortLevel]) {
            auto = levels.first { $0.value == "default" }
            let strengths = levels.filter { $0.value != "default" }
            steps = strengths.filter { $0.rank != nil }.sorted { $0.rank! < $1.rank! } + strengths.filter { $0.rank == nil }
        }

        func index(of value: String?) -> Int? { steps.firstIndex { $0.value == value } }
    }

    /// What every prototype draws from, and does: the scale, the level in force (nil: none of the scale's, the agent's
    /// own default), whether the person has chosen none (`isDefault`), the first panel row it may take, and a choice.
    struct EffortInput {
        let scale: EffortScale
        let chosen: String?
        let isDefault: Bool
        let first: Int
        let choose: (String) -> Void

        var index: Int? { scale.index(of: chosen) }
        var autoChosen: Bool { scale.auto.map { $0.value == chosen } ?? false }
        /// The level's own name, "Default" while the agent's own default is the one in force.
        var name: String? {
            if autoChosen { return "Default" }
            return index.map { scale.steps[$0].label }
        }
    }

    /// The effort control under a model card's list, as `EffortOption.current` says.
    struct EffortControl: View {
        let levels: [EffortLevel]
        let chosen: String?
        let isDefault: Bool
        let firstRow: Int
        let choose: (String) -> Void

        var body: some View {
            let input = EffortInput(
                scale: EffortScale(levels), chosen: chosen, isDefault: isDefault, first: firstRow, choose: choose)
            VStack(alignment: .leading, spacing: 0) {
                MenuDivider().padding(.vertical, Theme.size(5))
                if levels.isEmpty {
                    EffortNone(option: EffortOption.current)
                } else {
                    switch EffortOption.current {
                    case 1: EffortSlider(input: input)
                    case 2: EffortPullDown(input: input)
                    case 3: EffortBars(input: input)
                    case 4: EffortStepper(input: input)
                    default: EffortChips(input: input)
                    }
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Effort")
        }
    }

    // MARK: Pieces they share

    /// "Effort" and, at the end, the level in force, with "Default" beside it while none was chosen.
    private struct EffortHeader<Trailing: View>: View {
        let input: EffortInput
        var live: String? = nil
        var showsValue = true
        @ViewBuilder let trailing: Trailing

        var body: some View {
            HStack(spacing: Theme.size(6)) {
                Text("Effort").font(Theme.ui(11, .medium)).foregroundStyle(Theme.text3)
                Spacer(minLength: Theme.size(6))
                trailing
                if showsValue, let name = live ?? input.name {
                    Text(name).font(Theme.ui(12, .medium)).foregroundStyle(Theme.text)
                    if input.isDefault, !input.autoChosen {
                        Text("Default").font(Theme.ui(11)).foregroundStyle(Theme.text3)
                    }
                }
            }
            .padding(.horizontal, Theme.size(10))
            .padding(.top, Theme.size(2))
            .padding(.bottom, Theme.size(4))
        }
    }

    extension EffortHeader where Trailing == EmptyView {
        init(input: EffortInput, live: String? = nil, showsValue: Bool = true) {
            self.init(input: input, live: live, showsValue: showsValue) { EmptyView() }
        }
    }

    /// A pill: the agent's own "default" level, or a level that wraps.
    private struct EffortPill: View {
        let text: String
        let note: String?
        let chosen: Bool
        let row: Int
        let id: String
        let choose: () -> Void

        var body: some View {
            Button(action: choose) {
                HStack(spacing: Theme.size(4)) {
                    Text(text).font(Theme.ui(11.5, chosen ? .medium : .regular))
                    if let note { Text(note).font(Theme.ui(10.5)).foregroundStyle(Theme.text3) }
                }
                .foregroundStyle(chosen ? Theme.text : Theme.text2)
                .padding(.horizontal, Theme.size(9))
                .frame(height: Theme.size(22))
                .background(chosen ? Theme.selected : .clear, in: Capsule())
                .overlay(Capsule().strokeBorder(chosen ? Theme.selectedBorder : Theme.hairline))
                .contentShape(Capsule())
            }
            .buttonStyle(.panelRow)
            .panelRow(row, id: id, choosable: !chosen, lifts: true, choose: choose)
            .accessibilityIdentifier(id)
            .accessibilityAddTraits(chosen ? .isSelected : [])
        }
    }

    /// The agent's own default as a pill beside the header's value, where a scale has one.
    private struct EffortAutoPill: View {
        let input: EffortInput
        let row: Int

        var body: some View {
            if let auto = input.scale.auto {
                EffortPill(
                    text: "Default", note: nil, chosen: input.autoChosen, row: row, id: "effort.level.default",
                    choose: { input.choose(auto.value) })
            }
        }
    }

    /// A model that offers no levels: one quiet line, so the card keeps its height and says why.
    private struct EffortNone: View {
        let option: Int

        var body: some View {
            if option == 2 {
                HStack {
                    Text("Effort").font(Theme.ui(12.5)).foregroundStyle(Theme.text3)
                    Spacer()
                    Text("Not offered").font(Theme.ui(12.5)).foregroundStyle(Theme.text3)
                }
                .padding(.horizontal, Theme.size(10))
                .frame(height: Theme.size(28))
                .background(Theme.palette.menuFieldFill.opacity(0.5), in: RoundedRectangle(cornerRadius: Theme.size(8)))
                .padding(.horizontal, Theme.size(4))
            } else {
                VStack(alignment: .leading, spacing: Theme.size(4)) {
                    HStack {
                        Text("Effort").font(Theme.ui(11, .medium)).foregroundStyle(Theme.text3)
                        Spacer()
                        Text("No effort levels").font(Theme.ui(11.5)).foregroundStyle(Theme.text3)
                    }
                    if option == 1 {
                        Capsule().fill(Theme.palette.effortTrackFill.opacity(0.6)).frame(height: Theme.size(5))
                            .padding(.vertical, Theme.size(8))
                    }
                }
                .padding(.horizontal, Theme.size(10))
                .padding(.vertical, Theme.size(4))
            }
        }
    }

    // MARK: 1 · A slider with a notch for each level

    /// A track with a notch for each level and a thumb on the one in force: a click or a drag chooses, the label above
    /// follows the thumb, and the ends are named. The notches are the panel's rows, so ↓ ↩ reach them as they reach
    /// the segments today.
    private struct EffortSlider: View {
        let input: EffortInput
        @State private var dragging: Int?

        private var thumb: CGFloat { Theme.size(14) }
        private var height: CGFloat { Theme.size(26) }

        var body: some View {
            let steps = input.scale.steps
            let shown = dragging ?? input.index
            VStack(alignment: .leading, spacing: 0) {
                EffortHeader(input: input, live: dragging.map { steps[$0].label }) {
                    EffortAutoPill(input: input, row: input.first + steps.count)
                }
                track(steps, shown: shown)
                    .padding(.horizontal, Theme.size(10))
                HStack {
                    Text(steps.first?.short ?? "")
                    Spacer()
                    Text(steps.last?.short ?? "")
                }
                .font(Theme.ui(10.5)).foregroundStyle(Theme.text3)
                .padding(.horizontal, Theme.size(10) + thumb / 2 - Theme.size(4))
                .padding(.bottom, Theme.size(3))
            }
        }

        private func track(_ steps: [EffortLevel], shown: Int?) -> some View {
            GeometryReader { geo in
                let inset = thumb / 2
                let span = max(geo.size.width - 2 * inset, 1)
                let place = { (index: Int) -> CGFloat in
                    inset + span * CGFloat(index) / CGFloat(max(steps.count - 1, 1))
                }
                ZStack(alignment: .leading) {
                    Capsule().fill(Theme.palette.effortTrackFill).frame(height: Theme.size(5))
                    if let shown {
                        Capsule().fill(Theme.text2).frame(width: place(shown), height: Theme.size(5))
                    }
                    ForEach(Array(steps.enumerated()), id: \.offset) { index, level in
                        notch(level, index: index, shown: shown)
                            .position(x: place(index), y: height / 2)
                    }
                    if let shown {
                        Circle().fill(Theme.text).frame(width: thumb, height: thumb)
                            .shadow(color: .black.opacity(0.35), radius: 2, y: 1)
                            .position(x: place(shown), y: height / 2)
                            .allowsHitTesting(false)
                    }
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 3)
                        .onChanged { dragging = nearest($0.location.x, inset: inset, span: span, count: steps.count) }
                        .onEnded {
                            let index = nearest($0.location.x, inset: inset, span: span, count: steps.count)
                            dragging = nil
                            input.choose(steps[index].value)
                        }
                )
            }
            .frame(height: height)
        }

        private func nearest(_ x: CGFloat, inset: CGFloat, span: CGFloat, count: Int) -> Int {
            let fraction = min(max((x - inset) / span, 0), 1)
            return Int((fraction * CGFloat(max(count - 1, 1))).rounded())
        }

        /// A notch: a dot on the track, a button that chooses its level, ringed while the panel's light is on it.
        private func notch(_ level: EffortLevel, index: Int, shown: Int?) -> some View {
            let chosen = index == shown
            return Button {
                input.choose(level.value)
            } label: {
                NotchDot(filled: shown.map { index <= $0 } ?? false)
                    .frame(width: Theme.size(24), height: height)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.panelRow)
            .accessibilityIdentifier("effort.level.\(level.value)")
            .accessibilityLabel(level.label)
            .accessibilityAddTraits(chosen ? .isSelected : [])
            .help(level.label)
            .panelRow(
                input.first + index, id: "effort.level.\(level.value)", choosable: !chosen, lifts: false,
                choose: { input.choose(level.value) }
            )
        }
    }

    private struct NotchDot: View {
        let filled: Bool
        @Environment(\.menuRowLit) private var lit

        var body: some View {
            Circle().fill(filled ? Theme.sheet.opacity(0.6) : Theme.text3.opacity(0.55))
                .frame(width: Theme.size(5), height: Theme.size(5))
                .overlay { if lit { Circle().strokeBorder(Theme.text, lineWidth: 1.5).frame(width: Theme.size(14), height: Theme.size(14)) } }
        }
    }

    // MARK: 2 · One row that pulls down the levels

    /// "Effort" and the level in force on one row, as a pop-up button reads, its up-down chevrons at the end; a click
    /// pulls the levels down over the list, the one in force checked.
    private struct EffortPullDown: View {
        let input: EffortInput
        @State private var open = EffortOption.opensPullDown

        private var rowHeight: CGFloat { Theme.size(28) }

        var body: some View {
            Button {
                open.toggle()
            } label: {
                HStack(spacing: Theme.size(6)) {
                    Text("Effort").font(Theme.ui(12.5)).foregroundStyle(Theme.text2)
                    Spacer(minLength: Theme.size(6))
                    Text(input.name ?? "Default").font(Theme.ui(12.5, .medium)).foregroundStyle(Theme.text)
                    if input.isDefault, !input.autoChosen {
                        Text("Default").font(Theme.ui(11.5)).foregroundStyle(Theme.text3)
                    }
                    Image(systemName: "chevron.up.chevron.down").font(.system(size: Theme.size(8.5), weight: .semibold))
                        .foregroundStyle(Theme.text3)
                }
                .padding(.horizontal, Theme.size(10))
                .frame(height: rowHeight)
                .background(Theme.palette.menuFieldFill, in: RoundedRectangle(cornerRadius: Theme.size(8)))
                .overlay(RoundedRectangle(cornerRadius: Theme.size(8)).strokeBorder(Theme.hairline))
                .contentShape(Rectangle())
            }
            .buttonStyle(.hover(radius: Theme.size(8), id: "effort.pulldown"))
            .padding(.horizontal, Theme.size(4))
            .accessibilityLabel("Effort, \(input.name ?? "Default")")
            .accessibilityIdentifier("effort.pulldown")
            .accessibilityValue(open ? "open" : "closed")
            .overlay(alignment: .bottomTrailing) {
                if open { levels.offset(x: -Theme.size(4), y: -(rowHeight + Theme.size(4))) }
            }
        }

        private var levels: some View {
            let steps = input.scale.steps
            return VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(steps.enumerated()), id: \.offset) { index, level in
                    row(level, at: index)
                }
                if let auto = input.scale.auto {
                    MenuDivider().padding(.vertical, Theme.size(4))
                    row(auto, at: steps.count)
                }
            }
            .frame(width: Theme.size(190))
            .menuCard()
            .contentShape(RoundedRectangle(cornerRadius: MenuMetrics.cardRadius))
            .onTapGesture {}
        }

        private func row(_ level: EffortLevel, at index: Int) -> some View {
            let marked = input.chosen == level.value
            let act = {
                open = false
                input.choose(level.value)
            }
            return Button(action: act) {
                MenuRow(chosen: marked) {
                    Text(level.label).font(Theme.ui(12.5)).foregroundStyle(Theme.text)
                } trailing: {
                    if marked, input.isDefault, level.value != "default" {
                        Text("Default").font(Theme.ui(11)).foregroundStyle(Theme.text3)
                    }
                }
            }
            .buttonStyle(.panelRow)
            .panelRow(input.first + index, id: "effort.level.\(level.value)", choose: act)
            .accessibilityIdentifier("effort.level.\(level.value)")
            .accessibilityAddTraits(marked ? .isSelected : [])
        }
    }

    // MARK: 3 · Segments that carry a level's bars

    /// The app's own segmented track, each segment a level's rising bars (a few of them filled) and, where five fit, its
    /// short name; past five the names go to the header and the tooltip. The agent's own default is a pill apart.
    private struct EffortBars: View {
        let input: EffortInput

        var body: some View {
            let steps = input.scale.steps
            let named = steps.count <= 5
            VStack(alignment: .leading, spacing: 0) {
                EffortHeader(input: input) { EffortAutoPill(input: input, row: input.first + steps.count) }
                SegmentedTrack(
                    options: steps, chosen: input.index.map { steps[$0] }, fill: Theme.palette.effortTrackFill,
                    firstPanelRow: input.first, id: { "effort.level.\($0.value)" },
                    choose: { input.choose($0.value) }, radius: Theme.size(6), spacing: 0, border: nil
                ) { level, chosen in
                    let index = steps.firstIndex(of: level) ?? 0
                    VStack(spacing: Theme.size(3)) {
                        Bars(count: steps.count, filled: index + 1, on: chosen)
                        if named {
                            Text(level.short).font(Theme.ui(10.5, chosen ? .medium : .regular))
                                .foregroundStyle(chosen ? Theme.text : Theme.text3).fadingLine()
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: Theme.size(named ? 34 : 26))
                    .help(level.label)
                }
                .padding(.horizontal, Theme.size(6))
                .padding(.bottom, Theme.size(4))
            }
        }
    }

    /// One rising bar for each level of the scale (as t3code draws them, `refs/t3code/apps/web/src/components/chat/
    /// EffortGlyph.tsx:57-100`), `filled` of them lit.
    private struct Bars: View {
        let count: Int
        let filled: Int
        let on: Bool

        var body: some View {
            // Past five levels the names are gone, so the bars grow to carry them.
            let tall: CGFloat = count > 5 ? 15 : 11
            HStack(alignment: .bottom, spacing: Theme.size(1.5)) {
                ForEach(0..<count, id: \.self) { bar in
                    RoundedRectangle(cornerRadius: Theme.size(1))
                        .fill(bar < filled ? (on ? Theme.text : Theme.text2) : Theme.text3.opacity(0.35))
                        .frame(
                            width: Theme.size(3),
                            height: Theme.size(3 + (tall - 3) * CGFloat(bar) / CGFloat(max(count - 1, 1))))
                }
            }
            .frame(height: Theme.size(tall), alignment: .bottom)
        }
    }

    // MARK: 4 · A stepper over a meter of dots

    /// − and + step through the levels, a dot for each between them, filled up to the one in force; under it, where it
    /// stands in the scale. The steps are the panel's first two rows.
    private struct EffortStepper: View {
        let input: EffortInput

        var body: some View {
            let steps = input.scale.steps
            let index = input.index
            VStack(alignment: .leading, spacing: 0) {
                EffortHeader(input: input)
                HStack(spacing: Theme.size(8)) {
                    step("chevron.left", row: input.first, to: index.map { $0 - 1 }, steps: steps, name: "Lower")
                    Spacer(minLength: 0)
                    HStack(spacing: Theme.size(7)) {
                        ForEach(Array(steps.enumerated()), id: \.offset) { at, level in
                            Button { input.choose(level.value) } label: {
                                Circle().fill(index.map { at <= $0 } == true ? Theme.text : Theme.text3.opacity(0.35))
                                    .frame(width: Theme.size(8), height: Theme.size(8))
                                    .padding(Theme.size(2))
                                    .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .pointerStyle(.link)
                            .help(level.label)
                            .accessibilityLabel(level.label)
                            .accessibilityIdentifier("effort.dot.\(level.value)")
                        }
                    }
                    Spacer(minLength: 0)
                    step("chevron.right", row: input.first + 1, to: index.map { $0 + 1 }, steps: steps, name: "Higher")
                }
                .padding(.horizontal, Theme.size(6))
                HStack {
                    Text(caption(count: steps.count, index: index)).font(Theme.ui(11)).foregroundStyle(Theme.text3)
                    Spacer()
                    EffortAutoPill(input: input, row: input.first + 2)
                }
                .padding(.horizontal, Theme.size(10))
                .padding(.top, Theme.size(2))
                .padding(.bottom, Theme.size(4))
            }
        }

        private func caption(count: Int, index: Int?) -> String {
            guard let index else { return "The agent’s own default" }
            return "\(index + 1) of \(count)" + (input.isDefault ? " · the model’s default" : "")
        }

        private func step(_ symbol: String, row: Int, to target: Int?, steps: [EffortLevel], name: String) -> some View {
            let reach = target.flatMap { steps.indices.contains($0) ? steps[$0] : nil }
            let act = { if let reach { input.choose(reach.value) } }
            return Button(action: act) {
                Image(systemName: symbol).font(.system(size: Theme.size(10), weight: .semibold))
                    .foregroundStyle(Theme.text2)
                    .frame(width: Theme.size(30), height: Theme.size(24))
                    .background(Theme.palette.effortTrackFill, in: RoundedRectangle(cornerRadius: Theme.size(6)))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.panelRow)
            .panelRow(row, id: "effort.step.\(symbol)", choosable: reach != nil, lifts: true, choose: act)
            .disabled(reach == nil)
            .accessibilityLabel(name)
            .accessibilityIdentifier("effort.step.\(symbol)")
        }
    }

    // MARK: 5 · Pills that wrap, the default apart

    /// A pill for each level, wrapping to the card's width, the one in force filled; the agent's own default stands
    /// first, a rule between it and the strengths.
    private struct EffortChips: View {
        let input: EffortInput

        var body: some View {
            let steps = input.scale.steps
            VStack(alignment: .leading, spacing: 0) {
                EffortHeader(input: input, showsValue: false)
                EffortFlow(spacing: Theme.size(5)) {
                    if let auto = input.scale.auto {
                        EffortPill(
                            text: "Default", note: nil, chosen: input.autoChosen, row: input.first + steps.count,
                            id: "effort.level.default", choose: { input.choose(auto.value) })
                        Rectangle().fill(Theme.hairline).frame(width: 1, height: Theme.size(16))
                    }
                    ForEach(Array(steps.enumerated()), id: \.offset) { at, level in
                        let chosen = input.index == at
                        EffortPill(
                            text: level.label, note: chosen && input.isDefault ? "Default" : nil, chosen: chosen,
                            row: input.first + at, id: "effort.level.\(level.value)",
                            choose: { input.choose(level.value) })
                    }
                }
                .padding(.horizontal, Theme.size(10))
                .padding(.bottom, Theme.size(6))
            }
        }
    }

    /// Pills in lines: as many on a line as fit the width offered, the next on the line under it.
    private struct EffortFlow: Layout {
        let spacing: CGFloat

        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            let places = place(subviews, width: proposal.width ?? .infinity)
            return CGSize(width: proposal.width ?? places.map(\.maxX).max() ?? 0, height: places.map(\.maxY).max() ?? 0)
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            for (subview, frame) in zip(subviews, place(subviews, width: bounds.width)) {
                subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), proposal: .unspecified)
            }
        }

        private func place(_ subviews: Subviews, width: CGFloat) -> [CGRect] {
            var frames: [CGRect] = []
            var point = CGPoint.zero
            var line: CGFloat = 0
            for subview in subviews {
                let size = subview.sizeThatFits(.unspecified)
                if point.x > 0, point.x + size.width > width {
                    point = CGPoint(x: 0, y: point.y + line + spacing)
                    line = 0
                }
                frames.append(CGRect(origin: point, size: size))
                point.x += size.width + spacing
                line = max(line, size.height)
            }
            return frames
        }
    }
#endif
