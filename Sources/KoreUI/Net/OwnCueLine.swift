import HostClient
import SwiftUI

struct OwnCueLine: View {
    let box: String?
    let story: StoryID
    @StateObject private var hovered = Local(false)

    private var cue: OwnCue? {
        if let box { return Devices.shared.boxCue(box) }
        return Devices.shared.macCue()
    }

    var body: some View {
        if let cue {
            HStack(spacing: Space.xs) {
                Text(cue.line).foregroundStyle(Theme.tertiary).lineLimit(1).truncationMode(.tail)
                if let action = cue.action {
                    Text("·").foregroundStyle(Theme.tertiary)
                    Button(action.title) { act(cue) }
                        .buttonStyle(.plain)
                        .foregroundStyle(hovered.value ? Theme.text : Theme.accent)
                        .onHover { hovered.value = $0 }
                        .fixedSize()
                        .storyID(story.part(.use), press: { act(cue) })
                }
            }
            .font(Chrome.label)
            .storyID(story)
        }
    }

    private func act(_ cue: OwnCue) { Devices.shared.cueAction(cue, box: box) }
}

extension StoryID.Net {
    package static func welcomeCue(_ box: String?) -> StoryID { StoryID(.welcome, "net.cue", key: box ?? "this-mac") }
    package static func titleCue(_ box: String?) -> StoryID { StoryID(.titlebar, "net.cue", key: box ?? "this-mac") }
}
