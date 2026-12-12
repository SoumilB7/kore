import src
import SwiftUI

struct CommandsButton: View {
    let chat: Chat
    let height: CGFloat
    @StateObject private var hovered = Local(false)

    var body: some View {
        let summary = chat.commands.summary
        if summary.running > 0 {
            Button(action: open) {
                CommandCue(count: summary.running, dot: false)
                    .padding(.horizontal, Space.md)
                    .frame(height: height)
                    .hoverFill(hovered.value, Theme.tabHover, radius: Radius.control)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovered.value = $0 }
            .tip(summary.running == 1 ? "1 command in background" : "\(summary.running) commands in background")
            .accessibilityLabel(Text("Background commands"))
            .accessibilityValue(Text("\(summary.running)"))
            .storyID(StoryID.Titlebar.commands, press: open)
        }
    }

    private func open() {
        let summary = chat.commands.summary
        let map = chat.agentMap
        if summary.outlived > 0 {
            map.show(.outlived)
        } else if summary.live(.main) > 0 {
            map.show(.chat)
        } else if let id = summary.live.keys.lazy.compactMap({ if case .sub(let id) = $0 { id } else { nil } }).first {
            map.select(id)
        }
        map.open()
    }
}
