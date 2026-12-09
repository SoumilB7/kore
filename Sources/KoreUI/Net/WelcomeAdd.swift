import AppKit
import HostClient
import SwiftUI

struct WelcomeAddList: View {
    let useSSH: @MainActor () -> Void
    let newBox: @MainActor () -> Void
    let ready: @MainActor (String) -> Void

    var body: some View {
        BoxAddChoicesList(net: Devices.shared.picture().net, useSSH: useSSH, newBox: newBox, ready: ready) { NetPopupHost.shared.close() }
            .padding(.vertical, Space.xs + 1)
            .frame(width: Size.Net.listWidth, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .panel(.panel)
            .cornerMarks(Theme.cornerOption)
            .shadow(color: Elevation.floating.color, radius: Elevation.floating.radius, y: Elevation.floating.y)  // lint:allow the one shadow (Elevation.floating)
            .storyID(StoryID.Net.welcomeAdd)
    }
}

@MainActor
enum WelcomeClaim {
    static func ask(_ peer: ClaimPeer, ready: @escaping @MainActor (String) -> Void) async -> String? {
        guard let claims = Devices.shared.claims else { return "Turn KoreNet on first" }
        switch await claims.claim(peer) {
        case .failure(let refusal): return refusal.line
        case .success(let info):
            DeviceCardPanel.show(info) { allow, code in
                guard allow else { return }
                Task { @MainActor in
                    switch await claims.allow(peer, code: code) {
                    case .failure(let refusal):
                        Devices.shared.claimNote = "\(peer.name): \(refusal.line)"
                        Devices.shared.changed()
                    case .success(let key):
                        Devices.shared.claimNote = nil
                        Devices.shared.changed()
                        ready(key)
                        BoxOwnFollow.shared.follow(
                            key, name: NodeNames.name(key), own: NodeDirectory.shared.entry(forKey: key)?.own, open: Devices.shared.openURL)
                    }
                }
            }
            return nil
        }
    }
}

struct NewBoxPopup: View {
    let ready: @MainActor (String) -> Void

    var body: some View {
        let picture = Devices.shared.picture()
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Space.md) {
                Text("New box").font(Theme.Net.line).fontWeight(.medium).foregroundStyle(Theme.text)
                if let until = picture.addUntil { Countdown(until: until) }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Space.xl)
            .padding(.vertical, Space.xs)
            .frame(minHeight: Size.Net.header)
            NewBoxBody(ready: ready) { NetPopupHost.shared.close() }
        }
        .padding(.vertical, Space.xs + 1)
        .frame(width: Size.Net.sheetWidth - Space.md, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .panel(.panel)
        .cornerMarks(Theme.cornerOption)
        .shadow(color: Elevation.floating.color, radius: Elevation.floating.radius, y: Elevation.floating.y)  // lint:allow the one shadow (Elevation.floating)
        .storyID(StoryID.Net.newBoxPopup)
    }
}
