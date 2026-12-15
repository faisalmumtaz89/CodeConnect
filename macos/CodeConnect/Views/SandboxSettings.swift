import AppKit
import CodeConnectKit
import SwiftUI

/// Settings › Integrations › Sandboxes: a row for each provider (its mark, name and the one fact that matters, this
/// month's use against its cap and a ⋯, or Add Key), the Default tag on the provider moves use, and the sheets and asks
/// that add, change and remove one.
struct SandboxesGroup: View {
    let providers: SandboxProviders
    /// The provider whose Change Cap sheet opens over this group: Raise Cap on a session at its cap (C13).
    @Binding var raisingCap: SandboxProvider?
    @State private var sheet: KeySheet?
    @State private var removing: SandboxProvider?

    var body: some View {
        SettingsGroup(title: SandboxWords.group, line: SandboxWords.groupLine) {
            ForEach(providers.rows) { row in
                SandboxRow(row: row, providers: providers, sheet: $sheet, removing: $removing)
            }
        }
        .task(id: raisingCap) {
            guard let provider = raisingCap else { return }
            sheet = KeySheet(provider: provider, mode: .changeCap)
            raisingCap = nil
        }
        .sheet(item: $sheet) { sheet in
            ThemeRoot(content: KeySheetView(sheet: sheet, providers: providers))
                .environment(AppearanceStore.shared)
                .preferredColorScheme(AppearanceStore.shared.preferredColorScheme)
        }
        .confirmation($removing) { provider in
            Confirmation(
                SandboxWords.removal(provider),
                cancelID: "settings.sandboxes.\(provider.rawValue).remove.cancel",
                confirmID: "settings.sandboxes.\(provider.rawValue).remove.confirm"
            ) { try? providers.remove(provider) }
        }
    }
}

/// What a sheet over Settings asks for: both of a provider's fields to add it, or one of them to change it.
struct KeySheet: Identifiable {
    enum Mode { case add, replaceKey, changeCap }
    let provider: SandboxProvider
    let mode: Mode
    var id: String { "\(provider.rawValue).\(mode)" }
}

private struct SandboxRow: View {
    let row: SandboxProviders.Row
    let providers: SandboxProviders
    @Binding var sheet: KeySheet?
    @Binding var removing: SandboxProvider?
    @Environment(RowMenu.self) private var menu
    /// How many sandboxes the provider holds for sessions; nil until it has said.
    @State private var held: Int?

    private var provider: SandboxProvider { row.provider }
    private var id: String { "settings.sandboxes.\(provider.rawValue)" }

    var body: some View {
        if row.added {
            Button(action: makeDefault) { content }
                .buttonStyle(.hover(radius: Theme.size(6), id: id))
                .accessibilityIdentifier(id)
                .overlay(alignment: .trailing) {
                    SandboxMore(id: id + ".more", name: provider.listName, pressed: pressed, open: open)
                        .padding(.trailing, Theme.size(10))
                }
                .padding(.horizontal, Theme.size(6))
                .task { held = try? await providers.held(by: provider) }
        } else {
            content.padding(.horizontal, Theme.size(6))
        }
    }

    private var pressed: Bool { menu.shown?.owner == id + ".more" || removing == provider }

    private var content: some View {
        HStack(spacing: Theme.size(12)) {
            ProviderMark(provider: provider)
            VStack(alignment: .leading, spacing: Theme.size(3)) {
                HStack(spacing: Theme.size(8)) {
                    Text(provider.listName).font(Theme.ui(13)).foregroundStyle(Theme.text).fadingLine()
                        .modifier(SettingsLineBox(fontSize: 13))
                    if row.isDefault { SelectedRowTag(SandboxWords.defaultTag) }
                }
                Text(provider.fact).font(Theme.ui(13)).foregroundStyle(Theme.text3).fadingLine()
                    .frame(height: Theme.size(18))
            }
            Spacer(minLength: Theme.size(12))
            if row.added {
                HStack(spacing: Theme.size(8)) {
                    use
                    Color.clear.frame(width: SandboxMore.side, height: 1)
                }
            } else {
                SettingsButton(title: SandboxWords.addKey, id: id + ".add") { sheet = KeySheet(provider: provider, mode: .add) }
            }
        }
        .padding(.horizontal, Theme.size(10))
        .padding(.vertical, Theme.size(11))
        .frame(maxWidth: .infinity, minHeight: Theme.size(60), alignment: .leading)
        .contentShape(Rectangle())
    }

    /// This month's use in vCPU-hours against the cap, over a bar that fills as it nears it.
    private var use: some View {
        VStack(alignment: .trailing, spacing: Theme.size(4)) {
            Text(SandboxWords.use(row.budget)).font(Theme.mono(11.5)).foregroundStyle(Theme.text2)
            if row.budget.hasCap {
                Capsule().fill(Theme.tagFill).frame(width: Theme.size(64), height: Theme.size(3))
                    .overlay(alignment: .leading) {
                        Rectangle().fill(Theme.text2)
                            .frame(width: Theme.size(64) * min(1, row.budget.used / row.budget.cap))
                    }
                    .clipShape(Capsule())
            }
        }
        .frame(width: Theme.size(150), alignment: .trailing)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(SandboxWords.use(row.budget))
    }

    private func makeDefault() {
        if !row.isDefault { try? providers.makeDefault(provider) }
    }

    /// Change Cap, the provider's own page for dollars, Replace Key, and Remove (red, set apart) once no session is on
    /// the provider: until then it says how many are.
    private func open(_ rect: CGRect) {
        let on = held ?? 0
        let items: [RowMenu.Item] = [
            .init(id: id + ".cap", title: SandboxWords.changeCap, symbol: "gauge.with.needle", destructive: false) {
                sheet = KeySheet(provider: provider, mode: .changeCap)
            },
            .init(id: id + ".billing", title: SandboxWords.billing(provider), symbol: "chart.bar", destructive: false, opensPage: true) {
                if let url = URL(string: provider.billingURL) { NSWorkspace.shared.open(url) }
            },
            .init(id: id + ".replace", title: SandboxWords.replaceKey, symbol: "key", destructive: false) {
                sheet = KeySheet(provider: provider, mode: .replaceKey)
            },
            .init(
                id: id + ".remove", title: on > 0 ? SandboxWords.onProvider(on, provider) : SandboxWords.remove(provider),
                symbol: PanelSymbol.remove, destructive: true, enabled: held == 0
            ) { removing = provider },
        ]
        menu.toggle(rect, owner: id + ".more", items: items, trailing: true)
        Task { held = try? await providers.held(by: provider) }
    }
}

/// A row's ⋯ (28 pt, t2); it stays pressed while its menu is open.
private struct SandboxMore: View {
    let id: String
    let name: String
    let pressed: Bool
    let open: (CGRect) -> Void
    @State private var frame: CGRect = .zero

    static var side: CGFloat { Theme.size(28) }

    var body: some View {
        Button { open(frame) } label: {
            Image(systemName: "ellipsis").font(.system(size: Theme.size(12), weight: .semibold))
                .foregroundStyle(pressed ? Theme.text : Theme.text2)
                .frame(width: Self.side, height: Self.side)
                .background(pressed ? Theme.selected : .clear, in: RoundedRectangle(cornerRadius: Theme.size(7)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.hover(radius: Theme.size(7), id: id))
        .focusable(false)
        .help("More")
        .accessibilityLabel("More for \(name)")
        .accessibilityIdentifier(id)
        .accessibilityValue(pressed ? "open" : "closed")
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame = $0 }
        #if DEBUG
            .task {
                guard RenderWindow.openSandboxMenu == id else { return }
                // After the render has sized and placed its window, as a click comes on a window at rest.
                try? await Task.sleep(for: .seconds(1))
                open(frame)
            }
        #endif
    }
}

/// Add Key's sheet, 520 pt in Add Computer's chrome and bar: who pays, the API key with where to make it, and the
/// Monthly cap. Replace Key and Change Cap show only their own field. A key the provider refuses keeps the sheet up
/// with the provider's words under the field; one it takes closes it.
struct KeySheetView: View {
    let sheet: KeySheet
    let providers: SandboxProviders
    @Environment(\.dismiss) private var dismiss
    @State private var key = ""
    @State private var cap: String
    @State private var refusal: String?
    @State private var checking = false
    @FocusState private var focus: Field?

    private enum Field { case key, cap }

    /// Change Cap opens on the cap the provider has; Add on the 500 a provider starts at.
    init(sheet: KeySheet, providers: SandboxProviders) {
        self.sheet = sheet
        self.providers = providers
        let budget = providers.rows.first { $0.provider == sheet.provider }?.budget
        let hours = sheet.mode == .changeCap ? budget.map { $0.hasCap ? $0.cap : nil } ?? nil : SandboxProviders.startingCap
        _cap = State(initialValue: hours.map { $0 == $0.rounded() ? String(Int($0)) : String($0) } ?? "")
    }

    private var provider: SandboxProvider { sheet.provider }
    private var asksKey: Bool { sheet.mode != .changeCap }
    private var asksCap: Bool { sheet.mode != .replaceKey }
    private var capEntry: SandboxWords.CapEntry { SandboxWords.capEntry(cap) }

    private var title: String {
        switch sheet.mode {
        case .add: SandboxWords.addTitle(provider)
        case .replaceKey: SandboxWords.replaceTitle(provider)
        case .changeCap: SandboxWords.capTitle(provider)
        }
    }

    private var action: String {
        if checking { return "Checking" }
        switch sheet.mode {
        case .add: return "Add"
        case .replaceKey: return "Replace"
        case .changeCap: return "Save"
        }
    }

    private var blocked: Bool {
        checking || (asksKey && key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) || (asksCap && capEntry == .invalid)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: Theme.size(14)) {
                Text(title).font(Theme.ui(15, .semibold)).foregroundStyle(Theme.text)
                if sheet.mode == .add {
                    Text(SandboxWords.billedTo(provider)).font(Theme.ui(13)).foregroundStyle(Theme.text2)
                        .lineSpacing(Theme.size(4)).fixedSize(horizontal: false, vertical: true)
                }
                if asksKey { keyField }
                if asksCap { capField }
            }
            .padding(Theme.size(20))
            SheetBar(
                action: action, actionID: "settings.sandboxes.sheet.confirm", blocked: blocked, perform: submit,
                cancel: { dismiss() }, cancelID: "settings.sandboxes.sheet.cancel", returnAlone: true
            ) {
                if asksKey { Text(SandboxWords.keptInKeychain).font(Theme.ui(11.5)).foregroundStyle(Theme.text3) }
            }
        }
        .padding(1)
        .frame(width: Theme.size(520))
        .background(Theme.sheet)
        .overlay(RoundedRectangle(cornerRadius: Theme.size(12)).strokeBorder(Theme.cardBorder).allowsHitTesting(false))
        .onChange(of: key) { refusal = nil }
        .onAppear { focus = asksKey ? .key : .cap }
    }

    private var keyField: some View {
        VStack(alignment: .leading, spacing: Theme.size(6)) {
            Text(SandboxWords.apiKey).font(Theme.ui(11, .medium)).foregroundStyle(Theme.text3)
            SecureField("", text: $key, prompt: Text("Paste the key").foregroundStyle(Theme.text3))
                .accessibilityLabel(SandboxWords.apiKey)
                .accessibilityIdentifier("settings.sandboxes.sheet.key")
                .focused($focus, equals: .key)
                .modifier(SheetFieldFace())
                .disabled(checking)
            if let refusal {
                Text(refusal).font(Theme.ui(11.5)).foregroundStyle(Theme.red).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("settings.sandboxes.sheet.refusal")
            }
            Text(step).font(Theme.ui(11.5)).foregroundStyle(Theme.text3)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var capField: some View {
        VStack(alignment: .leading, spacing: Theme.size(6)) {
            Text(SandboxWords.monthlyCap).font(Theme.ui(11, .medium)).foregroundStyle(Theme.text3)
            HStack(spacing: 0) {
                TextField("", text: $cap, prompt: Text("None").foregroundStyle(Theme.text3))
                    .accessibilityLabel(SandboxWords.monthlyCap)
                    .accessibilityIdentifier("settings.sandboxes.sheet.cap")
                    .focused($focus, equals: .cap)
                    .textFieldStyle(.plain)
                    .fixedSize()
                    .frame(minWidth: Theme.size(24), alignment: .leading)
                Text(SandboxWords.capUnit)
                Spacer(minLength: 0)
            }
            .modifier(SheetFieldFace())
            .disabled(checking)
            Text(SandboxWords.capNote(provider)).font(Theme.ui(11.5)).foregroundStyle(Theme.text3)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Where to make the key, its page named as a link in the boards' link colour.
    private var step: AttributedString {
        let step = provider.keyStep
        var link = AttributedString(step.link + " ↗")
        link.link = URL(string: step.url)
        link.foregroundColor = Ink.link
        return AttributedString(step.before) + link + AttributedString(step.after)
    }

    private func submit() {
        let cap: Double? = if case .hours(let hours) = capEntry { hours } else { nil }
        checking = true
        Task {
            do {
                switch sheet.mode {
                case .add: try await providers.add(provider, key: key, cap: cap)
                case .replaceKey: try await providers.replaceKey(provider, key: key)
                case .changeCap: try providers.setCap(provider, cap: cap)
                }
                dismiss()
            } catch {
                refusal = error.localizedDescription
                checking = false
            }
        }
    }
}

/// A sheet's one-line field: 30 pt, radius 7, a hairline, the words 12.5 pt.
private struct SheetFieldFace: ViewModifier {
    func body(content: Content) -> some View {
        content
            .textFieldStyle(.plain)
            .font(Theme.ui(12.5))
            .foregroundStyle(Theme.text)
            .autocorrectionDisabled()
            .padding(.horizontal, Theme.size(10))
            .frame(height: Theme.size(30))
            .background(Theme.palette.isDark ? Color.black.opacity(0.25) : Theme.code, in: RoundedRectangle(cornerRadius: Theme.size(7)))
            .overlay(RoundedRectangle(cornerRadius: Theme.size(7)).strokeBorder(Theme.hairline))
    }
}

/// The provider's round mark: its letters in a circle, as Settings and Start's menu draw it.
struct ProviderMark: View {
    let provider: SandboxProvider
    var side: CGFloat = 18

    var body: some View {
        let scale = side / 18
        Text(provider.mark).font(Theme.ui((provider.mark.count > 1 ? 7.6 : 9.2) * scale, .semibold)).tracking(Theme.size(-0.2))
            .foregroundStyle(Theme.text2)
            .frame(width: Theme.size(side), height: Theme.size(side))
            .background(Theme.tagFill, in: Circle())
            .accessibilityHidden(true)
    }
}
