import SwiftUI
import src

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
    package static let rollbackStop = StoryID(.composer, "rollback.stop")
    static let rollbackKeep = StoryID(.composer, "rollback.keep")
}
