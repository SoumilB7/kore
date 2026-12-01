import AppKit
import HostClient
import KoreCore
import LinkProtocol
import src

/// Another folder's window for an agent's new chat (`kore new --folder`, Act device): the open one,
/// or one opened for it, in front or quietly (`--silent`: behind, not key, Kore not activated).
/// Each way a window is opened, raised or a box is checked is a seam, so tests see what happened.
@MainActor
package enum ArsenalWindows {
    /// Opens a window on `place` as a folder from outside opens one; `quiet`: behind the window
    /// that's key, which stays key, and Kore isn't activated.
    package static var open: @MainActor (FilePlace, _ quiet: Bool) -> Void = { place, quiet in
        switch place {
        case .mac(let path):
            let folder = AppModel.canonical(URL(fileURLWithPath: path, isDirectory: true))
            if quiet { Workspace.quietOpens.insert(folder.standardizedFileURL.path) }
            AppModel.shared?.openFolder(folder)
        case .box(let alias, let path):
            if quiet { Workspace.quietOpens.insert(BoxBinding.key(BoxPlace(alias: alias, folder: path))) }
            AppModel.shared?.storyOpenBox(alias: alias, folder: path)
        }
    }

    /// An open window to the front, as a click on it brings it; Kore isn't activated.
    package static var front: @MainActor (Workspace) -> Void = { workspace in
        guard let window = workspace.window else { return }
        if NSApp.isActive { window.makeKeyAndOrderFront(nil) } else { window.orderFront(nil) }
    }

    /// The boxes Kore has, by their shown name and alias (and each lowercased): those a window has
    /// open, and those in its list.
    package static var boxNames: @MainActor () -> [String: String] = {
        var names = Workspace.arsenalBoxNames()
        for alias in BoxList.shared.boxes.map(\.alias) {
            for name in [alias, NodeNames.name(alias)] where names[name] == nil {
                names[name] = alias
                names[name.lowercased()] = alias
            }
        }
        return names
    }

    /// The folder `path` names on the box (`~` and `~/x` as its home), or why a chat can't open
    /// there now: not connected, not there, a file, not a folder it serves. Only a served folder
    /// itself, as the box's `chat.new` takes one (a folder inside one opened a window whose chat
    /// could never start: "that folder isn't on <box>", 2026-11-29).
    /// Answered by one-level looks, never a walk of the folder (`fs.count` tallied a whole home:
    /// past `chat.new`'s wait).
    package static var boxReady: @MainActor (_ alias: String, _ path: String) async -> Result<String, ArsenalRefusal> = { alias, path in
        guard let connection = HostConnection.existing(alias), connection.phase == .online else { return .failure(notConnected(alias)) }
        connection.retain()
        defer { connection.release() }
        return await boxFolder(path, on: connection)
    }

    /// `boxReady`'s looks, on a connected box.
    static func boxFolder(_ given: String, on box: HostConnection) async -> Result<String, ArsenalRefusal> {
        let name = NodeNames.name(box.alias)
        let missing = ArsenalRefusal("\(given) isn't a folder on \(name).")
        var path = given
        if path == "~" || path.hasPrefix("~/") {
            // The box's home, as its folder browser learns it: a listing of the home.
            guard case .success(let home) = await box.list(nil, hidden: false), home.path.hasPrefix("/") else { return .failure(missing) }
            path = LinkFiles.normalised(home.path + path.dropFirst())
        }
        let folders = await box.listFolders()
        // Inside a served one it's listed (or said to be a file); anywhere else, not there for Kore.
        if folders.contains(where: { LinkFiles.inside(path, $0.path) }) {
            switch await box.list(path, hidden: false) {
            case .success: break
            case .failure(let why) where why.message == LinkFiles.notFolder: return .failure(.init("\(given) on \(name) is a file, not a folder."))
            case .failure: return .failure(missing)
            }
        }
        // As the box takes a chat's folder: one it serves, that very folder.
        guard folders.contains(where: { LinkFiles.normalised($0.path) == path }) else { return .failure(notServed(given, name)) }
        return .success(path)
    }

    /// A folder the box doesn't serve itself: its chats can't start there.
    package static func notServed(_ given: String, _ name: String) -> ArsenalRefusal {
        .init("\(given) isn't a folder \(name) serves.")
    }

    /// The line a box chat's tools give when the Mac isn't there, said here of a box.
    package static func notConnected(_ alias: String) -> ArsenalRefusal {
        .init("Kore isn't connected to \(NodeNames.name(alias)) right now.")
    }

    /// How many turns of the main actor a window just asked for may take to come up, a frame apart.
    package static var patience = 200

    /// The window `given` names (a path on the caller's device, `~` and links resolved, or
    /// `device:path`): an existing directory, on this Mac or a connected box Kore has. `opened`:
    /// no window had it, so one was opened (`quiet` as `open` takes it).
    package static func window(_ given: String, from home: Workspace, quiet: Bool) async -> Result<(window: Workspace, opened: Bool), ArsenalRefusal> {
        let place: FilePlace
        switch ArsenalFetch.place(given, base: home.arsenalPlace, names: boxNames()) {
        case .failure(.noDevice(let name)): return .failure(.init("Kore has no box named \(name)."))
        case .failure(let refusal): return .failure(.init(refusal.line))
        case .success(.mac(let path)):
            let real = ArsenalFetch.real(path)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: real, isDirectory: &isDir) else { return .failure(.init("\(given) isn't there.")) }
            guard isDir.boolValue else { return .failure(.init("\(given) is a file, not a folder.")) }
            place = .mac(real)
        case .success(.box(let alias, let path)):
            switch await boxReady(alias, ArsenalFetch.normalized(path)) {
            case .failure(let refusal): return .failure(refusal)
            case .success(let folder): place = .box(alias: alias, path: folder)
            }
        }
        if let found = shown(place) { return .success((found, false)) }
        open(place, quiet)
        for _ in 0..<patience {
            if let found = shown(place) { return .success((found, true)) }
            try? await Task.sleep(for: .milliseconds(25))
        }
        if let found = shown(place) { return .success((found, true)) }
        return .failure(.init("Kore opened a window for \(given), but it isn't ready yet: ask again in a moment."))
    }

    /// The open window whose folder `place` is.
    static func shown(_ place: FilePlace) -> Workspace? {
        Workspace.all.allObjects.first { !$0.isClosed && $0.window != nil && $0.arsenalIsFolder(place) }
    }

    /// A window opened quietly, put behind the one that was key once SwiftUI has shown it.
    static func lower(_ window: NSWindow) {
        let prior = NSApp.keyWindow.flatMap { $0 === window ? nil : $0 }
        DispatchQueue.main.async {
            if let prior, prior.isVisible {
                window.order(.below, relativeTo: prior.windowNumber)
                prior.makeKey()
            } else {
                window.orderBack(nil)
            }
        }
    }
}
