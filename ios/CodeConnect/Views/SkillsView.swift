import CodeConnectKit
import SwiftUI

/// Settings › Agents › Skills: discovered skills grouped by connected computer (mirroring `FoldersView`),
/// sharing the same editor sheet as `/skill` in `SessionDetailView`.
struct SkillsView: View {
    @Environment(Machines.self) private var machines

    @State private var catalogs: [String: SkillCatalog] = [:]
    @State private var editorTarget: IOSSkillEditorTarget?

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
                        if let machineID = machine.machineID {
                            let computerName = machine.machineName ?? "This computer"
                            SkillsMachineSection(
                                model: machine,
                                catalog: catalogs[machineID],
                                onCatalogLoaded: { catalogs[machineID] = $0 },
                                onNew: {
                                    editorTarget = IOSSkillEditorTarget(
                                        machineID: machineID,
                                        machineName: computerName,
                                        document: nil,
                                        initialScope: .personal)
                                },
                                onEdit: { doc in
                                    editorTarget = IOSSkillEditorTarget(
                                        machineID: machineID,
                                        machineName: computerName,
                                        document: doc,
                                        initialScope: doc.summary.scope)
                                })
                        }
                    }
                }
            }
            .padding(.vertical, CC.space.md)
        }
        .background(CC.color.bg)
        .ccNavigationChrome()
        .ccNavigationTitle(SkillWords.paneTitle)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $editorTarget) { target in
            IOSSkillEditorSheet(
                machineName: target.machineName,
                document: target.document,
                initialScope: target.initialScope,
                allowProjectScope: false,
                onSave: { draft in
                    guard let model = machines.model(for: target.machineID) else {
                        throw SkillRefusal(code: "disconnected", message: "Computer is not connected.")
                    }
                    let refreshed = try await model.connection.saveSkill(
                        id: target.document?.summary.id,
                        scope: draft.scope,
                        name: draft.name,
                        description: draft.description,
                        argumentHint: draft.argumentHint.isEmpty ? nil : draft.argumentHint,
                        instructions: draft.instructions,
                        expectedSHA256: draft.expectedSHA256)
                    catalogs[target.machineID] = refreshed
                    model.storeSkillCatalog(refreshed, for: nil, scope: draft.scope)
                },
                onDelete: target.document.flatMap { doc in
                    doc.summary.editable ? { sha in
                        guard let model = machines.model(for: target.machineID) else {
                            throw SkillRefusal(code: "disconnected", message: "Computer is not connected.")
                        }
                        let refreshed = try await model.connection.deleteSkill(
                            id: doc.summary.id,
                            expectedSHA256: sha)
                        catalogs[target.machineID] = refreshed
                        model.storeSkillCatalog(refreshed, for: nil, scope: doc.summary.scope)
                    } : nil
                })
            .ccConfirmationHost()
            .ccTallSheet()
        }
    }
}

private struct IOSSkillEditorTarget: Identifiable {
    let id = UUID()
    let machineID: String
    let machineName: String
    let document: SkillDocument?
    let initialScope: SkillScope
}

private struct SkillsMachineSection: View {
    let model: AppModel
    let catalog: SkillCatalog?
    let onCatalogLoaded: (SkillCatalog) -> Void
    let onNew: () -> Void
    let onEdit: (SkillDocument) -> Void

    @State private var failed = false
    @State private var busy = false
    @State private var errorMessage: String?

    private var computerName: String {
        model.machineName ?? "This computer"
    }

    private var readingComputerName: String {
        model.machineName ?? "this computer"
    }

    private var taskKey: String {
        "\(model.machineID ?? "")-\(model.connection.phase.isConnected)-\(model.connection.capabilities?.skills == true)-\(model.connection.generation)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: CC.rhythm.textSurface) {
            CCSectionHeader(
                computerName,
                actionTitle: catalog != nil ? SkillWords.newSkill : nil,
                action: catalog != nil ? onNew : nil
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
                                disabledReason: busy ? CCDisabledReason("Loading skill…") : nil,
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
                            .accessibilityIdentifier("skills.row.\(skill.name)")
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
                    VStack(alignment: .leading, spacing: CC.space.sm) {
                        Text(SkillWords.unreachable(readingComputerName))
                            .ccType(CC.type.footnote)
                            .foregroundStyle(CC.text.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        CCButton("Retry", variant: .secondary, size: .sm) {
                            Task { await reload() }
                        }
                        .accessibilityIdentifier("skills.retry")
                    }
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
                    .accessibilityIdentifier("skills.error")
            }
        }
        .task(id: taskKey) { await reload() }
    }

    private func reload() async {
        do {
            let loaded = try await model.connection.listSkills()
            onCatalogLoaded(loaded)
            model.cacheSkillCatalog(loaded, for: nil)
            failed = false
            errorMessage = nil
        } catch {
            if catalog == nil { failed = true }
        }
    }

    private func openDetail(_ skill: SkillSummary) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let doc = try await model.connection.getSkill(id: skill.id)
            errorMessage = nil
            onEdit(doc)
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

    private var newSkillDisabled: Bool {
        (loading && catalog == nil) || busy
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
                        .foregroundStyle(newSkillDisabled ? CC.text.tertiary : CC.text.primary)
                        .ccSheetButton()
                }
                .ccSheetButtonSizing()
                .disabled(newSkillDisabled)
                .accessibilityLabel(SkillWords.newSkill)
                .accessibilityIdentifier("skills.sheet.new")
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
                        .padding(.vertical, CC.space.sm)
                        .background(
                            CC.color.surfaceRaised,
                            in: RoundedRectangle(cornerRadius: CC.radius.md, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: CC.radius.md, style: .continuous)
                                .strokeBorder(CC.color.border, lineWidth: CC.stroke.hairline)
                        }
                        .accessibilityIdentifier("skills.sheet.filter")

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
                        VStack(alignment: .leading, spacing: CC.space.sm) {
                            Text(errorMessage)
                                .ccType(CC.type.footnote)
                                .foregroundStyle(CC.color.danger)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("skills.sheet.error")
                            if filtered.isEmpty && !loading {
                                CCButton("Retry", variant: .secondary, size: .sm) {
                                    Task { await refresh() }
                                }
                                .accessibilityIdentifier("skills.sheet.retry")
                            }
                        }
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
                                                    Text(verbatim: "/\(skill.name)")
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
                                        .accessibilityIdentifier("skills.sheet.use.\(skill.name)")

                                        CCButton(
                                            skill.editable ? "Tune" : "View",
                                            variant: .ghost,
                                            size: .sm,
                                            disabledReason: busy ? CCDisabledReason("Loading skill…") : nil
                                        ) {
                                            Task { await loadDetail(skill) }
                                        }
                                        .accessibilityIdentifier("skills.sheet.edit.\(skill.name)")
                                    }
                                    .padding(.horizontal, CC.space.md)
                                    .padding(.vertical, CC.space.sm)
                                    if index < filtered.count - 1 {
                                        CCHairline()
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(CC.space.md)
            }
            .scrollDismissesKeyboard(.interactively)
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
                    model.storeSkillCatalog(refreshed, for: sessionKey, scope: draft.scope)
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

private struct IOSEditableSkillBox: Identifiable {
    let document: SkillDocument
    var id: String { document.summary.id }
}

private struct IOSSkillDraft: Sendable {
    var scope: SkillScope
    var name: String
    var description: String
    var argumentHint: String
    var instructions: String
    var expectedSHA256: String?
}

private enum IOSSkillEditorConfirmation {
    case delete
    case discard
    case reload
}

private struct IOSSkillEditorSheet: View {
    let machineName: String
    let allowProjectScope: Bool
    let onSave: @MainActor (IOSSkillDraft) async throws -> Void
    let onDelete: (@MainActor (String) async throws -> Void)?

    @Environment(\.dismiss) private var dismiss

    @State private var currentDoc: SkillDocument?
    @State private var scope: SkillScope
    @State private var name: String
    @State private var description: String
    @State private var argumentHint: String
    @State private var instructions: String
    @State private var expectedSHA256: String?
    @State private var saving = false
    @State private var deleting = false
    @State private var errorMessage: String?
    @State private var conflictDoc: SkillDocument?
    @State private var activeConfirmation: IOSSkillEditorConfirmation?

    private var isNew: Bool { currentDoc == nil }
    private var isEditable: Bool { currentDoc?.summary.editable ?? true }
    private var inFlight: Bool { saving || deleting }

    private var isDirty: Bool {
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
        onSave: @escaping @MainActor (IOSSkillDraft) async throws -> Void,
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

    private var disabledSaveReason: CCDisabledReason? {
        if deleting { return CCDisabledReason("Deleting skill…") }
        if !isEditable { return CCDisabledReason("This skill is read-only.") }
        if isNew, let nameErr = SkillSlug.validationError(for: name) {
            return CCDisabledReason(nameErr)
        }
        if let limitError {
            return CCDisabledReason(limitError)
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
            onClose: { requestDismiss() }
        ) {
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: CC.space.md) {
                        if let reason = currentDoc?.readOnlyReason {
                            Text(reason)
                                .ccType(CC.type.footnote)
                                .foregroundStyle(CC.color.warning)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        if let privileged = currentDoc?.summary.privilegedFields, !privileged.isEmpty {
                            Text("Privileged frontmatter: \(privileged.joined(separator: ", "))")
                                .ccType(CC.type.footnote)
                                .foregroundStyle(CC.color.warning)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        if isNew && allowProjectScope {
                            VStack(alignment: .leading, spacing: CC.space.xs) {
                                CCSectionHeader("Scope")
                                scopeSegmentedRow
                            }
                        }

                        if isNew {
                            VStack(alignment: .leading, spacing: CC.space.xs) {
                                fieldSection("Command name") {
                                    TextField("e.g. review", text: $name)
                                        .textInputAutocapitalization(.never)
                                        .autocorrectionDisabled()
                                        .ccType(CC.type.readingMono)
                                        .foregroundStyle(CC.text.primary)
                                        .accessibilityIdentifier("skills.editor.name")
                                }
                                if let nameError {
                                    Text(nameError)
                                        .ccType(CC.type.footnote)
                                        .foregroundStyle(CC.color.danger)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }

                        fieldSection("Description") {
                            TextField(isEditable ? "What this skill helps with" : "", text: $description)
                                .disabled(!isEditable)
                                .ccType(CC.type.body)
                                .foregroundStyle(CC.text.primary)
                                .accessibilityIdentifier("skills.editor.description")
                        }

                        fieldSection("Argument hint (optional)") {
                            TextField(isEditable ? "e.g. [path or topic]" : "", text: $argumentHint)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .disabled(!isEditable)
                                .ccType(CC.type.readingMono)
                                .foregroundStyle(CC.text.primary)
                                .accessibilityIdentifier("skills.editor.hint")
                        }

                        if isEditable || !instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            fieldSection("Instructions (Markdown)") {
                                if isEditable {
                                    TextEditor(text: $instructions)
                                        .ccType(CC.type.readingMono)
                                        .foregroundStyle(CC.text.primary)
                                        .scrollContentBackground(.hidden)
                                        .frame(minHeight: 160)
                                        .accessibilityIdentifier("skills.editor.instructions")
                                } else {
                                    Text(verbatim: instructions)
                                        .ccType(CC.type.readingMono)
                                        .foregroundStyle(CC.text.secondary)
                                        .textSelection(.enabled)
                                        .fixedSize(horizontal: false, vertical: true)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .accessibilityIdentifier("skills.editor.instructions")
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
                    }
                    .padding(CC.space.md)
                }
                .scrollDismissesKeyboard(.interactively)

                if hasFooter {
                    VStack(alignment: .leading, spacing: CC.space.sm) {
                        if let displayedError = limitError ?? errorMessage {
                            Text(displayedError)
                                .ccType(CC.type.footnote)
                                .foregroundStyle(CC.color.danger)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("skills.editor.error")
                        }

                        if conflictDoc != nil {
                            CCButton("Load latest from disk", variant: .secondary, size: .md, fullWidth: true) {
                                if isDirty {
                                    activeConfirmation = .reload
                                } else {
                                    applyConflictReload()
                                }
                            }
                            .accessibilityIdentifier("skills.editor.reload")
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
                            .accessibilityIdentifier("skills.editor.save")
                        }

                        if onDelete != nil && isEditable {
                            CCButton(
                                SkillWords.delete,
                                variant: .destructive,
                                size: .md,
                                fullWidth: true,
                                isLoading: deleting,
                                disabledReason: saving ? CCDisabledReason("Saving skill…") : nil
                            ) {
                                activeConfirmation = .delete
                            }
                            .accessibilityIdentifier("skills.editor.delete")
                        }
                    }
                    .padding(CC.space.md)
                    .overlay(alignment: .top) { CCHairline() }
                    .background(CC.color.bg)
                }
            }
        }
        .interactiveDismissDisabled(isDirty || inFlight)
        .ccConfirmation($activeConfirmation) { kind in
            switch kind {
            case .delete:
                CCConfirmation(
                    title: SkillWords.deleteTitle(name),
                    message: SkillWords.deleteBody(name, companionCount: currentDoc?.companionFiles.count ?? 0),
                    answers: [
                        .init(title: SkillWords.cancel, kind: .cancel, id: "skills.delete.cancel"),
                        .init(title: SkillWords.delete, kind: .destructive, id: "skills.delete.confirm") {
                            Task { await performDelete() }
                        },
                    ])
            case .discard:
                CCConfirmation(
                    title: "Discard unsaved changes?",
                    message: "Your edits to this skill haven’t been saved yet.",
                    answers: [
                        .init(title: "Keep editing", kind: .cancel, id: "skills.discard.cancel"),
                        .init(title: "Discard", kind: .destructive, id: "skills.discard.confirm") {
                            dismiss()
                        },
                    ])
            case .reload:
                CCConfirmation(
                    title: "Replace edits with latest version?",
                    message: "Loading the version from disk will overwrite your unsaved changes.",
                    answers: [
                        .init(title: SkillWords.cancel, kind: .cancel, id: "skills.reload.cancel"),
                        .init(title: "Load latest", kind: .destructive, id: "skills.reload.confirm") {
                            applyConflictReload()
                        },
                    ])
            }
        }
    }

    private var hasFooter: Bool {
        isEditable || limitError != nil || errorMessage != nil || conflictDoc != nil
    }

    private var scopeSegmentedRow: some View {
        HStack(spacing: 0) {
            ForEach([SkillScope.personal, SkillScope.project], id: \.rawValue) { option in
                let isSelected = scope == option
                Button {
                    scope = option
                } label: {
                    Text(option.label)
                        .ccType(CC.type.footnote.weight(.medium))
                        .lineLimit(1).minimumScaleFactor(0.8)
                        .foregroundStyle(isSelected ? CC.text.primary : CC.text.tertiary)
                        .frame(maxWidth: .infinity, minHeight: CC.size.hitTarget)
                        .background(
                            isSelected ? Color.white.opacity(0.1) : .clear,
                            in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(inFlight)
                .accessibilityAddTraits(isSelected ? [.isSelected] : [])
                .accessibilityIdentifier("skills.editor.scope.\(option.rawValue)")
            }
        }
        .padding(2)
        .background(CC.color.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.white.opacity(0.08)))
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

    private func requestDismiss() {
        guard !inFlight else { return }
        if isDirty {
            activeConfirmation = .discard
        } else {
            dismiss()
        }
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
                IOSSkillDraft(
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
        deleting = true
        conflictDoc = nil
        defer { deleting = false }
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
