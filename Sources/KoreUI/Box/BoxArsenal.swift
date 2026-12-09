import AppKit
import HostClient
import src

extension Chat {
    package var boxPlace: (connection: HostConnection, chatId: String?)? {
        (services as? BoxChatServices).map { ($0.connection, $0.chatId) }
    }

    package var device: HostConnection? { boxPlace?.connection }
}

extension Workspace {
    package func macWindow(folder: String? = nil) -> Result<Workspace, MacWindowRefusal> {
        let open = Workspace.openWindows().filter { $0.box == nil }
        if let folder = folder?.trimmingCharacters(in: .whitespaces), !folder.isEmpty {
            return Self.macWindow(named: folder, in: open).map { .success($0) } ?? .failure(MacWindowRefusal(for: folder, open: open))
        }
        guard let box else { return .success(self) }
        if let pair = Self.syncPair(box.alias, box.folder), let synced = open.first(where: { Self.same($0.folder.path, pair.mac) }) {
            return .success(synced)
        }
        return .failure(MacWindowRefusal(for: boxFolder ?? box.shownFolder, open: open))
    }

    static var syncPair: (_ alias: String, _ box: String) -> SyncPair? = { SyncPairs.pair(alias: $0, box: $1) }

    static func macWindow(named folder: String, in open: [Workspace]) -> Workspace? {
        let path = folder.hasPrefix("mac:") ? String(folder.dropFirst(4)) : folder
        if path.hasPrefix("/") || path.hasPrefix("~") {
            return open.first { same($0.folder.path, path) }
        }
        let alike = open.filter { $0.folder.lastPathComponent.lowercased() == path.lowercased() }
        return alike.count == 1 ? alike[0] : nil
    }

    static func same(_ a: String, _ b: String) -> Bool {
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        func expanded(_ path: String) -> String {
            URL(fileURLWithPath: path.hasPrefix("~") ? home + path.dropFirst() : path).standardizedFileURL.path
        }
        return expanded(a) == expanded(b)
    }

    package var device: HostConnection? { box?.connection }

    package var isMinimised: Bool { window?.isMiniaturized == true }

    package var placeLine: String {
        let folder = boxFolder ?? Self.homeRelative(folder.path)
        return "\(windowName) (\(folder))" + (isMinimised ? ", its window minimised" : "")
    }

    static func homeRelative(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        return path == home ? "~" : path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }

    package var boxFolder: String? { box.map { NodeNames.name($0.alias) + ":" + $0.shownFolder } }

    package var boxFolders: [String] {
        guard let box, let shown = boxFolder else { return [] }
        let path = NodeNames.name(box.alias) + ":" + box.folder
        return shown == path ? [shown] : [shown, path]
    }

    package var windowName: String { box?.name ?? folder.lastPathComponent }

    func boxModels(_ provider: String) -> [ModelOption]? { box?.connection.models(provider) }
}

package struct MacWindowRefusal: Error, Equatable {
    package let message: String

    @MainActor init(for folder: String, open: [Workspace]) {
        let names = open.map { Workspace.homeRelative($0.folder.path) }
        message = "No Mac window for \(folder) · name a folder" + (names.isEmpty ? " (no Kore window is open on the Mac)." : ": open on the Mac are " + names.joined(separator: ", ") + ".")
    }
}
