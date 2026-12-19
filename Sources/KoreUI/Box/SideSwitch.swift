import Foundation
import HostClient
import KoreCore
import LinkProtocol
import src
import SwiftUI

@MainActor @Observable
final class SideFlips {
    static let shared = SideFlips()
    static let gap: Duration = .seconds(2)
    static let minFree: Int64 = 2_000_000_000

    private(set) var flipping: Set<String> = []
    private(set) var lines: [String: String] = [:]
    @ObservationIgnored private var last: [String: ContinuousClock.Instant] = [:]
    @ObservationIgnored var now: @MainActor () -> ContinuousClock.Instant = { .now }
    @ObservationIgnored var free: @MainActor (String) -> Int64? = { path in
        (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage
    }

    func begin(_ mac: String) -> Bool {
        guard !flipping.contains(mac) else { return false }
        if let at = last[mac], now() - at < Self.gap {
            lines[mac] = "Switched a moment ago · try again"
            return false
        }
        if let free = free(mac), free < Self.minFree {
            lines[mac] = "Only \(ByteCountFormatter.string(fromByteCount: free, countStyle: .file)) free on this Mac · not switched"
            return false
        }
        flipping.insert(mac)
        lines[mac] = nil
        return true
    }

    func end(_ mac: String, line: String? = nil, switched: Bool = false) {
        flipping.remove(mac)
        lines[mac] = line
        if switched { last[mac] = now() }
    }

    func note(_ mac: String, _ line: String?) { lines[mac] = line }

    func hold(_ mac: String) {
        flipping.insert(mac)
        lines[mac] = nil
    }
}

struct SideSwitch: View {
    let name: String
    let onBox: Bool
    let busy: Bool
    let flip: () -> Void

    var body: some View {
        Button(action: flip) {
            HStack(spacing: 0) {
                side(name, on: onBox)
                side("This Mac", on: !onBox)
            }
            .font(Chrome.label)
            .lineLimit(1)
            .background(Theme.surface, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(busy)
        .tip(onBox ? "Continue on the local copy" : "Continue on \(name)")
    }

    private func side(_ label: String, on: Bool) -> some View {
        Text(label)
            .foregroundStyle(on ? Theme.text : Theme.tertiary)
            .padding(.horizontal, Space.sm)
            .background(on ? Theme.surfaceRaised : .clear, in: Capsule())
    }
}

struct TitlebarSideSwitch: View {
    let workspace: Workspace

    var body: some View {
        let flips = SideFlips.shared
        if let copy = workspace.localCopy {
            if copy.cue.action != nil {
                SideSwitch(name: copy.name, onBox: false, busy: copy.resyncing) { copy.resync(workspace) }
                    .storyID(StoryID.Boxes.resync, press: { copy.resync(workspace) })
            }
        } else if let paired = workspace.paired, let mac = LocalCopy.localFolder(workspace.folder.path) {
            SideSwitch(name: NodeNames.name(paired.alias), onBox: false, busy: flips.flipping.contains(mac)) { WindowFlipping.toBox(workspace) }
                .storyID(StoryID.Boxes.toBox, press: { WindowFlipping.toBox(workspace) })
        } else if let box = workspace.box, box.connection.isOnline, box.connection.caps.contains(WindowSide.cap),
            let mac = LocalCopy.continuable(alias: box.alias, box: box.folder)
        {
            SideSwitch(name: NodeNames.name(box.alias), onBox: true, busy: flips.flipping.contains(mac)) { WindowFlipping.toMac(box) }
                .storyID(StoryID.Boxes.toLocal, press: { WindowFlipping.toMac(box) })
                .task(id: mac) { await WindowFlipping.look(box) }
        }
    }
}

struct SideLine: View {
    let mac: String
    let sync: HostSync?

    var body: some View {
        if let line = SideFlips.shared.lines[mac], !line.isEmpty {
            Text(line).font(Chrome.label).foregroundStyle(Theme.tertiary).lineLimit(1).layoutPriority(-1)
        } else if let sync {
            CatchUpCue(sync: sync)
        }
    }
}

struct CatchUpCue: View {
    let sync: HostSync

    var body: some View {
        if sync.held || (sync.catchingUp && sync.carrying) {
            HStack(spacing: Space.xs) {
                Text(sync.held ? "Catch-up paused" : "Catching up with \(NodeNames.name(sync.pair.alias))…").foregroundStyle(Theme.tertiary)
                Button(sync.held ? "Resume" : "Pause") { if sync.held { sync.go() } else { sync.pause() } }
                    .buttonStyle(.plain)
                    .foregroundStyle(Theme.accent)
                    .storyID(StoryID.Boxes.catchUp)
            }
            .font(Chrome.label)
            .lineLimit(1)
        }
    }
}

extension StoryID.Boxes {
    static let catchUp = StoryID(.titlebar, "boxes.catchup")
    package static let toLocal = StoryID(.titlebar, "boxes.switch.local")
}
