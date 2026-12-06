import AppKit
import HostClient
import src

// Arsenal for a chat on a box (link 1.6): its agent's tool calls come over the box's link, and
// Kore finds the tab they're for and the window a new chat opens in.

extension Chat {
    /// A chat on a box: its link and its id there (nil until the box made it).
    package var boxPlace: (connection: HostConnection, chatId: String?)? {
        (services as? BoxChatServices).map { ($0.connection, $0.chatId) }
    }

    /// The device it runs on: its box's link, nil on the Mac.
    package var device: HostConnection? { boxPlace?.connection }
}

extension Workspace {
    /// Where a chat of this window opens a chat on the Mac (`place` mac), picked on purpose,
    /// never by which window happens to be in front (the owner, 2026-12-06: a box chat's two chats
    /// went into a minimised, unrelated window): a folder the caller names (`folder`); this window
    /// when it's the Mac's; the window of the Mac folder the box folder syncs with. Nothing else
    /// picks one (Edge Cases, 2026-12-06: a path quoted in the message, or a look-alike folder's
    /// name, isn't a choice): else why not, with the Mac's open windows.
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

    /// The Mac folder a box folder syncs with (tests put their own).
    package static var syncPair: (_ alias: String, _ box: String) -> SyncPair? = { SyncPairs.pair(alias: $0, box: $1) }

    /// The open Mac window a caller's folder names: its path (`~` for home, "mac:" before it
    /// allowed), else the one window whose folder has that name.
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

    /// The device the window is on: its box's link, nil on this Mac.
    package var device: HostConnection? { box?.connection }

    /// The window minimised to the Dock.
    package var isMinimised: Bool { window?.isMiniaturized == true }

    /// Where a chat went, as its answer says it: the window's name and folder ("OnFinance
    /// (~/Code/OnFinance)"), and that it's minimised when it is.
    package var placeLine: String {
        let folder = boxFolder ?? Self.homeRelative(folder.path)
        return "\(windowName) (\(folder))" + (isMinimised ? ", its window minimised" : "")
    }

    static func homeRelative(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        return path == home ? "~" : path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }

    /// A box window's folder as an agent reads it: the box and its path there ("mybox:~/app").
    package var boxFolder: String? { box.map { NodeNames.name($0.alias) + ":" + $0.shownFolder } }

    /// A box window's folder in each of the box's spellings: as its window shows it ("mybox:~")
    /// and its path there ("mybox:/home/me"). Empty for a window on this Mac.
    package var boxFolders: [String] {
        guard let box, let shown = boxFolder else { return [] }
        let path = NodeNames.name(box.alias) + ":" + box.folder
        return shown == path ? [shown] : [shown, path]
    }

    /// The window's name as Kore shows it: a box window's box and folder ("mybox · ~"), else its
    /// folder's name.
    package var windowName: String { box?.name ?? folder.lastPathComponent }

    /// The models a box window's chats pick from: the box's own lists.
    func boxModels(_ provider: String) -> [ModelOption]? { box?.connection.models(provider) }
}

/// No Mac window for where a box chat asked to open a chat: its folder, and the Mac's open windows.
package struct MacWindowRefusal: Error, Equatable {
    package let message: String

    @MainActor init(for folder: String, open: [Workspace]) {
        let names = open.map { Workspace.homeRelative($0.folder.path) }
        message = "No Mac window for \(folder) · name a folder" + (names.isEmpty ? " (no Kore window is open on the Mac)." : ": open on the Mac are " + names.joined(separator: ", ") + ".")
    }
}
