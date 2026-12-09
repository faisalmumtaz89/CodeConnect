#if DEBUG
    import CodeConnectKit
    import SwiftUI

    // The effort controls of the "Agent and model" prototypes (`AgentModelPrototype`): each takes the levels of the chosen
    // model, Default first, and the value in force.

    /// One level in a row of one: its label, and a plain line saying what it asks of the agent.
    enum EffortWords {
        static func about(_ value: String) -> String {
            switch value {
            case "default": return "The model’s own choice"
            case "minimal": return "Barely any thinking, fastest"
            case "low": return "Quick, light reasoning"
            case "medium": return "Balanced speed and depth"
            case "high": return "Deeper reasoning, slower"
            case "xhigh": return "Very deep reasoning"
            case "max": return "The most thorough, slowest"
            case "none": return "No extended thinking"
            case "ultra": return "Everything the model can spend"
            default: return ""
            }
        }
    }

    /// Option 1: the levels as one segmented row, equal widths up to six, scrolling beyond.
    struct EffortSegments: View {
        let levels: [EffortChoice]
        @Binding var selection: String

        var body: some View {
            if levels.count <= 6 {
                track.frame(maxWidth: .infinity)
            } else {
                ScrollViewReader { reader in
                    ScrollView(.horizontal, showsIndicators: false) {
                        track.onAppear { reader.scrollTo(selection, anchor: .center) }
                    }
                    .scrollClipDisabled()
                }
            }
        }

        private var track: some View {
            HStack(spacing: 0) {
                ForEach(levels, id: \.value) { level in
                    let isOn = selection == level.value
                    Button { selection = level.value } label: {
                        Text(level.label)
                            .ccType(CC.type.footnote).fontWeight(.medium)
                            .lineLimit(levels.count <= 6 ? 2 : 1).minimumScaleFactor(0.8)
                            .multilineTextAlignment(.center)
                            .foregroundStyle(isOn ? CC.text.primary : CC.text.tertiary)
                            .padding(.horizontal, levels.count <= 6 ? 2 : CC.space.sm)
                            .frame(maxWidth: levels.count <= 6 ? .infinity : nil, minHeight: CC.size.hitTarget)
                            .background(
                                isOn ? Color.white.opacity(0.1) : .clear, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .id(level.value)
                    .accessibilityAddTraits(isOn ? .isSelected : [])
                    .accessibilityIdentifier("agent-model-level-\(level.value)")
                }
            }
            .padding(2)
            .background(CC.color.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.white.opacity(0.08)))
        }
    }

    /// Option 2: a stepper, minus and plus either side of the level in force, and a dot for every level under it.
    struct EffortStepper: View {
        let levels: [EffortChoice]
        @Binding var selection: String

        private var index: Int { levels.firstIndex { $0.value == selection } ?? 0 }

        var body: some View {
            VStack(spacing: CC.space.xs) {
                HStack(spacing: CC.space.sm) {
                    Text("Effort").ccType(CC.type.callout).foregroundStyle(CC.text.primary)
                    Spacer()
                    button("minus", enabled: index > 0, label: "Less effort") { selection = levels[index - 1].value }
                    Text(levels[index].label)
                        .ccType(CC.type.callout).foregroundStyle(CC.text.primary)
                        .lineLimit(1).minimumScaleFactor(0.7)
                        .frame(width: 92)
                        .accessibilityIdentifier("agent-model-effort-value")
                    button("plus", enabled: index < levels.count - 1, label: "More effort") { selection = levels[index + 1].value }
                }
                HStack(spacing: 6) {
                    ForEach(Array(levels.enumerated()), id: \.offset) { offset, _ in
                        Capsule()
                            .fill(offset == index ? CC.text.primary : Color.white.opacity(offset < index ? 0.45 : 0.16))
                            .frame(width: offset == index ? 18 : 6, height: 6)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.trailing, CC.space.xs)
                .animation(CC.motion.small, value: index)
                .accessibilityHidden(true)
            }
            .padding(.horizontal, CC.space.md)
            .padding(.vertical, CC.space.sm)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("agent-model-effort")
        }

        private func button(_ symbol: String, enabled: Bool, label: String, action: @escaping () -> Void) -> some View {
            Button(action: action) {
                Image(systemName: symbol).font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(enabled ? CC.text.primary : CC.text.disabled)
                    .frame(width: CC.size.hitTarget, height: CC.size.hitTarget)
                    .background(Color.white.opacity(0.08), in: Circle())
            }
            .buttonStyle(.plain)
            .disabled(!enabled)
            .accessibilityLabel(label)
            .accessibilityIdentifier("agent-model-effort-\(symbol)")
        }
    }

    /// Option 3: a slider with a notch for every level, its thumb snapping to them; the first and last named under it.
    struct EffortSlider: View {
        let levels: [EffortChoice]
        @Binding var selection: String

        private var index: Int { levels.firstIndex { $0.value == selection } ?? 0 }

        var body: some View {
            VStack(spacing: CC.space.xs) {
                HStack {
                    Text("Effort").ccType(CC.type.callout).foregroundStyle(CC.text.primary)
                    Spacer()
                    Text(levels[index].label).ccType(CC.type.callout).foregroundStyle(CC.text.secondary)
                        .accessibilityIdentifier("agent-model-effort-value")
                }
                track
                HStack {
                    Text(levels.first?.label ?? "").ccType(CC.type.footnote)
                    Spacer()
                    Text(levels.last?.label ?? "").ccType(CC.type.footnote)
                }
                .foregroundStyle(CC.text.tertiary)
                .accessibilityHidden(true)
            }
            .padding(.horizontal, CC.space.md)
            .padding(.vertical, CC.space.sm)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Effort")
            .accessibilityValue(levels[index].label)
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: selection = levels[min(index + 1, levels.count - 1)].value
                case .decrement: selection = levels[max(index - 1, 0)].value
                @unknown default: break
                }
            }
            .accessibilityIdentifier("agent-model-effort")
        }

        private var track: some View {
            GeometryReader { geometry in
                let inset: CGFloat = 14
                let width = max(geometry.size.width - 2 * inset, 1)
                let step = levels.count > 1 ? width / CGFloat(levels.count - 1) : width
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.14)).frame(height: 4).padding(.horizontal, inset)
                    Capsule().fill(CC.text.primary).frame(width: step * CGFloat(index), height: 4).padding(.leading, inset)
                    ForEach(Array(levels.enumerated()), id: \.offset) { offset, _ in
                        Circle()
                            .fill(offset <= index ? CC.text.primary : Color.white.opacity(0.3))
                            .frame(width: 6, height: 6)
                            .offset(x: inset + step * CGFloat(offset) - 3)
                    }
                    Circle()
                        .fill(Color.white)
                        .frame(width: 28, height: 28)
                        .shadow(color: .black.opacity(0.4), radius: 4, y: 2)
                        .offset(x: inset + step * CGFloat(index) - 14)
                }
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0).onChanged { drag in
                        let at = Int(((drag.location.x - inset) / step).rounded())
                        let clamped = min(max(at, 0), levels.count - 1)
                        if levels[clamped].value != selection {
                            selection = levels[clamped].value
                        }
                    }
                )
                .animation(CC.motion.micro, value: index)
            }
            .frame(height: 36)
        }
    }

    /// Option 5: every level as a pill in one scrolling row, always in view; Default carries a dot that marks it as the
    /// model's own.
    struct EffortPills: View {
        let levels: [EffortChoice]
        @Binding var selection: String

        var body: some View {
            VStack(alignment: .leading, spacing: CC.space.xs) {
                HStack {
                    Text("Effort").ccType(CC.type.footnote).foregroundStyle(CC.text.tertiary)
                    Spacer()
                    Text(EffortWords.about(selection)).ccType(CC.type.footnote).foregroundStyle(CC.text.tertiary).ccFade()
                }
                .padding(.horizontal, CC.space.md)
                ScrollViewReader { reader in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: CC.space.xs) {
                            ForEach(levels, id: \.value) { level in
                                pill(level).id(level.value)
                            }
                        }
                        .padding(.horizontal, CC.space.md)
                    }
                    .onAppear { reader.scrollTo(selection, anchor: .center) }
                }
            }
            .padding(.vertical, CC.space.sm)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Effort")
            .accessibilityIdentifier("agent-model-effort")
        }

        private func pill(_ level: EffortChoice) -> some View {
            let isOn = selection == level.value
            return Button { selection = level.value } label: {
                HStack(spacing: 5) {
                    if level.value == "default" {
                        Circle().fill(isOn ? CC.color.bg : CC.text.tertiary).frame(width: 5, height: 5)
                    }
                    Text(level.label).ccType(CC.type.footnote).fontWeight(.medium)
                }
                .foregroundStyle(isOn ? CC.color.bg : CC.text.secondary)
                .padding(.horizontal, CC.space.sm)
                .frame(minHeight: CC.size.hitTarget - 8)
                .background(isOn ? CC.text.primary : Color.white.opacity(0.08), in: Capsule())
                .fixedSize()
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(isOn ? .isSelected : [])
            .accessibilityIdentifier("agent-model-level-\(level.value)")
        }
    }

    /// Option 4: a short sheet over the sheet, a row for each level with what it asks of the agent, the one in force checked.
    struct EffortLevelsSheet: View {
        let model: String
        let levels: [EffortChoice]
        @Binding var selection: String
        @Environment(\.dismiss) private var dismiss

        var body: some View {
            VStack(spacing: 0) {
                VStack(spacing: 2) {
                    Text("Effort").ccType(CC.type.headline).foregroundStyle(CC.text.primary)
                    Text("for \(model)").ccType(CC.type.footnote).foregroundStyle(CC.text.tertiary).ccFade()
                }
                .frame(maxWidth: .infinity)
                .padding(.top, CC.space.lg)
                .padding(.bottom, CC.space.sm)
                ForEach(levels, id: \.value) { level in
                    let isOn = selection == level.value
                    Button {
                        selection = level.value
                        dismiss()
                    } label: {
                        HStack(spacing: CC.space.sm) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(level.label).ccType(CC.type.callout).foregroundStyle(CC.text.primary)
                                Text(EffortWords.about(level.value)).ccType(CC.type.footnote).foregroundStyle(CC.text.tertiary)
                                    .ccFade()
                            }
                            Spacer(minLength: 0)
                            if isOn {
                                Image(systemName: "checkmark").font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(CC.text.primary).accessibilityHidden(true)
                            }
                        }
                        .padding(.horizontal, CC.space.md)
                        .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isOn ? .isSelected : [])
                    .accessibilityIdentifier("agent-model-level-\(level.value)")
                }
                Color.clear.frame(height: CC.space.lg)
            }
            // As tall as its rows: the fitted sheet's one height.
            .ccSheetHeightPart()
            .frame(maxHeight: .infinity, alignment: .top)
            .background(CC.color.surfaceOverlay)
            .presentationBackground(CC.color.surfaceOverlay)
        }
    }
#endif
