import Foundation
import HostClient
import LinkProtocol
import src

/// Where Arsenal's fetches and asks' files come from and land (`ArsenalFetch`): each window's
/// folder as a place, the boxes by name, and their links held for a carry.
extension Workspace {
    /// The window's folder: this Mac's, or a box's as the box names it.
    package var arsenalPlace: FilePlace {
        guard let box else { return .mac(folder.path) }
        return .box(alias: box.alias, path: box.shownFolder)
    }

    /// Whether `place` is this window's folder: this Mac's with its links followed, or a box's as
    /// it names it (its path there, or as the window was opened with).
    package func arsenalIsFolder(_ place: FilePlace) -> Bool {
        switch (place, box) {
        case (.mac(let path), nil):
            return ArsenalFetch.real(path) == ArsenalFetch.real(folder.path)
        case (.box(let alias, let path), let box?):
            return box.alias == alias && [box.shownFolder, box.folder].map(ArsenalFetch.normalized).contains(ArsenalFetch.normalized(path))
        default:
            return false
        }
    }

    /// Whether `place` is this window's folder or inside it: what Window fetches from (the owner,
    /// 2026-12-04).
    package func arsenalHolds(_ place: FilePlace) -> Bool {
        switch (place, box) {
        case (.mac(let path), nil):
            return LinkFiles.inside(ArsenalFetch.real(path), ArsenalFetch.real(folder.path))
        case (.box(let alias, let path), let box?):
            return box.alias == alias && [box.shownFolder, box.folder].map(ArsenalFetch.normalized).contains { LinkFiles.inside(ArsenalFetch.normalized(path), $0) }
        default:
            return false
        }
    }

    /// The asker's inbox, inside its window's folder.
    package var arsenalInbox: FilePlace {
        var place = arsenalPlace
        for part in ArsenalFetch.inbox.split(separator: "/") { place = place.child(String(part)) }
        return place
    }

    /// Every open chat that reads the Always rule `chat` just kept is marked as having it (Edge
    /// Cases FC1-2): driven, then, only by a chat told the same.
    package static func alwaysKept(_ chat: Chat) {
        for other in openWindows().flatMap({ $0.tabs.compactMap { $0.agent == nil ? $0.chat : nil } }) where chat.sharesAlwaysRules(with: other) {
            other.alwaysAllowed = true
        }
    }

    /// An agent's Always rule kept or taken back in `chat`'s folder: it and every open chat there
    /// (this Mac's) turn Kore's hook on or off for it.
    package static func agentRulesChanged(_ chat: Chat) {
        let others = openWindows().flatMap { $0.tabs.compactMap { $0.agent == nil ? $0.chat : nil } }.filter { chat.sharesAlwaysRules(with: $0) }
        for one in [chat] + others { one.agentRulesChanged() }
    }

    /// The folder windows open now, once each, in the order they opened: what the link, Arsenal's
    /// reads and its opens all take as Kore's windows. A closed window's workspace can outlive it,
    /// its NSWindow kept (0.3.10: the phone showed a folder's window twice once it was opened
    /// again); a folder's window has one id, so one workspace per folder goes, the newest.
    package static func openWindows() -> [Workspace] {
        let open = all.allObjects.filter { !$0.isClosed && $0.window != nil }.sorted { $0.openedOrder < $1.openedOrder }
        var newest: [String: Workspace] = [:]
        for workspace in open { newest[workspace.folder.path] = workspace }
        return open.filter { newest[$0.folder.path] === $0 }
    }

    /// Open windows' folders on the device of `place`: this Mac's, or that box's. A box window's
    /// in both of the box's spellings: its path there ("/home/me") and as its window shows it ("~").
    package static func arsenalRoots(on alias: String?) -> [String] {
        var roots: [String] = []
        for window in openWindows() where window.box?.alias == alias {
            let paths = window.box.map { [$0.folder, $0.shownFolder] } ?? [window.folder.path]
            for path in paths where !roots.contains(path) { roots.append(path) }
        }
        return roots
    }

    /// The boxes a window has open, by their shown name and alias (and each lowercased), for
    /// `device:path`.
    package static func arsenalBoxNames() -> [String: String] {
        var names: [String: String] = [:]
        for box in openWindows().compactMap(\.box) {
            for name in [box.alias, NodeNames.name(box.alias)] {
                names[name] = box.alias
                names[name.lowercased()] = box.alias
            }
        }
        return names
    }

    /// A box path given from its home ("~/x") as the box's own ("/home/me/x"), when a window of
    /// that box shows a folder under its home; any other place as it is.
    package static func arsenalAbsolute(_ place: FilePlace) -> FilePlace {
        guard case .box(let alias, let path) = place, path == "~" || path.hasPrefix("~/"), let box = HostConnection.existing(alias) else { return place }
        let mapped = box.absolute(path)
        return mapped.hasPrefix("/") ? .box(alias: alias, path: ArsenalFetch.normalized(mapped)) : place
    }

    /// The boxes a carry reaches, their links held until `release`.
    package static func arsenalBoxes(_ aliases: Set<String>) -> (boxes: [String: CarryBox], release: @MainActor () -> Void) {
        var boxes: [String: CarryBox] = [:]
        var held: [HostConnection] = []
        for alias in aliases {
            let reached = FileCarries.shared.reach(alias)
            reached.connection.retain()
            held.append(reached.connection)
            boxes[alias] = reached.box
        }
        return (boxes, { for connection in held { connection.release() } })
    }
}
