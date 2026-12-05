import CodeConnectKit
import SwiftUI

/// Settings › Folders: the answers to the folder question that each computer able to start an agent keeps, newest first,
/// keeping each row in place while its answer changes, with Trusted | Not trusted and Forget. Each computer is read now
/// and every five seconds while the pane is open, so an answer given in the start sheet meanwhile shows. A computer is
/// sent one request at a time: every reply is its whole list, and the replies to two requests sent together can arrive
/// in either order. A change that fails says so, then the list is read again; what it said stays until the pane opens
/// again or a change succeeds. A paired computer whose link is down, or not yet connected, has not said whether it can
/// start an agent: it stays listed, and while it can't be read it shows the sentence that says so.
struct FoldersPane: View {
    @Environment(Machines.self) private var machines
    /// Each computer's answers, by its id, once read.
    @State private var lists: [String: [FolderAnswer]] = [:]
    @State private var unreadable: Set<String> = []
    @State private var busy: Set<String> = []
    @State private var refusal: String?

    var body: some View {
        let contexts = machines.models
            .filter { $0.machineID != nil && ($0.connection.capabilities?.startsSessions ?? true) }
            .map(StartContext.init(model:))
        SettingsColumn(title: FolderWords.paneTitle, intro: FolderWords.paneIntro) {
            ForEach(contexts, id: \.id) { computer($0) }
            // 18 pt under the last group, as a note on it.
            Text(FolderWords.forgetHelp).font(Theme.ui(13)).foregroundStyle(Theme.text3)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, Theme.size(2))
                .padding(.top, Theme.size(-18))
            if let refusal {
                Text(refusal).font(Theme.ui(13)).foregroundStyle(Theme.red).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("folders.refusal")
            }
        }
        #if DEBUG
            .background(RenderWindow(ready: contexts.allSatisfy { lists[$0.id] != nil || unreadable.contains($0.id) }))
        #endif
        .onAppear { refusal = nil }
        .task(id: contexts.map(\.id)) {
            #if DEBUG
                if let shown = RenderWindow.folders {
                    for context in contexts { update(shown[context.id] ?? shown[""] ?? [], for: context.id) }
                    return
                }
            #endif
            while !Task.isCancelled {
                for context in contexts { await send(context) }
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    private func computer(_ context: StartContext) -> some View {
        SettingsGroup(title: context.machineName) {
            if let list = lists[context.id] {
                if list.isEmpty {
                    note(FolderWords.empty)
                } else {
                    ForEach(list, id: \.path) { row($0, context) }
                }
            } else {
                note(unreadable.contains(context.id) ? FolderWords.unreachable(context.machineName) : FolderWords.reading(context.machineName))
            }
        }
        .disabled(busy.contains(context.id))
    }

    /// The folder, its answer as one of two segments, and Forget. Each control names its folder, so a list of the
    /// window's buttons reads "Trusted demo", never "Trusted, Trusted".
    private func row(_ answer: FolderAnswer, _ context: StartContext) -> some View {
        let id = "folders.\(answer.path)"
        let name = URL(fileURLWithPath: answer.path).lastPathComponent
        return HStack(spacing: Theme.size(14)) {
            SettingsSection.folders.icon.resizable().scaledToFit().frame(width: Theme.size(15))
                .foregroundStyle(Theme.text2).frame(width: Theme.size(16))
                .accessibilityHidden(true)
            Text(context.shown(answer.path)).font(Theme.mono(13)).foregroundStyle(Theme.text).fadingLine(start: true)
            Spacer(minLength: 0)
            HStack(spacing: Theme.size(14)) {
                SettingsSegmented(
                    options: [FolderTrust.trusted, .notTrusted], chosen: answer.trust,
                    title: { $0 == .trusted ? FolderWords.trusted : FolderWords.notTrusted },
                    spoken: { "\($0 == .trusted ? FolderWords.trusted : FolderWords.notTrusted) \(name)" },
                    id: { "\(id).\($0 == .trusted ? "trusted" : "notTrusted")" },
                    choose: { trust in
                        Task { await send(context) { try await $0.setFolderTrust(path: answer.path, trust: trust) } }
                    })
                SettingsButton(title: FolderWords.forget, id: "\(id).forget") {
                    Task { await send(context) { try await $0.forgetFolderTrust(path: answer.path) } }
                }
                .accessibilityLabel("\(FolderWords.forget) \(name)")
            }
        }
        .padding(.horizontal, Theme.size(16))
        .padding(.vertical, Theme.size(11))
        .frame(minHeight: Theme.size(60))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(id)
    }

    private func note(_ text: String) -> some View {
        Text(text).font(Theme.ui(13)).foregroundStyle(Theme.text3).fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, Theme.size(16))
            .padding(.vertical, Theme.size(11))
            .frame(maxWidth: .infinity, minHeight: Theme.size(60), alignment: .leading)
    }

    /// New paths come first in the service’s order. Refreshing a trust choice keeps the existing row under the pointer.
    private func update(_ answers: [FolderAnswer], for computer: String) {
        let previous = lists[computer] ?? []
        let known = Set(previous.map(\.path))
        let current = Dictionary(answers.map { ($0.path, $0) }, uniquingKeysWith: { _, latest in latest })
        lists[computer] = answers.filter { !known.contains($0.path) } + previous.compactMap { current[$0.path] }
    }

    /// One request to the computer, a change or else a read; a change that fails is followed by a read.
    private func send(_ context: StartContext, _ change: ((DaemonConnection) async throws -> [FolderAnswer])? = nil) async {
        guard let connection = machines.model(for: context.id)?.connection, !busy.contains(context.id) else { return }
        busy.insert(context.id)
        defer { busy.remove(context.id) }
        if let change {
            do {
                update(try await change(connection), for: context.id)
                refusal = nil
                return
            } catch {
                refusal = error.localizedDescription
            }
        }
        do {
            update(try await connection.listFolderTrust(), for: context.id)
            unreadable.remove(context.id)
        } catch {
            lists[context.id] = nil
            unreadable.insert(context.id)
        }
    }
}
