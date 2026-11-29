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
        if quiet { Workspace.quietOpens.insert(key(place)) }
        switch place {
        case .mac(let path):
            AppModel.shared?.openFolder(AppModel.canonical(URL(fileURLWithPath: path, isDirectory: true)))
        case .box(let alias, let path):
            AppModel.shared?.storyOpenBox(alias: alias, folder: path)
        }
    }

    /// The `Workspace.windowKey` a window opened on `place` has.
    static func key(_ place: FilePlace) -> String {
        switch place {
        case .mac(let path): AppModel.canonical(URL(fileURLWithPath: path, isDirectory: true)).standardizedFileURL.path
        case .box(let alias, let path): BoxBinding.key(BoxPlace(alias: alias, folder: path))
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
        guard let connection = knownBox(alias) else {
            HostLog.note(alias, "arsenal open refused", "unknown box")
            return .failure(notConnected(alias))
        }
        connection.retain()
        defer { connection.release() }
        guard await linked(connection) else { return .failure(notConnected(alias)) }
        return await boxFolder(path, on: connection)
    }

    /// The link to a box Kore has: held already, or one in its list (made, not dialed, until held).
    package static var knownBox: @MainActor (_ alias: String) -> HostConnection? = { alias in
        if let held = HostConnection.existing(alias) { return held }
        guard BoxList.shared.boxes.contains(where: { $0.alias == alias }) else { return nil }
        return BoxBinding.connection(alias)
    }

    /// How long an open waits for a box's link to come up, dialed for it.
    package static var dialWait: Duration = .seconds(15)

    /// Whether `connection`, held, is linked: at once when it is, else once its dial comes up,
    /// `dialWait` at most. Each way is a line in hosts.log.
    static func linked(_ connection: HostConnection) async -> Bool {
        guard connection.phase != .online else {
            HostLog.note(connection.alias, "arsenal open", "linked")
            return true
        }
        HostLog.note(connection.alias, "arsenal open dial", nil)
        let clock = ContinuousClock()
        let end = clock.now + dialWait
        while connection.phase != .online, clock.now < end { try? await Task.sleep(for: .milliseconds(20)) }
        guard connection.phase == .online else {
            HostLog.note(connection.alias, "arsenal open dial failed", "not linked")
            return false
        }
        HostLog.note(connection.alias, "arsenal open dialed", nil)
        return true
    }

    /// `boxReady`'s looks, on a connected box.
    static func boxFolder(_ given: String, on box: HostConnection) async -> Result<String, ArsenalRefusal> {
        let name = NodeNames.name(box.alias)
        let missing = ArsenalRefusal("\(given) isn't a folder on \(name).")
        var path = given
        // The folders it serves, asked first: they name its home too.
        let folders = await box.listFolders()
        if path == "~" || path.hasPrefix("~/") {
            // The box's home: from a served folder its windows show under `~`, else a listing of it.
            let mapped = box.absolute(path)
            if mapped.hasPrefix("/") {
                path = LinkFiles.normalised(mapped)
            } else {
                switch await box.list(nil, hidden: false) {
                case .success(let home) where home.path.hasPrefix("/"): path = LinkFiles.normalised(home.path + path.dropFirst())
                case .success: return .failure(.init("\(given) isn't a folder on \(name): it didn't say where its home is."))
                case .failure(let why):
                    let said = why.message.hasSuffix(".") ? String(why.message.dropLast()) : why.message
                    return .failure(.init("\(given) isn't a folder on \(name): \(said)."))
                }
            }
        }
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

    /// How long an open's phases took, for its log line: the box's link and looks, and the window
    /// coming up. Nil: that phase didn't run.
    package struct Times {
        package var dial: Duration?
        package var window: Duration?
        /// The folder named is a box's.
        package var box = false
        package init() {}
    }

    /// The window `given` names (a path on the caller's device, `~` and links resolved, or
    /// `device:path`): an existing directory, on this Mac or a connected box Kore has. `opened`:
    /// no window had it, so one was opened (`quiet` as `open` takes it). A box's link is held
    /// from its looks until its window has come up (or not), so it isn't dropped between them.
    package static func window(_ given: String, from home: Workspace, quiet: Bool) async -> Result<(window: Workspace, opened: Bool), ArsenalRefusal> {
        var times = Times()
        return await window(given, from: home, quiet: quiet, times: &times)
    }

    package static func window(
        _ given: String, from home: Workspace, quiet: Bool, times: inout Times
    ) async -> Result<(window: Workspace, opened: Bool), ArsenalRefusal> {
        let clock = ContinuousClock()
        let place: FilePlace
        var held: HostConnection?
        defer { held?.release() }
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
            times.box = true
            // A window open on it already, named as the box shows it or by its path there.
            if let found = shown(.box(alias: alias, path: ArsenalFetch.normalized(path))) {
                HostLog.note(alias, "arsenal window found", nil)
                return .success((found, false))
            }
            held = knownBox(alias)
            held?.retain()
            let start = clock.now
            let ready = await boxReady(alias, ArsenalFetch.normalized(path))
            times.dial = clock.now - start
            switch ready {
            case .failure(let refusal):
                HostLog.note(alias, "arsenal window failed", "box refused")
                return .failure(refusal)
            case .success(let folder): place = .box(alias: alias, path: folder)
            }
        }
        if let found = shown(place) {
            if let alias = place.alias { HostLog.note(alias, "arsenal window found", nil) }
            return .success((found, false))
        }
        // A window an agent opens doesn't take a full-screen space of its own (`Workspace.window`).
        Workspace.agentOpens.insert(key(place))
        open(place, quiet)
        let start = clock.now
        defer { times.window = clock.now - start }
        for _ in 0..<patience {
            if let found = shown(place) { return opened(found, place) }
            try? await Task.sleep(for: .milliseconds(25))
        }
        if let found = shown(place) { return opened(found, place) }
        if let alias = place.alias { HostLog.note(alias, "arsenal window failed", "not up in time") }
        return .failure(.init("Kore opened a window for \(given), but it isn't ready yet: ask again in a moment."))
    }

    private static func opened(_ window: Workspace, _ place: FilePlace) -> Result<(window: Workspace, opened: Bool), ArsenalRefusal> {
        if let alias = place.alias { HostLog.note(alias, "arsenal window opened", nil) }
        return .success((window, true))
    }

    /// The open window whose folder `place` is.
    static func shown(_ place: FilePlace) -> Workspace? {
        Workspace.openWindows().first { $0.arsenalIsFolder(place) }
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
