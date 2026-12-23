import CodeConnectKit
import SwiftUI

/// A run's Changes panel: the branch it is on, how its changes stand, the files it changed and each file's diff, as
/// its computer read them (`git diff HEAD` and the untracked files). Kit asks for them when the panel opens, again when
/// the run's line count changes, and again when the link comes back after it failed them: a diff is read when you are
/// about to read it, and says how old it is rather than passing for live. Who said what decides the state: the
/// computer's own words are quoted as they came, the app's account of its link is never passed off as them, and an
/// empty diff is called clean only when the computer added no note saying why it is empty.
struct ChangesPanel: View {
    let row: FleetRow
    let model: AppModel
    /// Gives the conversation back, while the panel stands in its place: its tabs row then always shows.
    let back: (() -> Void)?
    private var key: String { row.id }
    @State private var hunks: HunkActions
    /// Changes or Checks, while the run's open pull request has checks to show.
    @State private var tab = PanelTab.changes
    @Environment(Machines.self) private var machines

    init(row: FleetRow, model: AppModel, back: (() -> Void)?) {
        self.row = row
        self.model = model
        self.back = back
        let key = row.id
        _hunks = State(initialValue: HunkActions(model: model.conversation, key: key))
    }

    /// The run's computer is offline: the panel keeps what it last read, says so and how old it is, and asks nothing
    /// until the computer is back.
    private var offline: Bool { model.linkHealth.level == .offline || paused != nil }
    /// The run's sandbox, while it is paused: what was last read stays, with its age, under Resume.
    private var paused: SandboxStanding? { machines.standing(session: key).flatMap { $0.offersResume ? $0 : nil } }
    private var computer: String { model.githubHome?.name ?? model.machineName ?? "your computer" }
    /// A session in a sandbox takes its GitHub from its home: while that computer is away, Create PR, Push and Merge wait
    /// for it, and what the panel last read of GitHub stays.
    private var homeAway: String? {
        model.githubHome.flatMap { $0.offline ? SandboxSessionWords.offline($0.name) : nil }
    }
    /// The session that started this one, while it is listed and not archived: it merges this run's branch.
    private var main: FleetRow? {
        row.summary.startedBy.flatMap { by in machines.fleet.first { $0.summary.sessionUID == by.sessionUID } }
    }

    var body: some View {
        let state = model.diffState(for: key)
        let diff = onHand(model.displayedDiff(for: key))
        let reply = model.runGit(for: key)
        let git = reply?.git
        VStack(alignment: .leading, spacing: 0) {
            // The branch and the state as the run's repository was read (minor 56); before a read, and from an older
            // computer, the branch the run's summary names and the diff's own count. A read that found no repository
            // names no branch.
            if let git {
                // A pull request just opened stands for the one the repository has not read yet.
                let opened: (number: UInt64, url: String)? =
                    if case .opened(let number, let url) = model.gitActionState(for: key) { (number, url) } else { nil }
                BranchLine(
                    branch: git.branch?.displaySafe, base: git.base?.name.displaySafe,
                    pullRequest: (git.pullRequest?.url ?? opened?.url).flatMap { URL(string: $0) },
                    host: git.ghHost ?? "github.com")
                // The panel's one action: a commit while there are changes; once they are committed, a pull request
                // into the repository the computer names, while the branch has none. The line under the state says
                // whether it can be done now; Commit's row follows it, and Create PR stands at the state line's end. A
                // session another session started stops at Commit: that session merges its branch.
                let committable = !offline && model.commitsChanges && git.changed.files > 0
                let reviewed = committable && diff.map { $0.raw.note == nil || !$0.parsed.isEmpty || $0.raw.files?.isEmpty == false } == true
                let target = git.ghRepo.map {
                    ChangesWords.pullRequestTarget(
                        repo: $0, base: git.base?.name, origin: git.ghHost == "github.com" ? row.summary.repo?.remote : nil)
                }
                let proposable =
                    !offline && !committable && model.opensPullRequests && git.pullRequest == nil && opened == nil
                    && (git.ahead ?? 0) > 0 && git.branch != nil && target != nil && row.summary.startedBy == nil
                // The run's commit compared with its base (artboard 17): its conflicts lead the line and name their
                // files under it.
                let compared = model.conflicts(for: key)
                let line = StateLine(
                    text: git.pullRequest == nil && opened != nil
                        ? "PR #\(opened?.number ?? 0) · Open"
                        : ChangesWords.state(git, conflicts: compared, started: row.summary.startedBy != nil),
                    delta: nil, read: ISO8601.parse(git.readAt), merged: git.pullRequest,
                    besideAction: proposable, followingField: (reviewed && commitWait(git) == nil) || (proposable && git.gh == .signedOut),
                    unreachable: offline && paused == nil ? computer : nil,
                    note: paused != nil ? nil : reviewed
                        ? commitWait(git) ?? ChangesWords.commitReady
                        : proposable
                            ? pullRequestWait(git) ?? target
                            : (git.pullRequest?.state == .open ? homeAway : nil)
                                ?? conflicted.flatMap(ChangesWords.conflictsNote)
                                ?? ChangesWords.checksNote(git, conflicts: compared))
                VStack(alignment: .leading, spacing: 0) {
                    if proposable {
                        PullRequestRow(
                            row: row, model: model, ready: pullRequestWait(git) == nil,
                            signedOut: git.gh == .signedOut, line: line)
                    } else if !offline, model.pushesToPullRequests, let pr = git.pullRequest, pr.state == .open, !git.pushed {
                        PushRow(
                            row: row, model: model, pr: pr, ready: commitWait(git) == nil && homeAway == nil, line: line)
                    } else if !offline, model.mergesPullRequests, let pr = git.pullRequest, pr.state == .open {
                        MergeRow(
                            row: row, model: model, pr: pr, conflicts: compared,
                            quiet: commitWait(git) == nil && homeAway == nil, line: line)
                    } else if let target = model.archiveTarget(for: row, git: git) {
                        ArchiveRow(
                            row: row, model: model, branch: target.branch, headOID: target.headOID,
                            quiet: commitWait(git) == nil && row.summary.sandboxProvider == nil,
                            line: line)
                    } else if !offline, let main, !committable, (git.ahead ?? 0) > 0 {
                        MergedByRow(line: line, title: main.title)
                    } else if reviewed {
                        CommitRow(row: row, model: model, ready: commitWait(git) == nil, line: line)
                    } else {
                        line
                    }
                }
                .padding(.bottom, 1)
                .overlay(alignment: .bottom) { Rectangle().fill(Theme.hairline).frame(height: 1) }
                // Above the tabs and the list under it, so a row's menu opens over them.
                .zIndex(1)
            } else if reply == nil, let branch = row.summary.gitBranch?.displaySafe {
                BranchLine(branch: branch, base: nil, pullRequest: nil, host: "")
            }
            // An open pull request's checks take a tab beside its changes (artboards 00, 07); the tabs stand where the
            // changes' band stood.
            let checks = git.flatMap(Self.checks)
            if let checks {
                PanelTabs(
                    tab: $tab, checks: checks, cut: diff.map { $0.raw.truncated || $0.raw.filesTruncated } ?? false,
                    back: back)
            }
            if let paused, checks != nil || diff != nil { PausedChanges(row: row, standing: paused, fills: false) }
            if let checks, tab == .checks {
                ChecksList(
                    checks: checks, complete: git?.pullRequest?.checksComplete != false, model: model, key: key)
            } else if let diff {
                // One branch draws a read diff, the one on hand or, while it is read again, the last one, so a reread
                // keeps the same views and their folds, scroll and unsent comment.
                loaded(diff.raw, diff.parsed, diff.fetchedAt, counted: git == nil, banded: checks == nil)
            } else {
                unread(state)
            }
            // The run's shell, under both tabs, at the panel's foot; it sets its own height.
            TerminalFoot(row: row, model: model)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Theme.window, ignoresSafeAreaEdges: [])
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("changes.pane")
        // Read when it opens, again when a turn ends (an agent's commit or push changes no line count), and when the
        // run's branch or line count changes, so the panel follows the run.
        .task(id: key) { reread() }
        .onChange(of: row.status == .running) { _, running in if !running { reread() } }
        .onChange(of: model.branchGeneration(for: key)) { _, _ in reread() }
        .onChange(of: row.summary.diffStat) { _, _ in reread() }
        // The session that started this one merges its branch in a turn of its own, which moves this run's base.
        .onChange(of: main?.status == .running) { _, running in if !running { reread() } }
        .onChange(of: main?.summary.gitBranch) { _, _ in reread() }
        // Read again the moment the link is back, as the iPhone does, but never over a refusal the computer made: its
        // words stay until the person asks again.
        .onChange(of: model.daemonProfile.isConnected) { _, connected in
            guard connected else { return }
            if case .failed(.daemon) = model.diffState(for: key) {
                model.loadRunGit(key: key)
            } else {
                reread()
            }
        }
    }

    /// Why the run's changes cannot be committed yet: its agent works, a card waits for the person, a merge is
    /// unresolved or no branch is checked out; nil when they can.
    private func commitWait(_ git: RunGit) -> String? {
        ChangesWords.commitWait(git, status: row.status)
    }

    /// The run's commit's conflicts with its base, when the computer compared the commit checked out and found some.
    private var conflicted: RunConflicts? {
        guard let compared = model.conflicts(for: key), !compared.clean,
            compared.headOID == model.runGit(for: key)?.git?.headOID
        else { return nil }
        return compared
    }

    /// The checks the computer read at the head of an open or merged pull request.
    private static func checks(_ git: RunGit) -> [RunGit.PullRequest.Check]? {
        guard let pr = git.pullRequest, pr.state != .closed, let checks = pr.checks, !checks.isEmpty else { return nil }
        return checks
    }

    /// Why Create PR cannot be pressed yet: what holds a commit back, then what the computer would refuse it for (the
    /// branch is the base itself; gh is missing or signed out); nil when it can.
    private func pullRequestWait(_ git: RunGit) -> String? {
        if let wait = commitWait(git) { return wait }
        if let away = homeAway { return away }
        if git.base?.name == git.branch { return ChangesWords.pullRequestWaitsBase }
        switch git.gh {
        case .signedOut: return "\(computer) isn’t signed in to GitHub, so it can’t open a PR"
        case .missing: return ChangesWords.pullRequestWaitsGh
        default: return nil
        }
    }

    /// The diff a read gave, when the state holds one.
    private func onHand(_ state: DiffState) -> (raw: SessionDiff, parsed: UnifiedDiff, fetchedAt: Date)? {
        if case .loaded(let raw, let parsed, let fetchedAt) = state { return (raw, parsed, fetchedAt) }
        return nil
    }

    /// A state with no read diff to draw: reading, the app's link failing, or the computer's refusal in its words.
    @ViewBuilder
    private func unread(_ state: DiffState) -> some View {
        backBand
        if let paused {
            if model.runGit(for: key)?.git.flatMap(Self.checks) == nil {
                PausedChanges(row: row, standing: paused, fills: true)
            } else {
                Spacer(minLength: 0)
            }
        } else {
            unanswered(state)
        }
    }

    @ViewBuilder
    private func unanswered(_ state: DiffState) -> some View {
        switch state {
        case .failed(.app(let reason)) where offline:
            Message(
                id: "changes.offline", title: ChangesWords.cantReach(computer),
                sentence: model.linkHealth.disabledReason ?? reason)
        case .failed(.app(let reason)):
            Message(id: "changes.offline", title: "The changes could not be read", sentence: reason) {
                reread()
            }
        case .failed(.daemon(let reason)):
            Message(
                id: "changes.failed", title: ChangesWords.couldNotRead,
                sentence: ChangesWords.itsReason, quote: (reason, "changes.failed.reason"))
        case .idle, .loading, .loaded:
            Message(id: "changes.loading", title: ChangesWords.reading)
        }
    }

    /// The tabs row with no count, where there is no diff to count, only while it gives the conversation back and the
    /// Checks tabs (which give it back themselves) are not shown.
    @ViewBuilder private var backBand: some View {
        if let back, model.runGit(for: key)?.git.flatMap(Self.checks) == nil {
            Band(count: nil, cut: false, back: back)
        }
    }

    private func reread() { model.loadChanges(key: key) }

    /// A diff the computer read: clean when it changed nothing and said nothing, its note when it said why it is
    /// empty, else the band and the document, under the diff's own count where the repository gave none (`counted`).
    @ViewBuilder
    private func loaded(
        _ raw: SessionDiff, _ parsed: UnifiedDiff, _ fetchedAt: Date, counted: Bool, banded: Bool
    ) -> some View {
        let git = model.runGit(for: key)?.git
        let fromBase = model.diffIsFromBase(key: key)
        if parsed.isEmpty && raw.files?.isEmpty != false && raw.note == nil, let conflicted {
            // Nothing to list, and the commit conflicts with its base: its conflicts stand where the diff would.
            backBand
            ConflictsList(key: key, model: model, compared: conflicted)
        } else if parsed.isEmpty && raw.files?.isEmpty != false && raw.note == nil {
            backBand
            Message(
                id: "changes.clean",
                title: fromBase
                    ? git?.base.flatMap { $0.name == git?.branch ? nil : ChangesWords.noChanges(from: $0.name) }
                        ?? ChangesWords.noUncommitted
                    : ChangesWords.noUncommitted,
                sentence: ChangesWords.clean)
        } else if parsed.isEmpty && raw.files?.isEmpty != false {
            backBand
            Message(
                id: "changes.empty", title: ChangesWords.noDiff,
                sentence: ChangesWords.computersReason, quote: (raw.note ?? "", "changes.note"))
        } else {
            // The panel leads with the most added lines. The Kit’s folder and name order breaks ties.
            let files = ChangedFile.rows(raw, parsed).sorted { first, second in
                guard let added = first.added else { return false }
                return second.added.map { added > $0 } ?? true
            }
            if counted {
                StateLine(
                    text: "\(ChangesWords.files(files.count)) changed",
                    delta: (files.reduce(0) { $0 + ($1.added ?? 0) }, files.reduce(0) { $0 + ($1.removed ?? 0) }),
                    read: raw.capturedDate ?? fetchedAt, unreachable: offline && paused == nil ? computer : nil, note: nil)
                .overlay(alignment: .bottom) { Rectangle().fill(Theme.hairline).frame(height: 1) }
            }
            if banded { Band(count: files.count, cut: raw.truncated || raw.filesTruncated, back: back) }
            Document(
                raw: raw, diff: parsed, files: files,
                conflicts: conflicted.map { compared in
                    let conflictPaths = Set(compared.files)
                    let listed = files.map(\.path).filter(conflictPaths.contains)
                    let listedPaths = Set(listed)
                    return ConflictBlocks(key: key, model: model, compared: compared,
                        paths: listed + compared.files.filter { !listedPaths.contains($0) })
                }
            )
            .environment(hunks)
        }
    }
}

/// The branch the run's folder has checked out, and the branch it is measured against when the computer knows one.
private struct BranchLine: View {
    /// Nil on a detached head.
    let branch: String?
    let base: String?
    /// The branch's pull request on its host, once it has one.
    let pullRequest: URL?
    let host: String

    var body: some View {
        HStack(spacing: Theme.size(8)) {
            Image(.gitBranch).resizable().frame(width: Theme.size(13), height: Theme.size(13)).foregroundStyle(Theme.text2)
                .accessibilityHidden(true)
            // The branch and its base read as one; the pull request's link stands on its own.
            HStack(spacing: Theme.size(8)) {
                Text(verbatim: branch ?? "Detached HEAD").font(Theme.mono(11.5)).foregroundStyle(Theme.text)
                    .fadingLine(start: true)
                if let base, base != branch {
                    Text(verbatim: "→").font(Theme.ui(12)).foregroundStyle(Theme.text3)
                        .accessibilityLabel("onto")
                    Text(verbatim: base).font(Theme.mono(11.5)).foregroundStyle(Theme.text2).fadingLine()
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("changes.branch")
            Spacer(minLength: 0)
            if let pullRequest {
                Link(destination: pullRequest) { Text(verbatim: "\(host) ↗") }
                    .font(Theme.ui(11.5))
                    .foregroundStyle(Theme.text3)
                    .accessibilityIdentifier("changes.pullRequest.link")
            }
        }
        .padding(.horizontal, Theme.size(14))
        .frame(minHeight: Theme.size(16))
        .padding(.top, Theme.size(12))
    }
}

/// How the run's changes stand, then when that was read, or what the person can do about them.
private struct StateLine: View {
    let text: String
    /// Lines added and removed, where the line counts them itself.
    let delta: (added: UInt64, removed: UInt64)?
    let read: Date?
    var merged: RunGit.PullRequest? = nil
    var besideAction = false
    var followingField = false
    /// The computer the panel cannot reach, while it is offline: said with how old the read is, in place of the note.
    let unreachable: String?
    /// Said in place of when it was read.
    let note: String?

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.size(2)) {
            HStack(spacing: Theme.size(6)) {
                Text(verbatim: text).font(Theme.ui(12.5, .medium)).foregroundStyle(Theme.text)
                if let delta { LineDelta(added: delta.added, removed: delta.removed) }
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("changes.summary")
            if let unreachable {
                VStack(alignment: .leading, spacing: Theme.size(2)) {
                    Text(ChangesWords.cantReach(unreachable)).font(Theme.ui(12, .medium)).foregroundStyle(Theme.text2)
                        .fadingLine()
                    AgeText(since: read) { ChangesWords.lastSaid(since: read, now: $0) }
                        .font(Theme.ui(12))
                        .foregroundStyle(Theme.text3)
                        .monospacedDigit()
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("changes.lastSaid")
            } else if let note {
                Text(note).font(Theme.ui(11.5)).foregroundStyle(Theme.text3).fadingLine()
                    .accessibilityIdentifier("changes.note.action")
            } else {
                AgeText(since: merged?.mergedAt.flatMap(ISO8601.parse) ?? read) { now in
                    merged.flatMap { ChangesWords.mergeDetail($0, now: now) } ?? ChangesWords.checked(since: read, now: now)
                }
                .font(merged?.state == .merged ? Theme.ui(11.5) : Theme.ui(12).monospacedDigit())
                .foregroundStyle(Theme.text3)
                .accessibilityIdentifier("changes.age")
            }
        }
        .alignmentGuide(VerticalAlignment.center) { $0[VerticalAlignment.center] }
        .padding(.leading, Theme.size(14))
        .padding(.trailing, besideAction ? 0 : Theme.size(14))
        .padding(.top, Theme.size(10))
        .padding(.bottom, Theme.size(followingField ? 10 : 12))
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The commit row: the message, the run's title to begin with, and Commit, which Return in the field presses too. Only
/// while the run's agent is quiet; what the computer said when it did not commit stays under it.
private struct CommitRow: View {
    let row: FleetRow
    let model: AppModel
    /// The agent is quiet, so the changes can be committed.
    let ready: Bool
    let line: StateLine
    @State private var message: String

    init(row: FleetRow, model: AppModel, ready: Bool, line: StateLine) {
        self.row = row
        self.model = model
        self.ready = ready
        self.line = line
        _message = State(initialValue: row.title)
    }

    var body: some View {
        let state = model.gitActionState(for: row.id)
        let words = message.trimmingCharacters(in: .whitespacesAndNewlines)
        let enabled = ready && state != .working && !words.isEmpty
        VStack(alignment: .leading, spacing: 0) {
            if ready { line }
            HStack(spacing: Theme.size(8)) {
                if ready {
                    TextField("", text: $message, prompt: Text("Commit message").foregroundStyle(Theme.text3))
                        .textFieldStyle(.plain)
                        .font(Theme.ui(13))
                        .foregroundStyle(Theme.text)
                        .padding(.horizontal, Theme.size(10))
                        .frame(height: Theme.size(26))
                        .background(Theme.buttonFill, in: RoundedRectangle(cornerRadius: Theme.size(7)))
                        .overlay(RoundedRectangle(cornerRadius: Theme.size(7)).strokeBorder(Theme.menuBorder))
                        .disabled(state == .working)
                        .onSubmit { if enabled { model.commit(key: row.id, message: words) } }
                        .accessibilityLabel("Commit message")
                        .accessibilityIdentifier("changes.commit.message")
                } else {
                    line
                }
                ActionButton(title: "Commit", key: ready ? "↩" : nil, prominent: ready, id: "changes.commit") {
                    model.commit(key: row.id, message: words)
                }
                .disabled(!enabled)
            }
            .padding(.leading, ready ? Theme.size(14) : 0)
            .padding(.trailing, Theme.size(14))
            .padding(.bottom, ready ? Theme.size(12) : 0)
            if case .refused(let why, .commit) = state {
                Text(why)
                    .font(Theme.ui(12))
                    .foregroundStyle(Theme.amber)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, Theme.size(14))
                    .padding(.bottom, Theme.size(12))
                    .accessibilityIdentifier("changes.commit.refused")
            }
        }
    }
}

/// The pull request row: the state line, and at its end Create PR (⇧⌘P), which pushes the branch and opens its pull
/// request where that line says. Only while the run's agent is quiet; what the computer said when it did not open one
/// stays under it.
private struct PullRequestRow: View {
    let row: FleetRow
    let model: AppModel
    /// The agent is quiet, so the pull request can be opened.
    let ready: Bool
    let signedOut: Bool
    /// The state line, with Create PR at its row's end.
    let line: StateLine
    /// A confirmation or a sheet covers the window: ⇧⌘P must not act under it.
    @FocusedValue(\.windowCovered) private var covered

    var body: some View {
        let state = model.gitActionState(for: row.id)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Theme.size(8)) {
                line
                ActionButton(title: "Create PR", key: "⇧⌘P", prominent: ready, id: "changes.createPR") {
                    model.createPullRequest(key: row.id)
                }
                .keyboardShortcut("p", modifiers: [.command, .shift])
                .disabled(!ready || state == .working || covered == true)
                .padding(.trailing, Theme.size(14))
            }
            if signedOut {
                VStack(alignment: .leading, spacing: Theme.size(6)) {
                    Text("gh auth login").font(Theme.mono(12)).textSelection(.enabled)
                        .padding(.horizontal, Theme.size(10))
                        .frame(maxWidth: .infinity, minHeight: Theme.size(30), alignment: .leading)
                        .background(Theme.code, in: RoundedRectangle(cornerRadius: Theme.size(6)))
                        .overlay(alignment: .trailing) { CopyButton(text: "gh auth login", id: "changes.createPR.copy") }
                    HStack(spacing: Theme.size(4)) {
                        Text("After signing in on the session’s computer,")
                            .foregroundStyle(Theme.text3)
                        Button { model.loadRunGit(key: row.id) } label: {
                            Text(ChangesWords.checkAgain.titleStyle).underline().foregroundStyle(Theme.text2)
                        }
                        .buttonStyle(.hover(bare: true, id: "changes.createPR.checkAgain"))
                        .accessibilityIdentifier("changes.createPR.checkAgain")
                    }
                    .font(Theme.ui(11.5))
                }
                .padding(.horizontal, Theme.size(14))
                .padding(.bottom, Theme.size(12))
            }
            if case .refused(let why, .pullRequest) = state {
                Text(why)
                    .font(Theme.ui(12))
                    .foregroundStyle(Theme.amber)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Theme.size(14))
                    .padding(.bottom, Theme.size(12))
                    .accessibilityIdentifier("changes.createPR.refused")
            }
        }
    }
}

/// A session in a sandbox's open pull request that lacks the commits its branch has: Push updates it from its home, in
/// Create PR's place, only while the pull request's head is the one shown, and never forces. Off while the agent works
/// or home is away; what home said when it did not push stays under it.
private struct PushRow: View {
    let row: FleetRow
    let model: AppModel
    let pr: RunGit.PullRequest
    let ready: Bool
    /// The state line, with Push at its row's end.
    let line: StateLine
    /// A confirmation or a sheet covers the window: ⇧⌘P must not act under it.
    @FocusedValue(\.windowCovered) private var covered

    var body: some View {
        let state = model.gitActionState(for: row.id)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Theme.size(8)) {
                line
                ActionButton(title: "Push", key: "⇧⌘P", prominent: ready, id: "changes.push") {
                    model.pushPullRequest(key: row.id, number: pr.number, headOID: pr.headOID)
                }
                .keyboardShortcut("p", modifiers: [.command, .shift])
                .disabled(!ready || state == .working || covered == true)
                .padding(.trailing, Theme.size(14))
            }
            if case .refused(let why, .push) = state {
                Text(why)
                    .font(Theme.ui(12))
                    .foregroundStyle(Theme.amber)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Theme.size(14))
                    .padding(.bottom, Theme.size(12))
                    .accessibilityIdentifier("changes.push.refused")
            }
        }
    }
}

/// A started session's state line, with where Create PR would stand the session that started it, which merges its
/// branch (artboard 52's rule): its title cut at its end, so the words after it always show.
private struct MergedByRow: View {
    let line: StateLine
    let title: String

    var body: some View {
        HStack(spacing: Theme.size(8)) {
            line
            HStack(spacing: 0) {
                Text(verbatim: "“\(title)").fadingLine()
                Text(verbatim: "” \(ChangesWords.mergesThisBranch)").fixedSize()
            }
            .font(Theme.ui(12))
            .foregroundStyle(Theme.text3)
            .padding(.trailing, Theme.size(14))
            // Up to 260 pt is the line's before the state line's, which cuts its own note: the title shows to its
            // first few words in a side panel, and the state line keeps room for its count and when it was read.
            .frame(maxWidth: Theme.size(260), alignment: .trailing)
            .layoutPriority(1)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("“\(title)” \(ChangesWords.mergesThisBranch)")
            .accessibilityAddTraits(.isStaticText)
            .accessibilityIdentifier("changes.mergedBy")
        }
    }
}

/// Sends a failed check or a conflict to the run's agent, as a message of its own (`ChangesWords.sendCheck`,
/// `sendConflict`), and says what became of it: Sent for a few seconds once it landed, else the run's own outcome
/// note, as a hunk's comment does. Off while the run can't take a message.
private struct SendToRun: View {
    let model: AppModel
    let key: String
    let title: String
    let id: String
    let message: () -> String
    @State private var sending = false
    @State private var result: ComposeAttempt?
    @State private var hasSent = false
    @State private var sent = false

    var body: some View {
        let blocked = model.sendBlockedReason(for: key, draft: title, files: false)
        HStack(spacing: Theme.size(8)) {
            ActionButton(title: title, key: nil, prominent: false, small: true, id: id, action: send)
                .disabled(blocked != nil || sending)
                .help(blocked ?? "")
            if sent {
                KitNote(text: ChangesWords.commentSent, tone: .success, id: "\(id).sent")
            } else if !sending, hasSent, let note = model.outcomeNote(for: key, lastSend: result) {
                KitNote(text: note.text, tone: note.tone, id: "\(id).note")
            }
        }
    }

    private func send() {
        let text = message()
        sending = true
        result = nil
        hasSent = true
        Task {
            let landed: Bool
            if model.shownSummary(for: key)?.isCodex == true {
                landed = await model.composeToCodex(sessionKey: key, text: text)?.landed == true
            } else {
                let attempt = await model.send(text: text, to: key)
                result = attempt
                landed = attempt.landed
            }
            sending = false
            guard landed else { return }
            // Landed: what the run does next is its own, not this button's.
            hasSent = false
            sent = true
            try? await Task.sleep(for: .seconds(4))
            sent = false
        }
    }
}

/// A commit's conflicts with its base (artboard 17), each file's under its name: the lines on this branch, then the
/// base's, each marked at its edge. A file's hunks are read when its block comes into view.
private struct ConflictsList: View {
    let key: String
    let model: AppModel
    let compared: RunConflicts

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Theme.size(12)) {
                ConflictBlocks(key: key, model: model, compared: compared)
            }
            .padding(Theme.size(12))
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityIdentifier("changes.conflicts")
    }
}

/// Each conflicting file's block, or the line that says the computer named none.
private struct ConflictBlocks: View {
    let key: String
    let model: AppModel
    let compared: RunConflicts

    var paths: [String]? = nil
    @State private var active: String?

    var body: some View {
        let ordered = paths ?? compared.files
        let selected = active.flatMap { ordered.contains($0) ? $0 : nil } ?? ordered.first
        if compared.files.isEmpty {
            Text(ChangesWords.conflictsUnnamed).font(Theme.ui(12)).foregroundStyle(Theme.text3)
        }
        ForEach(ordered, id: \.self) { path in
            ConflictBlock(key: key, model: model, path: path, base: compared.base.name.displaySafe,
                active: path == selected, select: { active = path })
                .padding(.top, path == ordered.first ? 0 : Theme.size(2))
        }
    }
}

private struct ConflictBlock: View {
    let key: String
    let model: AppModel
    let path: String
    let base: String
    let active: Bool
    let select: () -> Void
    @State private var hovered = false

    var body: some View {
        let reply = model.conflict(for: key, path: path)
        VStack(alignment: .leading, spacing: Theme.size(8)) {
            HStack(spacing: Theme.size(8)) {
                Button(action: select) {
                    Text(ChangesWords.conflictTitle(path)).font(Theme.ui(11.5)).foregroundStyle(Theme.text3)
                }
                .buttonStyle(.hover(id: "changes.conflict.select.\(path)"))
                .accessibilityLabel(ChangesWords.conflictTitle(path))
                .accessibilityIdentifier("changes.conflict.select.\(path)")
                Spacer(minLength: Theme.size(8))
                // Its hunks, once read, are what is sent.
                if active || hovered, let hunks = reply?.hunks {
                    SendToRun(
                        model: model.conversation, key: key,
                        title: ChangesWords.askToResolve(
                            model.conversation.shownSummary(for: key)?.agent.displayName ?? "the agent"),
                        id: "changes.conflict.resolve.\(path)"
                    ) {
                        select()
                        return ChangesWords.sendConflict(nil, path: path, base: base, hunks: hunks)
                    }
                }
            }
            .padding(.horizontal, Theme.size(2))
            VStack(alignment: .leading, spacing: 0) {
                if let hunks = reply?.hunks {
                    if hunks.isEmpty { quiet(ChangesWords.conflictNoLines) }
                    ForEach(Array(hunks.enumerated()), id: \.offset) { _, hunk in
                        if let before = hunk.before { context(before) }
                        side(ChangesWords.conflictThisBranch, hunk.ours)
                        side(base, hunk.theirs)
                        if let after = hunk.after { context(after) }
                    }
                    if reply?.hunksComplete == false { quiet(ChangesWords.conflictMore) }
                } else if let note = reply?.note {
                    quiet(note.displaySafe)
                } else {
                    quiet(ChangesWords.reading)
                }
            }
            .padding(.vertical, Theme.size(8))
            .padding(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.code, in: RoundedRectangle(cornerRadius: Theme.size(7)))
            .overlay(RoundedRectangle(cornerRadius: Theme.size(7)).strokeBorder(Theme.hairline))
        }
        .onHover { hovered = $0 }
        .task(id: path) { model.loadConflict(key: key, path: path) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("changes.conflict.\(path)")
    }

    private func context(_ line: String) -> some View {
        Text(verbatim: line.displaySafe).font(Theme.code(11.5)).foregroundStyle(Theme.text2)
            .fadingLine()
            .padding(.leading, Theme.size(13))
            .frame(minHeight: Theme.size(19))
    }

    /// One side's lines under its name, each marked at its leading edge.
    private func side(_ name: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(verbatim: name).font(Theme.ui(11.5)).foregroundStyle(Theme.text3)
                .padding(.leading, Theme.size(13))
                .padding(.top, Theme.size(3))
                .padding(.bottom, Theme.size(1))
            // A side's text ends its last line with a newline, which is not a line of its own.
            let lines = (text.hasSuffix("\n") ? String(text.dropLast()) : text)
                .split(separator: "\n", omittingEmptySubsequences: false)
            ForEach(Array(lines.enumerated()), id: \.offset) {
                _, line in
                HStack(spacing: 0) {
                    Rectangle().fill(Theme.amber).frame(width: Theme.size(3))
                    Text(verbatim: String(line).displaySafe).font(Theme.code(11.5)).foregroundStyle(Theme.text)
                        .fadingLine()
                        .padding(.leading, Theme.size(10))
                }
                .frame(minHeight: Theme.size(19))
            }
        }
    }

    private func quiet(_ text: String) -> some View {
        Text(text).font(Theme.ui(12)).foregroundStyle(Theme.text3).padding(.horizontal, Theme.size(13)).padding(.vertical, Theme.size(4))
    }
}

/// A finished run's row (artboard 11): the state line, and at its end Archive Session, which asks first on the one card
/// (`FleetWords.archiveAsk`), then ends the run, removes its worktree and deletes its branch, only while the branch is
/// at the commit the panel shows. What the computer said when it did not archive stays under it. A run that started
/// sessions reads theirs afresh first: the card says those already merged into its branch go with it, and names the
/// rest with why they stay (r3-rules).
private struct ArchiveRow: View {
    let row: FleetRow
    let model: AppModel
    let branch: String
    let headOID: String
    /// The run's agent is quiet.
    let quiet: Bool
    let line: StateLine
    /// The run whose archiving is being asked about, with its started sessions' plan when it has some.
    @State private var asking: (row: FleetRow, started: StartedArchive?)?
    /// Its started sessions are being read before the card.
    @State private var reading = false
    /// A confirmation or a sheet covers the window.
    @FocusedValue(\.windowCovered) private var covered
    @Environment(Machines.self) private var machines

    var body: some View {
        let state = model.gitActionState(for: row.id)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Theme.size(8)) {
                line
                ActionButton(title: "Archive Session", key: nil, prominent: false, id: "changes.archive", action: ask)
                    .disabled(!quiet || state == .working || covered == true || reading)
                    .padding(.trailing, Theme.size(14))
            }
            if case .refused(let why, .archive) = state {
                Text(why)
                    .font(Theme.ui(12))
                    .foregroundStyle(Theme.amber)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Theme.size(14))
                    .padding(.bottom, Theme.size(12))
                    .accessibilityIdentifier("changes.archive.refused")
            }
        }
        .confirmation($asking) { asked in
            let agent = asked.row.summary.agent.displayName
            let pr = line.merged
            let mergedPR = pr?.state == .merged && pr?.headOID == headOID ? pr?.number : nil
            return Confirmation(
                asked.started.map {
                    StartedSessionWords.archiveMainAsk(asked.row.title, agent: agent, plan: $0, branch: branch, mergedPR: mergedPR)
                } ?? FleetWords.archiveAsk(asked.row.title, agent: agent, mergedPR: mergedPR),
                cancelID: "changes.archive.cancel", confirmID: "changes.archive.confirm"
            ) { model.archiveRun(key: asked.row.id, branch: branch, headOID: headOID) }
        }
    }

    /// Asks at once, or, for a run that started sessions, once each of theirs has been read on its computer.
    private func ask() {
        let started = machines.fleet.filter {
            $0.summary.startedBy?.sessionUID == row.summary.sessionUID && !$0.summary.archived
        }
        guard !started.isEmpty else {
            asking = (row, nil)
            return
        }
        reading = true
        Task {
            var gits: [String: RunGit] = [:]
            for child in started {
                if let git = await model.readRunGit(key: child.id) { gits[child.id] = git }
            }
            reading = false
            asking = (row, StartedArchive(started, gits: gits))
        }
    }
}

/// An open pull request's row: the state line, and at its end the merge button (artboard 10), which names the method it
/// merges by, ⇧⌘M, with the repository's methods a click away on its chevron. It merges only what GitHub would merge as
/// it stands, while the run's agent is quiet, and only the pull request and commit the panel shows; what the computer
/// said when it did not merge stays under it.
private struct MergeRow: View {
    let row: FleetRow
    let model: AppModel
    let pr: RunGit.PullRequest
    /// The run's agent is quiet.
    /// The run's commit compared with its base: a conflict withholds the merge.
    let conflicts: RunConflicts?
    let quiet: Bool
    let line: StateLine
    /// The method chosen from the menu; until then the repository's default (`ChangesWords.defaultMergeMethod`).
    @State private var chosen: MergeMethod?
    @State private var menuOpen = false
    /// A confirmation or a sheet covers the window: ⇧⌘M must not act under it.
    @FocusedValue(\.windowCovered) private var covered

    var body: some View {
        let state = model.gitActionState(for: row.id)
        let allowed = pr.mergeMethods ?? []
        let method = chosen.flatMap { allowed.contains($0) ? $0 : nil } ?? ChangesWords.defaultMergeMethod(allowed)
        let ready =
            quiet && ChangesWords.mergeable(pr, conflicts: conflicts) && method != nil && state != .working
            && covered != true
        let ink = ready ? Theme.onProminent : Theme.text
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Theme.size(8)) {
                line
                HStack(spacing: Theme.size(1)) {
                    Button {
                        if let method {
                            model.mergePullRequest(key: row.id, number: pr.number, method: method, headOID: pr.headOID)
                        }
                    } label: {
                        HStack(spacing: Theme.size(7)) {
                            Text(method.map(ChangesWords.mergeMethod) ?? ChangesWords.mergeMethod(.squash))
                                .font(Theme.ui(12.5, .medium))
                            KeyCap("⇧⌘M", onLight: ready)
                        }
                        .foregroundStyle(ink)
                        .padding(.horizontal, Theme.size(10) + 1)
                        .frame(height: Theme.size(26))
                        .background(face(ready: ready, corners: .init(topLeading: Theme.size(6), bottomLeading: Theme.size(6))))
                    }
                    // Only the pair's own 0.5 dims it, so both halves read as one button.
                    .buttonStyle(.hover(corners: .init(topLeading: 6, bottomLeading: 6), over: true, fades: false, id: "changes.merge"))
                    .keyboardShortcut("m", modifiers: [.command, .shift])
                    .disabled(!ready)
                    .accessibilityIdentifier("changes.merge")
                    Button { menuOpen.toggle() } label: {
                        PanelGlyph("chevron.down", size: 8)
                            .foregroundStyle(ink)
                            .frame(width: Theme.size(8))
                            .padding(.horizontal, Theme.size(7) + 1)
                            .frame(height: Theme.size(26))
                            .background(face(ready: ready, corners: .init(bottomTrailing: Theme.size(6), topTrailing: Theme.size(6))))
                    }
                    .buttonStyle(.hover(corners: .init(bottomTrailing: 6, topTrailing: 6), over: true, fades: false, id: "changes.merge.methods"))
                    .disabled(allowed.isEmpty || state == .working)
                    .accessibilityLabel(ChangesWords.mergeMethods)
                    .accessibilityIdentifier("changes.merge.methods")
                }
                .compositingGroup()
                .opacity(ready ? 1 : (Theme.palette.isLegacyDefaultDark ? 0.5 : Theme.disabledOpacity))
                .overlay(alignment: .topTrailing) {
                    if menuOpen {
                        menu(chosen: method)
                            .openPanel()
                            .offset(y: Theme.size(26) + Theme.panelGap)
                    }
                }
                .closesPanel($menuOpen)
                .padding(.trailing, Theme.size(14))
            }
            if case .refused(let why, .merge) = state {
                Text(why)
                    .font(Theme.ui(12))
                    .foregroundStyle(Theme.amber)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Theme.size(14))
                    .padding(.bottom, Theme.size(12))
                    .accessibilityIdentifier("changes.merge.refused")
            }
        }
    }

    private func face(ready: Bool, corners: RectangleCornerRadii) -> some View {
        let shape = UnevenRoundedRectangle(cornerRadii: corners, style: .circular)
        return shape.fill(ready ? Theme.prominentFill : Theme.buttonFill)
            .overlay { if !ready { shape.strokeBorder(Theme.buttonBorder, lineWidth: Theme.size(1)) } }
    }

    /// The methods the repository allows, the one the button uses checked, then a rule and the ones it turns off,
    /// dimmed, each saying so.
    private func menu(chosen method: MergeMethod?) -> some View {
        let allowed = MergeMethod.ordered.filter { (pr.mergeMethods ?? []).contains($0) }
        let off = MergeMethod.ordered.filter { !allowed.contains($0) }
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(allowed.enumerated()), id: \.element) { index, option in
                let choose = {
                    chosen = option
                    menuOpen = false
                }
                Button(action: choose) {
                    MenuRow(chosen: option == method) {
                        Text(ChangesWords.mergeMethod(option)).font(Theme.ui(12.5)).foregroundStyle(Theme.text)
                            .fadingLine()
                    }
                }
                .buttonStyle(.panelRow)
                .panelRow(index, id: "changes.merge.method.\(option.rawValue)", gap: index == 0 ? 0 : MenuMetrics.rowGap, choose: choose)
                .accessibilityIdentifier("changes.merge.method.\(option.rawValue)")
                .accessibilityAddTraits(option == method ? .isSelected : [])
            }
            if !off.isEmpty && !allowed.isEmpty { MenuDivider().padding(.vertical, Theme.size(5)) }
            ForEach(off, id: \.self) { option in
                MenuRow(chosen: false) {
                    Text(ChangesWords.mergeMethodOff(option)).font(Theme.ui(12.5)).foregroundStyle(Theme.text)
                        .fadingLine()
                }
                .environment(\.menuRowExternalGap, option == off.first)
                .opacity(Theme.disabledOpacity)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("changes.merge.method.\(option.rawValue)")
            }
        }
        .frame(width: Theme.size(270) - 2 * MenuMetrics.borderedInset)
        .fixedSize(horizontal: false, vertical: true)
        .menuCard(inset: MenuMetrics.borderedInset)
        // Every click inside the card is its own: one on a dimmed row or a gap does nothing below it.
        .contentShape(RoundedRectangle(cornerRadius: MenuMetrics.cardRadius))
        .onTapGesture {}
    }
}

extension MergeMethod {
    /// The menu's order (artboard 10): squash, a merge commit, then rebase.
    static let ordered: [MergeMethod] = [.squash, .merge, .rebase]
}

/// The panel's two tabs once its open pull request has checks: Changes, and Checks with how many passed. Where the
/// band said the diff was cut short, so does this row while Changes is chosen.
enum PanelTab: Hashable { case changes, checks }

private struct PanelTabs: View {
    @Binding var tab: PanelTab
    let checks: [RunGit.PullRequest.Check]
    let cut: Bool
    /// Gives the conversation back, while the panel stands in its place (Esc does the same).
    let back: (() -> Void)?

    var body: some View {
        HStack(spacing: Theme.size(8)) {
            SegmentedTrack(
                options: [PanelTab.changes, .checks], chosen: tab, fill: Theme.raised.opacity(0.6),
                id: { $0 == .changes ? "changes.tab.changes" : "changes.tab.checks" }, choose: { tab = $0 },
                radius: Theme.size(6), spacing: 0, border: .clear
            ) { option, chosen in
                Text(option == .changes ? "Changes" : ChangesWords.checksTab(checks))
                    .font(Theme.ui(11.5, chosen ? .medium : .regular))
                    .foregroundStyle(chosen ? Theme.text : Theme.text3)
                    .padding(.horizontal, Theme.size(9))
                    .frame(height: Theme.size(22))
            }
            .fixedSize()
            if cut && tab == .changes {
                Text("Cut short by your computer").font(Theme.ui(12)).foregroundStyle(Theme.amber)
                    .accessibilityIdentifier("changes.truncated")
            }
            Spacer(minLength: 0)
            if let back {
                ActionButton(
                    title: "‹ Conversation", key: "Esc", prominent: false, small: true, id: "session.changes.back",
                    action: back)
            }
        }
        .padding(.horizontal, Theme.size(12))
        .frame(height: Theme.size(38))
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.hairline).frame(height: 1) }
    }
}

/// An open pull request's checks, in the computer's order (a failure first), as artboard 07 lists them: each one's
/// mark, name and duration, and a failure open in place with its first failure line and its log.
private struct ChecksList: View {
    let checks: [RunGit.PullRequest.Check]
    /// False when there were more than the computer reads, or its head moved while they were read.
    let complete: Bool
    let model: AppModel
    let key: String

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(checks.enumerated()), id: \.offset) { _, check in
                    CheckRow(check: check, model: model, key: key)
                }
                if !complete {
                    Text(ChangesWords.checksNotAll).font(Theme.ui(11.5)).foregroundStyle(Theme.text3)
                        .padding(.horizontal, Theme.size(14))
                        .padding(.vertical, Theme.size(8))
                        .accessibilityIdentifier("changes.checks.notAll")
                }
            }
            .padding(.vertical, Theme.size(6))
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityIdentifier("changes.checks")
    }
}

/// One check: its state's mark, its name, its duration ("running" while it runs), and, failed, its first failure line
/// and a link to its log, open in place.
private struct CheckRow: View {
    let check: RunGit.PullRequest.Check
    let model: AppModel
    let key: String

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Theme.size(9)) {
                PanelGlyph(mark.symbol, size: 12).foregroundStyle(mark.tint)
                    .accessibilityLabel(mark.spoken)
                Text(verbatim: check.name.displaySafe).font(Theme.ui(12)).foregroundStyle(Theme.text)
                    .fadingLine()
                Spacer(minLength: Theme.size(8))
                let duration: String? =
                    check.state == .pending ? ChangesWords.checkRunning : ChangesWords.checkDuration(check, now: .now)
                if let duration {
                    Text(verbatim: duration).font(Theme.mono(10.5)).foregroundStyle(Theme.text3)
                }
            }
            .padding(.horizontal, Theme.size(14))
            .frame(height: Theme.size(30))
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("changes.check.\(check.name)")
            if check.state == .fail {
                VStack(alignment: .leading, spacing: Theme.size(8)) {
                    if let line = check.failureLine {
                        Text(verbatim: line.displaySafe).font(Theme.mono(11.5)).foregroundStyle(Theme.text2)
                            .lineSpacing(Theme.size(4))
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("changes.check.failure")
                    }
                    HStack(spacing: Theme.size(8)) {
                        SendToRun(
                            model: model.conversation, key: key,
                            title: ChangesWords.sendTo(model.conversation.shownSummary(for: key)?.agent.displayName ?? "the agent"),
                            id: "changes.check.send.\(check.name)"
                        ) { ChangesWords.sendCheck(nil, check: check) }
                        if let url = check.url.flatMap(URL.init(string:)) {
                            Link(destination: url) { Text(verbatim: "Log ↗") }
                                .font(Theme.ui(11.5))
                                .foregroundStyle(Theme.text3)
                                .accessibilityIdentifier("changes.check.log")
                        }
                    }
                }
                .padding(.horizontal, Theme.size(10))
                .padding(.vertical, Theme.size(9))
                .padding(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    Theme.palette.isDark ? Theme.red.opacity(0.06) : Theme.diffRemoveBg,
                    in: RoundedRectangle(cornerRadius: Theme.size(7)))
                .overlay(RoundedRectangle(cornerRadius: Theme.size(7)).strokeBorder(Theme.red.opacity(Theme.palette.isDark ? 0.18 : 0.28)))
                .padding(.leading, Theme.size(35))
                .padding(.trailing, Theme.size(14))
                .padding(.top, Theme.size(2))
                .padding(.bottom, Theme.size(10))
            }
        }
    }

    /// The mark for the check's state, its color, and what a screen reader says for it.
    private var mark: (symbol: String, tint: Color, spoken: String) {
        switch check.state {
        case .pass: ("checkmark.circle", Theme.green, "Passed")
        case .fail: ("xmark.circle", Theme.red, "Failed")
        case .pending: ("clock", Theme.amber, "Running")
        case .cancelled: ("minus.circle", Theme.text3, "Cancelled")
        case .skipped: ("arrow.right.circle", Theme.text3, "Skipped")
        case .unknown: ("questionmark.circle", Theme.text3, "Unknown")
        }
    }
}

/// The panel's tabs row before the run has a pull request: its changes, how many files when there are some, and while
/// the panel stands in the conversation's place, at its trailing end, the way back to it (Esc does the same).
private struct Band: View {
    let count: Int?
    /// The computer cut the diff short.
    let cut: Bool
    let back: (() -> Void)?

    var body: some View {
        HStack(spacing: Theme.size(8)) {
            HStack(spacing: Theme.size(8)) {
                Text("Changes").font(Theme.ui(12, .medium)).foregroundStyle(Theme.text)
                if let count { Text(ChangesWords.files(count)).font(Theme.ui(11.5)).foregroundStyle(Theme.text3) }
                if cut {
                    Text("Cut short by your computer").font(Theme.ui(12)).foregroundStyle(Theme.amber)
                        .accessibilityIdentifier("changes.truncated")
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("changes.band")
            Spacer(minLength: 0)
            if let back {
                ActionButton(title: "‹ Conversation", key: "Esc", prominent: false, small: true,
                    id: "session.changes.back", action: back)
            }
        }
        .padding(.leading, Theme.size(16))
        .padding(.trailing, back == nil ? Theme.size(20) : Theme.size(12))
        .frame(height: Theme.size(38))
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.hairline).frame(height: 1) }
    }
}

/// A paused sandbox's changes: where the session is, what to do and Resume, which the open terminal holds instead. It fills
/// the panel (`fills`) where nothing was read, and stands over what was.
private struct PausedChanges: View {
    let row: FleetRow
    let standing: SandboxStanding
    let fills: Bool

    var body: some View {
        VStack(spacing: Theme.size(10)) {
            VStack(spacing: Theme.size(6)) {
                Text(standing.place ?? "").font(Theme.ui(13, .medium)).foregroundStyle(Theme.text)
                Text(SandboxStateWords.resumeForChanges).font(Theme.ui(12.5)).foregroundStyle(Theme.text2)
            }
            if !Shells.shared.open.contains(row.summary.sessionUID) {
                ResumeButton(session: row.id, standing: standing)
                if let cost = standing.resumeCost {
                    Text(cost).font(Theme.ui(12)).foregroundStyle(Theme.text3)
                }
            }
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: Theme.size(460))
        .padding(Theme.size(fills ? 28 : 14))
        .frame(maxWidth: .infinity, maxHeight: fills ? .infinity : nil)
        .overlay(alignment: .bottom) { if !fills { Rectangle().fill(Theme.hairline).frame(height: 1) } }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("changes.paused")
    }
}

/// A state with nothing to draw: what it is, the app's sentence about it, and the computer's own words when it gave
/// some, set as machine text and never paraphrased.
private struct Message: View {
    let id: String
    let title: String
    var sentence: String?
    var quote: (text: String, id: String)?
    /// Asks again, where only the app's link failed.
    var retry: (() -> Void)?

    var body: some View {
        VStack(spacing: Theme.size(10)) {
            VStack(spacing: Theme.size(6)) {
                Text(title).font(Theme.ui(13, .medium)).foregroundStyle(Theme.text)
                if let sentence { Text(sentence).font(Theme.ui(12.5)).foregroundStyle(Theme.text2) }
            }
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier(id)
            if let quote {
                Text(verbatim: quote.text)
                    .font(Theme.mono(11.5))
                    .foregroundStyle(Theme.text2)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(Theme.size(10))
                    .background(Theme.code, in: RoundedRectangle(cornerRadius: Theme.size(6)))
                    .accessibilityIdentifier(quote.id)
            }
            if let retry {
                ActionButton(title: ChangesWords.checkAgain, key: nil, prominent: false, id: "changes.refresh", action: retry)
            }
        }
        .frame(maxWidth: Theme.size(460))
        .padding(Theme.size(28))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The files the run changed, each a click from its diff, then the commit's conflicts with its base when it has
/// some, then each file's diff folded to its header or open: the computer's note when it qualified a diff it did
/// send, each file the capture holds, and from an older computer the lines that belong to no file (the untracked
/// names). Lazy in its files.
private struct Document: View {
    let raw: SessionDiff
    let diff: UnifiedDiff
    let files: [ChangedFile]
    let conflicts: ConflictBlocks?
    /// The files whose diffs are folded to their headers.
    @State private var folded: Set<String> = []
    @State private var selected: String?

    var body: some View {
        let listed = Dictionary(files.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        let captures = files.compactMap(\.diff)
        let named = Set(captures.map(\.id))
        // A conflict opens on its competing lines. Choosing a file in the list opens the regular patch.
        // A patch without a file row has no other way to open, so keep it in the document.
        let opened = selected.flatMap { listed[$0]?.diff } != nil
        let blocks = (conflicts == nil || opened ? captures : []) + diff.files.filter { !named.contains($0.id) }
        let chosen = selected.flatMap { listed[$0]?.diff == nil ? nil : $0 } ?? files.first(where: { $0.diff != nil })?.id
        ScrollViewReader { reader in
            ScrollView {
                // One column: the list, its rule, then the conflicts and the diffs. A scroll view's views are not
                // stacked by it.
                VStack(alignment: .leading, spacing: 0) {
                    VStack(alignment: .leading, spacing: Theme.size(2)) {
                        ForEach(files) { file in
                            FileRow(file: file, selected: file.id == chosen) { block in
                                selected = file.id
                                folded.remove(block)
                                Task { @MainActor in
                                    await Task.yield()
                                    withAnimation(.easeOut(duration: 0.2)) { reader.scrollTo("block:\(block)", anchor: .top) }
                                }
                            }
                        }
                    }
                    .padding(Theme.size(6))
                    Rectangle().fill(Theme.hairline).frame(height: 1)
                    LazyVStack(alignment: .leading, spacing: Theme.size(12)) {
                        if let conflicts { conflicts }
                        if let note = raw.note {
                            Text(verbatim: note)
                                .font(Theme.mono(11.5))
                                .foregroundStyle(Theme.text2)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("changes.note")
                        }
                        ForEach(blocks) { fileDiff in
                            FileBlock(
                                file: fileDiff, listed: listed[fileDiff.newPath ?? fileDiff.oldPath ?? fileDiff.id],
                                expanded: Binding(
                                    get: { !folded.contains(fileDiff.id) },
                                    set: { open in if open { folded.remove(fileDiff.id) } else { folded.insert(fileDiff.id) } })
                            )
                            .id("block:\(fileDiff.id)")
                        }
                        let extra = raw.files == nil ? (diff.preamble + diff.trailing).filter { !$0.allSatisfy(\.isWhitespace) } : []
                        if !extra.isEmpty {
                            VStack(alignment: .leading, spacing: Theme.size(4)) {
                                Text("Also reported").font(Theme.ui(12, .medium)).foregroundStyle(Theme.text2)
                                // Not selectable: a selectable text is dropped from the combined element, so the names would
                                // be drawn but never read.
                                // Each as a file header names its file: the path, then its kind in a word.
                                ForEach(Array(UnifiedDiff.reported(extra).enumerated()), id: \.offset) { _, reported in
                                    HStack(alignment: .firstTextBaseline, spacing: Theme.size(6)) {
                                        Text(verbatim: reported.text.displaySafe).font(Theme.mono(11.5)).foregroundStyle(Theme.text2)
                                            .fixedSize(horizontal: false, vertical: true)
                                        if let label = reported.label {
                                            Text(label).font(Theme.ui(11)).foregroundStyle(Theme.text3)
                                        }
                                    }
                                }
                            }
                            .accessibilityElement(children: .combine)
                            .accessibilityIdentifier("changes.extra")
                        }
                    }
                    .padding(.horizontal, Theme.size(12))
                    .padding(.vertical, Theme.size(10))
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .defaultScrollAnchor(.top)
        }
    }
}

/// One changed file in the panel's list: its folder quiet, its name plain, and its lines when they were counted. A
/// click opens its diff and brings it up, where the capture holds one; a file with none (an untracked one) is a plain
/// row.
private struct FileRow: View {
    let file: ChangedFile
    let selected: Bool
    /// Opens the diff block with this id and brings it up.
    let open: (String) -> Void

    var body: some View {
        if let block = file.diff?.id {
            Button { open(block) } label: { row }
                .buttonStyle(.hover(id: "changes.row.\(file.id)"))
                .accessibilityIdentifier("changes.row.\(file.id)")
        } else {
            row.accessibilityElement(children: .combine).accessibilityIdentifier("changes.row.\(file.id)")
        }
    }

    private var row: some View {
        HStack(spacing: Theme.size(8)) {
            ChangedPath(path: file.path)
            Spacer(minLength: Theme.size(8))
            if let added = file.added, let removed = file.removed { LineDelta(added: added, removed: removed) }
        }
        .padding(.horizontal, Theme.size(10))
        .frame(height: Theme.size(28))
        .background(selected ? Theme.selected : .clear, in: RoundedRectangle(cornerRadius: Theme.size(5)))
        .contentShape(Rectangle())
    }
}

struct ChangedPath: View {
    let path: String

    var body: some View {
        let name = (path as NSString).lastPathComponent
        let folder = String(path.dropLast(name.count))
        HStack(spacing: Theme.size(8)) {
            Image(.changedFile).resizable().foregroundStyle(Theme.text3)
                .frame(width: Theme.size(11), height: Theme.size(11)).accessibilityHidden(true)
            Text(
                "\(Text(verbatim: folder.displaySafe).foregroundStyle(Theme.text3))\(Text(verbatim: name.displaySafe).foregroundStyle(Theme.text))"
            )
            .font(Theme.ui(12))
            .fadingLine(start: true)
        }
    }
}

/// One file, drawn up to a budget of lines and the rest a click away: a single file of thousands of lines would
/// otherwise be built whole before the tab could draw at all.
private struct FileBlock: View {
    let file: UnifiedDiff.FileDiff
    let listed: ChangedFile?
    let expanded: Binding<Bool>
    @State private var limit = Self.step

    /// Lines a file draws before it stops and says how many it holds back; each click draws this many more.
    static let step = 400

    var body: some View {
        let total = file.hunks.reduce(0) { $0 + $1.lines.count }
        VStack(alignment: .leading, spacing: Theme.size(6)) {
            FileDiffView(file: file, lineLimit: limit, expanded: expanded, listed: listed)
            if expanded.wrappedValue, total > limit {
                Button(ChangesWords.showMoreLines(min(total - limit, Self.step))) { limit += Self.step }
                    .buttonStyle(.hover(bare: true, flush: .leading, id: "changes.file.\(file.id).more"))
                    .font(Theme.ui(12))
                    .foregroundStyle(Theme.text2)
                    .accessibilityIdentifier("changes.file.\(file.id).more")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(
            Text(verbatim: "\(file.displayPath.displaySafe), \(file.status.label), "
                + "+\(listed?.added ?? UInt64(file.additions)) −\(listed?.removed ?? UInt64(file.deletions))"))
        .accessibilityIdentifier("changes.file.\(file.id)")
    }
}
