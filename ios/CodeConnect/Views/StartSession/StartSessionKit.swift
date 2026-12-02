import CodeConnectKit
import SwiftUI

// What the New session steps are built from: a recent folder's row, the
// search field, the first-message pill and the title of the screen a start
// lands on. What a start knows about its computer, and the rules the steps
// follow, are Kit's (`StartContext`).

// MARK: - Project row

/// A project: its name, its folder cut from the front, and its branch, age
/// and last agent, with a caret, since a tap moves on.
struct StartProjectRow: View {
    let project: StartProject

    var body: some View {
        HStack(alignment: .center, spacing: CC.space.sm) {
            VStack(alignment: .leading, spacing: CC.space.xxs) {
                // Two lines at most, then a cut in its middle that keeps the end.
                Text(project.name)
                    .ccType(CC.type.rowTitle)
                    .foregroundStyle(CC.text.primary)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .fixedSize(horizontal: false, vertical: true)
                // One line at every size: the name above already says the
                // tail, and wrapped at AX5 the path made a row half a screen.
                Text(verbatim: project.shownPath)
                    .ccType(CC.type.monoSmall)
                    .foregroundStyle(CC.text.tertiary)
                    .lineLimit(1)
                    .truncationMode(.head)
                // One line: a long branch gives way in its middle, and when
                // and by which agent it was last used stays whole.
                HStack(alignment: .firstTextBaseline, spacing: 0) {
                    if let branch = project.gitBranch {
                        Text(verbatim: branch).truncationMode(.middle)
                        Text(verbatim: " · ").fixedSize()
                    }
                    Text(startProjectLastUsed(project)).fixedSize()
                }
                .lineLimit(1)
                .ccType(CC.type.footnote)
                .foregroundStyle(CC.text.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            CCIcon("caret-right", size: 16).foregroundStyle(CC.text.tertiary)
        }
        .padding(.horizontal, CC.space.md)
        .padding(.vertical, CC.space.sm)
        .frame(minHeight: CC.size.rowMin)
        .contentShape(Rectangle())
    }
}

/// A whole row as one target, lightening one step under a finger.
struct StartRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(configuration.isPressed ? CC.color.surfaceRaised : Color.clear)
    }
}

// MARK: - Search

/// A field that narrows a project list by name or folder.
struct StartSearchField: View {
    @Binding var text: String
    let placeholder: String

    var body: some View {
        HStack(spacing: CC.space.xs) {
            CCIcon("magnifying-glass", size: 18)
                .foregroundStyle(CC.text.tertiary)
            field
                .ccType(CC.type.body)
                .foregroundStyle(CC.text.primary)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
        }
        .padding(.horizontal, CC.space.sm)
        .frame(minHeight: CC.size.controlMd)
        .ccSurface(fill: CC.color.surfaceRaised, radius: CC.radius.lg, border: CC.color.border)
    }

    private var field: some View {
        TextField("", text: $text, prompt: Text(placeholder).foregroundStyle(CC.text.placeholder))
            .accessibilityIdentifier("start-search")
    }
}

// MARK: - Bar title

/// The session screen's bar title, for a session that does not exist yet:
/// the project over its folder, set as the session's own bar sets them, so
/// nothing moves when the session takes over.
struct StartBarTitle: View {
    let start: SessionStart

    private var project: StartProject { start.project }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(verbatim: project.name)
                .ccType(CC.type.headline)
                .foregroundStyle(CC.text.primary)
                .lineLimit(1)
                .truncationMode(.middle)
            Text(verbatim: start.folder ?? "\(project.path) · new worktree")
                .ccType(CC.type.monoSmall)
                .foregroundStyle(CC.text.tertiary)
                .lineLimit(1)
                .truncationMode(.head)
        }
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    }
}
