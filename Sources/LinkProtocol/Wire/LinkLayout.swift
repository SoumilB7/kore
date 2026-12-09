import Foundation
import src

/// 0.3.14 (S4, S6; §6 of the replica plan): a Mac's layout of a box's windows as it hands it to
/// the box at the layout switch, and the box's receipt per item. A dry run (`dryRun: true`)
/// writes nothing but that it ran; a real one (`dryRun: false`, cap `layout-authority`) is the
/// switch: one box transaction that takes the export, keeps the receipt under the export's id and
/// makes the box the one that lays out its windows (`LayoutState.mode` active).
package struct LayoutExport: Codable, Sendable, Equatable {
    /// The export's id: the same one again gets the same receipt.
    package var export: String
    package var dryRun: Bool
    package var windows: [LayoutWindow]
    /// Box chats' reminders this Mac keeps (F17's `BoxReminders`), one slot per chat (F42).
    package var reminders: [LayoutReminder]?
    /// Messages this Mac holds for box chats (F18): drained into each chat's queue on the box at
    /// the switch, each taken once by its id.
    package var held: [LayoutHeld]?
    /// The box it was made for, by its device id: another box refuses it (`invalid`).
    package var box: String?
    /// D15: a box that lays out its windows already (another Mac switched it) answers `choose`
    /// until the Mac sends which layout to keep: `box` (its windows stay; only reminders and held
    /// messages are taken) or `mac` (this export's windows, box tombstones still first).
    package var keep: Keep?
    /// D16: after a downgrade and re-upgrade (`LayoutState.refill`), the Mac's legacy layout fills
    /// only what the box has no window for; the box's own windows stay.
    package var fill: Bool?
    /// Box folders this Mac hid from its recents for the box (`boxRecentsForgotten`).
    package var forgotten: [String]?

    package enum Keep: String, Codable, Sendable { case box, mac }

    package init(
        export: String, dryRun: Bool = true, windows: [LayoutWindow], reminders: [LayoutReminder]? = nil, held: [LayoutHeld]? = nil,
        box: String? = nil, keep: Keep? = nil, fill: Bool? = nil, forgotten: [String]? = nil
    ) {
        self.export = export
        self.dryRun = dryRun
        self.windows = windows
        self.reminders = reminders
        self.held = held
        self.box = box
        self.keep = keep
        self.fill = fill
        self.forgotten = forgotten
    }

    /// In a welcome's caps: the box takes `layout.import` (a dry run).
    package static let cap = "layout"
    /// In a welcome's caps, and a client's `hello` caps (D17): the switch itself, `layout.rollback`,
    /// `chat.reminder`, and box windows' groups, boards and tab order kept by the box. A box refuses
    /// the switch while a Mac without it is linked.
    package static let authorityCap = "layout-authority"

    /// Windows one call may carry, and tabs in each (F42).
    package static let windowsMax = 64
    package static let tabsMax = 500
    /// Held messages one call may carry, over all its chats.
    package static let heldMax = 1000

    /// Within bounds, every id and name one plain line.
    package var plain: Bool {
        guard LinkPolicy.plainID(export), windows.count <= Self.windowsMax, (reminders?.count ?? 0) <= Self.windowsMax * Self.tabsMax,
            (held?.count ?? 0) <= Self.heldMax, box.map(LinkPolicy.plainID) ?? true, (forgotten?.count ?? 0) <= Self.tabsMax,
            (forgotten ?? []).allSatisfy(LayoutWindow.plainFolder)
        else { return false }
        return windows.allSatisfy(\.plain) && (reminders ?? []).allSatisfy { LinkPolicy.plainID($0.chatId) && $0.reminder.plain }
            && (held ?? []).allSatisfy(\.plain)
    }
}

/// One window of a box as a Mac lays it out: its folder on the box, its chats' tabs in order, its
/// boards (F37), its tab groups, the order of all its tabs, whether it's open, and when the Mac
/// last changed it (ms since 1970, the Mac's clock: compared only with the box's own `editedAt`
/// for the same window at the switch, M7).
package struct LayoutWindow: Codable, Sendable, Equatable {
    package var folder: String
    package var chatIds: [String]
    package var boards: [LayoutBoard]?
    package var editedAt: Int64
    /// Its tab groups, each with its tabs (`tabIds`).
    package var groups: [LayoutGroup]?
    /// Every tab in order, chats' (`chatTab`) and boards' (`LayoutBoard.tabId`); absent: the
    /// chats in `chatIds` order, then the boards.
    package var order: [String]?
    /// False: closed on the box (it shows only while a chat is in it). Absent: open.
    package var open: Bool?

    package init(
        folder: String, chatIds: [String], boards: [LayoutBoard]? = nil, editedAt: Int64, groups: [LayoutGroup]? = nil, order: [String]? = nil,
        open: Bool? = nil
    ) {
        self.folder = folder
        self.chatIds = chatIds
        self.boards = boards
        self.editedAt = editedAt
        self.groups = groups
        self.order = order
        self.open = open
    }

    /// A chat's tab, by the id a box window's `LinkTab` has.
    package static func chatTab(_ chatId: String) -> String { "t_" + chatId }

    static func plainFolder(_ folder: String) -> Bool { folder.hasPrefix("/") && !folder.contains("\0") && folder.utf8.count <= 4096 }

    var plain: Bool {
        Self.plainFolder(folder) && chatIds.count <= LayoutExport.tabsMax
            && chatIds.allSatisfy { LinkPolicy.plainID($0) } && (boards ?? []).count <= LayoutExport.tabsMax && (boards ?? []).allSatisfy(\.plain)
            && (groups ?? []).count <= LayoutExport.tabsMax && (groups ?? []).allSatisfy(\.plain)
            && (order ?? []).count <= 2 * LayoutExport.tabsMax && (order ?? []).allSatisfy { LinkPolicy.plainID($0) }
    }
}

/// A tab group in a box window: its look (as `LinkGroup`) and its tabs by id, in order.
package struct LayoutGroup: Codable, Sendable, Equatable {
    package var id: String
    package var name: String
    package var color: String
    package var folded: Bool
    package var tabIds: [String]
    /// S6c (F20): the box chat that made it, by its id; none: the user's.
    package var madeBy: String?

    package init(id: String, name: String, color: String, folded: Bool = false, tabIds: [String], madeBy: String? = nil) {
        self.id = id
        self.name = name
        self.color = color
        self.folded = folded
        self.tabIds = tabIds
        self.madeBy = madeBy
    }

    var plain: Bool {
        LinkPolicy.plainID(id) && name.utf8.count <= 256 && !name.contains(where: \.isNewline) && LinkPolicy.plainID(color) && color.count <= 32
            && tabIds.count <= LayoutExport.tabsMax && tabIds.allSatisfy { LinkPolicy.plainID($0) } && (madeBy.map(LinkPolicy.plainID) ?? true)
    }

    /// As a window's `groups` carries it.
    package var link: LinkGroup { LinkGroup(id: id, name: name, color: color, folded: folded, madeBy: madeBy) }

    /// A group's colours, as a Mac's tab groups have them (`TabGroupColor`): a new one takes the
    /// first its window doesn't use.
    package static let colors = ArsenalStrip.colors
}

/// Who lays out a box's windows now, as its snapshot and each delta with windows say it (cap
/// `layout-authority`): `legacy` (each Mac, as before), `frozen` (a switch under way) or `active`
/// (the box: its windows' groups, boards and order are the box's, and viewers send intents).
package struct LayoutState: Codable, Sendable, Equatable {
    package var mode: String
    package var generation: Int
    /// The Mac whose export made it active, by its name.
    package var by: String?
    /// D16: an older kore-host ran since the switch: the box's layout stays, and a Mac may fill
    /// gaps from its legacy layout (`layout.import` with `fill`).
    package var refill: Bool?
    /// Box folders hidden from viewers' recents for the box.
    package var forgotten: [String]?

    package init(mode: String, generation: Int, by: String? = nil, refill: Bool? = nil, forgotten: [String]? = nil) {
        self.mode = mode
        self.generation = generation
        self.by = by
        self.refill = refill
        self.forgotten = forgotten
    }

    package var active: Bool { mode == "active" }
}

/// A board in a box window (F37): a tab of its own whose sections hold chats, as the Mac's board
/// tab keeps them (`LinkTab.Board`). Kept by the box from the switch on (S6, D4 C: on the Mac and
/// the phone alike); refused before it.
package struct LayoutBoard: Codable, Sendable, Equatable {
    package var tabId: String
    package var title: String
    package var board: LinkTab.Board

    package init(tabId: String, title: String, board: LinkTab.Board) {
        self.tabId = tabId
        self.title = title
        self.board = board
    }

    var plain: Bool {
        LinkPolicy.plainID(tabId) && title.utf8.count <= 256 && board.sections.count <= LayoutExport.tabsMax
            && board.sections.allSatisfy { LinkPolicy.plainID($0.id) && $0.name.utf8.count <= 256 && $0.chatIds.allSatisfy { LinkPolicy.plainID($0) } }
    }
}

/// A box chat's reminder as the Mac keeps it for its tab.
package struct LayoutReminder: Codable, Sendable, Equatable {
    package var chatId: String
    package var reminder: LinkReminder

    package init(chatId: String, reminder: LinkReminder) {
        self.chatId = chatId
        self.reminder = reminder
    }
}

/// A message a Mac holds for a box chat (`HeldSend`), as an export carries it: its id (the box
/// takes each once), when it was sent (its place among the box's own), its text, its sender
/// (another chat's; nil: the owner's) and how many files it has (those stay on the Mac: refused).
package struct LayoutHeld: Codable, Sendable, Equatable {
    package var chatId: String
    package var id: String
    package var text: String
    package var at: Int64
    package var sender: MessageSender?
    package var files: Int?

    package init(chatId: String, id: String, text: String, at: Int64, sender: MessageSender? = nil, files: Int? = nil) {
        self.chatId = chatId
        self.id = id
        self.text = text
        self.at = at
        self.sender = sender
        self.files = files
    }

    var plain: Bool { LinkPolicy.plainID(chatId) && LinkPolicy.plainID(id) && text.utf8.count <= ArsenalRules.textMax && at > 0 }

    /// Why a held message with files stays on the Mac.
    package static let filesStay = "Its files are on the Mac: send it from there."

    /// As the box's queue holds it.
    package var send: HeldSend {
        HeldSend(id: id, text: text, sender: sender, at: Date(timeIntervalSince1970: Double(at) / 1000))
    }
}

/// What the box does with each item of an export: takes it, keeps its own (newer, made on the
/// box), or refuses it, saying why.
package struct LayoutReceipt: Codable, Sendable, Equatable {
    package enum Outcome: String, Codable, Sendable { case take, keepBox, refuse }

    package struct Item: Codable, Sendable, Equatable {
        /// `window`, `board`, `reminder` or `held`.
        package var kind: String
        /// The window's folder, the board's tab, the reminder's chat, the held message's id.
        package var ref: String
        package var outcome: Outcome
        package var why: String?

        package init(kind: String, ref: String, outcome: Outcome, why: String? = nil) {
            self.kind = kind
            self.ref = ref
            self.outcome = outcome
            self.why = why
        }
    }

    package var export: String
    package var dryRun: Bool
    package var items: [Item]
    /// A switch's: the generation it made.
    package var generation: Int?

    package init(export: String, dryRun: Bool, items: [Item], generation: Int? = nil) {
        self.export = export
        self.dryRun = dryRun
        self.items = items
        self.generation = generation
    }
}

/// `layout.import`'s answer: the receipt, or why not.
package struct LayoutResult: Codable, Sendable, Equatable {
    package var t = "result"
    package var id: String
    package var ok: Bool
    package var code: ResultCode?
    package var message: String?
    package var receipt: LayoutReceipt?
    /// `layout.rollback`'s: the box's layout as it was, for the Mac's own keys (reminders included).
    package var layout: LayoutExport?

    package init(id: String, ok: Bool, code: ResultCode? = nil, message: String? = nil, receipt: LayoutReceipt? = nil, layout: LayoutExport? = nil) {
        self.id = id
        self.ok = ok
        self.code = code
        self.message = message
        self.receipt = receipt
        self.layout = layout
    }

    /// D17: why the switch waits.
    package static func olderMac(_ name: String) -> String { "Kore on \(name) is older: update it first, then switch this box's layout." }
    /// D15: the box lays out its windows already.
    package static func choose(_ by: String?) -> String {
        "This box lays out its windows already\(by.map { " (from \($0))" } ?? ""): keep its layout, or this Mac's?"
    }
    /// D17: a layout change from a device whose Kore is older than the switch.
    package static let updateKore = "This box lays out its windows now: update Kore on this device to change them."
    /// Before the switch, box windows' layout is each Mac's.
    package static let notYet = "This box's windows are laid out on each Mac until the layout switch."
    /// `layout.rollback`'s one line on what stays.
    package static let rolledBack = "Back to each Mac's layout. Held messages and asks stay on the box with their chats."
}
