import Foundation
import src

package struct LayoutExport: Codable, Sendable, Equatable {
    package var export: String
    package var dryRun: Bool
    package var windows: [LayoutWindow]
    package var reminders: [LayoutReminder]?
    package var held: [LayoutHeld]?
    package var box: String?
    package var keep: Keep?
    package var fill: Bool?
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

    package static let cap = "layout"
    package static let authorityCap = "layout-authority"

    package static let windowsMax = 64
    package static let tabsMax = 500
    package static let heldMax = 1000

    package var plain: Bool {
        guard LinkPolicy.plainID(export), windows.count <= Self.windowsMax, (reminders?.count ?? 0) <= Self.windowsMax * Self.tabsMax,
            (held?.count ?? 0) <= Self.heldMax, box.map(LinkPolicy.plainID) ?? true, (forgotten?.count ?? 0) <= Self.tabsMax,
            (forgotten ?? []).allSatisfy(LayoutWindow.plainFolder)
        else { return false }
        return windows.allSatisfy(\.plain) && (reminders ?? []).allSatisfy { LinkPolicy.plainID($0.chatId) && $0.reminder.plain }
            && (held ?? []).allSatisfy(\.plain)
    }
}

package struct LayoutWindow: Codable, Sendable, Equatable {
    package var folder: String
    package var chatIds: [String]
    package var boards: [LayoutBoard]?
    package var editedAt: Int64
    package var groups: [LayoutGroup]?
    package var order: [String]?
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

    package static func chatTab(_ chatId: String) -> String { "t_" + chatId }

    static func plainFolder(_ folder: String) -> Bool { folder.hasPrefix("/") && !folder.contains("\0") && folder.utf8.count <= 4096 }

    var plain: Bool {
        Self.plainFolder(folder) && chatIds.count <= LayoutExport.tabsMax
            && chatIds.allSatisfy { LinkPolicy.plainID($0) } && (boards ?? []).count <= LayoutExport.tabsMax && (boards ?? []).allSatisfy(\.plain)
            && (groups ?? []).count <= LayoutExport.tabsMax && (groups ?? []).allSatisfy(\.plain)
            && (order ?? []).count <= 2 * LayoutExport.tabsMax && (order ?? []).allSatisfy { LinkPolicy.plainID($0) }
    }
}

package struct LayoutGroup: Codable, Sendable, Equatable {
    package var id: String
    package var name: String
    package var color: String
    package var folded: Bool
    package var tabIds: [String]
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

    package var link: LinkGroup { LinkGroup(id: id, name: name, color: color, folded: folded, madeBy: madeBy) }

    package static let colors = ArsenalStrip.colors
}

package struct LayoutState: Codable, Sendable, Equatable {
    package var mode: String
    package var generation: Int
    package var by: String?
    package var refill: Bool?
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

package struct LayoutReminder: Codable, Sendable, Equatable {
    package var chatId: String
    package var reminder: LinkReminder

    package init(chatId: String, reminder: LinkReminder) {
        self.chatId = chatId
        self.reminder = reminder
    }
}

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

    package static let filesStay = "Its files are on the Mac: send it from there."

    package var send: HeldSend {
        HeldSend(id: id, text: text, sender: sender, at: Date(timeIntervalSince1970: Double(at) / 1000))
    }
}

package struct LayoutReceipt: Codable, Sendable, Equatable {
    package enum Outcome: String, Codable, Sendable { case take, keepBox, refuse }

    package struct Item: Codable, Sendable, Equatable {
        package var kind: String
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
    package var generation: Int?

    package init(export: String, dryRun: Bool, items: [Item], generation: Int? = nil) {
        self.export = export
        self.dryRun = dryRun
        self.items = items
        self.generation = generation
    }
}

package struct LayoutResult: Codable, Sendable, Equatable {
    package var t = "result"
    package var id: String
    package var ok: Bool
    package var code: ResultCode?
    package var message: String?
    package var receipt: LayoutReceipt?
    package var layout: LayoutExport?

    package init(id: String, ok: Bool, code: ResultCode? = nil, message: String? = nil, receipt: LayoutReceipt? = nil, layout: LayoutExport? = nil) {
        self.id = id
        self.ok = ok
        self.code = code
        self.message = message
        self.receipt = receipt
        self.layout = layout
    }

    package static func olderMac(_ name: String) -> String { "Kore on \(name) is older: update it first, then switch this box's layout." }
    package static func choose(_ by: String?) -> String {
        "This box lays out its windows already\(by.map { " (from \($0))" } ?? ""): keep its layout, or this Mac's?"
    }
    package static let updateKore = "This box lays out its windows now: update Kore on this device to change them."
    package static let notYet = "This box's windows are laid out on each Mac until the layout switch."
    package static let rolledBack = "Back to each Mac's layout. Held messages and asks stay on the box with their chats."
}
