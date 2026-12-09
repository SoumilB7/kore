import Foundation
import LinkProtocol

/// The layout switch from this Mac's side (S6, `docs/link-1.4-box.md`): the owner flips a box,
/// this Mac's layout of its windows, reminders and held messages go to it in one export, and from
/// the receipt on the box lays them out. For 30 days this Mac writes the box's layout into its own
/// keys too, never reading them as truth, so a box taken back to an older kore-host finds them
/// current; "back to this Mac's layout" takes them back.
@MainActor
package final class BoxLayoutSwitch {
    /// What this Mac holds for one box, through its stores.
    package struct Stores {
        package var windows: () -> [LayoutWindow] = { [] }
        package var reminders: () -> [LayoutReminder] = { [] }
        package var held: () -> [LayoutHeld] = { [] }
        package var forgotten: () -> [String] = { [] }
        /// Reminders the box holds now, by chat id: this Mac's let go.
        package var disarm: ([String]) -> Void = { _ in }
        /// Held messages the box took: gone from this Mac's queue.
        package var drained: ([(chatId: String, id: String)]) -> Void = { _ in }
        /// The box's layout into this Mac's own keys (the shadow, and the way back).
        package var writeLegacy: (LayoutExport) -> Void = { _ in }
        package init() {}
    }

    package enum Outcome: Equatable {
        case switched(LayoutReceipt)
        /// D15: the box lays out its windows already; the owner picks, then `flip(keep:)`.
        case choose(String)
        case refused(String)
    }

    package let connection: HostConnection
    package var stores: Stores
    let defaults: UserDefaults
    /// Layout edits wait while the switch is made.
    package private(set) var frozen = false

    package static let shadowDays = 30

    package init(connection: HostConnection, stores: Stores, defaults: UserDefaults = .standard) {
        self.connection = connection
        self.stores = stores
        self.defaults = defaults
    }

    /// Whether the box takes the switch, and whether it lays out its windows now.
    package var offered: Bool { connection.caps.contains(LayoutExport.authorityCap) }
    package var active: Bool { connection.layout?.active == true }

    private var switchedKey: String { "boxLayoutSwitched." + connection.alias }

    /// When this Mac switched the box, while its shadow writes last.
    package var switchedAt: Date? {
        get { defaults.object(forKey: switchedKey) as? Date }
        set { newValue.map { defaults.set($0, forKey: switchedKey) } ?? defaults.removeObject(forKey: switchedKey) }
    }

    /// The export, its id new each flip. `fill`: windows the box has no layout for only (D16).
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

    /// The switch: layout edits held while it's made, then the receipt's reminders and held
    /// messages let go here.
    package func flip(keep: LayoutExport.Keep? = nil) async -> Outcome {
        guard connection.isOnline else { return .refused("\(NodeNames.name(connection.alias)) can't be reached now.") }
        guard offered else { return .refused("\(NodeNames.name(connection.alias)) is older: update it first.") }
        frozen = true
        defer { frozen = false }
        return await send(export(keep: keep))
    }

    /// D16: after an older kore-host ran since the switch, this Mac's layout fills what the box
    /// has none for.
    package func refill() async -> Outcome {
        guard connection.isOnline, connection.layout?.refill == true else { return .refused("Nothing to fill.") }
        return await send(export(fill: true))
    }

    private var refilled: Int?

    /// The box asks for this Mac's layout to fill its gaps (D16): sent once per its generation.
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
        switchedAt = Date()
        return .switched(receipt)
    }

    /// The receipt: what the box holds now goes here (taken, or kept as the box's own); what it
    /// refused stays.
    func took(_ receipt: LayoutReceipt, of made: LayoutExport) {
        let held = receipt.items.filter { $0.kind == "held" && $0.outcome != .refuse }.map(\.ref)
        let reminders = receipt.items.filter { $0.kind == "reminder" && $0.outcome != .refuse }.map(\.ref)
        if !reminders.isEmpty { stores.disarm(reminders) }
        let byId = Dictionary((made.held ?? []).map { ($0.id, $0.chatId) }, uniquingKeysWith: { a, _ in a })
        let drained = held.compactMap { id in byId[id].map { (chatId: $0, id: id) } }
        if !drained.isEmpty { stores.drained(drained) }
    }

    /// Back to this Mac's layout (M6): the box's layout into this Mac's keys. Nil when done, else
    /// why not.
    package func rollback() async -> String? {
        guard connection.isOnline else { return "\(NodeNames.name(connection.alias)) can't be reached now." }
        let result = await connection.command { HostWire.command(id: $0, .control(.layoutRollback, ControlArgs())) }
        guard result.ok else { return result.message ?? "The box didn't give the layout back." }
        if let layout = result.layout { stores.writeLegacy(layout) }
        switchedAt = nil
        return nil
    }

    /// The box's layout now, as an export: what the shadow writes keep.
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

    /// While active and for 30 days after this Mac's switch: the box's layout into this Mac's keys.
    package func shadow(now: Date = Date()) {
        guard active, let at = switchedAt else { return }
        guard now.timeIntervalSince(at) < Double(Self.shadowDays) * 86400 else {
            switchedAt = nil
            return
        }
        stores.writeLegacy(current())
    }

    /// One box window as its layout.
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
