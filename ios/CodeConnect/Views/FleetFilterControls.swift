import CodeConnectKit
import SwiftUI

/// What the home can be narrowed to: every computer the list names, each with its mark and what it has for the
/// person. Built with the screen, from the rows it already read, so a screen held behind a chat reads no session for it.
struct FleetFilterChoices {
    struct Choice: Identifiable {
        let filter: FleetFilter
        let name: String
        /// `"macos"` or `"linux"` as the computer reported it when paired; nil draws no mark.
        let os: String?
        /// What it has for the person: "Offline", how many need them, or how many run; nil with none of those.
        let note: String?
        let offline: Bool
        var id: FleetFilter { filter }
    }

    let computers: [Choice]
    /// Every computer's line in the menu's first row.
    let allNote: String?

    @MainActor init(machines: Machines, fleet: [FleetRow]) {
        computers = machines.models.filter(\.showsFleet).compactMap { model in
            guard let name = model.machineName else { return nil }
            let id = model.machineID ?? ""
            let offline = model.linkHealth.level == .offline
            return Choice(
                filter: .computer(id), name: name, os: model.machineOS,
                note: offline ? model.linkHealth.word : Self.note(fleet.filter { $0.machineID == id }),
                offline: offline)
        }
        allNote = Self.note(fleet)
    }

    /// What needs the person among `rows`, else what runs, else nothing.
    private static func note(_ rows: [FleetRow]) -> String? {
        let needing = rows.count(where: SessionList.needsYou)
        if needing > 0 { return RunListWords.needYou(needing) }
        let running = rows.count { SessionList.bucket($0) == .running }
        return running > 0 ? RunListWords.running(running) : nil
    }

    func choice(_ filter: FleetFilter?) -> Choice? { computers.first { $0.filter == filter } }
}

/// The home's header: the computer menu, in the system's own menu style. All computers, each computer with what it has
/// for the person or Offline, then Computers, which opens Settings at its Computers. The title names what the list
/// shows: All computers, or the chosen computer with its mark.
struct FleetFilterMenu: View {
    let choices: FleetFilterChoices
    @Binding var chosen: FleetFilter?
    let openComputers: () -> Void

    /// 20pt bold, the header's one title.
    static let titleStyle = CCTextStyle(
        size: 20, lineHeight: 25, weight: .bold, tracking: -0.3, design: .default, relativeTo: .title3,
        documentedColor: CC.text.primary, maxSize: 28)

    var body: some View {
        let shown = choices.choice(chosen)
        Menu {
            item(RunListWords.allTitle, os: nil, note: choices.allNote, filter: nil)
            Section {
                ForEach(choices.computers) { item($0.name, os: $0.os, note: $0.note, filter: $0.filter) }
            }
            Section {
                Button(FleetWords.computers, action: openComputers)
            }
        } label: {
            HStack(spacing: CC.space.xs) {
                if let shown { ComputerKindMark(os: shown.os, size: 16) }
                Text(shown?.name ?? RunListWords.allTitle)
                    .ccType(Self.titleStyle)
                    .foregroundStyle(CC.text.primary)
                    .lineLimit(1)
                CCIcon("caret-down", size: 13, weight: .bold, relativeTo: .title3)
                    .foregroundStyle(CC.text.tertiary)
            }
            .ccHitTarget(minWidth: 0)
        }
        .accessibilityLabel(shown?.name ?? RunListWords.allTitle)
        // The home's one heading: VoiceOver's rotor lands on it first.
        .accessibilityAddTraits(.isHeader)
        .accessibilityHint(FleetWords.chooseComputer)
        .accessibilityIdentifier("fleet-filter-menu")
    }

    /// One line of the menu, checked while it is the one shown: the name, its mark, and what it has as the subtitle.
    private func item(_ name: String, os: String?, note: String?, filter: FleetFilter?) -> some View {
        Toggle(isOn: Binding(get: { chosen == filter }, set: { if $0 { chosen = filter } })) {
            Text(name)
            if let note { Text(note) }
            if let symbol = ComputerKindMark.symbol(os) { Image(systemName: symbol) }
        }
    }
}

/// A computer's kind, from what it reported when paired: a Mac's display, a Linux server's rack. An unknown kind draws
/// nothing.
struct ComputerKindMark: View {
    let os: String?
    var size: CGFloat = 12

    @ScaledMetric private var scaled: CGFloat

    init(os: String?, size: CGFloat = 12) {
        self.os = os
        self.size = size
        _scaled = ScaledMetric(wrappedValue: size, relativeTo: .footnote)
    }

    static func symbol(_ os: String?) -> String? {
        switch os {
        case "macos": "display"
        case "linux": "server.rack"
        default: nil
        }
    }

    var body: some View {
        if let symbol = Self.symbol(os) {
            Image(systemName: symbol)
                .font(.system(size: scaled))
                .accessibilityHidden(true)
        }
    }
}
