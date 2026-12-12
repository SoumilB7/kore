import Foundation
import LinkProtocol
import src

struct PendingCutover: Codable {
    var export: LayoutExport
    var by: String
}

struct CutoverReceipts: Codable {
    static let kept = 16
    var version = 1
    var receipts: [LayoutReceipt]
}

extension HostLayoutStore {
    var pendingURL: URL { authorityURL.deletingLastPathComponent().appendingPathComponent("cutover.json") }
    var receiptsURL: URL { authorityURL.deletingLastPathComponent().appendingPathComponent("layout-receipts.json") }

    func beginCutover(_ pending: PendingCutover) -> Bool { Self.save(pending, extra: [:], to: pendingURL) }

    func pendingCutover() -> PendingCutover? {
        switch Self.read(pendingURL, as: PendingCutover.self) {
        case .missing: return nil
        case .bad:
            HostJournal.note("state rebuilt", ["files": Self.setAside(pendingURL, at: now())])
            return nil
        case .read(let pending, _): return pending
        }
    }

    func endCutover() { try? FileManager.default.removeItem(at: pendingURL) }

    func receipt(_ export: String) -> LayoutReceipt? {
        guard case .read(let kept, _) = Self.read(receiptsURL, as: CutoverReceipts.self) else { return nil }
        return kept.receipts.last { $0.export == export }
    }

    func keep(_ receipt: LayoutReceipt) {
        var kept: [LayoutReceipt] = []
        if case .read(let file, _) = Self.read(receiptsURL, as: CutoverReceipts.self) { kept = file.receipts.filter { $0.export != receipt.export } }
        kept.append(receipt)
        Self.save(CutoverReceipts(receipts: Array(kept.suffix(CutoverReceipts.kept))), extra: [:], to: receiptsURL)
    }
}

extension HostDaemon {
    var olderMac: LinkClient? {
        connections.first { $0.proven && $0.routes && !$0.isPhone && !$0.caps.contains(LayoutExport.authorityCap) }
    }

    func layoutImport(_ export: LayoutExport, id: String, from client: LinkClient? = nil) -> LayoutResult {
        func fail(_ code: ResultCode, _ message: String) -> LayoutResult { LayoutResult(id: id, ok: false, code: code, message: message) }
        guard !export.dryRun else {
            let receipt = layoutStore.dryRun(
                export, serves: { served($0) != nil }, has: { chat($0) != nil }, holds: { chatId, id in heldRecord(chatId)?.holds(id) ?? false })
            return LayoutResult(id: id, ok: true, receipt: receipt)
        }
        guard client?.isPhone != true else { return fail(.deniedControl, "The layout switch is made from the owner's Mac.") }
        if let box = export.box, let mine = deviceId, box != mine { return fail(.invalid, "That layout was made for another box.") }
        if let kept = layoutStore.receipt(export.export) { return LayoutResult(id: id, ok: true, receipt: kept) }
        if let older = olderMac { return fail(.busy, LayoutResult.olderMac(older.shownName)) }
        if layoutActive, export.fill != true, export.keep == nil { return fail(.choose, LayoutResult.choose(layoutStore.authority.by)) }
        let by = client?.shownName ?? "the Mac"
        guard layoutStore.beginCutover(PendingCutover(export: export, by: by)) else {
            return fail(.busy, "The box couldn't keep the switch, so nothing was taken: try again.")
        }
        return LayoutResult(id: id, ok: true, receipt: commitCutover(export, by: by))
    }

    func served(_ folder: String) -> String? {
        config.folders.first { Self.standard($0) == Self.standard(folder) && !HostConfig.missing($0) }
    }

    @discardableResult
    func commitCutover(_ export: LayoutExport, by: String) -> LayoutReceipt {
        var items: [LayoutReceipt.Item] = []
        var layout = layoutStore.layout
        let tombstones = Set(layout.deletedGroups ?? [])
        for window in export.windows {
            guard let folder = served(window.folder) else {
                items.append(.init(kind: "window", ref: window.folder, outcome: .refuse, why: "Not a folder this box serves."))
                continue
            }
            let windowId = Self.windowID(folder)
            let own = layout.windows.first { $0.id == windowId }
            let keepBox: String? =
                if export.fill == true, let own, own.byBox == true || own.arranged { "The box's own." }
                else if export.keep == .box, own != nil { "The box's own." }
                else if let own, own.byBox == true, own.editedAt > window.editedAt { "Changed on the box since." }
                else { nil }
            if let keepBox {
                items.append(.init(kind: "window", ref: window.folder, outcome: .keepBox, why: keepBox))
                continue
            }
            let present = Set(chats.filter { Self.standard($0.record.folder) == Self.standard(folder) }.map(\.id))
            let named = Set(window.chatIds + (window.boards ?? []).flatMap { $0.board.sections.flatMap(\.chatIds) })
            let missing = named.subtracting(present).count
            var taken = BoxLayout.Window(
                id: windowId, folder: folder, chatIds: window.chatIds.filter(present.contains), boards: window.boards, editedAt: window.editedAt,
                groups: window.groups?.filter { !tombstones.contains($0.id) }, order: window.order)
            taken.prune(alive: present)
            if let i = layout.windows.firstIndex(where: { $0.id == windowId }) { layout.windows[i] = taken } else { layout.windows.append(taken) }
            if let open = window.open { setClosed(folder, !open, broadcast: false) }
            items.append(.init(kind: "window", ref: window.folder, outcome: .take, why: missing > 0 ? "\(missing) of its chats aren't on the box." : nil))
            for board in taken.boards ?? [] { items.append(.init(kind: "board", ref: board.tabId, outcome: .take)) }
        }
        if export.keep != .box, let forgotten = export.forgotten { layout.forgotten = forgotten.compactMap(served) }
        layoutStore.change { $0 = layout }
        for item in export.reminders ?? [] {
            guard let hc = chat(item.chatId) else {
                items.append(.init(kind: "reminder", ref: item.chatId, outcome: .refuse, why: "No such chat on the box."))
                continue
            }
            if hc.record.reminderGen != nil {
                items.append(.init(kind: "reminder", ref: item.chatId, outcome: .keepBox, why: "Set on the box since."))
                continue
            }
            hc.setReminderSlot(item.reminder, gen: 1)
            try? hc.saveRecord()
            items.append(.init(kind: "reminder", ref: item.chatId, outcome: .take))
        }
        items += drainHeld(export.held ?? [])
        layoutStore.setAuthority { authority in
            authority.mode = .active
            authority.generation += 1
            authority.by = by
            authority.export = export.export
            authority.refill = nil
        }
        let receipt = LayoutReceipt(export: export.export, dryRun: false, items: items, generation: layoutStore.authority.generation)
        layoutStore.keep(receipt)
        layoutStore.endCutover()
        let count = { (outcome: LayoutReceipt.Outcome) in "\(items.filter { $0.outcome == outcome }.count)" }
        HostJournal.note(
            "layout switch",
            ["export": export.export, "by": by, "generation": "\(receipt.generation ?? 0)", "take": count(.take), "keep": count(.keepBox), "refuse": count(.refuse)])
        broadcastLayout()
        return receipt
    }

    func finishCutover() {
        guard let pending = layoutStore.pendingCutover() else { return }
        HostJournal.note("layout switch resumed", ["export": pending.export.export])
        commitCutover(pending.export, by: pending.by)
    }

    func layoutRollback(id: String, from client: LinkClient? = nil) -> LayoutResult {
        guard client?.isPhone != true else { return LayoutResult(id: id, ok: false, code: .deniedControl, message: "Only the owner's Mac takes the layout back.") }
        guard layoutActive else { return LayoutResult(id: id, ok: false, code: .invalid, message: "This box doesn't lay out its windows.") }
        let values = layoutExport()
        for hc in chats where hc.record.reminderGen != nil {
            hc.setReminderSlot(hc.record.reminder, gen: nil)
            try? hc.saveRecord()
        }
        layoutStore.setAuthority { authority in
            authority.mode = .legacy
            authority.generation += 1
            authority.by = nil
            authority.export = nil
            authority.refill = nil
        }
        HostJournal.note("layout rollback", ["by": client?.shownName ?? "the box", "generation": "\(layoutStore.authority.generation)"])
        broadcastLayout()
        return LayoutResult(id: id, ok: true, message: LayoutResult.rolledBack, layout: values)
    }

    func layoutExport() -> LayoutExport {
        let windows = layoutStore.layout.windows.map { window in
            LayoutWindow(
                folder: window.folder, chatIds: window.chatIds, boards: window.boards, editedAt: window.editedAt, groups: window.groups,
                order: window.order, open: isClosed(window.folder) ? false : nil)
        }
        let reminders = chats.compactMap { hc in
            hc.record.reminderGen != nil ? hc.record.reminder.map { LayoutReminder(chatId: hc.id, reminder: $0) } : nil
        }
        return LayoutExport(
            export: "box-\(layoutStore.authority.generation)", dryRun: false, windows: windows, reminders: reminders.isEmpty ? nil : reminders,
            box: deviceId, forgotten: layoutStore.layout.forgotten)
    }

    func chatReminder(_ args: ControlArgs, id: String) -> LinkMessage.Result {
        guard layoutActive else { return .init(id: id, ok: false, code: .invalid, message: LayoutResult.notYet) }
        guard let hc = args.chatId.flatMap(chat) else { return .init(id: id, ok: false, code: .goneChat, message: "No such chat on this box.") }
        setReminder(hc, args.reminder)
        return .init(id: id, ok: true)
    }

    func broadcastLayout() {
        broadcast(windows: true, chats: chats)
        let rev = revs.note(extras: true)
        for connection in provenClients where connection.takesPushes() {
            connection.send(.delta(rev: connection.sent(rev), windows: nil, chats: nil, removed: nil, extras: switchExtras))
        }
    }
}
