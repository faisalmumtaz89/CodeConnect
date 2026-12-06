import CodeConnectKit
import SwiftUI

/// What the home can be narrowed to: every computer the list names, each with its mark and what it has for the
/// person. Built with the screen, from the rows it already read, so a screen held behind a chat reads no session for it.
/// Whether each computer is reached is read by the menu itself (`FleetFilterMenu`): a link is derived from the clock.
struct FleetFilterChoices {
    struct Choice: Identifiable {
        let filter: FleetFilter
        let name: String
        /// `"macos"` or `"linux"` as the computer reported it when paired; nil draws no mark.
        let os: String?
        /// What it has for the person: how many need them, or how many run; nil with neither.
        let note: String?
        /// Its machine id, for its link.
        let machineID: String
        var id: FleetFilter { filter }
    }

    let computers: [Choice]
    /// Every computer's line in the menu's first row.
    let allNote: String?

    @MainActor init(machines: Machines, fleet: [FleetRow]) {
        computers = machines.models.filter(\.showsFleet).compactMap { model in
            guard let name = model.machineName else { return nil }
            let id = model.machineID ?? ""
            return Choice(
                filter: .computer(id), name: name, os: model.machineOS,
                note: Self.note(fleet.filter { ($0.machineID ?? "") == id }), machineID: id)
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

/// The home's header: the computer menu, anchored under the heading. All computers, each computer with what it has
/// for the person or Offline, then Computers, which opens Settings at its Computers. The title names what the list
/// shows: All computers, or the chosen computer with its mark.
struct FleetFilterMenu: View {
    @Environment(Machines.self) private var machines
    let choices: FleetFilterChoices
    @Binding var chosen: FleetFilter?
    let openComputers: () -> Void

    @State private var isOpen = false

    var body: some View {
        let shown = choices.choice(chosen)
        Button { isOpen = true } label: {
            HStack(spacing: 6) {
                if let shown { ComputerKindMark(os: shown.os, size: 18) }
                Text(shown?.name ?? RunListWords.allTitle)
                    .ccType(CC.type.homeTitle, color: nil)
                    .ccFade()
                CCIcon("caret-down", size: 10, weight: .bold, relativeTo: .title3)
                    .foregroundStyle(CC.text.tertiary)
            }
            .ccHitTarget(minWidth: 0)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(shown?.name ?? RunListWords.allTitle)
        // The home's one heading: VoiceOver's rotor lands on it first.
        .accessibilityAddTraits(.isHeader)
        .accessibilityHint(FleetWords.chooseComputer)
        .accessibilityIdentifier("fleet-filter-menu")
        .popover(isPresented: $isOpen, arrowEdge: .top) {
            ViewThatFits(in: .vertical) {
                menuRows
                ScrollView { menuRows }
            }
            .frame(idealWidth: 290)
            .presentationCompactAdaptation(.popover)
        }
    }

    private var menuRows: some View {
        VStack(alignment: .leading, spacing: 0) {
            item(RunListWords.allTitle, os: nil, note: choices.allNote, filter: nil)
            Divider()
            ForEach(choices.computers) { choice in
                item(choice.name, os: choice.os, note: note(choice), filter: choice.filter)
            }
            Divider()
            Button(FleetWords.computers) {
                isOpen = false
                openComputers()
            }
            .frame(maxWidth: .infinity, minHeight: CC.size.hitTarget, alignment: .leading)
            .padding(.leading, CC.space.lg)
        }
        .buttonStyle(.plain)
        .ccType(CC.type.callout)
        .padding(.horizontal, CC.space.md)
        .padding(.vertical, CC.space.xs)
    }

    /// The status beside a computer's name: "Offline" while it is not reached, else what it has for the person.
    private func note(_ choice: FleetFilterChoices.Choice) -> String? {
        let link = machines.model(for: choice.machineID)?.linkHealth
        return link?.level == .offline ? link?.word : choice.note
    }

    private func item(_ name: String, os: String?, note: String?, filter: FleetFilter?) -> some View {
        Button {
            chosen = filter
            isOpen = false
        } label: {
            HStack(spacing: CC.space.xs) {
                Image(systemName: "checkmark").opacity(chosen == filter ? 1 : 0)
                    .accessibilityHidden(true)
                ComputerKindMark(os: os, size: 14)
                Text(verbatim: name)
                Spacer(minLength: CC.space.sm)
                if let note {
                    Text(verbatim: note).ccType(CC.type.footnote).foregroundStyle(CC.text.secondary)
                }
            }
            .frame(minHeight: CC.size.hitTarget)
            .contentShape(Rectangle())
        }
        .accessibilityAddTraits(chosen == filter ? .isSelected : [])
    }
}

/// A computer's kind, from what it reported when paired: a Mac's display, a Linux server's rack. An unknown kind draws
/// nothing.
struct ComputerKindMark: View {
    let os: String?

    @ScaledMetric private var scaled: CGFloat

    init(os: String?, size: CGFloat = 12) {
        self.os = os
        _scaled = ScaledMetric(wrappedValue: size, relativeTo: .footnote)
    }

    static func symbol(_ os: String?) -> String? {
        switch os {
        case "macos": "display"
        case "linux": "server.rack"
        case "sandbox": "cloud"
        default: nil
        }
    }

    private var image: Image? {
        switch os {
        case "macos": Image("home-mac")
        case "linux": Image("home-server")
        default: Self.symbol(os).map { Image(systemName: $0) }
        }
    }

    var body: some View {
        if let image {
            image.renderingMode(.template).resizable().scaledToFit()
                .frame(width: scaled, height: scaled)
                .accessibilityHidden(true)
        }
    }
}
