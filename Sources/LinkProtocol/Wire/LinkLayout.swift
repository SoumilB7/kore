import Foundation
import src

/// 0.3.14 (S4; §6 of the replica plan): a Mac's layout of a box's windows as it would hand it to
/// the box at the layout switch (S6), and the box's receipt per item. Until then only a dry run
/// (`layout.import {layout: {dryRun: true}}`): the box says what it would take, keep or refuse,
/// and writes nothing but that it ran.
package struct LayoutExport: Codable, Sendable, Equatable {
    /// The export's id: the same one again gets the same receipt (S6).
    package var export: String
    package var dryRun: Bool
    package var windows: [LayoutWindow]
    /// Box chats' reminders this Mac keeps (F17's `BoxReminders`), one slot per chat (F42).
    package var reminders: [LayoutReminder]?
    /// Messages this Mac holds for box chats (F18): drained into each chat's queue on the box at
    /// the switch, each taken once by its id.
    package var held: [LayoutHeld]?

    package init(export: String, dryRun: Bool = true, windows: [LayoutWindow], reminders: [LayoutReminder]? = nil, held: [LayoutHeld]? = nil) {
        self.export = export
        self.dryRun = dryRun
        self.windows = windows
        self.reminders = reminders
        self.held = held
    }

    /// In a welcome's caps: the box takes `layout.import` (a dry run).
    package static let cap = "layout"

    /// Windows one call may carry, and tabs in each (F42).
    package static let windowsMax = 64
    package static let tabsMax = 500
    /// Held messages one call may carry, over all its chats.
    package static let heldMax = 1000

    /// Within bounds, every id and name one plain line.
    package var plain: Bool {
        guard LinkPolicy.plainID(export), windows.count <= Self.windowsMax, (reminders?.count ?? 0) <= Self.windowsMax * Self.tabsMax,
            (held?.count ?? 0) <= Self.heldMax
        else { return false }
        return windows.allSatisfy(\.plain) && (reminders ?? []).allSatisfy { LinkPolicy.plainID($0.chatId) && $0.reminder.plain }
            && (held ?? []).allSatisfy(\.plain)
    }
}

/// One window of a box as a Mac lays it out: its folder on the box, its chats' tabs in order, its
/// boards (F37), and when the Mac last changed it (ms since 1970, the Mac's clock: compared only
/// with the box's own `editedAt` for the same window at the switch, M7).
package struct LayoutWindow: Codable, Sendable, Equatable {
    package var folder: String
    package var chatIds: [String]
    package var boards: [LayoutBoard]?
    package var editedAt: Int64

    package init(folder: String, chatIds: [String], boards: [LayoutBoard]? = nil, editedAt: Int64) {
        self.folder = folder
        self.chatIds = chatIds
        self.boards = boards
        self.editedAt = editedAt
    }

    var plain: Bool {
        folder.hasPrefix("/") && !folder.contains("\0") && folder.utf8.count <= 4096 && chatIds.count <= LayoutExport.tabsMax
            && chatIds.allSatisfy { LinkPolicy.plainID($0) } && (boards ?? []).count <= LayoutExport.tabsMax && (boards ?? []).allSatisfy(\.plain)
    }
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

    /// Why a box window keeps no board yet.
    package static let notYet = "Boards come to box windows with the layout switch."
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

    package init(export: String, dryRun: Bool, items: [Item]) {
        self.export = export
        self.dryRun = dryRun
        self.items = items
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

    package init(id: String, ok: Bool, code: ResultCode? = nil, message: String? = nil, receipt: LayoutReceipt? = nil) {
        self.id = id
        self.ok = ok
        self.code = code
        self.message = message
        self.receipt = receipt
    }

    package static let dryRunOnly = "Only a dry run until the layout switch: nothing was taken."
}
