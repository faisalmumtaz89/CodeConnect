import CodeConnectKit
import SwiftUI

/// One run, opened beside the list: where it runs, what it is called, how it stands, its conversation, and its changes
/// beside it or, in a narrow pane, in its place. Opening and closing it mark the run reviewed, as the iPhone does.
struct SessionPane: View {
    let row: FleetRow
    let model: AppModel
    /// The run's changes panel is open: the window's, which keeps it for each run.
    @Binding var changesOpen: Bool
    var onOpenHandoff: (String) -> Void = { _ in }
    @State private var handoffSource: SessionSummary?
    @State private var handoffTarget: String?
    @State private var evidenceSource: SessionSummary?
    @State private var endingSwitch: String?
    @State private var endSwitchNote: String?
    @State private var size: CGSize = .zero
    /// A request holds the reply box's place.
    @State private var boxTaken = false
    /// How tall the reply box stands (none while a request holds its place): a request shares the half pane with it.
    @State private var replyHeight: CGFloat = 0
    /// How tall the limit band stands over the box (none while the run is at no limit): a request shares the half pane
    /// with it too.
    @State private var limitHeight: CGFloat = 0
    @State private var stoppedHeight: CGFloat = 0
    /// A sent message opened to edit, in the reply box's place.
    @State private var edit = MessageEdit()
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
            Band(
                row: row, model: model, changesOpen: $changesOpen,
                onHandoff: { handoffSource = row.summary }, onEvidence: { evidenceSource = row.summary })
            if row.summary.handoffPending {
                pendingSwitchNotice
            } else if let uid = row.summary.handoffFrom { handoffLink(uid, forward: false) }
            // The conversation stays mounted under its changes, so neither loses its place when the pane crosses the
            // width that holds them side by side: there the panel stands beside it, narrower it covers it. Covered, its
            // foot goes: no request is read or answered, and no reply typed, where it can't be seen (the reply's words
            // are the run's, kept).
            VStack(spacing: 0) {
                // Hidden only while covered, and on the conversation alone: an explicit `accessibilityHidden(false)` on
                // the stack would stand over the reply box's own hiding while a request has its place.
                Conversation(model: model, key: row.id, edit: row.summary.handoffReadOnly ? nil : edit)
                    .opacity(inPlace ? 0 : 1)
                    .allowsHitTesting(!inPlace)
                    .disabled(inPlace)
                    .accessibilityHidden(inPlace)
                if !inPlace, !row.summary.handoffPending {
                    if let uid = row.summary.handoffTo { handoffLink(uid, forward: true) } else { foot }
                }
            }
            .onPreferenceChange(HoldsReplyBox.self) { boxTaken = $0 }
            // Files dropped anywhere on the conversation go with the next message, so a drop can't miss; the plate
            // stands above the box they land in. Not while the changes stand in its place.
            .takesDroppedFiles(
                !row.summary.handoffReadOnly && model.canUpload(row.id) && !boxTaken && edit.item == nil && !inPlace,
                held: model.files(for: row.id).count,
                plateBottom: replyHeight
            ) { name, size, read in model.attach(name: name, size: size, to: row.id, read: read) }
            .padding(.trailing, changesOpen && !inPlace ? 1 + Self.panelWidth : 0)
            .overlay(alignment: .trailing) { if changesOpen { changes } }
        }
        .sheet(item: $handoffSource, onDismiss: {
            if let uid = handoffTarget {
                handoffTarget = nil
                onOpenHandoff(uid)
            }
        }) { source in
            ProviderHandoffSheet(source: source) { uid in
                handoffTarget = uid
                handoffSource = nil
            }
            .environment(model)
        }
        .sheet(item: $evidenceSource) { source in
            ProviderEvidenceSheet(source: source) { excerpt in
                guard !excerpt.isEmpty, model.canLookupHandoff(sessionKey: source.sessionKey),
                    model.shownSummary(for: source.sessionKey)?.handoffReadOnly == false,
                    let draft = model.drafts(for: source.sessionKey)
                else { return }
                draft.reply += (draft.reply.isEmpty ? "" : "\n\n") + excerpt
            }
            .environment(model)
        }
        .onChange(of: row.summary.handoffReadOnly) { _, readOnly in
            if readOnly { evidenceSource = nil }
        }
        .confirmation($endSwitchNote) { note in
            Confirmation(
                title: "Couldn’t end switch attempt", message: note,
                answers: [.init(title: "OK", kind: .ok, id: "endSwitchAttempt.ok")])
        }
        #if DEBUG
            .task {
                guard model.fixturesActive, UserDefaults.standard.string(forKey: "CC_FIXTURE") == "hostedSettings",
                    RenderWindow.opened == row.id, row.summary.agent == .claude || row.summary.agent == .codex
                else { return }
                if RenderWindow.opensHandoffReview { handoffSource = row.summary }
                else if RenderWindow.opensHandoffEvidence { evidenceSource = row.summary }
            }
            .task { if RenderWindow.opensChanges { changesOpen = true } }
            // `-CC_REWIND_EDIT <n>`: the run's nth sent message opens to edit once its timeline is in.
            .onChange(of: model.shown(for: row.id)?.timeline.count ?? 0, initial: true) {
                guard edit.item == nil, let at = Int(UserDefaults.standard.string(forKey: "CC_REWIND_EDIT") ?? "")
                else { return }
                let sent = (model.shown(for: row.id)?.timeline ?? []).filter {
                    if case .userMessage(_, let isCommand) = $0.content { return !isCommand && !$0.notSent }
                    return false
                }
                if sent.indices.contains(at), case .userMessage(let text, _) = sent[at].content {
                    UserDefaults.standard.removeObject(forKey: "CC_REWIND_EDIT")
                    edit.open(sent[at], text: text)
                }
            }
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

    private var pendingSwitchNotice: some View {
        HStack(spacing: 8) {
            Text("Switch pending — target delivery not confirmed. Do not resend the brief.")
                .font(Theme.ui(12, .medium))
                .foregroundStyle(Theme.text2)
                .accessibilityIdentifier("session.handoffPending")
            Spacer()
            if row.summary.canEndHandoffAttempt {
                ActionButton(
                    title: "End switch attempt", key: nil, prominent: false, destructive: true, small: true,
                    id: "session.endSwitchAttempt"
                ) { endingSwitch = row.id }
                .disabled(!model.canEndRun(row.summary))
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .confirmation($endingSwitch) { uid in
            Confirmation(
                title: "End switch attempt · \(row.summary.agent.displayName)",
                message: "End this destination run? If the brief has already arrived, this ends the new run; it does not undo delivery.",
                answers: [
                    .init(title: "Cancel", kind: .cancel, id: "endSwitchAttempt.cancel"),
                    .init(title: "End switch attempt", kind: .destructive, id: "endSwitchAttempt.confirm") {
                        Task {
                            guard let current = model.shownSummary(for: uid),
                                current.canEndHandoffAttempt, model.canEndRun(current)
                            else { return }
                            endSwitchNote = await model.endRun(current)
                        }
                    },
                ])
        }
        .onDisappear { endingSwitch = nil }
    }

    private func handoffLink(_ uid: String, forward: Bool) -> some View {
        let other = model.shownSummary(for: uid).flatMap { $0.handoffPending ? nil : $0 }
        let title = other.map { forward ? "Read-only · Continued in \($0.agent.displayName)" : "Continued from \($0.agent.displayName)" }
            ?? (forward ? "Read-only · Continuation unavailable" : "Earlier run unavailable")
        return HStack {
            Button { onOpenHandoff(uid) } label: {
                HStack(spacing: 5) {
                    Text(verbatim: title)
                    if other != nil { Image(systemName: "chevron.right") }
                }
            }
            .buttonStyle(.plain)
            .pointerStyle(other == nil ? .default : .link)
            .disabled(other == nil)
            .accessibilityIdentifier(forward ? "session.handoffTo" : "session.handoffFrom")
            Spacer()
        }
        .font(Theme.ui(12, .medium))
        .foregroundStyle(Theme.text2)
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
    }

    /// The limit band, the messages a Stop kept from the agent, what waits on you and the reply box, under the
    /// conversation. The stopped cards stay while a request takes the reply box's place.
    @ViewBuilder private var foot: some View {
        LimitBand(model: model, key: row.id)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { limitHeight = $0 }
        StoppedCardsStrip(
            model: model, key: row.id, shownRows: model.shown(for: row.id)?.pendingApprovals.isEmpty == false ? 1 : 4)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { stoppedHeight = $0 }
            // Their messages come after any sent message, so an edit open removes them too: dimmed with the rest.
            .opacity(edit.removes(.max) ? 0.45 : 1)
            .disabled(edit.removes(.max))
        // What waits on you sits at the foot, outside the conversation's scroll, in at most half the pane with
        // the reply box when that shows, so the window holds them both at its smallest; its answers take the
        // reply box's place. Not while the reply field holds the keyboard: the box stays the writer's until it
        // lets go (a hunk's comment field, which holds Esc too, is not the reply's). Once a request has the box,
        // the field can't take the keyboard back, so what holds it then is the request's own field.
        PendingRequests(
            model: model, key: row.id, maxHeight: max(0, size.height / 2 - replyHeight - limitHeight - stoppedHeight),
            held: composerHolds == true && changesFieldFocused != true && !boxTaken,
            keysElsewhere: adding.map { $0.wrappedValue != nil } ?? false || setup.shown || changesFieldFocused == true
                || covered == true)
        // A sent message opened to edit takes the reply box's place, as a request does.
        if edit.item != nil, !boxTaken { MessageEditPanel(model: model, key: row.id, edit: edit) }
        // Standing aside, the reply box stays mounted: its words, its last outcome and a send on its way are
        // kept. It takes no room, no click, no keyboard (Tab can't reach it) and no reading. Not clipped: its
        // command list opens above it.
        let aside = boxTaken || edit.item != nil
        ComposerBar(key: row.id, model: model) { changesOpen = true }
            .frame(height: aside ? 0 : nil, alignment: .top)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { replyHeight = $0 }
            .opacity(aside ? 0 : 1)
            .allowsHitTesting(!aside)
            .disabled(aside)
            .accessibilityHidden(aside)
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
    let onHandoff: () -> Void
    let onEvidence: () -> Void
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
            let canSwitch = model.canHandoff(sessionKey: row.id)
            let canFind = !row.summary.handoffReadOnly && row.summary.handoffFrom != nil
                && model.canLookupHandoff(sessionKey: row.id)
            if canSwitch || canFind {
                Menu {
                    if canSwitch {
                        Button("Switch provider…", action: onHandoff)
                            .accessibilityIdentifier("session.handoff")
                    }
                    if canFind {
                        Button("Find earlier context…", action: onEvidence)
                            .accessibilityIdentifier("session.handoffLookup")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("Session actions")
                .accessibilityLabel("Session actions")
                .accessibilityIdentifier("session.actions")
            }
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
                    Text(verbatim: StartAskWords.startedByHeader(StartAskWords.shortTitle(starter))).fixedSize()
                }
                .buttonStyle(.hover(bare: true, flush: [.leading, .trailing], id: "session.startedBy"))
                .layoutPriority(-1)
                .help(StartAskWords.startedByHeader(starter))
                .accessibilityLabel(StartAskWords.startedByHeader(starter))
                .accessibilityIdentifier("session.startedBy")
                Text(verbatim: "·").accessibilityHidden(true)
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
