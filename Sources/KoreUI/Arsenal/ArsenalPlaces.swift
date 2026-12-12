import Foundation
import HostClient
import LinkProtocol
import src

extension Workspace {
    package var arsenalPlace: FilePlace {
        guard let box else { return .mac(folder.path) }
        return .box(alias: box.alias, path: box.shownFolder)
    }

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

    package var arsenalInbox: FilePlace {
        var place = arsenalPlace
        for part in ArsenalFetch.inbox.split(separator: "/") { place = place.child(String(part)) }
        return place
    }

    package static func alwaysKept(_ chat: Chat) {
        for other in openWindows().flatMap({ $0.tabs.compactMap { $0.agent == nil ? $0.chat : nil } }) where chat.sharesAlwaysRules(with: other) {
            other.alwaysAllowed = true
        }
    }

    package static func agentRulesChanged(_ chat: Chat) {
        let others = openWindows().flatMap { $0.tabs.compactMap { $0.agent == nil ? $0.chat : nil } }.filter { chat.sharesAlwaysRules(with: $0) }
        for one in [chat] + others { one.agentRulesChanged() }
    }

    package static func openWindows() -> [Workspace] {
        let open = all.allObjects.filter { !$0.isClosed && $0.window != nil }.sorted { $0.openedOrder < $1.openedOrder }
        var newest: [String: Workspace] = [:]
        for workspace in open { newest[workspace.folder.path] = workspace }
        return open.filter { newest[$0.folder.path] === $0 }
    }

    package static func arsenalRoots(on alias: String?) -> [String] {
        var roots: [String] = []
        for window in openWindows() where window.box?.alias == alias {
            let paths = window.box.map { [$0.folder, $0.shownFolder] } ?? [window.folder.path]
            for path in paths where !roots.contains(path) { roots.append(path) }
        }
        return roots
    }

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

    package static func arsenalAbsolute(_ place: FilePlace) -> FilePlace {
        guard case .box(let alias, let path) = place, path == "~" || path.hasPrefix("~/"), let box = HostConnection.existing(alias) else { return place }
        let mapped = box.absolute(path)
        return mapped.hasPrefix("/") ? .box(alias: alias, path: ArsenalFetch.normalized(mapped)) : place
    }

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
