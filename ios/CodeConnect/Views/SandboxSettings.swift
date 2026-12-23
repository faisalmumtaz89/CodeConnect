import CodeConnectKit
import SwiftUI

/// Settings › Integrations › Sandboxes: a row for each provider (its mark, name and the one fact that matters, this
/// month's use against its cap and a ⋯, or Add Key), the Default tag on the provider moves use, and the sheets and asks
/// that add, change and remove one. The cap is changed on a Mac: a provider added here starts at 500 vCPU-hours.
struct SandboxesGroup: View {
    let providers: SandboxProviders
    @State private var sheet: KeySheet?
    @State private var removing: SandboxProvider?

    var body: some View {
        VStack(alignment: .leading, spacing: CC.rhythm.textSurface) {
            CCSectionHeader(SandboxWords.group)
            Text(SandboxWords.groupLine)
                .ccType(CC.type.footnote)
                .foregroundStyle(CC.text.tertiary)
                .fixedSize(horizontal: false, vertical: true)
            CCCard(padding: 0) {
                VStack(spacing: 0) {
                    ForEach(Array(providers.rows.enumerated()), id: \.element.provider) { index, row in
                        SandboxRow(
                            row: row, providers: providers, separator: index < providers.rows.count - 1, sheet: $sheet,
                            removing: $removing)
                    }
                }
            }
        }
        .sheet(item: $sheet) { sheet in
            KeySheetView(sheet: sheet, providers: providers)
                .ccResizableSheet()
                .ccConfirmationHost()
        }
        .ccConfirmation($removing) { provider in
            let ask = SandboxWords.removal(provider)
            return CCConfirmation(
                title: ask.title, message: ask.message,
                answers: [
                    .init(title: ask.cancel, kind: .cancel, id: "settings.sandboxes.\(provider.rawValue).remove.cancel"),
                    .init(title: ask.confirm, kind: .destructive, id: "settings.sandboxes.\(provider.rawValue).remove.confirm") {
                        try? providers.remove(provider)
                    },
                ])
        }
    }
}

/// What a sheet over Settings asks for: a provider's API key, to add it or to replace its key.
struct KeySheet: Identifiable {
    enum Mode { case add, replaceKey }
    let provider: SandboxProvider
    let mode: Mode
    var id: String { "\(provider.rawValue).\(mode)" }
}

private struct SandboxRow: View {
    let row: SandboxProviders.Row
    let providers: SandboxProviders
    let separator: Bool
    @Binding var sheet: KeySheet?
    @Binding var removing: SandboxProvider?
    /// How many sandboxes the provider holds for sessions; nil until it has said.
    @State private var held: Int?

    private var provider: SandboxProvider { row.provider }
    private var id: String { "settings.sandboxes.\(provider.rawValue)" }

    var body: some View {
        if row.added {
            CCRow(
                provider.listName,
                titleDetail: row.isDefault ? SandboxWords.defaultTag : nil,
                subtitle: provider.fact,
                showsChevron: false,
                separator: separator,
                accessibilityLabelText: [provider.listName, row.isDefault ? SandboxWords.defaultTag : nil, provider.fact,
                                         SandboxWords.use(row.budget)].compactMap { $0 }.joined(separator: ", "),
                action: { if !row.isDefault { try? providers.makeDefault(provider) } }
            ) {
                SandboxMark(provider: provider)
            } trailing: {
                Color.clear.frame(width: 32, height: 1)
            } meta: {
                Text(SandboxWords.use(row.budget)).ccType(CC.type.monoSmall).foregroundStyle(CC.text.secondary)
            }
            .accessibilityIdentifier(id)
            .overlay(alignment: .trailing) { more.padding(.trailing, CC.space.xs) }
            .task { held = try? await providers.held(by: provider) }
        } else {
            CCRow(provider.listName, subtitle: provider.fact, showsChevron: false, separator: separator, leading: {
                SandboxMark(provider: provider)
            }, trailing: {
                CCButton(SandboxWords.addKey, variant: .filled, size: .sm) { sheet = KeySheet(provider: provider, mode: .add) }
            })
        }
    }

    /// Change Cap, which only a Mac does, the provider's own page for dollars, Replace Key, and Remove once no session
    /// is on the provider: until then it says how many are.
    private var more: some View {
        Menu {
            Button {} label: { Label(SandboxWords.capOnTheMac, systemImage: "gauge.with.needle") }
                .disabled(true)
            Link(destination: URL(string: provider.billingURL)!) {
                Label(SandboxWords.billing(provider), systemImage: "chart.bar")
            }
            Button { sheet = KeySheet(provider: provider, mode: .replaceKey) } label: {
                Label(SandboxWords.replaceKey, systemImage: "key")
            }
            let on = held ?? 0
            Button(role: .destructive) { removing = provider } label: {
                Label(on > 0 ? SandboxWords.onProvider(on, provider) : SandboxWords.remove(provider), systemImage: "trash")
            }
            .disabled(held != 0)
        } label: {
            CCIcon("dots-three", size: CC.size.icon, weight: .medium)
                .foregroundStyle(CC.text.secondary)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("More for \(provider.listName)")
        .accessibilityIdentifier(id + ".more")
    }
}

/// The provider's round mark: its one or two letters.
struct SandboxMark: View {
    let provider: SandboxProvider

    var body: some View {
        Text(provider.mark)
            .font(.system(size: provider.mark.count > 1 ? 8 : 10, weight: .semibold))
            .foregroundStyle(CC.text.secondary)
            .frame(width: 22, height: 22)
            .background(Color.white.opacity(0.08), in: Circle())
            .accessibilityHidden(true)
    }
}

/// Add Key's and Replace Key's sheet: who pays, the API key with where to make it. A key the provider refuses keeps
/// the sheet up with the provider's words under the field; one it takes closes it.
struct KeySheetView: View {
    let sheet: KeySheet
    let providers: SandboxProviders
    @Environment(\.dismiss) private var dismiss
    @State private var key = ""
    @State private var refusal: String?
    @State private var checking = false

    private var provider: SandboxProvider { sheet.provider }
    private var title: String {
        sheet.mode == .add ? SandboxWords.addTitle(provider) : SandboxWords.replaceTitle(provider)
    }
    private var empty: Bool { key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        CCSheetChrome(title, onClose: { dismiss() }) {
            ScrollView {
                VStack(alignment: .leading, spacing: CC.space.md) {
                    if sheet.mode == .add {
                        Text(SandboxWords.billedTo(provider)).ccType(CC.type.callout).foregroundStyle(CC.text.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    CCField(
                        label: SandboxWords.apiKey, text: $key, placeholder: "Paste the key", error: refusal, isSecure: true,
                        autocapitalization: .never, disableAutocorrection: true, isMono: true, focusOnAppear: true,
                        onSubmit: submit
                    )
                    .disabled(checking)
                    Text(step).ccType(CC.type.footnote).foregroundStyle(CC.text.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(SandboxWords.keptInKeychain).ccType(CC.type.footnote).foregroundStyle(CC.text.tertiary)
                    CCButton(
                        sheet.mode == .add ? "Add" : "Replace", variant: .primary, size: .lg, fullWidth: true, isLoading: checking,
                        disabledReason: empty ? CCDisabledReason("Paste the key first") : nil, action: submit)
                }
                .padding(CC.space.md)
            }
            .onChange(of: key) { refusal = nil }
        }
    }

    /// Where to make the key, its page named as a link in the boards' link colour.
    private var step: AttributedString {
        let step = provider.keyStep
        var link = AttributedString(step.link + " ↗")
        link.link = URL(string: step.url)
        link.foregroundColor = ToolCallTokens.link.color(isDark: true)
        return AttributedString(step.before) + link + AttributedString(step.after)
    }

    private func submit() {
        guard !empty, !checking else { return }
        checking = true
        Task {
            do {
                if sheet.mode == .add {
                    try await providers.add(provider, key: key, cap: SandboxProviders.startingCap)
                } else {
                    try await providers.replaceKey(provider, key: key)
                }
                dismiss()
            } catch {
                refusal = error.localizedDescription
                checking = false
            }
        }
    }
}

/// Settings › Integrations › Where agents run: one choice for every agent, from a menu of Ask me, the sandbox and each
/// connected computer.
struct AgentPlaceGroup: View {
    @Environment(Machines.self) private var machines
    let providers: SandboxProviders
    private var place: AgentPlace { providers.agentPlace.current(in: machines.agentComputers) }

    var body: some View {
        VStack(alignment: .leading, spacing: CC.rhythm.textSurface) {
            CCSectionHeader(AgentPlaceWords.group)
            Text(AgentPlaceWords.groupLine).ccType(CC.type.footnote).foregroundStyle(CC.text.tertiary)
                .fixedSize(horizontal: false, vertical: true)
            CCCard(padding: 0) {
                VStack(alignment: .leading, spacing: 0) {
                    Menu {
                        choice(.ask)
                        choice(.sandbox)
                        Divider()
                        ForEach(machines.agentComputers) { choice($0) }
                    } label: {
                        VStack(alignment: .leading, spacing: CC.space.xs) {
                            HStack(spacing: CC.space.xs) {
                                Text(AgentPlaceWords.row).ccType(CC.type.headline).foregroundStyle(CC.text.primary)
                                Spacer(minLength: CC.space.sm)
                                Text(AgentPlaceWords.title(place)).ccType(CC.type.footnote).foregroundStyle(CC.text.primary)
                                CCIcon("caret-down", size: 14).foregroundStyle(CC.text.tertiary)
                            }
                            Text(AgentPlaceWords.line).ccType(CC.type.footnote).foregroundStyle(CC.text.secondary)
                                .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(CC.space.md)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("settings.agentPlace")
                }
            }
        }
    }

    private func choice(_ each: AgentPlace) -> some View {
        Toggle(isOn: Binding(get: { each.id == place.id }, set: { _ in try? providers.choose(each) })) {
            Text(AgentPlaceWords.title(each))
            Text(AgentPlaceWords.detail(each))
        }
    }
}
