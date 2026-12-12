import Foundation
import LinkProtocol

@MainActor
package final class BoxLayoutSwitch {
    package struct Stores {
        package var windows: () -> [LayoutWindow] = { [] }
        package var reminders: () -> [LayoutReminder] = { [] }
        package var held: () -> [LayoutHeld] = { [] }
        package var forgotten: () -> [String] = { [] }
        package var disarm: ([String]) -> Void = { _ in }
        package var drained: ([(chatId: String, id: String)]) -> Void = { _ in }
        package var writeLegacy: (LayoutExport) -> Void = { _ in }
        package init() {}
    }

    package enum Outcome: Equatable {
        case switched(LayoutReceipt)
        case choose(String)
        case refused(String)
    }

    package let connection: HostConnection
    package var stores: Stores
    package let defaults: UserDefaults
    package private(set) var frozen = false

    package static let shadowDays = 30

    package init(connection: HostConnection, stores: Stores, defaults: UserDefaults = .standard) {
        self.connection = connection
        self.stores = stores
        self.defaults = defaults
    }

    package var offered: Bool { connection.caps.contains(LayoutExport.authorityCap) }
    package var active: Bool { connection.layout?.active == true }

    package struct Cutover: Codable, Equatable, Sendable {
        package var generation: Int
        package var at: Date
        package var retired = false

        package init(generation: Int, at: Date, retired: Bool = false) {
            self.generation = generation
            self.at = at
            self.retired = retired
        }
    }

    package static let cutoverPrefix = "boxLayoutCutover."

    package var cutover: Cutover? {
        get { Self.cutover(connection.alias, defaults: defaults) }
        set {
            let key = Self.cutoverPrefix + connection.alias
            if let newValue, let data = try? JSONEncoder().encode(newValue) { defaults.set(data, forKey: key) } else { defaults.removeObject(forKey: key) }
        }
    }

    package static func cutover(_ alias: String, defaults: UserDefaults = .standard) -> Cutover? {
        defaults.data(forKey: cutoverPrefix + alias).flatMap { try? JSONDecoder().decode(Cutover.self, from: $0) }
    }

    package static func retired(_ alias: String, defaults: UserDefaults = .standard) -> Bool {
        cutover(alias, defaults: defaults)?.retired == true
    }

    package var directory: NodeDirectory = .shared

    package func names() -> Set<String> {
        var names = BoxForget.names(connection.alias, in: directory).names
        let renames = NodeRenames(root: connection.cache.root.deletingLastPathComponent())
        for old in renames.renames.keys where names.contains(renames.map(old)) { names.insert(old) }
        return names
    }

    package var backupURL: URL { connection.cache.folder.appendingPathComponent("layout-backup.json") }

    package func export(keep: LayoutExport.Keep? = nil, fill: Bool = false) -> LayoutExport {
        var made = LayoutExport(
            export: UUID().uuidString.lowercased(), dryRun: false, windows: Array(stores.windows().prefix(LayoutExport.windowsMax)))
        made.reminders = stores.reminders()
        made.held = Array(stores.held().prefix(LayoutExport.heldMax))
        made.forgotten = stores.forgotten()
        made.box = connection.boxDevice?.uuidString.lowercased()
        made.keep = keep
        made.fill = fill ? true : nil
        return made
    }

    package func flip(keep: LayoutExport.Keep? = nil) async -> Outcome {
        guard connection.isOnline else { return .refused("\(NodeNames.name(connection.alias)) can't be reached now.") }
        guard offered else { return .refused("\(NodeNames.name(connection.alias)) is older: update it first.") }
        frozen = true
        defer { frozen = false }
        return await send(export(keep: keep))
    }

    package func refill() async -> Outcome {
        guard connection.isOnline, connection.layout?.refill == true else { return .refused("Nothing to fill.") }
        return await send(export(fill: true))
    }

    private var refilled: Int?

    package func refillIfAsked() {
        guard let state = connection.layout, state.refill == true, refilled != state.generation, connection.isOnline else { return }
        refilled = state.generation
        Task { _ = await refill() }
    }

    private func send(_ made: LayoutExport) async -> Outcome {
        let result = await connection.command { HostWire.command(id: $0, .control(.layoutImport, ControlArgs(layout: made))) }
        if result.code == .choose { return .choose(result.message ?? LayoutResult.choose(connection.layout?.by)) }
        guard result.ok, let receipt = result.receipt else { return .refused(result.message ?? "The box didn't take the layout.") }
        took(receipt, of: made)
        cutover = Cutover(generation: receipt.generation ?? connection.layout?.generation ?? 0, at: Date())
        return .switched(receipt)
    }

    func took(_ receipt: LayoutReceipt, of made: LayoutExport) {
        let held = receipt.items.filter { $0.kind == "held" && $0.outcome != .refuse }.map(\.ref)
        let reminders = receipt.items.filter { $0.kind == "reminder" && $0.outcome != .refuse }.map(\.ref)
        if !reminders.isEmpty { stores.disarm(reminders) }
        let byId = Dictionary((made.held ?? []).map { ($0.id, $0.chatId) }, uniquingKeysWith: { a, _ in a })
        let drained = held.compactMap { id in byId[id].map { (chatId: $0, id: id) } }
        if !drained.isEmpty { stores.drained(drained) }
    }

    package func rollback() async -> String? {
        guard connection.isOnline else { return "\(NodeNames.name(connection.alias)) can't be reached now." }
        let result = await connection.command { HostWire.command(id: $0, .control(.layoutRollback, ControlArgs())) }
        guard result.ok else { return result.message ?? "The box didn't give the layout back." }
        if let layout = result.layout { stores.writeLegacy(layout) }
        cutover = nil
        return nil
    }

    package func current() -> LayoutExport {
        let folders = Dictionary(connection.folders.map { ($0.windowId, $0.path) }, uniquingKeysWith: { a, _ in a })
        var made = LayoutExport(
            export: "shadow", dryRun: false,
            windows: connection.windows.map { window in
                var made = Self.window(window)
                made.folder = folders[window.id] ?? window.path
                return made
            })
        made.reminders = connection.chats.values.compactMap { meta in
            guard let reminder = meta.reminder, reminder.firedAt == nil else { return nil }
            return LayoutReminder(chatId: meta.id, reminder: reminder)
        }
        made.forgotten = connection.layout?.forgotten
        return made
    }

    package func shadow(now: Date = Date()) {
        guard let state = connection.layout else { return }
        guard state.active else {
            if state.mode == "legacy" { cutover = nil }
            return
        }
        var made = cutover ?? Cutover(generation: state.generation, at: now)
        if made.generation != state.generation { made = Cutover(generation: state.generation, at: now) }
        if made != cutover { cutover = made }
        guard !made.retired else { return }
        if Self.retires(made, state, linked: connection.isOnline && offered, now: now) { return retire(made, now: now) }
        if now.timeIntervalSince(made.at) < Double(Self.shadowDays) * 86400 { stores.writeLegacy(current()) }
    }

    package static func retires(_ made: Cutover, _ state: LayoutState, linked: Bool, now: Date) -> Bool {
        !made.retired && made.generation == state.generation && now.timeIntervalSince(made.at) >= Double(shadowDays) * 86400
            && linked && state.active && state.refill != true
    }

    private func retire(_ made: Cutover, now: Date) {
        let backup = LayoutBackup(at: Int64(now.timeIntervalSince1970 * 1000), generation: made.generation, layout: current())
        do {
            try FileManager.default.createDirectory(at: connection.cache.folder, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(backup).write(to: backupURL, options: .atomic)
        } catch {
            return HostLog.note(connection.alias, "layout backup not kept", "\(error)")
        }
        let names = names()
        BoxChatStores.retire(defaults, names: names)
        var retired = made
        retired.retired = true
        cutover = retired
        HostLog.note(connection.alias, "layout keys retired", names.sorted().joined(separator: " "))
    }

    package struct LayoutBackup: Codable, Equatable, Sendable {
        package var at: Int64
        package var generation: Int
        package var layout: LayoutExport
    }

    package nonisolated static func window(_ window: LinkWindow) -> LayoutWindow {
        let tabs = window.tabs.filter { $0.kind == .chat || $0.kind == .board }
        var made = LayoutWindow(folder: window.path, chatIds: tabs.compactMap(\.chatId), editedAt: Int64(Date().timeIntervalSince1970 * 1000))
        made.order = tabs.map(\.id)
        made.groups = (window.groups ?? []).map { group in
            LayoutGroup(id: group.id, name: group.name, color: group.color, folded: group.folded, tabIds: tabs.filter { $0.groupId == group.id }.map(\.id))
        }
        made.boards = tabs.compactMap { tab in tab.board.map { LayoutBoard(tabId: tab.id, title: tab.title, board: $0) } }
        made.open = true
        return made
    }
}
