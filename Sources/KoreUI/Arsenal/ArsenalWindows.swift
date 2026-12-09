import AppKit
import HostClient
import KoreCore
import LinkProtocol
import src

@MainActor
package enum ArsenalWindows {
    package static var open: @MainActor (FilePlace, _ quiet: Bool) -> Void = { place, quiet in
        if quiet { Workspace.quietOpens.insert(key(place)) }
        switch place {
        case .mac(let path):
            AppModel.shared?.openFolder(AppModel.canonical(URL(fileURLWithPath: path, isDirectory: true)))
        case .box(let alias, let path):
            AppModel.shared?.storyOpenBox(alias: alias, folder: path)
        }
    }

    static func key(_ place: FilePlace) -> String {
        switch place {
        case .mac(let path): AppModel.canonical(URL(fileURLWithPath: path, isDirectory: true)).standardizedFileURL.path
        case .box(let alias, let path): BoxBinding.key(BoxPlace(alias: alias, folder: path))
        }
    }

    package static var front: @MainActor (Workspace) -> Void = { workspace in
        guard let window = workspace.window else { return }
        if NSApp.isActive { window.makeKeyAndOrderFront(nil) } else { window.orderFront(nil) }
    }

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

    static var boxReady: @MainActor (_ alias: String, _ path: String) async -> Result<String, ArsenalRefusal> = { alias, path in
        guard let connection = knownBox(alias) else {
            HostLog.note(alias, "arsenal open refused", "unknown box")
            return .failure(notConnected(alias))
        }
        connection.retain()
        defer { connection.release() }
        guard await linked(connection) else { return .failure(notConnected(alias)) }
        return await boxFolder(path, on: connection)
    }

    static var knownBox: @MainActor (_ alias: String) -> HostConnection? = { alias in
        if let held = HostConnection.existing(alias) { return held }
        guard BoxList.shared.boxes.contains(where: { $0.alias == alias }) else { return nil }
        return BoxBinding.connection(alias)
    }

    static var dialWait: Duration = .seconds(15)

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

    static func boxFolder(_ given: String, on box: HostConnection) async -> Result<String, ArsenalRefusal> {
        let name = NodeNames.name(box.alias)
        let missing = ArsenalRefusal("\(given) isn't a folder on \(name).")
        var path = given
        let folders = await box.listFolders()
        if path == "~" || path.hasPrefix("~/") {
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
        if folders.contains(where: { LinkFiles.inside(path, $0.path) }) {
            switch await box.list(path, hidden: false) {
            case .success: break
            case .failure(let why) where why.message == LinkFiles.notFolder: return .failure(.init("\(given) on \(name) is a file, not a folder."))
            case .failure: return .failure(missing)
            }
        }
        guard folders.contains(where: { LinkFiles.normalised($0.path) == path }) else { return .failure(notServed(given, name)) }
        return .success(path)
    }

    static func notServed(_ given: String, _ name: String) -> ArsenalRefusal {
        .init("\(given) isn't a folder \(name) serves.")
    }

    package static func notConnected(_ alias: String) -> ArsenalRefusal {
        .init("Kore isn't connected to \(NodeNames.name(alias)) right now.")
    }

    package static var patience = 200

    package struct Times {
        package var dial: Duration?
        package var window: Duration?
        package var box = false
        package init() {}
    }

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

    static func shown(_ place: FilePlace) -> Workspace? {
        Workspace.openWindows().first { $0.arsenalIsFolder(place) }
    }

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
