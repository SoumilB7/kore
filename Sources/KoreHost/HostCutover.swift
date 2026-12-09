import Foundation
import LinkProtocol
import src

/// The layout switch (0.3.14 S6, the replica plan's §6; F5, M4, M5, M6, M7, D15, D16, D17): one
/// box transaction, made from the owner's Mac. The export is kept first (`cutover.json`), so a
/// switch cut short finishes at the next start; then each item is taken by §6's precedence (box
/// tombstones, a window changed on the box since, the Mac's, defaults), reminders take their slots
/// (armed only once committed, M4), held messages are drained once each (M5), and the authority
/// goes active under a new generation with the receipt kept under the export's id (the same id
/// again gets it back). Refused while an older Mac is linked (D17); a second Mac is asked which
/// layout to keep (D15). `layout.rollback` gives it all back to the Macs (M6, D16).
struct PendingCutover: Codable {
    var export: LayoutExport
    var by: String
}

/// Receipts of switches made, by export id, the last few.
struct CutoverReceipts: Codable {
    static let kept = 16
    var version = 1
    var receipts: [LayoutReceipt]
}

extension HostLayoutStore {
    var pendingURL: URL { authorityURL.deletingLastPathComponent().appendingPathComponent("cutover.json") }
    var receiptsURL: URL { authorityURL.deletingLastPathComponent().appendingPathComponent("layout-receipts.json") }

    /// The export kept before anything is taken: false when it couldn't be (nothing is taken).
    func beginCutover(_ pending: PendingCutover) -> Bool { Self.save(pending, extra: [:], to: pendingURL) }

    /// A switch a restart cut short.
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
    /// A Mac linked now whose Kore is older than the switch (D17).
    var olderMac: LinkClient? {
        connections.first { $0.proven && $0.routes && !$0.isPhone && !$0.caps.contains(LayoutExport.authorityCap) }
    }

    /// `layout.import`: a dry run's receipt, or the switch. `from`: the link it came on (none: the
    /// box's own, tests).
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

    /// A folder this box serves, as it keeps it, for one an export names.
    func served(_ folder: String) -> String? {
        config.folders.first { Self.standard($0) == Self.standard(folder) && !HostConfig.missing($0) }
    }

    /// The switch, from its kept export: every step can run again (a restart mid-way), taking
    /// nothing twice.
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
        // Reminders (M4): a slot the box holds already (set or cleared there, or taken by a
        // switch cut short) is the box's; else the Mac's, armed below once committed.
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

    /// A switch a restart cut short finishes as it was kept.
    func finishCutover() {
        guard let pending = layoutStore.pendingCutover() else { return }
        HostJournal.note("layout switch resumed", ["export": pending.export.export])
        commitCutover(pending.export, by: pending.by)
    }

    /// `layout.rollback` (M6, D16): the box's layout given back, for the Macs' own keys; its
    /// reminders disarmed first (each Mac arms them again from these values); the held messages
    /// and asks stay with their chats on the box.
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

    /// The box's layout now, as an export: its windows, its reminders, its forgotten recents.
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

    /// `chat.reminder` (F12, D9): a viewer sets or clears a box chat's reminder, once the box
    /// keeps them.
    func chatReminder(_ args: ControlArgs, id: String) -> LinkMessage.Result {
        guard layoutActive else { return .init(id: id, ok: false, code: .invalid, message: LayoutResult.notYet) }
        guard let hc = args.chatId.flatMap(chat) else { return .init(id: id, ok: false, code: .goneChat, message: "No such chat on this box.") }
        setReminder(hc, args.reminder)
        return .init(id: id, ok: true)
    }

    /// Who lays out the windows changed: every viewer gets the windows, the chats (their
    /// reminders) and the layout state.
    func broadcastLayout() {
        broadcast(windows: true, chats: chats)
        let rev = revs.note(extras: true)
        for connection in provenClients where connection.takesPushes() {
            connection.send(.delta(rev: connection.sent(rev), windows: nil, chats: nil, removed: nil, extras: switchExtras))
        }
    }
}
