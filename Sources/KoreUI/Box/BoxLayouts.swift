import AppKit
import CryptoKit
import Foundation
import HostClient
import KoreModel
import LinkProtocol
import src

/// Each box's layout switch on this Mac (S6): what this Mac holds for the box, read for the
/// export and let go on the receipt; the box's layout written back into this Mac's keys for 30
/// days, and on the way back.
@MainActor
enum BoxLayouts {
    private static var switches: [String: BoxLayoutSwitch] = [:]

    /// The box's switch, its windows following the box's layout from now on.
    static func of(_ connection: HostConnection) -> BoxLayoutSwitch {
        if let made = switches[connection.alias], made.connection === connection { return made }
        let made = BoxLayoutSwitch(connection: connection, stores: stores(connection))
        switches[connection.alias] = made
        connection.onLayout = { [weak made] in
            guard let made else { return }
            made.shadow()
            made.refillIfAsked()
            for workspace in Workspace.boxWindows(connection.alias) { workspace.followBoxLayout() }
        }
        return made
    }

    static func active(_ alias: String) -> Bool { switches[alias]?.active == true }
    static func frozen(_ alias: String) -> Bool { switches[alias]?.frozen == true }

    static func awayLine(_ alias: String) -> String {
        "\(NodeNames.name(alias)) lays out its windows and can't be reached now: change them once it's back."
    }

    /// The owner's flip: the switch, asking which layout to keep when the box has one (D15).
    static func flip(_ connection: HostConnection, in window: NSWindow?) async {
        let layouts = of(connection)
        var outcome = await layouts.flip()
        if case .choose(let line) = outcome {
            let box = NodeNames.name(connection.alias)
            let answer = await KoreAsk.shared.ask(
                AskQuestion(
                    title: line, choices: [AskChoice("Keep \(box)'s", .accent), AskChoice("Keep this Mac's"), AskChoice("Cancel", .cancel)],
                    preferred: 0, key: "box.layout.choose"),
                in: window)
            guard answer.choice < 2 else { return }
            outcome = await layouts.flip(keep: answer.choice == 0 ? .box : .mac)
        }
        if case .refused(let line) = outcome { await KoreAsk.tell(line, key: "box.layout.refused", in: window) }
        for workspace in Workspace.boxWindows(connection.alias) { workspace.followBoxLayout() }
    }

    /// The owner's "back to this Mac's layout".
    static func back(_ connection: HostConnection, in window: NSWindow?) async {
        if let line = await of(connection).rollback() { return await KoreAsk.tell(line, key: "box.layout.back", in: window) }
        await KoreAsk.tell(LayoutResult.rolledBack, key: "box.layout.back", in: window)
    }

    /// A stable id here for a group the box names.
    nonisolated static func uuid(_ id: String) -> UUID {
        if let uuid = UUID(uuidString: id) { return uuid }
        var bytes = Array(SHA256.hash(data: Data(("box-group:" + id).utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7], bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    // MARK: This Mac's stores

    private static func ms(_ date: Date) -> Int64 { Int64(date.timeIntervalSince1970 * 1000) }

    static func stores(_ connection: HostConnection) -> BoxLayoutSwitch.Stores {
        let alias = connection.alias
        var stores = BoxLayoutSwitch.Stores()
        stores.windows = {
            let open = Workspace.boxWindows(alias)
            var windows = open.compactMap { $0.boxLayoutWindow(editedAt: Workspace.boxEditedAt(alias: alias, folder: $0.box?.folder ?? "")) }
            let shown = Set(windows.map(\.folder))
            for (folder, kept) in Workspace.keptBoxGroups(alias: alias) where !shown.contains(folder) {
                windows.append(kept.layoutWindow(folder: folder, editedAt: Workspace.boxEditedAt(alias: alias, folder: folder)))
            }
            return windows
        }
        stores.reminders = {
            BoxReminders.everything(alias).sorted { $0.key < $1.key }.map { LayoutReminder(chatId: $0.key, reminder: LinkReminder($0.value)) }
        }
        stores.held = {
            connection.chats.keys.sorted().flatMap { chatId in
                (ArsenalRecords.read(chatId)?.queue ?? []).map { item in
                    LayoutHeld(chatId: chatId, id: item.id, text: item.text, at: ms(item.at), sender: item.sender, files: item.files.isEmpty ? nil : item.files.count)
                }
            }
        }
        stores.forgotten = { BoxBinding.forgotten(alias) }
        stores.disarm = { chatIds in
            for chatId in chatIds {
                BoxReminders.put(nil, alias: alias, id: chatId)
                Workspace.boxChat(alias: alias, id: chatId)?.mirrorReminder(nil)
            }
        }
        stores.drained = { items in
            for (chatId, ids) in Dictionary(grouping: items, by: \.chatId).mapValues({ Set($0.map(\.id)) }) {
                if let chat = Workspace.boxChat(alias: alias, id: chatId) {
                    chat.heldMoved(ids)
                } else if var record = ArsenalRecords.read(chatId) {
                    record.queue.removeAll { ids.contains($0.id) }
                    ArsenalRecords.write(record, key: chatId)
                }
            }
        }
        stores.writeLegacy = { layout in writeLegacy(layout, alias: alias) }
        return stores
    }

    /// The box's layout into this Mac's keys: its windows' groups, its reminders, the folders
    /// its Welcome forgot.
    static func writeLegacy(_ layout: LayoutExport, alias: String) {
        for window in layout.windows { Workspace.keepBoxGroups(KeptTabGroups(window), alias: alias, folder: window.folder) }
        BoxReminders.replace(alias, with: Dictionary((layout.reminders ?? []).map { ($0.chatId, $0.reminder.chatReminder) }, uniquingKeysWith: { a, _ in a }))
        BoxBinding.setForgotten(layout.forgotten ?? [], alias: alias)
    }
}

extension KeptTabGroups {
    /// A box window's groups as the box lays them out.
    init(_ window: LayoutWindow) {
        let groups = (window.groups ?? []).map { group in
            TabGroup(
                id: BoxLayouts.uuid(group.id), name: group.name, color: TabGroupColor(rawValue: group.color) ?? .grey, folded: group.folded,
                madeBy: group.madeBy)
        }
        let members = (window.groups ?? []).flatMap { group in
            group.tabIds.compactMap { tab in
                tab.hasPrefix("t_") ? Member(chat: String(tab.dropFirst(2)), group: BoxLayouts.uuid(group.id)) : nil
            }
        }
        self.init(groups: groups, members: members)
    }

    /// As an export's window: its chats and their groups, in the order kept.
    func layoutWindow(folder: String, editedAt: Int64) -> LayoutWindow {
        var made = LayoutWindow(folder: folder, chatIds: members.map(\.chat), editedAt: editedAt)
        made.groups = groups.map { group in
            LayoutGroup(
                id: group.id.uuidString.lowercased(), name: group.name, color: group.color.rawValue, folded: group.folded,
                tabIds: members.filter { $0.group == group.id }.map { LayoutWindow.chatTab($0.chat) }, madeBy: BoxLayouts.maker(group))
        }.filter { !$0.tabIds.isEmpty }
        return made
    }
}

extension BoxLayouts {
    /// A group's maker as the box keeps it (a box chat's opener key is its id there).
    nonisolated static func maker(_ group: TabGroup) -> String? { group.madeBy.flatMap { LinkPolicy.plainID($0) ? $0 : nil } }
}
