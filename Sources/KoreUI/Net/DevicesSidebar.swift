import SwiftUI

struct DevicesSidebar: View {
    let holdKey: String
    let floating: Bool

    var body: some View {
        DevicesPopup(pane: true, holdKey: holdKey)
            .background(floating ? Theme.surface : Theme.background)
    }

    static func key(_ workspace: Workspace) -> String { "devices:\(ObjectIdentifier(workspace))" }

    private static var shown: [String: Int] = [:]

    static func hold(_ key: String, by change: Int) {
        let count = max(0, (shown[key] ?? 0) + change)
        shown[key] = count == 0 ? nil : count
        Devices.shared.net?.hold(key, count > 0)
    }
}

struct DevicesSash: View {
    @Binding var width: CGFloat
    let dragging: (Bool) -> Void

    var body: some View {
        PaneSash(width: $width, range: Layout.Devices.minWidth...Layout.Devices.maxWidth, dragging: dragging) {
            width = Layout.Devices.width
        }
        .storyID(StoryID.Net.sash)
    }
}

extension StoryID.Net {
    package static let panel = StoryID(.titlebar, "net.panel")
    package static let sash = StoryID(.titlebar, "net.sash")
}
