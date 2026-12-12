import AppKit
import HostClient
import KoreCore
import SwiftUI

enum DropAct: Equatable {
    case copy, move
    case refused
}

@MainActor
struct DragSources: Equatable {
    var places: [FilePlace]
    var fromKore: Bool

    static func now() -> DragSources {
        let urls = Self.dragURLs()
        if urls.isEmpty, BoxDrag.active, let alias = BoxDrag.alias {
            return DragSources(places: BoxDrag.paths.map { .box(alias: alias, path: $0) }, fromKore: true)
        }
        return mac(urls.map(\.path), tree: TreeDrag.paths)
    }

    static func mac(_ onBoard: [String], tree rows: [String]) -> DragSources {
        let paths = onBoard.map(realPath), tree = rows.map(realPath)
        let fromKore = !paths.isEmpty && !tree.isEmpty && paths.allSatisfy(tree.contains)
        let all = fromKore && paths.count == 1 ? tree : paths
        return DragSources(places: all.map { .mac($0) }, fromKore: fromKore)
    }

    private static var cached: (count: Int, urls: [URL])?

    private static func dragURLs() -> [URL] {
        let board = NSPasteboard(name: .drag)
        if let cached, cached.count == board.changeCount { return cached.urls }
        let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        cached = (board.changeCount, urls)
        return urls
    }
}

@MainActor
enum DropRules {
    static func target(row: String?, isFolder: Bool, root: String) -> String {
        guard let row else { return root }
        return isFolder ? row : (row as NSString).deletingLastPathComponent
    }

    static func act(_ sources: DragSources, into folder: FilePlace, flags: NSEvent.ModifierFlags, reachable: Bool = true, writable: Bool = true)
        -> DropAct
    {
        guard reachable, writable else { return .refused }
        if sources.places.contains(where: { folder.within($0) }) { return .refused }
        let sameDevice = !sources.places.isEmpty && sources.places.allSatisfy { $0.sameDevice(folder) }
        let move = sources.fromKore && sameDevice ? !flags.contains(.option) : flags.contains(.command)
        if move, sameDevice, sources.places.allSatisfy({ $0.parent == folder }) { return .refused }
        return move ? .move : .copy
    }

    // SwiftUI drags offer AppKit only a copy; proposing a move makes AppKit refuse the drop.
    static func proposal(_ act: DropAct) -> DropOperation { act == .refused ? .forbidden : .copy }

    static func badge(_ act: DropAct, sources: DragSources, into folder: FilePlace, shown: String) -> String {
        guard act != .refused else { return "Can't drop here" }
        let across = sources.places.contains { !$0.sameDevice(folder) }
        return (act == .move ? "Move to " : "Copy to ") + (across ? folder.device + ": " : "") + shown + "/"
    }
}

@MainActor @Observable
final class TreeDropping {
    struct Badge: Equatable {
        var row: String?
        var point: CGPoint
        var text: String
        var refused: Bool
    }

    private(set) var target: String?
    private(set) var badge: Badge?
    @ObservationIgnored var springDelay: Duration = .milliseconds(600)
    @ObservationIgnored var leaveDelay: Duration = .milliseconds(250)
    @ObservationIgnored private(set) var sprung: [String] = []
    @ObservationIgnored private var holding: String?
    @ObservationIgnored private var spring: Task<Void, Never>?
    @ObservationIgnored private var leaving: Task<Void, Never>?
    @ObservationIgnored private var nudged = Date.distantPast
    @ObservationIgnored var isOpen: (String) -> Bool = { _ in true }
    @ObservationIgnored var expand: (String) -> Void = { _ in }
    @ObservationIgnored var collapse: (String) -> Void = { _ in }
    @ObservationIgnored var nudge: ((String) -> Void)?

    func over(row: String?, isFolder: Bool, folder: String, point: CGPoint, act: DropAct, text: String) {
        leaving?.cancel()
        leaving = nil
        let next = Badge(row: row, point: point, text: text, refused: act == .refused)
        if badge != next { badge = next }
        let aimed = act == .refused ? nil : folder
        if target != aimed { target = aimed }
        let closed = row != nil && isFolder && act != .refused && !isOpen(folder) ? folder : nil
        if closed != holding {
            holding = closed
            spring?.cancel()
            spring = closed.map { folder in
                Task { [weak self] in
                    guard let delay = self?.springDelay else { return }
                    try? await Task.sleep(for: delay)
                    guard !Task.isCancelled, let self, self.holding == folder, !self.isOpen(folder) else { return }
                    self.expand(folder)
                    self.sprung.append(folder)
                }
            }
        }
        if let row, let nudge, Date().timeIntervalSince(nudged) > 0.12 {
            nudged = Date()
            nudge(row)
        }
    }

    func out(row: String?) {
        guard badge?.row == row else { return }
        leaving?.cancel()
        leaving = Task { [weak self] in
            guard let delay = self?.leaveDelay else { return }
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.ended(droppedInto: nil)
        }
    }

    func ended(droppedInto folder: String?) {
        leaving?.cancel()
        spring?.cancel()
        holding = nil
        for opened in Self.toClose(sprung, droppedInto: folder).reversed() { collapse(opened) }
        sprung = []
        if target != nil { target = nil }
        if badge != nil { badge = nil }
    }

    static func toClose(_ sprung: [String], droppedInto folder: String?) -> [String] {
        guard let folder else { return sprung }
        return sprung.filter { folder != $0 && !folder.hasPrefix($0 + "/") }
    }
}

struct DropBadge: View {
    let badge: TreeDropping.Badge

    var body: some View {
        Text(badge.text)
            .font(Chrome.caption)
            .foregroundStyle(badge.refused ? Theme.tertiary : Theme.text)
            .lineLimit(1)
            .padding(.horizontal, Space.sm)
            .padding(.vertical, Space.xxs)
            .background(Theme.surface, in: Capsule())
            .overlay(Capsule().strokeBorder(Theme.Tree.guide, lineWidth: Stroke.hairline))
            .fixedSize()
            .offset(x: badge.point.x + 14, y: badge.point.y + 12)
            .allowsHitTesting(false)
            .transition(.opacity)
    }
}

struct CarryBar: View {
    let fraction: Double

    var body: some View {
        GeometryReader { geometry in
            Capsule().fill(Theme.accent.opacity(0.6))
                .frame(width: max(geometry.size.width * fraction, 4), height: 2)
                .animation(Motion.fade, value: fraction)
        }
        .frame(height: 2)
        .allowsHitTesting(false)
    }
}
