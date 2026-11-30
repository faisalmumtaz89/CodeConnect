import CodeConnectKit
import SwiftUI

/// Settings › Agents › Skills: discovered skills grouped by connected computer (mirroring `FoldersView`),
/// sharing the same editor sheet as `/skill` in `SessionDetailView`.
struct SkillsView: View {
    @Environment(Machines.self) private var machines

    private var capable: [AppModel] {
        machines.models.filter {
            $0.machineID != nil && $0.connection.phase.isConnected
                && $0.connection.capabilities?.skills == true
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: CC.space.lg) {
                CCProse(
                    SkillWords.paneIntro,
                    style: CC.type.callout, color: CC.text.secondary
                )
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, CC.space.md)

                if capable.isEmpty {
                    Text("Connect to a computer running CodeConnect with skills support to manage its skills.")
                        .ccType(CC.type.footnote)
                        .foregroundStyle(CC.text.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, CC.space.md)
                } else {
                    ForEach(capable, id: \.machineID) { machine in
                        SkillsMachineSection(model: machine)
                    }
                }
            }
            .padding(.vertical, CC.space.md)
        }
        .background(CC.color.bg)
        .ccNavigationChrome()
        .ccNavigationTitle(SkillWords.paneTitle)
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct SkillsMachineSection: View {
    let model: AppModel

    @State private var catalog: SkillCatalog?
    @State private var failed = false
    @State private var busy = false
    @State private var errorMessage: String?
    @State private var creatingNew = false
    @State private var editingDoc: SkillDocument?

    private var computerName: String {
        model.machineName ?? "This computer"
    }

    private var readingComputerName: String {
        model.machineName ?? "this computer"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: CC.rhythm.textSurface) {
            CCSectionHeader(
                computerName,
                actionTitle: SkillWords.newSkill,
                action: { creatingNew = true }
            )
            .padding(.horizontal, CC.space.md)

            CCCard(padding: 0) {
                if let catalog {
                    if catalog.skills.isEmpty {
                        Text(SkillWords.empty)
                            .ccType(CC.type.footnote)
                            .foregroundStyle(CC.text.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(CC.space.md)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        ForEach(Array(catalog.skills.enumerated()), id: \.element.id) { index, skill in
                            CCRow(
                                "/\(skill.name)",
                                titleIsMono: true,
                                subtitle: skillSubtitle(skill),
                                separator: index < catalog.skills.count - 1 || catalog.truncated,
                                action: { Task { await openDetail(skill) } }
                            ) {
                                CCIcon("lightning", size: 16, weight: .regular, relativeTo: .body)
                                    .foregroundStyle(CC.text.tertiary)
                            } trailing: {
                                HStack(spacing: CC.space.xs) {
                                    if !skill.privilegedFields.isEmpty {
                                        Text("Elevated")
                                            .ccType(CC.type.micro)
                                            .foregroundStyle(CC.color.warning)
                                            .fixedSize()
                                    }
                                    Text(skill.scope.label)
                                        .ccType(CC.type.micro)
                                        .foregroundStyle(CC.text.tertiary)
                                        .fixedSize()
                                }
                            }
                        }
                        if catalog.truncated {
                            Text(SkillWords.truncatedNote)
                                .ccType(CC.type.footnote)
                                .foregroundStyle(CC.text.tertiary)
                                .padding(CC.space.md)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                } else if failed {
                    Text(SkillWords.unreachable(readingComputerName))
                        .ccType(CC.type.footnote)
                        .foregroundStyle(CC.text.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(CC.space.md)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Text(SkillWords.reading(readingComputerName))
                        .ccType(CC.type.footnote)
                        .foregroundStyle(CC.text.secondary)
                        .padding(CC.space.md)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, CC.space.md)

            if let errorMessage {
                Text(errorMessage)
                    .ccType(CC.type.footnote)
                    .foregroundStyle(CC.color.danger)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, CC.space.md)
            }
        }
        .task { await reload() }
        .sheet(isPresented: $creatingNew) {
            IOSSkillEditorSheet(
                machineName: computerName,
                document: nil,
                initialScope: .personal,
                allowProjectScope: false,
                onSave: { draft in
                    let refreshed = try await model.connection.saveSkill(
                        id: nil,
                        scope: draft.scope,
                        name: draft.name,
                        description: draft.description,
                        argumentHint: draft.argumentHint.isEmpty ? nil : draft.argumentHint,
                        instructions: draft.instructions,
                        expectedSHA256: nil)
                    catalog = refreshed
                    model.storeSkillCatalog(refreshed, for: nil)
                },
                onDelete: nil)
            .ccConfirmationHost()
            .ccTallSheet()
        }
        .sheet(item: Binding(
            get: { editingDoc.map(IOSEditableSkillBox.init) },
            set: { if $0 == nil { editingDoc = nil } }
        )) { box in
            IOSSkillEditorSheet(
                machineName: computerName,
                document: box.document,
                initialScope: box.document.summary.scope,
                allowProjectScope: false,
                onSave: { draft in
                    let refreshed = try await model.connection.saveSkill(
                        id: box.document.summary.id,
                        scope: box.document.summary.scope,
                        name: box.document.summary.name,
                        description: draft.description,
                        argumentHint: draft.argumentHint.isEmpty ? nil : draft.argumentHint,
                        instructions: draft.instructions,
                        expectedSHA256: draft.expectedSHA256)
                    catalog = refreshed
                    model.storeSkillCatalog(refreshed, for: nil)
                },
                onDelete: box.document.summary.editable ? { sha in
                    let refreshed = try await model.connection.deleteSkill(
                        id: box.document.summary.id,
                        expectedSHA256: sha)
                    catalog = refreshed
                    model.storeSkillCatalog(refreshed, for: nil)
                } : nil)
            .ccConfirmationHost()
            .ccTallSheet()
        }
    }

    private func reload() async {
        do {
            let loaded = try await model.connection.listSkills()
            catalog = loaded
            model.storeSkillCatalog(loaded, for: nil)
            failed = false
        } catch {
            if catalog == nil { failed = true }
        }
    }

    private func openDetail(_ skill: SkillSummary) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            editingDoc = try await model.connection.getSkill(id: skill.id)
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

/// Session `/skill` modal sheet on iOS: browse, run, create or tune skills for the active run.
struct IOSSkillsSheet: View {
    let sessionKey: String
    let onUse: (SkillSummary) -> Void

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var catalog: SkillCatalog?
    @State private var loading = true
    @State private var busy = false
    @State private var query = ""
    @State private var errorMessage: String?
    @State private var creatingNew = false
    @State private var editingDoc: SkillDocument?

    private var computerName: String {
        model.machineName ?? "This computer"
    }

    private var readingComputerName: String {
        model.machineName ?? "this computer"
    }

    private var filtered: [SkillSummary] {
        let all = catalog?.skills ?? model.skills(for: sessionKey)
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return all }
        return all.filter {
            $0.name.lowercased().contains(needle) || $0.description.lowercased().contains(needle)
        }
    }

    var body: some View {
        CCSheetChrome(
            SkillWords.paneTitle,
            subtitle: computerName,
            onClose: { dismiss() },
            trailing: {
                Button {
                    creatingNew = true
                } label: {
                    CCIcon("plus", size: CC.size.icon, weight: .semibold, relativeTo: .footnote)
                        .foregroundStyle(CC.text.primary)
                        .ccSheetButton()
                }
                .ccSheetButtonSizing()
                .accessibilityLabel(SkillWords.newSkill)
            }
        ) {
            ScrollView {
                VStack(alignment: .leading, spacing: CC.space.md) {
                    TextField("Filter skills…", text: $query)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .ccType(CC.type.body)
                        .foregroundStyle(CC.text.primary)
                        .padding(.horizontal, CC.space.sm)
                        .padding(.vertical, CC.space.xs + 2)
                        .background(
                            CC.color.surfaceRaised,
                            in: RoundedRectangle(cornerRadius: CC.radius.md, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: CC.radius.md, style: .continuous)
                                .strokeBorder(CC.color.border, lineWidth: CC.stroke.hairline)
                        }

                    if let catalog, !catalog.projectTrusted, catalog.projectPath != nil {
                        Text(SkillWords.untrustedProjectNote)
                            .ccType(CC.type.footnote)
                            .foregroundStyle(CC.text.tertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if let catalog, catalog.truncated {
                        Text(SkillWords.truncatedNote)
                            .ccType(CC.type.footnote)
                            .foregroundStyle(CC.text.tertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if let errorMessage {
                        Text(errorMessage)
                            .ccType(CC.type.footnote)
                            .foregroundStyle(CC.color.danger)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if loading && filtered.isEmpty {
                        Text(SkillWords.reading(readingComputerName))
                            .ccType(CC.type.footnote)
                            .foregroundStyle(CC.text.secondary)
                    } else if filtered.isEmpty {
                        Text(query.isEmpty ? SkillWords.empty : "No skills match “\(query)”.")
                            .ccType(CC.type.footnote)
                            .foregroundStyle(CC.text.secondary)
                    } else {
                        CCCard(padding: 0) {
                            ForEach(Array(filtered.enumerated()), id: \.element.id) { index, skill in
                                VStack(spacing: 0) {
                                    HStack(alignment: .center, spacing: CC.space.sm) {
                                        Button {
                                            onUse(skill)
                                            dismiss()
                                        } label: {
                                            VStack(alignment: .leading, spacing: CC.space.xxs) {
                                                HStack(spacing: CC.space.xs) {
                                                    Text("/\(skill.name)")
                                                        .ccType(CC.type.readingMono)
                                                        .foregroundStyle(CC.text.primary)
                                                    Text(skill.scope.label)
                                                        .ccType(CC.type.micro)
                                                        .foregroundStyle(CC.text.tertiary)
                                                    if !skill.privilegedFields.isEmpty {
                                                        Text("Elevated")
                                                            .ccType(CC.type.micro)
                                                            .foregroundStyle(CC.color.warning)
                                                    }
                                                }
                                                if let sub = skillSubtitle(skill) {
                                                    Text(sub)
                                                        .ccType(CC.type.footnote)
                                                        .foregroundStyle(CC.text.secondary)
                                                        .lineLimit(2)
                                                        .multilineTextAlignment(.leading)
                                                }
                                            }
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)

                                        CCButton(
                                            skill.editable ? "Tune" : "View",
                                            variant: .ghost,
                                            size: .sm
                                        ) {
                                            Task { await loadDetail(skill) }
                                        }
                                        .disabled(busy)
                                    }
                                    .padding(.horizontal, CC.space.md)
                                    .padding(.vertical, CC.space.sm)
                                    if index < filtered.count - 1 {
                                        CCHairline().padding(.leading, CC.space.md)
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(CC.space.md)
            }
        }
        .task { await refresh() }
        .sheet(isPresented: $creatingNew) {
            IOSSkillEditorSheet(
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
                    model.storeSkillCatalog(refreshed, for: sessionKey)
                },
                onDelete: nil)
            .ccConfirmationHost()
            .ccTallSheet()
        }
        .sheet(item: Binding(
            get: { editingDoc.map(IOSEditableSkillBox.init) },
            set: { if $0 == nil { editingDoc = nil } }
        )) { box in
            IOSSkillEditorSheet(
                machineName: computerName,
                document: box.document,
                initialScope: box.document.summary.scope,
                allowProjectScope: catalog?.projectTrusted == true,
                onSave: { draft in
                    let refreshed = try await model.connection.saveSkill(
                        id: box.document.summary.id,
                        scope: box.document.summary.scope,
                        name: box.document.summary.name,
                        description: draft.description,
                        argumentHint: draft.argumentHint.isEmpty ? nil : draft.argumentHint,
                        instructions: draft.instructions,
                        expectedSHA256: draft.expectedSHA256,
                        sessionUID: sessionKey)
                    catalog = refreshed
                    model.storeSkillCatalog(refreshed, for: sessionKey)
                },
                onDelete: box.document.summary.editable ? { sha in
                    let refreshed = try await model.connection.deleteSkill(
                        id: box.document.summary.id,
                        expectedSHA256: sha,
                        sessionUID: sessionKey)
                    catalog = refreshed
                    model.storeSkillCatalog(refreshed, for: sessionKey)
                } : nil)
            .ccConfirmationHost()
            .ccTallSheet()
        }
    }

    private func refresh() async {
        loading = true
        defer { loading = false }
        do {
            let loaded = try await model.connection.listSkills(sessionUID: sessionKey)
            catalog = loaded
            model.storeSkillCatalog(loaded, for: sessionKey)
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

private struct IOSEditableSkillBox: Identifiable {
    let document: SkillDocument
    var id: String { document.summary.id }
}

private struct IOSSkillDraft {
    var scope: SkillScope
    var name: String
    var description: String
    var argumentHint: String
    var instructions: String
    var expectedSHA256: String?
}

private struct IOSSkillEditorSheet: View {
    let machineName: String
    let document: SkillDocument?
    let initialScope: SkillScope
    let allowProjectScope: Bool
    let onSave: (IOSSkillDraft) async throws -> Void
    let onDelete: ((String) async throws -> Void)?

    @Environment(\.dismiss) private var dismiss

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

    private var isNew: Bool { currentDoc == nil }
    private var isEditable: Bool { currentDoc?.summary.editable ?? true }

    init(
        machineName: String,
        document: SkillDocument?,
        initialScope: SkillScope,
        allowProjectScope: Bool,
        onSave: @escaping (IOSSkillDraft) async throws -> Void,
        onDelete: ((String) async throws -> Void)?
    ) {
        self.machineName = machineName
        self.document = document
        self.initialScope = initialScope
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

    private var disabledSaveReason: CCDisabledReason? {
        if !isEditable { return CCDisabledReason("This skill is read-only.") }
        if isNew, let nameErr = SkillSlug.validationError(for: name) {
            return CCDisabledReason(nameErr)
        }
        if instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return CCDisabledReason("Add instructions before saving.")
        }
        return nil
    }

    var body: some View {
        CCSheetChrome(
            isNew ? SkillWords.newSkill : (isEditable ? "Tune /\(name)" : "/\(name)"),
            subtitle: machineName,
            onClose: { dismiss() }
        ) {
            ScrollView {
                VStack(alignment: .leading, spacing: CC.space.md) {
                    if let reason = currentDoc?.readOnlyReason {
                        Text(reason)
                            .ccType(CC.type.footnote)
                            .foregroundStyle(CC.color.warning)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if let privileged = currentDoc?.summary.privilegedFields, !privileged.isEmpty {
                        Text("Preserved frontmatter: \(privileged.joined(separator: ", "))")
                            .ccType(CC.type.footnote)
                            .foregroundStyle(CC.color.warning)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if isNew && allowProjectScope {
                        Picker("Scope", selection: $scope) {
                            Text(SkillScope.personal.label).tag(SkillScope.personal)
                            Text(SkillScope.project.label).tag(SkillScope.project)
                        }
                        .pickerStyle(.segmented)
                    }

                    if isNew {
                        fieldSection("Command name") {
                            TextField("e.g. review", text: $name)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .ccType(CC.type.readingMono)
                                .foregroundStyle(CC.text.primary)
                        }
                    }

                    fieldSection("Description") {
                        TextField("What this skill helps with", text: $description)
                            .disabled(!isEditable)
                            .ccType(CC.type.body)
                            .foregroundStyle(CC.text.primary)
                    }

                    fieldSection("Argument hint (optional)") {
                        TextField("e.g. [path or topic]", text: $argumentHint)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .disabled(!isEditable)
                            .ccType(CC.type.readingMono)
                            .foregroundStyle(CC.text.primary)
                    }

                    if isEditable || !instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        fieldSection("Instructions (Markdown)") {
                            if isEditable {
                                TextEditor(text: $instructions)
                                    .font(.system(.footnote, design: .monospaced))
                                    .foregroundStyle(CC.text.primary)
                                    .scrollContentBackground(.hidden)
                                    .frame(minHeight: 160)
                            } else {
                                Text(instructions)
                                    .font(.system(.footnote, design: .monospaced))
                                    .foregroundStyle(CC.text.secondary)
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }

                    if let companions = currentDoc?.companionFiles, !companions.isEmpty {
                        VStack(alignment: .leading, spacing: CC.space.xxs) {
                            CCSectionHeader("Companion files (\(companions.count))")
                            Text(companions.joined(separator: ", "))
                                .ccType(CC.type.monoSmall)
                                .foregroundStyle(CC.text.tertiary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    if let errorMessage {
                        Text(errorMessage)
                            .ccType(CC.type.footnote)
                            .foregroundStyle(CC.color.danger)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if let conflictDoc {
                        CCButton("Load latest from disk", variant: .secondary, size: .md, fullWidth: true) {
                            currentDoc = conflictDoc
                            description = conflictDoc.summary.description
                            argumentHint = conflictDoc.summary.argumentHint ?? ""
                            instructions = conflictDoc.instructions
                            expectedSHA256 = conflictDoc.sha256
                            self.conflictDoc = nil
                            errorMessage = nil
                        }
                    }

                    if isEditable {
                        CCButton(
                            isNew ? SkillWords.create : SkillWords.save,
                            variant: .primary,
                            size: .lg,
                            fullWidth: true,
                            isLoading: saving,
                            disabledReason: disabledSaveReason
                        ) {
                            Task { await submit() }
                        }
                    }

                    if onDelete != nil && isEditable {
                        CCButton(
                            SkillWords.delete,
                            variant: .destructive,
                            size: .md,
                            fullWidth: true,
                            isLoading: saving
                        ) {
                            confirmingDelete = true
                        }
                    }
                }
                .padding(CC.space.md)
            }
        }
        .ccConfirmation(isPresented: $confirmingDelete) {
            CCConfirmation(
                title: SkillWords.deleteTitle(name),
                message: SkillWords.deleteBody(name, companionCount: currentDoc?.companionFiles.count ?? 0),
                answers: [
                    .init(title: SkillWords.cancel, kind: .cancel, id: "skills.delete.cancel"),
                    .init(title: SkillWords.delete, kind: .destructive, id: "skills.delete.confirm") {
                        Task { await performDelete() }
                    },
                ])
        }
    }

    private func fieldSection<Field: View>(_ title: String, @ViewBuilder content: () -> Field) -> some View {
        VStack(alignment: .leading, spacing: CC.space.xs) {
            CCSectionHeader(title)
            content()
                .padding(CC.space.sm)
                .background(
                    CC.color.surfaceRaised,
                    in: RoundedRectangle(cornerRadius: CC.radius.md, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: CC.radius.md, style: .continuous)
                        .strokeBorder(CC.color.border, lineWidth: CC.stroke.hairline)
                }
        }
    }

    private func submit() async {
        saving = true
        defer { saving = false }
        do {
            try await onSave(
                IOSSkillDraft(
                    scope: scope,
                    name: name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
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

private func skillSubtitle(_ skill: SkillSummary) -> String? {
    if !skill.description.isEmpty { return skill.description }
    if let hint = skill.argumentHint, !hint.isEmpty { return hint }
    return nil
}
