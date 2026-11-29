import SwiftUI
import src

/// After a rollback past the turn that opened them: the chats this one opened then that still
/// work, in one quiet line over the composer (the owner via Kore-main, 2026-11-30). Stop them
/// stops each, as kore_stop does; Keep leaves them going, no longer reporting back.
struct RollbackOrphansLine: View {
    let chat: Chat
    let line: String

    var body: some View {
        HStack(spacing: Space.sm) {
            Image(systemName: "arrow.uturn.backward")
            Text(line)
            Text("·")
            QuietAction(title: "Stop them", id: StoryID.Composer.rollbackStop) { chat.stopRollbackOrphans() }
            Text("·")
            QuietAction(title: "Keep", id: StoryID.Composer.rollbackKeep) { chat.keepRollbackOrphans() }
        }
        .font(Chrome.label)
        .foregroundStyle(Theme.tertiary)
        .padding(.horizontal, Space.sm)
        .frame(height: Size.importLine)
        .frame(maxWidth: .infinity, alignment: .leading)
        .transition(.opacity)
    }
}

/// One of the line's words as a button: brighter on hover.
private struct QuietAction: View {
    let title: String
    let id: StoryID
    let action: () -> Void
    @StateObject private var hovered = Local(false)

    var body: some View {
        Button(action: action) {
            Text(title)
                .foregroundStyle(hovered.value ? Theme.text : Theme.secondary)
                .padding(.horizontal, Space.xs)
                .background(hovered.value ? Theme.toolHover : .clear, in: RoundedRectangle(cornerRadius: Radius.chip))
                .contentShape(RoundedRectangle(cornerRadius: Radius.chip))
        }
        .buttonStyle(.plain)
        .onHover { hovered.value = $0 }
        .storyID(id) { action() }
    }
}

extension StoryID.Composer {
    /// After a rollback: Stop them, for the chats it opened in the cut turns that still work.
    package static let rollbackStop = StoryID(.composer, "rollback.stop")
    /// After a rollback: Keep them going, unlinked.
    package static let rollbackKeep = StoryID(.composer, "rollback.keep")
}
