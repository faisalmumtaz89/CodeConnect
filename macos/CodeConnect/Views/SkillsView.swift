import CodeConnectKit
import SwiftUI

/// Settings › Skills: discovered skills grouped by connected computer (mirroring `FoldersPane`),
/// with Create, Tune and Delete flows shared with `/skill`'s session sheet (`SkillsSheet`).
struct SkillsPane: View {
    @Environment(Machines.self) private var machines
    @Environment(\.sheetRoom) private var room
    @State private var catalogs: [String: SkillCatalog] = [:]
    @State private var unreadable: Set<String> = []
    @State private var busy: Set<String> = []
    @State private var refusal: String?
    @State private var editorTarget: EditorTarget?

    private struct EditorTarget: Identifiable {
        let id = UUID()
        let context: StartContext
        let document: SkillDocument?
        let initialScope: SkillScope
    }

    var body: some View {
        let contexts = machines.models
            .filter { $0.machineID != nil && $0.connection.capabilities?.skills == true }
            .map(StartContext.init(model:))
        let taskKey = machines.models
            .filter { $0.machineID != nil }
            .map {
                "\($0.machineID ?? "")-\($0.connection.phase.isConnected)-\($0.connection.capabilities?.skills == true)-\($0.connection.generation)"
            }
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 6) {
                Text(SkillWords.paneTitle).font(Theme.ui(15, .semibold)).foregroundStyle(Theme.text)
                    .accessibilityAddTraits(.isHeader)
                Text(SkillWords.paneIntro).font(Theme.ui(13)).foregroundStyle(Theme.text2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.bottom, 6)

            if contexts.isEmpty {
                SettingsGroup {
                    note("Connect a computer running CodeConnect with skills support to manage skills here.")
                }
            } else {
                ForEach(contexts, id: \.id) { computer($0) }
            }

            if let refusal {
                Text(refusal).font(Theme.ui(12)).foregroundStyle(Theme.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("skills.refusal")
            }
        }
        .preference(key: ModalSheetOpen.self, value: editorTarget != nil)
        .onAppear { refusal = nil }
        .task(id: taskKey) {
            while !Task.isCancelled {
                for context in contexts { await load(context) }
                try? await Task.sleep(for: .seconds(10))
            }
        }
        .sheet(item: $editorTarget) { target in
            SkillEditorSheet(
                machineName: target.context.machineName,
                document: target.document,
                initialScope: target.initialScope,
                allowProjectScope: false,
                onSave: { draft in
                    try await save(target: target, draft: draft)
                },
                onDelete: target.document.flatMap { doc in
                    doc.summary.editable ? { sha in
                        try await remove(target: target, id: doc.summary.id, expectedSHA256: sha)
                    } : nil
                })
            .environment(\.sheetRoom, room)
        }
    }

    private func computer(_ context: StartContext) -> some View {
        SettingsGroup(title: context.machineName) {
            HStack {
                Text("Personal skills").font(Theme.ui(12, .medium)).foregroundStyle(Theme.text2)
                Spacer()
                ActionButton(title: SkillWords.newSkill, key: nil, prominent: false, small: true, id: "skills.\(context.id).new") {
                    editorTarget = EditorTarget(context: context, document: nil, initialScope: .personal)
                }
                .accessibilityLabel("\(SkillWords.newSkill) on \(context.machineName)")
                .disabled(catalogs[context.id] == nil)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            if let catalog = catalogs[context.id] {
                if catalog.skills.isEmpty {
                    note(SkillWords.empty)
                } else {
                    ForEach(catalog.skills) { skill in
                        SkillListRow(
                            skill: skill,
                            idPrefix: "skills.\(context.id).\(skill.name)",
                            onUse: nil,
                            onInspect: {
                                Task { await openEditor(context: context, skill: skill) }
                            })
                    }
                    if catalog.truncated {
                        note(SkillWords.truncatedNote)
                    }
                }
            } else {
                note(
                    unreadable.contains(context.id)
                        ? SkillWords.unreachable(context.machineName)
                        : SkillWords.reading(context.machineName))
            }
        }
        .disabled(busy.contains(context.id))
    }

    private func note(_ text: String) -> some View {
        Text(text).font(Theme.ui(12)).foregroundStyle(Theme.text3)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func load(_ context: StartContext) async {
        guard let model = machines.model(for: context.id), !busy.contains(context.id) else { return }
        do {
            let catalog = try await model.connection.listSkills()
            catalogs[context.id] = catalog
            model.cacheSkillCatalog(catalog, for: nil)
            unreadable.remove(context.id)
        } catch {
            catalogs[context.id] = nil
            unreadable.insert(context.id)
        }
    }

    private func openEditor(context: StartContext, skill: SkillSummary) async {
        guard let model = machines.model(for: context.id), !busy.contains(context.id) else { return }
        busy.insert(context.id)
        defer { busy.remove(context.id) }
        do {
            let doc = try await model.connection.getSkill(id: skill.id)
            refusal = nil
            editorTarget = EditorTarget(context: context, document: doc, initialScope: skill.scope)
        } catch {
            refusal = error.localizedDescription
        }
    }

    private func save(target: EditorTarget, draft: SkillDraft) async throws {
        guard let model = machines.model(for: target.context.id) else {
            throw SkillRefusal(code: "disconnected", message: "Computer is not connected.")
        }
        let catalog = try await model.connection.saveSkill(
            id: target.document?.summary.id,
            scope: draft.scope,
            name: draft.name,
            description: draft.description,
            argumentHint: draft.argumentHint.isEmpty ? nil : draft.argumentHint,
            instructions: draft.instructions,
            expectedSHA256: draft.expectedSHA256)
        catalogs[target.context.id] = catalog
        model.storeSkillCatalog(catalog, for: nil, scope: draft.scope)
    }

    private func remove(target: EditorTarget, id: String, expectedSHA256: String) async throws {
        guard let model = machines.model(for: target.context.id) else {
            throw SkillRefusal(code: "disconnected", message: "Computer is not connected.")
        }
        let catalog = try await model.connection.deleteSkill(
            id: id,
            expectedSHA256: expectedSHA256)
        catalogs[target.context.id] = catalog
        model.storeSkillCatalog(catalog, for: nil, scope: target.document?.summary.scope)
    }
}

/// Session `/skill` modal sheet on macOS: browse, run, create or tune skills for the active run.
struct SkillsSheet: View {
    let model: AppModel
    let sessionKey: String
    let onUse: (SkillSummary) -> Void
    let onClose: () -> Void

    @Environment(\.sheetRoom) private var room
    @State private var catalog: SkillCatalog?
    @State private var loading = true
    @State private var busy = false
    @State private var search = ""
    @State private var errorMessage: String?
    @State private var editingDoc: SkillDocument?
    @State private var creatingNew = false

    private var computerName: String {
        HostDevice.current.computer("this computer", named: model.machineName)
    }

    private var filtered: [SkillSummary] {
        let all = catalog?.skills ?? model.skills(for: sessionKey)
        let q = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return all }
        return all.filter {
            $0.name.lowercased().contains(q) || $0.description.lowercased().contains(q)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Text(SkillWords.paneTitle).font(Theme.ui(15, .semibold)).foregroundStyle(Theme.text)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                ActionButton(title: SkillWords.newSkill, key: nil, prominent: true, small: true, id: "skills.sheet.new") {
                    creatingNew = true
                }
                .accessibilityLabel(SkillWords.newSkill)
                .disabled(loading && catalog == nil)
                ActionButton(title: "Done", key: "Esc", prominent: false, small: true, id: "skills.sheet.close") {
                    onClose()
                }
                .accessibilityLabel("Close skills")
                .keyboardShortcut(creatingNew || editingDoc != nil ? nil : .cancelAction)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)

            Rectangle().fill(Theme.hairline).frame(height: 1)

            VStack(alignment: .leading, spacing: 10) {
                TextField("", text: $search, prompt: Text("Filter skills…").foregroundStyle(Theme.text3))
                    .textFieldStyle(.plain)
                    .font(Theme.ui(13))
                    .foregroundStyle(Theme.text)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(Theme.boxFill, in: RoundedRectangle(cornerRadius: Theme.boxRadius))
                    .overlay(RoundedRectangle(cornerRadius: Theme.boxRadius).strokeBorder(Theme.hairline))
                    .accessibilityLabel("Filter skills")
                    .accessibilityIdentifier("skills.sheet.filter")

                if let catalog, !catalog.projectTrusted, catalog.projectPath != nil {
                    Text(SkillWords.untrustedProjectNote)
                        .font(Theme.ui(11.5))
                        .foregroundStyle(Theme.text3)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let catalog, catalog.truncated {
                    Text(SkillWords.truncatedNote)
                        .font(Theme.ui(11.5))
                        .foregroundStyle(Theme.text3)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let errorMessage {
                    Text(errorMessage)
                        .font(Theme.ui(12))
                        .foregroundStyle(Theme.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("skills.sheet.error")
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 12)
            .padding(.bottom, 10)

            ScrollView {
                VStack(spacing: 0) {
                    if loading && filtered.isEmpty {
                        Text(SkillWords.reading(computerName))
                            .font(Theme.ui(12.5))
                            .foregroundStyle(Theme.text3)
                            .padding(18)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else if filtered.isEmpty {
                        Text(search.isEmpty ? SkillWords.empty : "No skills match “\(search)”.")
                            .font(Theme.ui(12.5))
                            .foregroundStyle(Theme.text3)
                            .padding(18)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        ForEach(Array(filtered.enumerated()), id: \.element.id) { index, skill in
                            if index > 0 {
                                Rectangle().fill(Theme.hairline).frame(height: 1).padding(.horizontal, 18)
                            }
                            SkillListRow(
                                skill: skill,
                                idPrefix: "skills.sheet.\(skill.name)",
                                onUse: {
                                    onUse(skill)
                                    onClose()
                                },
                                onInspect: {
                                    Task { await loadDetail(skill) }
                                })
                                .padding(.horizontal, 4)
                                .disabled(busy)
                        }
                    }
                }
            }
            .frame(minHeight: 240, maxHeight: min(440, max(260, room - 160)))
        }
        .frame(width: 560)
        .background(Theme.sheet)
        .task { await refresh() }
        .sheet(isPresented: $creatingNew) {
            SkillEditorSheet(
                machineName: computerName,
                document: nil,
                initialScope: (catalog?.projectTrusted == true) ? .project : .personal,
                allowProjectScope: catalog?.projectTrusted == true,
                onSave: { draft in
                    let refreshed = try await model.connection.saveSkill(
                        id: nil,
                        scope: draft.scope,
                        name: draft.name,
                        description: draft.description,
                        argumentHint: draft.argumentHint.isEmpty ? nil : draft.argumentHint,
                        instructions: draft.instructions,
                        expectedSHA256: nil,
                        sessionUID: sessionKey)
                    catalog = refreshed
                    model.storeSkillCatalog(refreshed, for: sessionKey, scope: draft.scope)
                },
                onDelete: nil)
            .environment(\.sheetRoom, room)
        }
        .sheet(item: Binding(
            get: { editingDoc.map(EditableSkillBox.init) },
            set: { if $0 == nil { editingDoc = nil } }
        )) { box in
            SkillEditorSheet(
                machineName: computerName,
                document: box.document,
                initialScope: box.document.summary.scope,
                allowProjectScope: catalog?.projectTrusted == true,
                onSave: { draft in
                    let refreshed = try await model.connection.saveSkill(
                        id: box.document.summary.id,
                        scope: box.document.summary.scope,
                        name: draft.name,
                        description: draft.description,
                        argumentHint: draft.argumentHint.isEmpty ? nil : draft.argumentHint,
                        instructions: draft.instructions,
                        expectedSHA256: draft.expectedSHA256,
                        sessionUID: sessionKey)
                    catalog = refreshed
                    model.storeSkillCatalog(refreshed, for: sessionKey, scope: box.document.summary.scope)
                },
                onDelete: box.document.summary.editable ? { sha in
                    let refreshed = try await model.connection.deleteSkill(
                        id: box.document.summary.id,
                        expectedSHA256: sha,
                        sessionUID: sessionKey)
                    catalog = refreshed
                    model.storeSkillCatalog(refreshed, for: sessionKey, scope: box.document.summary.scope)
                } : nil)
            .environment(\.sheetRoom, room)
        }
    }

    private func refresh() async {
        loading = true
        defer { loading = false }
        do {
            let loaded = try await model.connection.listSkills(sessionUID: sessionKey)
            catalog = loaded
            model.cacheSkillCatalog(loaded, for: sessionKey)
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func loadDetail(_ skill: SkillSummary) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            editingDoc = try await model.connection.getSkill(id: skill.id, sessionUID: sessionKey)
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

private struct EditableSkillBox: Identifiable {
    let document: SkillDocument
    var id: String { document.summary.id }
}

/// One row shared between Settings › Skills and the `/skill` session sheet.
private struct SkillListRow: View {
    let skill: SkillSummary
    let idPrefix: String
    let onUse: (() -> Void)?
    let onInspect: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(verbatim: "/\(skill.name)")
                        .font(Theme.mono(12.5))
                        .foregroundStyle(Theme.text)
                    Text(skill.scope.label)
                        .font(Theme.ui(10.5, .medium))
                        .foregroundStyle(Theme.text3)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Theme.raised, in: RoundedRectangle(cornerRadius: 4))
                    if !skill.privilegedFields.isEmpty {
                        Text("Elevated")
                            .font(Theme.ui(10.5, .medium))
                            .foregroundStyle(Theme.amber)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Theme.amber.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
                    }
                }
                if !skill.description.isEmpty {
                    Text(skill.description)
                        .font(Theme.ui(12))
                        .foregroundStyle(Theme.text2)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 8)
            if let onUse {
                ActionButton(title: SkillWords.runSkill, key: nil, prominent: false, small: true, id: "\(idPrefix).use") {
                    onUse()
                }
                .accessibilityLabel("Use /\(skill.name)")
            }
            ActionButton(
                title: skill.editable ? "Tune" : "View",
                key: nil,
                prominent: false,
                small: true,
                id: "\(idPrefix).edit"
            ) {
                onInspect()
            }
            .accessibilityLabel("\(skill.editable ? "Tune" : "View") /\(skill.name)")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}

struct SkillDraft: Sendable {
    var scope: SkillScope
    var name: String
    var description: String
    var argumentHint: String
    var instructions: String
    var expectedSHA256: String?
}

/// Shared Create / Tune / Inspect modal sheet for one skill on macOS.
private struct SkillEditorSheet: View {
    let machineName: String
    let allowProjectScope: Bool
    let onSave: @MainActor (SkillDraft) async throws -> Void
    let onDelete: (@MainActor (String) async throws -> Void)?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.sheetRoom) private var room

    @State private var currentDoc: SkillDocument?
    @State private var scope: SkillScope
    @State private var name: String
    @State private var description: String
    @State private var argumentHint: String
    @State private var instructions: String
    @State private var expectedSHA256: String?
    @State private var saving = false
    @State private var errorMessage: String?
    @State private var conflictDoc: SkillDocument?
    @State private var confirmingDelete = false
    @State private var confirmingDiscard = false
    @State private var confirmingReload = false

    private var isNew: Bool { currentDoc == nil }
    private var isEditable: Bool { currentDoc?.summary.editable ?? true }

    private var isDirty: Bool {
        guard isEditable else { return false }
        if let doc = currentDoc {
            return description != doc.summary.description
                || argumentHint != (doc.summary.argumentHint ?? "")
                || instructions != doc.instructions
        }
        return !name.isEmpty || !description.isEmpty || !argumentHint.isEmpty || !instructions.isEmpty
    }

    init(
        machineName: String,
        document: SkillDocument?,
        initialScope: SkillScope,
        allowProjectScope: Bool,
        onSave: @escaping @MainActor (SkillDraft) async throws -> Void,
        onDelete: (@MainActor (String) async throws -> Void)?
    ) {
        self.machineName = machineName
        self.allowProjectScope = allowProjectScope
        self.onSave = onSave
        self.onDelete = onDelete
        _currentDoc = State(initialValue: document)
        _scope = State(initialValue: document?.summary.scope ?? initialScope)
        _name = State(initialValue: document?.summary.name ?? "")
        _description = State(initialValue: document?.summary.description ?? "")
        _argumentHint = State(initialValue: document?.summary.argumentHint ?? "")
        _instructions = State(initialValue: document?.instructions ?? "")
        _expectedSHA256 = State(initialValue: document?.sha256)
    }

    private var nameError: String? {
        guard isNew else { return nil }
        return name.isEmpty ? nil : SkillSlug.validationError(for: name)
    }

    private var limitError: String? {
        guard isEditable else { return nil }
        if description.trimmingCharacters(in: .whitespacesAndNewlines).utf8.count > SkillLimits.maxDescriptionBytes {
            return "Description exceeds the \(SkillLimits.maxDescriptionBytes)-byte limit."
        }
        if argumentHint.trimmingCharacters(in: .whitespacesAndNewlines).utf8.count > SkillLimits.maxArgumentHintBytes {
            return "Argument hint exceeds the \(SkillLimits.maxArgumentHintBytes)-byte limit."
        }
        if instructions.utf8.count > SkillLimits.maxSkillBytes {
            return "Skill instructions exceed the 64 KiB size limit."
        }
        return nil
    }

    private var canSubmit: Bool {
        guard isEditable, !saving, limitError == nil else { return false }
        if isNew, SkillSlug.validationError(for: name) != nil { return false }
        return !instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var hasAnyConfirmation: Bool {
        confirmingDelete || confirmingDiscard || confirmingReload
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(isNew ? SkillWords.newSkill : (isEditable ? "Tune /\(name)" : "/\(name)"))
                    .font(Theme.ui(15, .semibold))
                    .foregroundStyle(Theme.text)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Text(machineName).font(Theme.ui(12)).foregroundStyle(Theme.text3)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)

            Rectangle().fill(Theme.hairline).frame(height: 1)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let reason = currentDoc?.readOnlyReason {
                        Text(reason)
                            .font(Theme.ui(12))
                            .foregroundStyle(Theme.amber)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if let privileged = currentDoc?.summary.privilegedFields, !privileged.isEmpty {
                        Text("Privileged frontmatter: \(privileged.joined(separator: ", "))")
                            .font(Theme.ui(11.5))
                            .foregroundStyle(Theme.amber)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if isNew && allowProjectScope {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Scope").font(Theme.ui(12, .medium)).foregroundStyle(Theme.text2)
                            SegmentedTrack(
                                options: [SkillScope.personal, SkillScope.project],
                                chosen: scope,
                                fill: Theme.window,
                                id: { "skills.editor.scope.\($0.rawValue)" },
                                choose: { scope = $0 }
                            ) { option, chosen in
                                Text(option.label)
                                    .font(Theme.ui(12, chosen ? .medium : .regular))
                                    .foregroundStyle(chosen ? Theme.text : Theme.text3)
                                    .padding(.horizontal, 12)
                                    .frame(height: 24)
                                    .accessibilityLabel("Scope \(option.label)")
                            }
                            .fixedSize()
                        }
                    }

                    if isNew {
                        VStack(alignment: .leading, spacing: 5) {
                            Text("Command name").font(Theme.ui(12, .medium)).foregroundStyle(Theme.text2)
                            TextField("", text: $name, prompt: Text("e.g. review").foregroundStyle(Theme.text3))
                                .textFieldStyle(.plain)
                                .font(Theme.mono(13))
                                .foregroundStyle(Theme.text)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .background(Theme.boxFill, in: RoundedRectangle(cornerRadius: Theme.boxRadius))
                                .overlay(RoundedRectangle(cornerRadius: Theme.boxRadius).strokeBorder(Theme.hairline))
                                .accessibilityLabel("Skill command name")
                                .accessibilityIdentifier("skills.editor.name")
                            if let nameError {
                                Text(nameError).font(Theme.ui(11.5)).foregroundStyle(Theme.red)
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 5) {
                        Text("Description").font(Theme.ui(12, .medium)).foregroundStyle(Theme.text2)
                        TextField(
                            "",
                            text: $description,
                            prompt: isEditable ? Text("What this skill helps with").foregroundStyle(Theme.text3) : nil
                        )
                            .textFieldStyle(.plain)
                            .font(Theme.ui(13))
                            .foregroundStyle(Theme.text)
                            .disabled(!isEditable)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(Theme.boxFill, in: RoundedRectangle(cornerRadius: Theme.boxRadius))
                            .overlay(RoundedRectangle(cornerRadius: Theme.boxRadius).strokeBorder(Theme.hairline))
                            .accessibilityLabel("Skill description")
                            .accessibilityIdentifier("skills.editor.description")
                    }

                    VStack(alignment: .leading, spacing: 5) {
                        Text("Argument hint (optional)").font(Theme.ui(12, .medium)).foregroundStyle(Theme.text2)
                        TextField(
                            "",
                            text: $argumentHint,
                            prompt: isEditable ? Text("e.g. [path or topic]").foregroundStyle(Theme.text3) : nil
                        )
                            .textFieldStyle(.plain)
                            .font(Theme.mono(12.5))
                            .foregroundStyle(Theme.text)
                            .disabled(!isEditable)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(Theme.boxFill, in: RoundedRectangle(cornerRadius: Theme.boxRadius))
                            .overlay(RoundedRectangle(cornerRadius: Theme.boxRadius).strokeBorder(Theme.hairline))
                            .accessibilityLabel("Skill argument hint")
                            .accessibilityIdentifier("skills.editor.hint")
                    }

                    if isEditable || !instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        VStack(alignment: .leading, spacing: 5) {
                            Text("Instructions (Markdown)").font(Theme.ui(12, .medium)).foregroundStyle(Theme.text2)
                            if isEditable {
                                TextEditor(text: $instructions)
                                    .font(Theme.mono(12.5))
                                    .foregroundStyle(Theme.text)
                                    .scrollContentBackground(.hidden)
                                    .padding(8)
                                    .frame(minHeight: 180)
                                    .background(Theme.boxFill, in: RoundedRectangle(cornerRadius: Theme.boxRadius))
                                    .overlay(RoundedRectangle(cornerRadius: Theme.boxRadius).strokeBorder(Theme.hairline))
                                    .accessibilityLabel("Skill instructions")
                                    .accessibilityIdentifier("skills.editor.instructions")
                            } else {
                                Text(verbatim: instructions)
                                    .font(Theme.mono(12.5))
                                    .foregroundStyle(Theme.text2)
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .padding(10)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(Theme.boxFill, in: RoundedRectangle(cornerRadius: Theme.boxRadius))
                                    .overlay(RoundedRectangle(cornerRadius: Theme.boxRadius).strokeBorder(Theme.hairline))
                                    .accessibilityLabel("Skill instructions")
                                    .accessibilityIdentifier("skills.editor.instructions")
                            }
                        }
                    }

                    if let companions = currentDoc?.companionFiles, !companions.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Companion files (\(companions.count))")
                                .font(Theme.ui(12, .medium))
                                .foregroundStyle(Theme.text2)
                            Text(companions.joined(separator: ", "))
                                .font(Theme.mono(11.5))
                                .foregroundStyle(Theme.text3)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(18)
            }
            .frame(maxHeight: min(460, max(280, room - 120)))

            if let displayedError = limitError ?? errorMessage {
                VStack(alignment: .leading, spacing: 8) {
                    Rectangle().fill(Theme.hairline).frame(height: 1)
                    Text(displayedError)
                        .font(Theme.ui(12))
                        .foregroundStyle(Theme.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("skills.editor.error")
                    if conflictDoc != nil {
                        HStack {
                            Text("Load latest version from disk to resolve conflict.")
                                .font(Theme.ui(12))
                                .foregroundStyle(Theme.amber)
                            Spacer()
                            ActionButton(title: "Load latest", key: nil, prominent: false, small: true, id: "skills.editor.reload") {
                                if isDirty {
                                    confirmingReload = true
                                } else {
                                    applyConflictReload()
                                }
                            }
                            .accessibilityLabel("Load latest version of skill")
                        }
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
            }

            Rectangle().fill(Theme.hairline).frame(height: 1)

            HStack(spacing: 10) {
                if onDelete != nil && isEditable {
                    ActionButton(
                        title: SkillWords.delete,
                        key: nil,
                        prominent: false,
                        destructive: true,
                        id: "skills.editor.delete"
                    ) {
                        confirmingDelete = true
                    }
                    .accessibilityLabel("Delete /\(name)")
                    .disabled(saving || hasAnyConfirmation)
                }
                Spacer()
                ActionButton(title: SkillWords.cancel, key: "Esc", prominent: false, id: "skills.editor.cancel") {
                    if isDirty {
                        confirmingDiscard = true
                    } else {
                        dismiss()
                    }
                }
                .accessibilityLabel(SkillWords.cancel)
                .keyboardShortcut(hasAnyConfirmation ? nil : .cancelAction)
                if isEditable {
                    ActionButton(
                        title: isNew ? SkillWords.create : SkillWords.save,
                        key: "⌘↩",
                        prominent: true,
                        id: "skills.editor.save"
                    ) {
                        Task { await submit() }
                    }
                    .accessibilityLabel(isNew ? SkillWords.create : SkillWords.save)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!canSubmit || hasAnyConfirmation)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
        }
        .frame(width: 560)
        .background(Theme.sheet)
        .confirmation(Binding(get: { confirmingDelete ? true : nil }, set: { confirmingDelete = $0 ?? false })) { _ in
            Confirmation(
                title: SkillWords.deleteTitle(name),
                message: SkillWords.deleteBody(name, companionCount: currentDoc?.companionFiles.count ?? 0),
                answers: [
                    .init(title: SkillWords.cancel, kind: .cancel, id: "skills.editor.delete.cancel"),
                    .init(title: SkillWords.delete, kind: .destructive, id: "skills.editor.delete.confirm") {
                        Task { await performDelete() }
                    },
                ])
        }
        .confirmation(Binding(get: { confirmingDiscard ? true : nil }, set: { confirmingDiscard = $0 ?? false })) { _ in
            Confirmation(
                title: "Discard unsaved changes?",
                message: "Your edits to this skill haven’t been saved yet.",
                answers: [
                    .init(title: "Keep editing", kind: .cancel, id: "skills.editor.discard.cancel"),
                    .init(title: "Discard", kind: .destructive, id: "skills.editor.discard.confirm") {
                        dismiss()
                    },
                ])
        }
        .confirmation(Binding(get: { confirmingReload ? true : nil }, set: { confirmingReload = $0 ?? false })) { _ in
            Confirmation(
                title: "Replace edits with latest version?",
                message: "Loading the version from disk will overwrite your unsaved changes.",
                answers: [
                    .init(title: SkillWords.cancel, kind: .cancel, id: "skills.editor.reload.cancel"),
                    .init(title: "Load latest", kind: .destructive, id: "skills.editor.reload.confirm") {
                        applyConflictReload()
                    },
                ])
        }
        .confirmationHost()
    }

    private func applyConflictReload() {
        guard let latest = conflictDoc else { return }
        currentDoc = latest
        name = latest.summary.name
        description = latest.summary.description
        argumentHint = latest.summary.argumentHint ?? ""
        instructions = latest.instructions
        expectedSHA256 = latest.sha256
        conflictDoc = nil
        errorMessage = nil
    }

    private func submit() async {
        saving = true
        conflictDoc = nil
        defer { saving = false }
        do {
            try await onSave(
                SkillDraft(
                    scope: scope,
                    name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                    description: description,
                    argumentHint: argumentHint,
                    instructions: instructions,
                    expectedSHA256: expectedSHA256))
            dismiss()
        } catch let refusal as SkillRefusal {
            errorMessage = refusal.message
            if refusal.isConflict, let latest = refusal.current {
                conflictDoc = latest
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func performDelete() async {
        guard let onDelete, let sha = expectedSHA256 else { return }
        saving = true
        conflictDoc = nil
        defer { saving = false }
        do {
            try await onDelete(sha)
            dismiss()
        } catch let refusal as SkillRefusal {
            errorMessage = refusal.message
            if refusal.isConflict, let latest = refusal.current {
                conflictDoc = latest
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
