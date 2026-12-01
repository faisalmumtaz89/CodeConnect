import CodeConnectKit
import SwiftUI

/// One run, opened beside the list: where it runs, what it is called, how it stands, its conversation, and its changes
/// beside it or, in a narrow pane, in its place. Opening and closing it mark the run reviewed, as the iPhone does.
struct SessionPane: View {
    let row: FleetRow
    let model: AppModel
    /// The run's changes panel is open: the window's, which keeps it for each run.
    @Binding var changesOpen: Bool
    @State private var size: CGSize = .zero
    /// A request holds the reply box's place.
    @State private var boxTaken = false
    /// How tall the reply box stands (none while a request holds its place): a request shares the half pane with it.
    @State private var replyHeight: CGFloat = 0
    /// How tall the limit band stands over the box (none while the run is at no limit): a request shares the half pane
    /// with it too.
    @State private var limitHeight: CGFloat = 0
    /// How tall the persistent Undo Code Revert band stands over the box when available.
    @State private var undoHeight: CGFloat = 0
    /// Prompt seq the reader asked to rewind back to; non-nil opens `MacRewindSheet`.
    @State private var rewindTarget: MacRewindTarget?
    /// The reply field (or its command list) holds the keyboard.
    @FocusedValue(\.composerHoldsEscape) private var composerHolds
    @FocusedValue(\.changesFieldFocused) private var changesFieldFocused
    /// The window's Add sheet, and its setup checklist: either covers the window, and then a request's answers take no
    /// keys, as the window's own Esc stands down for the Add sheet.
    @FocusedValue(\.adding) private var adding
    /// A confirmation or sheet over the window: a request's keys wait for it.
    @FocusedValue(\.windowCovered) private var covered
    @Environment(Setup.self) private var setup
    @Environment(\.agentsShown) private var agentsShown

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Band(row: row, model: model, changesOpen: $changesOpen)
            // The conversation stays mounted under its changes, so neither loses its place when the pane crosses the
            // width that holds them side by side: there the panel stands beside it, narrower it covers it. Covered, its
            // foot goes: no request is read or answered, and no reply typed, where it can't be seen (the reply's words
            // are the run's, kept).
            VStack(spacing: 0) {
                // Hidden only while covered, and on the conversation alone: an explicit `accessibilityHidden(false)` on
                // the stack would stand over the reply box's own hiding while a request has its place.
                Conversation(
                    model: model, key: row.id,
                    onRewind: model.canRewind(sessionKey: row.id)
                        ? { seq in rewindTarget = MacRewindTarget(seq: seq) } : nil
                )
                    .opacity(inPlace ? 0 : 1)
                    .allowsHitTesting(!inPlace)
                    .disabled(inPlace)
                    .accessibilityHidden(inPlace)
                if !inPlace { foot }
            }
            .onPreferenceChange(HoldsReplyBox.self) { boxTaken = $0 }
            // Files dropped anywhere on the conversation go with the next message, so a drop can't miss; the plate
            // stands above the box they land in. Not while the changes stand in its place.
            .takesDroppedFiles(
                model.canUpload(row.id) && !boxTaken && !inPlace, held: model.files(for: row.id).count,
                plateBottom: replyHeight
            ) { name, size, read in model.attach(name: name, size: size, to: row.id, read: read) }
            .padding(.trailing, changesOpen && !inPlace ? 1 + Self.panelWidth : 0)
            .overlay(alignment: .trailing) { if changesOpen { changes } }
        }
        .sheet(item: $rewindTarget) { target in
            MacRewindSheet(model: model, sessionKey: row.id, promptSeq: target.seq)
        }
        #if DEBUG
            .task { if RenderWindow.opensChanges { changesOpen = true } }
        #endif
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
        .preference(key: ChangesInPlace.self, value: inPlace)
        .background(Theme.window)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("session.pane")
        // Seen only while on screen: under Settings nothing is marked, and coming back from it is seeing the run.
        .onAppear { if agentsShown { model.markReviewed(row.id) } }
        .onDisappear { if agentsShown { model.markReviewed(row.id) } }
        .onChange(of: agentsShown) { _, shown in if shown { model.markReviewed(row.id) } }
    }

    /// The undo-revert band, limit band, what waits on you and the reply box, under the conversation.
    @ViewBuilder private var foot: some View {
        UndoCodeRevertBand(model: model, key: row.id)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { undoHeight = $0 }
        LimitBand(model: model, key: row.id)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { limitHeight = $0 }
        // What waits on you sits at the foot, outside the conversation's scroll, in at most half the pane with
        // the reply box when that shows, so the window holds them both at its smallest; its answers take the
        // reply box's place. Not while the reply field holds the keyboard: the box stays the writer's until it
        // lets go (a hunk's comment field, which holds Esc too, is not the reply's). Once a request has the box,
        // the field can't take the keyboard back, so what holds it then is the request's own field.
        PendingRequests(
            model: model, key: row.id, maxHeight: max(0, size.height / 2 - replyHeight - limitHeight - undoHeight),
            held: composerHolds == true && changesFieldFocused != true && !boxTaken,
            keysElsewhere: adding.map { $0.wrappedValue != nil } ?? false || setup.shown || changesFieldFocused == true
                || covered == true || rewindTarget != nil)
        // Standing aside, the reply box stays mounted: its words, its last outcome and a send on its way are
        // kept. It takes no room, no click, no keyboard (Tab can't reach it) and no reading. Not clipped: its
        // command list opens above it.
        ComposerBar(key: row.id) { changesOpen = true }
            .frame(height: boxTaken ? 0 : nil, alignment: .top)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { replyHeight = $0 }
            .opacity(boxTaken ? 0 : 1)
            .allowsHitTesting(!boxTaken)
            .disabled(boxTaken)
            .accessibilityHidden(boxTaken)
    }

    /// The run's changes: beside the conversation, behind a hairline, or in its place.
    private var changes: some View {
        HStack(spacing: 0) {
            if !inPlace { Rectangle().fill(Theme.hairline).frame(width: 1) }
            // The panel ends with the run's shell at its foot, sized by itself: its bar closed, its screen open. In the
            // conversation's place, its tabs row gives the conversation back.
            ChangesPanel(row: row, model: model, back: inPlace ? { changesOpen = false } : nil)
                .frame(width: inPlace ? nil : Self.panelWidth)
        }
        // Not up into the window's toolbar band: the run's header stands there.
        .background(Theme.window, ignoresSafeAreaEdges: [])
    }

    /// The changes panel's width, beside the conversation.
    static let panelWidth: CGFloat = 480

    /// The changes stand in the conversation's place: the pane can't hold the conversation's column and the panel side
    /// by side. Before the pane has a width, they stand beside it: its first frame on a wide window draws both.
    private var inPlace: Bool {
        changesOpen && size.width > 0 && size.width < Theme.conversationColumn + 1 + Self.panelWidth
    }
}

/// The run's changes panel stands in the conversation's place: Esc gives the conversation back before it closes the run.
struct ChangesInPlace: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

extension View {
    /// On the conversation's column (`Theme.conversationColumn`), centred in a wider pane.
    func onConversationColumn() -> some View {
        frame(maxWidth: Theme.conversationColumn, alignment: .leading).frame(maxWidth: .infinity)
    }
}

/// The run's band: what it is called, and under it where it runs, its project, the branch checked out there when git
/// names one, and its computer with that computer's mark, greyed while offline and its link's word beside it while the
/// link is not working, as the run list says it; at its end the changes panel's toggle, with the lines the run has
/// changed.
private struct Band: View {
    let row: FleetRow
    let model: AppModel
    @Binding var changesOpen: Bool
    @Environment(\.headerClearance) private var headerClearance
    @Environment(Machines.self) private var machines
    @Environment(\.openSession) private var openSession

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(row.title)
                    .font(Theme.ui(13, .semibold))
                    .foregroundStyle(Theme.text)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("session.title")
                place
            }
            Spacer(minLength: 0)
            PanelToggle(diff: row.summary.diffStat, open: $changesOpen)
        }
        .padding(.leading, max(20, headerClearance.leading))
        .padding(.trailing, max(14, headerClearance.trailing))
        .frame(height: 52)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.hairline).frame(height: 1) }
    }

    /// Where the run is. The computer and its link's word give way last, so a long project or branch is what shortens;
    /// the whole line, with the folder as a shell prints it, is the help.
    private var place: some View {
        let link = model.linkHealth
        let live = link.level != .offline
        let branch = row.summary.gitBranch?.displaySafe
        let computer = row.machineName ?? "Unknown computer"
        let word = link.machineWord.map { live ? "· \($0)" : RunListWords.offline }
        let starter = row.summary.startedBy.flatMap { machines.title(ofSession: $0.sessionUID) }
        return HStack(spacing: 5) {
            if let starter, let main = row.summary.startedBy?.sessionUID {
                // Its title in the short form the brief and the End card use (`shortTitle`), whole; where the session
                // runs has the rest. A click opens the session it names. A control of its own, beside the line read as
                // one.
                Button { openSession(main) } label: {
                    HStack(spacing: 5) {
                        Text(verbatim: StartAskWords.startedByHeader(StartAskWords.shortTitle(starter))).fixedSize()
                        Text(verbatim: "·").accessibilityHidden(true)
                    }
                }
                .buttonStyle(.plain)
                .layoutPriority(-1)
                .help(StartAskWords.startedByHeader(starter))
                .accessibilityLabel(StartAskWords.startedByHeader(starter))
                .accessibilityIdentifier("session.startedBy")
            }
            placeLine(branch: branch, computer: computer, live: live, word: word, starter: starter)
        }
        .font(Theme.ui(11.5))
        .foregroundStyle(Theme.text3)
        .lineLimit(1)
    }

    /// Where the run is, read as one line, its project named as the list names its group (`ProjectList.projectName`),
    /// not by the worktree folder it runs in.
    private func placeLine(branch: String?, computer: String, live: Bool, word: String?, starter: String?) -> some View {
        let project = ProjectList.projectName(row)
        return PlaceLine(
            project: project, branch: branch, computer: computer, os: model.machineOS, word: word, live: live,
            branchID: "session.branch"
        )
        .help(
            [starter.map(StartAskWords.startedByHeader), project, FleetGroup.shellPath(row.summary.shownCwd), branch,
             computer].compactMap { $0 }
                .joined(separator: " · "))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("session.place")
    }
}

/// Where a session is, read as one line, as its header writes it: project › branch · computer, its link's word after
/// the computer in the header. The computer gives way last, so a long project or branch is what shortens.
struct PlaceLine: View {
    let project: String
    let branch: String?
    let computer: String
    let os: String?
    /// The header's: its link's word after the computer, and whether the link is up.
    var word: String? = nil
    var live = true
    /// The header's identifier for its branch, which is its alone.
    var branchID: String? = nil

    var body: some View {
        HStack(spacing: 5) {
            Text(project)
            if let branch {
                Image(systemName: "chevron.right").font(.system(size: 7, weight: .semibold)).accessibilityHidden(true)
                Text(branch).font(Theme.mono(11)).accessibilityIdentifier(branchID ?? "")
            }
            Text(verbatim: "·").accessibilityHidden(true)
            HStack(spacing: 4) {
                ComputerMark(os: os)
                Text(computer)
                if let word { Text(word).foregroundStyle(Theme.text3) }
            }
            .foregroundStyle(live ? Theme.text2 : Theme.text3)
            .layoutPriority(1)
        }
        .font(Theme.ui(11.5))
        .foregroundStyle(Theme.text3)
        .lineLimit(1)
    }
}

/// The changes panel's toggle: its mark and the lines the run has changed, lighter while the panel is open. It always
/// opens: the count comes at a turn's end, and an older computer sends none, while the panel reads the changes as they
/// are.
private struct PanelToggle: View {
    let diff: DiffStat?
    @Binding var open: Bool

    var body: some View {
        let changed = diff.flatMap { $0.added + $0.removed > 0 ? $0 : nil }
        Button { open.toggle() } label: {
            HStack(spacing: 6) {
                Image(systemName: "sidebar.right").font(.system(size: 12))
                if let changed { LineDelta(added: changed.added, removed: changed.removed) }
            }
            .foregroundStyle(Theme.text)
            .padding(.horizontal, 8)
            .frame(height: 22)
            .background(open ? Theme.buttonFillActive : Theme.buttonFill, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.buttonBorder))
        }
        .buttonStyle(.hover(id: "session.changes.toggle"))
        .help(open ? "Hide Changes" : "Show Changes")
        .accessibilityLabel("Changes")
        .accessibilityValue(changed.map { "+\($0.added) −\($0.removed)" } ?? "")
        .accessibilityAddTraits(open ? .isSelected : [])
        .accessibilityIdentifier("session.changes.toggle")
    }
}

/// Lines added and removed, green and red: the one place those two colours mean something.
struct LineDelta: View {
    let added: UInt64
    let removed: UInt64

    var body: some View {
        HStack(spacing: 5) {
            Text(verbatim: "+\(added)").foregroundStyle(Theme.green)
            Text(verbatim: "−\(removed)").foregroundStyle(Theme.red)
        }
        .font(Theme.mono(11))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("+\(added) −\(removed)")
    }
}

extension CodexProse.CodexTone {
    /// A Kit outcome's tone on the Mac: its colour only where it means something, and one symbol per tone.
    @MainActor
    var color: Color {
        switch self {
        case .info, .success: Theme.text3
        case .warning: Theme.amber
        case .danger: Theme.red
        }
    }

    var symbol: String {
        switch self {
        case .info: "info.circle"
        case .success: "checkmark.circle"
        case .warning: "exclamationmark.circle"
        case .danger: "xmark.circle"
        }
    }
}

private struct MacRewindTarget: Identifiable {
    let seq: UInt64
    var id: UInt64 { seq }
}

/// Persistent 1-click Undo Code Revert band over the reply box whenever a backup snapshot is
/// available to restore after a `codeAndConversation` rewind (minor 75).
private struct UndoCodeRevertBand: View {
    let model: AppModel
    let key: String
    @State private var errorMessage: String?

    var body: some View {
        if let undo = model.undoCodeRevertState(for: key) {
            let undoing = model.isUndoingCodeRevert(for: key)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                    Image(systemName: "arrow.uturn.backward.circle")
                        .font(.system(size: 13))
                        .foregroundStyle(Theme.amber)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(RewindWords.undoBannerTitle)
                            .font(Theme.ui(12.5, .medium))
                            .foregroundStyle(Theme.text)
                        Text(RewindWords.undoBannerSubtitle)
                            .font(Theme.ui(11.5))
                            .foregroundStyle(Theme.text2)
                    }
                    Spacer(minLength: 12)
                    ActionButton(
                        title: undoing ? "Undoing…" : RewindWords.undoButtonTitle,
                        key: nil,
                        prominent: false,
                        small: true,
                        id: "session.undoCodeRevert"
                    ) {
                        performUndo(undo)
                    }
                    .disabled(undoing)
                }
                if let errorMessage {
                    Text(errorMessage)
                        .font(Theme.ui(11.5))
                        .foregroundStyle(Theme.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("session.undoCodeRevert.error")
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 12)
            .overlay(alignment: .top) { Rectangle().fill(Theme.hairline).frame(height: 1) }
            .padding(.horizontal, 4)
            .onConversationColumn()
            .onChange(of: undo.opID) { _, _ in
                errorMessage = nil
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("session.undoCodeRevert.band")
        }
    }

    private func performUndo(_ undo: UndoCodeRevertState) {
        guard !model.isUndoingCodeRevert(for: key) else { return }
        errorMessage = nil
        Task {
            do {
                switch try await model.undoCodeRevert(sessionKey: key, opID: undo.opID) {
                case .applied, .duplicate:
                    break
                case .refused(let reason), .failed(let reason):
                    errorMessage = reason
                case .unknown(let status):
                    errorMessage = "Unrecognised response status: \(status)"
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

/// Dry-run preview and confirmation sheet for rewinding a session on macOS (minor 75).
private struct MacRewindSheet: View {
    let model: AppModel
    let sessionKey: String
    let promptSeq: UInt64

    @Environment(\.dismiss) private var dismiss

    private enum PreviewPhase {
        case loading
        case loaded(RewindPreview)
        case refused(String)
        case rewoundPromptNotSent(String)
    }

    @State private var phase: PreviewPhase = .loading
    @State private var mode: RewindMode = .conversationOnly
    @State private var editedPrompt = ""
    @State private var previewEpoch: UInt64?
    @State private var requestID = "rw-" + UUID().uuidString
    @State private var submitting = false
    @State private var submitError: String?

    private var promptByteCount: Int { editedPrompt.utf8.count }

    private var isPreviewStale: Bool {
        guard let previewEpoch else { return false }
        return model.currentRewindEpoch(for: sessionKey) > previewEpoch
    }

    private var promptTooLongReason: String? {
        guard promptByteCount > Wire.maxComposeBytes else { return nil }
        return "Prompt is too long (\(promptByteCount) bytes; limit \(Wire.maxComposeBytes))."
    }

    private func blockedReason(for preview: RewindPreview) -> String? {
        if isPreviewStale {
            return "This session was rewound elsewhere. Refresh the preview before continuing."
        }
        if let tooLong = promptTooLongReason { return tooLong }
        if mode == .codeAndConversation, let reason = preview.codeRevert.unavailableReason {
            return reason
        }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(RewindWords.sheetTitle)
                    .font(Theme.ui(15, .semibold))
                    .foregroundStyle(Theme.text)
                Spacer(minLength: 8)
                Button {
                    if !submitting { dismiss() }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Theme.text3)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.hover(radius: 5, bare: true, id: "rewind.close"))
                .disabled(submitting)
                .accessibilityLabel("Close")
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            Rectangle().fill(Theme.hairline).frame(height: 1)

            switch phase {
            case .loading:
                VStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Checking rewind impact…")
                        .font(Theme.ui(12))
                        .foregroundStyle(Theme.text2)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(28)
            case .refused(let reason):
                VStack(alignment: .leading, spacing: 14) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: "exclamationmark.circle")
                            .foregroundStyle(Theme.amber)
                            .accessibilityHidden(true)
                        Text(reason)
                            .font(Theme.ui(13))
                            .foregroundStyle(Theme.text)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.boxFill, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.hairline))
                    Spacer(minLength: 0)
                    HStack {
                        Spacer()
                        ActionButton(title: "Refresh", key: nil, prominent: false, id: "rewind.refresh.refused") {
                            Task { await loadPreview() }
                        }
                        ActionButton(title: "Close", key: "Esc", prominent: false, id: "rewind.close.refused") {
                            dismiss()
                        }
                    }
                }
                .padding(20)
            case .rewoundPromptNotSent(let unsent):
                VStack(alignment: .leading, spacing: 14) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(Theme.amber)
                            .accessibilityHidden(true)
                        Text(
                            "The session rewound, but your edited prompt couldn’t be sent. It has been restored to an empty reply box — you can also copy it below."
                        )
                        .font(Theme.ui(12.5))
                        .foregroundStyle(Theme.text)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.amber.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.amber.opacity(0.35)))

                    ScrollView {
                        Text(verbatim: unsent)
                            .font(Theme.reading(13))
                            .foregroundStyle(Theme.text)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(10)
                    .frame(maxHeight: 160)
                    .background(Theme.raised, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.hairline))

                    Spacer(minLength: 0)
                    HStack {
                        Spacer()
                        ActionButton(title: "Done", key: "Esc", prominent: true, id: "rewind.done.unsent") {
                            dismiss()
                        }
                    }
                }
                .padding(20)
            case .loaded(let preview):
                loadedBody(preview)
            }
        }
        .frame(minWidth: 460, idealWidth: 500, maxWidth: 560, minHeight: 360)
        .background(Theme.window)
        .interactiveDismissDisabled(submitting)
        .task(id: promptSeq) {
            await loadPreview()
        }
        .onChange(of: mode) { _, _ in
            requestID = "rw-" + UUID().uuidString
            submitError = nil
        }
        .onChange(of: editedPrompt) { _, _ in
            requestID = "rw-" + UUID().uuidString
            submitError = nil
        }
        .onExitCommand {
            if !submitting { dismiss() }
        }
    }

    @ViewBuilder
    private func loadedBody(_ preview: RewindPreview) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if isPreviewStale {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.amber)
                            .accessibilityHidden(true)
                        Text("This session was rewound elsewhere.")
                            .font(Theme.ui(12, .medium))
                            .foregroundStyle(Theme.text)
                        Spacer(minLength: 8)
                        ActionButton(title: "Refresh", key: nil, prominent: false, small: true, id: "rewind.refresh.stale") {
                            Task { await loadPreview() }
                        }
                        .disabled(submitting)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.amber.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.amber.opacity(0.35)))
                }

                if let banner = preview.replaySeedBanner {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.amber)
                            .accessibilityHidden(true)
                        Text(banner)
                            .font(Theme.ui(12.5, .medium))
                            .foregroundStyle(Theme.text)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.amber.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.amber.opacity(0.35)))
                    .accessibilityIdentifier("rewind.replaySeedNotice")
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("What to revert")
                        .font(Theme.ui(11.5, .semibold))
                        .foregroundStyle(Theme.text3)
                    VStack(spacing: 0) {
                        modeRow(
                            title: RewindWords.conversationOnlyTitle,
                            detail: RewindWords.conversationOnlyDetail,
                            selected: mode == .conversationOnly,
                            unavailableReason: nil,
                            id: "rewind.mode.conversation"
                        ) {
                            mode = .conversationOnly
                        }
                        Rectangle().fill(Theme.hairline).frame(height: 1)
                        modeRow(
                            title: RewindWords.codeAndConversationTitle,
                            detail: RewindWords.codeAndConversationDetail,
                            selected: mode == .codeAndConversation,
                            unavailableReason: preview.codeRevert.unavailableReason,
                            id: "rewind.mode.code"
                        ) {
                            if preview.codeRevert.isAvailable {
                                mode = .codeAndConversation
                            }
                        }
                    }
                    .background(Theme.boxFill, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.hairline))
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("Impact")
                        .font(Theme.ui(11.5, .semibold))
                        .foregroundStyle(Theme.text3)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(RewindWords.hiddenEventsSummary(preview.affectedEvents))
                            .font(Theme.ui(12))
                            .foregroundStyle(Theme.text2)
                        if mode == .codeAndConversation {
                            if preview.affectedFiles.isEmpty {
                                Text("No files changed since this prompt.")
                                    .font(Theme.ui(12))
                                    .foregroundStyle(Theme.text3)
                            } else {
                                let displayed = Array(preview.affectedFiles.prefix(20))
                                VStack(alignment: .leading, spacing: 2) {
                                    ForEach(displayed, id: \.self) { path in
                                        Text(verbatim: path)
                                            .font(Theme.mono(11.5))
                                            .foregroundStyle(Theme.text)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                    if preview.affectedFiles.count > displayed.count {
                                        Text("+\(preview.affectedFiles.count - displayed.count) more files")
                                            .font(Theme.ui(11.5))
                                            .foregroundStyle(Theme.text3)
                                    }
                                }
                                .padding(.top, 2)
                            }
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.boxFill, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.hairline))
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(RewindWords.promptSectionTitle)
                            .font(Theme.ui(11.5, .semibold))
                            .foregroundStyle(Theme.text3)
                        Spacer()
                        if !editedPrompt.isEmpty {
                            Button("Clear") { editedPrompt = "" }
                                .buttonStyle(.hover(bare: true, id: "rewind.prompt.clear"))
                                .font(Theme.ui(11.5))
                                .foregroundStyle(Theme.text2)
                                .disabled(submitting)
                        }
                    }
                    TextEditor(text: $editedPrompt)
                        .font(Theme.reading(13))
                        .foregroundStyle(Theme.text)
                        .scrollContentBackground(.hidden)
                        .frame(minHeight: 72, maxHeight: 140)
                        .padding(8)
                        .background(Theme.raised, in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.hairline))
                        .disabled(submitting)
                        .accessibilityIdentifier("rewind.promptEditor")
                    Text(RewindWords.promptHint)
                        .font(Theme.ui(11.5))
                        .foregroundStyle(Theme.text3)
                }

                if let blocked = blockedReason(for: preview) {
                    Text(blocked)
                        .font(Theme.ui(12))
                        .foregroundStyle(Theme.amber)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let submitError {
                    HStack(alignment: .top, spacing: 8) {
                        Text(submitError)
                            .font(Theme.ui(12))
                            .foregroundStyle(Theme.red)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        ActionButton(title: "Refresh", key: nil, prominent: false, small: true, id: "rewind.refresh.error") {
                            Task { await loadPreview() }
                        }
                        .disabled(submitting)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.red.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                    .accessibilityIdentifier("rewind.submitError")
                }
            }
            .padding(20)
        }

        Rectangle().fill(Theme.hairline).frame(height: 1)
        HStack(spacing: 10) {
            Spacer()
            ActionButton(title: "Cancel", key: "Esc", prominent: false, id: "rewind.cancel") {
                dismiss()
            }
            .disabled(submitting)

            ActionButton(
                title: submitting ? "Rewinding…" : "Rewind",
                key: nil,
                prominent: mode == .conversationOnly,
                destructive: mode == .codeAndConversation,
                id: "rewind.confirm"
            ) {
                confirmRewind()
            }
            .disabled(submitting || blockedReason(for: preview) != nil)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private func modeRow(
        title: String,
        detail: String,
        selected: Bool,
        unavailableReason: String?,
        id: String,
        action: @escaping () -> Void
    ) -> some View {
        let disabled = unavailableReason != nil || submitting
        return Button(action: action) {
            HStack(alignment: .top, spacing: 9) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 13))
                    .foregroundStyle(disabled ? Theme.text3 : selected ? Theme.accent : Theme.text3)
                    .padding(.top, 1)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(Theme.ui(12.5, .medium))
                        .foregroundStyle(disabled ? Theme.text3 : Theme.text)
                    Text(unavailableReason ?? detail)
                        .font(Theme.ui(11.5))
                        .foregroundStyle(unavailableReason != nil ? Theme.amber : Theme.text2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
        .accessibilityIdentifier(id)
    }

    private func loadPreview() async {
        phase = .loading
        submitError = nil
        requestID = "rw-" + UUID().uuidString
        previewEpoch = model.currentRewindEpoch(for: sessionKey)
        do {
            switch try await model.previewRewind(sessionKey: sessionKey, promptSeq: promptSeq) {
            case .ok(let preview):
                editedPrompt = preview.promptText
                mode = .conversationOnly
                phase = .loaded(preview)
            case .refused(let reason):
                phase = .refused(reason)
            case .unknown(let status):
                phase = .refused("Unrecognised rewind preview status: \(status)")
            }
        } catch {
            phase = .refused(error.localizedDescription)
        }
    }

    private func confirmRewind() {
        guard !submitting else { return }
        submitting = true
        submitError = nil
        let activeRequestID = requestID
        let submittedPrompt = editedPrompt
        let hasPromptToSend = !submittedPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        Task {
            defer { submitting = false }
            do {
                switch try await model.executeRewind(
                    sessionKey: sessionKey,
                    promptSeq: promptSeq,
                    mode: mode,
                    editedPrompt: submittedPrompt,
                    expectedEpoch: previewEpoch,
                    requestID: activeRequestID
                ) {
                case .applied(_, _, _, _, _, _, _, let editedPromptSent):
                    if hasPromptToSend, !editedPromptSent {
                        phase = .rewoundPromptNotSent(submittedPrompt)
                    } else {
                        dismiss()
                    }
                case .duplicate:
                    dismiss()
                case .refused(let reason), .failed(let reason):
                    submitError = reason
                    requestID = "rw-" + UUID().uuidString
                case .unknown(let status):
                    submitError = "Unrecognised rewind status: \(status)"
                }
            } catch {
                // Keep `requestID` unchanged on transport/timeout errors so a retry stays idempotent.
                submitError = error.localizedDescription
            }
        }
    }
}
