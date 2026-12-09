import SwiftUI

struct ChatPasteLineView: View {
    let workspace: Workspace

    var body: some View {
        VStack(spacing: Space.sm) {
            if let line = workspace.chatPaste {
                HStack(spacing: Space.sm) {
                    Circle().fill(Theme.accent).frame(width: Size.statusPoint, height: Size.statusPoint)
                    Text(line.text).font(Chrome.label).foregroundStyle(Theme.secondary).lineLimit(1).truncationMode(.middle)
                    if let ask = line.ask {
                        Button("Cancel") { workspace.chatPaste = nil }.smallButton()
                            .storyID(StoryID.History.paste.part(.cancel))
                        Button(ask) { line.go() }.smallButton(prominent: true)
                            .storyID(StoryID.History.paste.part(.use))
                    }
                }
                .padding(.horizontal, Space.lg)
                .padding(.vertical, Space.sm)
                .panel(.panel)
                .transition(.opacity)
                .accessibilityElement(children: .combine)
                .storyID(StoryID.History.pasteLine)
            }
            if !explorerShowsBar, !TransferProgress.shared.shown(under: nil, window: workspace.transferKey).isEmpty {
                TransferBar(root: nil, window: workspace.transferKey)
                    .frame(width: 360)
                    .panel(.panel)
                    .transition(.opacity)
            }
        }
        .padding(.top, Space.md)
        .animation(Motion.fade, value: workspace.chatPaste?.id)
    }

    private var explorerShowsBar: Bool { workspace.explorerOpen && workspace.sidebar != .search }
}

extension StoryID.History {
    package static let paste = StoryID(.history, "paste")
}
