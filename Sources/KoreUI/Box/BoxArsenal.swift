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
}

extension Workspace {
    /// Where a chat of this window opens a chat on the Mac (`place` mac), picked on purpose,
    /// never by which window happens to be in front (the owner, 2026-12-06: a box chat's two chats
    /// went into a minimised, unrelated window): a folder the caller names (`folder`); this window
    /// when it's the Mac's; the window of the Mac folder the box folder syncs with; the window of
    /// a path the caller's text names; the Mac window whose folder has the box folder's name.
    /// Else why not, with the Mac's open windows.
    package func macWindow(folder: String? = nil, text: String? = nil) -> Result<Workspace, MacWindowRefusal> {
        let open = Workspace.openWindows().filter { $0.box == nil }
        if let folder = folder?.trimmingCharacters(in: .whitespaces), !folder.isEmpty {
            return Self.macWindow(named: folder, in: open).map { .success($0) } ?? .failure(MacWindowRefusal(for: folder, open: open))
        }
        guard let box else { return .success(self) }
        if let pair = SyncPairs.pair(alias: box.alias, box: box.folder), let synced = open.first(where: { Self.same($0.folder.path, pair.mac) }) {
            return .success(synced)
        }
        if let text, let named = Self.macWindow(in: text, open) { return .success(named) }
        let name = URL(fileURLWithPath: box.folder).lastPathComponent.lowercased()
        let alike = open.filter { $0.folder.lastPathComponent.lowercased() == name }
        if alike.count == 1 { return .success(alike[0]) }
        return .failure(MacWindowRefusal(for: boxFolder ?? box.shownFolder, open: open))
    }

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

    /// The open Mac window whose folder holds a path the text names ("~/Code/OnFinance", "/Users/me/x/y"),
    /// the deepest such; nil when none, or two different ones.
    static func macWindow(in text: String, _ open: [Workspace]) -> Workspace? {
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        let paths = text.split(whereSeparator: { $0.isWhitespace || "\"'`,;()<>[]".contains($0) }).compactMap { word -> String? in
            var path = String(word).trimmingCharacters(in: CharacterSet(charactersIn: ".:"))
            if path.hasPrefix("~") { path = home + path.dropFirst() }
            return path.hasPrefix("/") ? URL(fileURLWithPath: path).standardizedFileURL.path : nil
        }
        var found: Set<ObjectIdentifier> = []
        var picked: [Workspace] = []
        for path in paths {
            let holds = open.filter { path == $0.folder.standardizedFileURL.path || path.hasPrefix($0.folder.standardizedFileURL.path + "/") }
            guard let deepest = holds.max(by: { $0.folder.path.count < $1.folder.path.count }) else { continue }
            if found.insert(ObjectIdentifier(deepest)).inserted { picked.append(deepest) }
        }
        return picked.count == 1 ? picked[0] : nil
    }

    static func same(_ a: String, _ b: String) -> Bool {
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        func expanded(_ path: String) -> String {
            URL(fileURLWithPath: path.hasPrefix("~") ? home + path.dropFirst() : path).standardizedFileURL.path
        }
        return expanded(a) == expanded(b)
    }

    /// The device the window is on: its box's alias, nil on this Mac.
    package var deviceAlias: String? { box?.alias }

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
