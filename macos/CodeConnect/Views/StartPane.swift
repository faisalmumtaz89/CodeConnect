import CodeConnectKit
import SwiftUI

/// The window's main area while no run is open: where an agent is started. The start form once a computer can start
/// one, or while a start this Mac sent has no answer yet, which it opens on; before that, why none can (none paired,
/// none connected, or a computer's CodeConnect too old to start one from here). New Agent comes here.
struct StartPane: View {
    @Environment(Machines.self) private var machines
    /// The window's start, which the form draws.
    let draft: StartDraft
    let addComputer: () -> Void
    /// Settings › Integrations, from the computer menu's Sandboxes.
    let openSandboxSettings: () -> Void
    /// The run just started is in the list, by its id.
    let started: (String) -> Void
    /// The form has been shown. It stays when its computer's link drops, which empties the computers that can start,
    /// so what was typed and chosen is there when the link is back.
    @State private var formShown = false
    @State private var height: CGFloat = 0
    /// Where the form, or the page standing in its place, is in the panel: the ground stays calm around it.
    @State private var standing: CGRect = .zero
    /// The place the form chose takes files.
    @State private var takesFiles = false
    /// Where the form's box and the row over it stand in the panel: dropped files' plate stands above them.
    @State private var box: CGRect = .zero

    var body: some View {
        // The start box stands at the middle of the card, whatever the form shows above or below it, and lower only
        // where what is above it would pass the card's top; a page of a sent start, which has no box, stands at the
        // middle itself (`VerticalAlignment.startBox`).
        ZStack(alignment: Alignment(horizontal: .center, vertical: .startBox)) {
            Color.clear
            Group {
                if formShown || !machines.startContexts.isEmpty || machines.outstandingStart != nil {
                    StartForm(
                        started: started, addComputer: addComputer, openSandboxSettings: openSandboxSettings, whyNone: why,
                        draft: draft, takesFiles: $takesFiles, box: $box)
                        .onAppear { formShown = true }
                } else {
                    noComputer
                }
            }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(StartForm.space)) } action: { standing = $0 }
            .padding(.horizontal, Theme.size(32))
            .alignmentGuide(.startBox) { min($0[.startBox], max(0, height / 2 - PanelPlace.margin)) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // The start screen's ground, under the form; the main card (`mainCard`) clips it to its corners.
        .background(NumericGround(clear: standing.insetBy(dx: 0, dy: -Theme.size(15))))
        // Files dropped anywhere on the panel go with the first message, staged until Start sends them; the plate
        // stands above the box they land in, whose rim lights.
        .takesDroppedFiles(takesFiles, held: draft.files.count, plateBottom: max(0, height - box.minY), draft.attach)
        .coordinateSpace(.named(StartForm.space))
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        .mainCard()
        // A start this Mac sent with no answer yet, from before the app last quit: the form opens on it.
        .onAppear {
            guard let start = machines.outstandingStart,
                let owner = machines.models.first(where: { $0.starter.starts[start.requestID] != nil })
            else { return }
            draft.adopt(
                start.requestID,
                asking: StartDraft.Ask(
                    computerID: StartContext(model: owner).id, folderPath: start.project.path, place: start.place,
                    agent: start.agent, model: start.model, effort: start.effort,
                    message: start.prompt ?? ""))
        }
        .environment(\.sheetRoom, height)
    }

    private var noComputer: some View {
        VStack(alignment: .leading, spacing: Theme.size(10)) {
            Text(FleetWords.startAnAgent).font(Theme.ui(19, .semibold)).foregroundStyle(Theme.text)
            Text(why)
                .font(Theme.ui(13.5))
                .foregroundStyle(Theme.text2)
                .lineSpacing(Theme.size(3))
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: Theme.size(8)) {
                if let refused {
                    ActionButton(title: "Try Again", key: nil, prominent: true, id: "agent.tryAgain") {
                        refused.connection.retryNow()
                    }
                }
                ActionButton(title: AddKind.computer.title, key: nil, prominent: false, id: "agent.addComputer", action: addComputer)
            }
            .padding(.top, Theme.size(6))
        }
        .frame(maxWidth: StartForm.column, alignment: .leading)
    }

    /// A computer refused for running a different version of CodeConnect, which only updating cures.
    private var refused: AppModel? { machines.startRefusedComputer }

    /// Why no computer can start an agent, in the words the iPhone says it with.
    private var why: String { machines.noStartReason }
}

extension VerticalAlignment {
    /// The start box's middle, which the start pane puts at its own middle; a view without the box is centred by its own.
    private enum StartBoxMiddle: AlignmentID {
        static func defaultValue(in d: ViewDimensions) -> CGFloat { d[VerticalAlignment.center] }
    }

    static let startBox = VerticalAlignment(StartBoxMiddle.self)
}
