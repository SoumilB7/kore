import Foundation
import LinkProtocol
import src

/// Who lays out a box's windows (0.3.14, S4; the replica plan's §6, INV-13, INV-14, F24, F29, L4):
/// `legacy` (the Mac, as before), `frozen` (a switch under way) or `active` (the box), with a
/// generation the switch moves on, and the kore-host version that last wrote it. In its own file
/// beside `chats/`, which an older kore-host never reads or rewrites. Until the switch (S6) it
/// stays `legacy`: the box only records its windows (`BoxLayout`) and the last dry run.
package struct BoxAuthority: Codable, Equatable, Sendable {
    package enum Mode: String, Codable, Sendable { case legacy, frozen, active }

    package var mode: Mode
    package var generation: Int
    package var writer: String
    /// The last import dry run, while nothing an older kore-host wrote since makes it stale (L4).
    package var dryRun: DryRun?
    /// S6: the Mac whose export made it active (its name), and that export's id.
    package var by: String?
    package var export: String?
    /// D16: an older kore-host ran since the switch: the box's layout stays, a Mac may fill gaps.
    package var refill: Bool?

    package struct DryRun: Codable, Equatable, Sendable {
        package var export: String
        package var at: Int64
        package var writer: String
        package var taken: Int
        package var kept: Int
        package var refused: Int
    }

    package static func legacy(_ writer: String) -> BoxAuthority { BoxAuthority(mode: .legacy, generation: 0, writer: writer) }
}

/// The box's windows as it keeps them (`windows.json`, versioned): each one's folder, its chats in
/// order, its boards (F37) and when it last changed (`editedAt`, kept on every write, M7).
/// Dormant until the switch: made from the box's own state, every entry a default (`byBox` nil),
/// which never beats a Mac's layout.
package struct BoxLayout: Codable, Equatable, Sendable {
    package static let current = 1

    package var version: Int
    package var windows: [Window]
    /// S6: box folders hidden from viewers' recents for the box.
    package var forgotten: [String]?
    /// S6: groups deleted on the box since the switch (its tombstones): an import never brings
    /// them back (§6).
    package var deletedGroups: [String]?

    package struct Window: Codable, Equatable, Sendable {
        package var id: String
        package var folder: String
        /// Its chats with a tab, in order (a chat on a board has none).
        package var chatIds: [String]
        package var boards: [LayoutBoard]?
        package var editedAt: Int64
        /// Made on the box (S6 on), not a default.
        package var byBox: Bool?
        /// S6: its tab groups, and every tab in order (chats' `LayoutWindow.chatTab`, boards').
        package var groups: [LayoutGroup]?
        package var order: [String]?

        package init(
            id: String, folder: String, chatIds: [String], boards: [LayoutBoard]? = nil, editedAt: Int64, byBox: Bool? = nil, groups: [LayoutGroup]? = nil,
            order: [String]? = nil
        ) {
            self.id = id
            self.folder = folder
            self.chatIds = chatIds
            self.boards = boards
            self.editedAt = editedAt
            self.byBox = byBox
            self.groups = groups
            self.order = order
        }

        /// The same window, whenever it changed.
        func same(_ other: Window) -> Bool {
            id == other.id && folder == other.folder && chatIds == other.chatIds && boards == other.boards && groups == other.groups && order == other.order
        }

        /// Something only a layout holds: lost if the window were made again from the chats.
        var arranged: Bool { !(boards ?? []).isEmpty || !(groups ?? []).isEmpty || order != nil }
    }

    package init(windows: [Window]) {
        version = Self.current
        self.windows = windows
    }
}

/// A window close under way (F23): the window's folder and the exact chats checked for it, kept
/// before any is closed, so a close cut short by a crash finishes as checked at the next start.
package struct CloseBatch: Codable, Equatable, Sendable {
    package var folder: String
    package var chatIds: [String]
    package var at: Int64
}

/// The box's layout files: read at start, kept current, never deciding anything before the switch.
/// A file that doesn't read is kept aside (`.bad-<ms>`), said in one journal line and the link's
/// `stateNote` (F24); the layout is made again from the box's chats, the authority loads as
/// `legacy` (the least it can be, INV-13). Fields a newer kore-host wrote are kept (INV-14).
@MainActor
package final class HostLayoutStore {
    let authorityURL: URL
    let windowsURL: URL
    let batchURL: URL
    /// `windows.json` as last written whole (D14): what a lost or unreadable one is restored from.
    let backupURL: URL
    let writer: String
    let now: () -> Int64
    package private(set) var authority: BoxAuthority
    package private(set) var layout = BoxLayout(windows: [])
    /// One line while state found unreadable this run was rebuilt.
    package private(set) var note: String?
    private var authorityExtra: [String: Any] = [:]
    private var layoutExtra: [String: Any] = [:]

    init(state: URL, writer: String, now: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }) {
        authorityURL = state.appendingPathComponent("authority.json")
        windowsURL = state.appendingPathComponent("windows.json")
        batchURL = state.appendingPathComponent("close-batch.json")
        backupURL = state.appendingPathComponent("windows.json.prev")
        self.writer = writer
        self.now = now
        authority = .legacy(writer)
    }

    /// Reads both files. `windows`: the box's windows now, from its chats, for a layout missing,
    /// unreadable or stale. `stale`: something an older kore-host wrote since these files were
    /// last written (L4): the dry run is forgotten and the layout made again. Whether
    /// `authority.json` was here already (false: the first run that keeps it).
    @discardableResult
    func load(windows: [BoxLayout.Window], stale: (Bool) -> Bool) -> Bool {
        var bad: [String] = []
        let had: Bool
        switch Self.read(authorityURL, as: BoxAuthority.self) {
        case .missing:
            had = false
        case .bad:
            had = true
            bad.append(Self.setAside(authorityURL, at: now()))
        case .read(let kept, let extra):
            had = true
            authority = kept
            authorityExtra = extra
        }
        var rebuild = false
        var restored = false
        switch Self.read(windowsURL, as: BoxLayout.self) {
        case .missing:
            // Lost (D14): its last good copy first, else made again from the chats.
            if case .read(let kept, let extra) = Self.read(backupURL, as: BoxLayout.self) {
                (layout, layoutExtra, restored) = (kept, extra, true)
            } else {
                rebuild = true
            }
        case .bad:
            bad.append(Self.setAside(windowsURL, at: now()))
            if case .read(let kept, let extra) = Self.read(backupURL, as: BoxLayout.self) {
                (layout, layoutExtra, restored) = (kept, extra, true)
            } else {
                rebuild = true
            }
        case .read(let kept, let extra) where kept.version <= BoxLayout.current:
            layout = kept
            layoutExtra = extra
        case .read(let kept, let extra):
            // A newer kore-host's layout: kept as it is, never written by this one.
            layout = kept
            layoutExtra = extra
        }
        if stale(had) {
            HostJournal.note("layout stale", ["why": "an older kore-host wrote since", "dryRun": authority.dryRun == nil ? "none" : "forgotten"])
            authority.dryRun = nil
            // D16: laid out by the box, its layout stays; a Mac's legacy one fills the gaps.
            if authority.mode == .active { authority.refill = true } else { rebuild = true }
        }
        if !bad.isEmpty || restored {
            note = restored && !rebuild ? Self.restoredNote : Self.rebuiltNote
            HostJournal.note(restored && !rebuild ? "state restored" : "state rebuilt", ["files": bad.joined(separator: ","), "from": restored ? backupURL.lastPathComponent : "chats"])
        }
        let at = now()
        if rebuild, layout.version <= BoxLayout.current {
            layout = BoxLayout(windows: windows.map { $0.with(editedAt: at) })
            saveLayout()
        } else if restored, layout.version <= BoxLayout.current {
            saveLayout()
        }
        authority.writer = writer
        saveAuthority()
        return had
    }

    /// The box's windows changed: the file follows, each changed window's `editedAt` moved on.
    /// A window's groups, boards and order stay, less the chats closed since (`alive`: every open
    /// chat); a closed window keeps them for when it opens again. Once the box lays out its
    /// windows, a change is the box's own (`byBox`).
    func noteWindows(_ windows: [BoxLayout.Window], alive: Set<String>) {
        guard layout.version <= BoxLayout.current else { return }
        let before = Dictionary(layout.windows.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let at = now()
        let byBox = authority.mode == .active ? true : nil
        var next = windows.map { window -> BoxLayout.Window in
            guard var old = before[window.id] else {
                var made = window.with(editedAt: at)
                made.byBox = byBox
                return made
            }
            let was = old
            old.folder = window.folder
            if old.arranged {
                // Its tab order is the layout's own: only chats opened or closed change it.
                let now = Set(window.chatIds)
                let had = Set(old.chatIds)
                old.chatIds = old.chatIds.filter(now.contains) + window.chatIds.filter { !had.contains($0) }
            } else {
                old.chatIds = window.chatIds
            }
            old.prune(alive: alive)
            guard !old.same(was) else { return was }
            old.editedAt = at
            old.byBox = byBox ?? old.byBox
            return old
        }
        let shown = Set(next.map(\.id))
        for old in layout.windows where !shown.contains(old.id) && old.arranged {
            var kept = old
            kept.prune(alive: alive)
            next.append(kept)
        }
        guard next != layout.windows else { return }
        layout.windows = next
        saveLayout()
    }

    /// A change to the layout itself (S6: an intent, the switch): `editedAt` is the caller's.
    func change(_ edit: (inout BoxLayout) -> Void) {
        guard layout.version <= BoxLayout.current else { return }
        edit(&layout)
        saveLayout()
    }

    /// S6: the authority as the switch, a rollback or a start leaves it; kept, and said to every
    /// viewer by the caller.
    func setAuthority(_ edit: (inout BoxAuthority) -> Void) {
        edit(&authority)
        authority.writer = writer
        saveAuthority()
        modeChanged?()
    }

    /// A Mac's export as the switch would take it (§6's precedence, M7): box tombstones (none
    /// before the switch), then a window the box made and changed after the Mac's, then the Mac's.
    /// A folder the box doesn't serve, a reminder for a chat it doesn't have, and every board
    /// (until the switch, F37) are refused. A dry run writes only that it ran.
    /// A held message is taken once (F18): one the chat holds or held already is the box's.
    func dryRun(_ export: LayoutExport, serves: (String) -> Bool, has: (String) -> Bool, holds: (String, String) -> Bool) -> LayoutReceipt {
        let mine = Dictionary(layout.windows.map { ($0.folder, $0) }, uniquingKeysWith: { a, _ in a })
        var items: [LayoutReceipt.Item] = []
        for window in export.windows {
            if !serves(window.folder) {
                items.append(.init(kind: "window", ref: window.folder, outcome: .refuse, why: "Not a folder this box serves."))
                continue
            }
            let own = mine[window.folder]
            if export.fill == true, let own, own.byBox == true || own.arranged {
                items.append(.init(kind: "window", ref: window.folder, outcome: .keepBox, why: "The box's own."))
            } else if export.keep == .box, own != nil {
                items.append(.init(kind: "window", ref: window.folder, outcome: .keepBox, why: "The box's own."))
            } else if let own, own.byBox == true, own.editedAt > window.editedAt {
                items.append(.init(kind: "window", ref: window.folder, outcome: .keepBox, why: "Changed on the box since."))
            } else {
                let missing = window.chatIds.filter { !has($0) }.count
                items.append(.init(kind: "window", ref: window.folder, outcome: .take, why: missing > 0 ? "\(missing) of its chats aren't on the box." : nil))
                for board in window.boards ?? [] { items.append(.init(kind: "board", ref: board.tabId, outcome: .take)) }
            }
        }
        for reminder in export.reminders ?? [] {
            items.append(
                has(reminder.chatId)
                    ? .init(kind: "reminder", ref: reminder.chatId, outcome: .take)
                    : .init(kind: "reminder", ref: reminder.chatId, outcome: .refuse, why: "No such chat on the box."))
        }
        for item in export.held ?? [] { items.append(Self.heldOutcome(item, has: has, holds: holds)) }
        let count = { (outcome: LayoutReceipt.Outcome) in items.filter { $0.outcome == outcome }.count }
        authority.dryRun = .init(export: export.export, at: now(), writer: writer, taken: count(.take), kept: count(.keepBox), refused: count(.refuse))
        authority.writer = writer
        saveAuthority()
        HostJournal.note("layout dry run", ["export": export.export, "take": "\(count(.take))", "keep": "\(count(.keepBox))", "refuse": "\(count(.refuse))"])
        return LayoutReceipt(export: export.export, dryRun: true, items: items)
    }

    /// Called once the mode changed (the box's reminders arm or disarm).
    var modeChanged: (() -> Void)?

    /// The switch's commit (S6), or the owner's way back to the Mac's layout: the mode, under a
    /// new generation, kept and journaled.
    func commit(_ mode: BoxAuthority.Mode) {
        authority.mode = mode
        authority.generation += 1
        authority.writer = writer
        saveAuthority()
        HostJournal.note("layout authority", ["mode": mode.rawValue, "generation": "\(authority.generation)"])
        modeChanged?()
    }

    /// What the switch does with one held message: refused for a chat the box doesn't have or
    /// one with files, the box's own when it holds or held it already, else taken.
    static func heldOutcome(_ item: LayoutHeld, has: (String) -> Bool, holds: (String, String) -> Bool) -> LayoutReceipt.Item {
        if !has(item.chatId) { return .init(kind: "held", ref: item.id, outcome: .refuse, why: "No such chat on the box.") }
        if (item.files ?? 0) > 0 { return .init(kind: "held", ref: item.id, outcome: .refuse, why: LayoutHeld.filesStay) }
        if holds(item.chatId, item.id) { return .init(kind: "held", ref: item.id, outcome: .keepBox, why: "On the box already.") }
        return .init(kind: "held", ref: item.id, outcome: .take)
    }

    // MARK: A window close's batch (F23)

    /// Kept before the close: false when it couldn't be (the close doesn't go ahead).
    func begin(_ batch: CloseBatch) -> Bool {
        do {
            try HostChat.write(Self.encoder.encode(batch), batchURL)
            return true
        } catch {
            HostJournal.note("close batch not saved", ["folder": batch.folder, "error": "\(error)"])
            return false
        }
    }

    /// Done: nothing to finish at the next start.
    func end() { try? FileManager.default.removeItem(at: batchURL) }

    /// A close a restart cut short, to finish now (an unreadable one is set aside and journaled).
    func unfinished() -> CloseBatch? {
        switch Self.read(batchURL, as: CloseBatch.self) {
        case .missing: return nil
        case .bad:
            HostJournal.note("state rebuilt", ["files": Self.setAside(batchURL, at: now())])
            return nil
        case .read(let batch, _): return batch
        }
    }

    // MARK: Files

    private func saveAuthority() { Self.save(authority, extra: authorityExtra, to: authorityURL) }

    private func saveLayout() {
        guard Self.save(layout, extra: layoutExtra, to: windowsURL) else { return }
        Self.save(layout, extra: layoutExtra, to: backupURL)
    }

    static let rebuiltNote = "Rebuilt its window list from its chats (a file didn't read; kept aside)"
    static let restoredNote = "Restored its window list from its last good copy"


    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()

    enum Read<T> {
        case missing
        case bad
        /// What it holds, and the fields this kore-host doesn't know.
        case read(T, [String: Any])
    }

    static func read<T: Codable>(_ url: URL, as type: T.Type) -> Read<T> {
        guard let data = try? Data(contentsOf: url) else { return FileManager.default.fileExists(atPath: url.path) ? .bad : .missing }
        guard let value = try? JSONDecoder().decode(T.self, from: data), let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let known = try? JSONSerialization.jsonObject(with: encoder.encode(value)) as? [String: Any]
        else { return .bad }
        return .read(value, raw.filter { known[$0.key] == nil && !Self.optionalKey($0.key, of: value) })
    }

    /// A key this type has but left out (nil): not someone else's field.
    private static func optionalKey(_ key: String, of value: some Any) -> Bool {
        Mirror(reflecting: value).children.contains { $0.label == key }
    }

    /// Written whole (0600, atomically), with the fields kept from a newer kore-host. A failed write
    /// is journaled; the next change writes again.
    @discardableResult
    static func save(_ value: some Encodable, extra: [String: Any], to url: URL) -> Bool {
        do {
            var object = (try JSONSerialization.jsonObject(with: encoder.encode(value)) as? [String: Any]) ?? [:]
            for (key, kept) in extra where object[key] == nil { object[key] = kept }
            try HostChat.write(JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]), url)
            return true
        } catch {
            HostJournal.note("state not saved", ["file": url.lastPathComponent, "error": "\(error)"])
            return false
        }
    }

    /// The unreadable file kept aside, by its new name.
    static func setAside(_ url: URL, at ms: Int64) -> String {
        let aside = url.deletingLastPathComponent().appendingPathComponent("\(url.lastPathComponent).bad-\(ms)")
        try? FileManager.default.moveItem(at: url, to: aside)
        return aside.lastPathComponent
    }
}

extension BoxLayout.Window {
    func with(editedAt: Int64) -> Self {
        var copy = self
        copy.editedAt = editedAt
        return copy
    }

    /// Its tabs' ids: its chats' and its boards'.
    var tabIds: Set<String> { Set(chatIds.map(LayoutWindow.chatTab) + (boards ?? []).map(\.tabId)) }

    /// Chats closed since gone from its boards; tabs gone from its groups and order; a group with
    /// no tab left gone.
    mutating func prune(alive: Set<String>) {
        boards = boards.map { boards in
            boards.map { board in
                var board = board
                board.board.sections = board.board.sections.map { section in
                    var section = section
                    section.chatIds = section.chatIds.filter(alive.contains)
                    return section
                }
                return board
            }
        }
        let tabs = tabIds
        groups = groups.map { groups in
            groups.map { group in
                var group = group
                group.tabIds = group.tabIds.filter(tabs.contains)
                return group
            }.filter { !$0.tabIds.isEmpty }
        }
        order = order.map { $0.filter(tabs.contains) }
    }
}

extension HostDaemon {
    /// The box's windows as `windows.json` keeps them: each one's folder and its chats in order.
    var layoutWindows: [BoxLayout.Window] {
        windows.compactMap { window in
            folder(windowId: window.id).map { BoxLayout.Window(id: window.id, folder: $0, chatIds: window.tabs.compactMap(\.chatId), editedAt: 0) }
        }
    }

    /// At start: the layout files read, stale when a record has no writer mark though the files
    /// were here before (an older kore-host rewrote or made it since, L4); every record marked as
    /// this version's; and a window close a restart cut short finished as it was checked (F23).
    func loadLayout(_ all: [HostChat]) {
        let unmarked = all.filter(\.loadedUnmarked)
        layoutStore.load(windows: layoutWindows) { had in had && !unmarked.isEmpty }
        layoutStore.modeChanged = { [weak self] in self?.armReminders() }
        for chat in unmarked { try? chat.saveRecord() }
        askLedger.load()
        attention.load(state: paths.state, at: layoutStore.now())
        armReminders()
        guard let batch = layoutStore.unfinished() else { return }
        let open = chats.filter { batch.chatIds.contains($0.id) }
        for chat in open { close(chat, prune: false) }
        let saved = setClosed(batch.folder, true, broadcast: false)
        pruneClosed()
        HostJournal.note("window close finished", ["folder": batch.folder, "chats": "\(open.count)", "saved": saved ? "yes" : "no"])
        if saved { layoutStore.end() }
    }

    /// A box chat's held messages and those it took before (`ArsenalRecord`): its live chat's, else
    /// as kept under its session; nil for a chat that never started (it holds none).
    func heldRecord(_ chatId: String) -> ArsenalRecord? {
        guard let hc = chat(chatId) else { return nil }
        if let live = hc.chat { return live.arsenalRecord }
        return hc.record.session.flatMap(ArsenalRecords.read) ?? ArsenalRecord()
    }

    /// The Mac's held messages for box chats drained into the box's queues (F18, M5; the switch's
    /// commit, S6): each taken once by its id, in its place by when it was sent, and goes as the
    /// chat's work ends. A receipt per item: the Mac removes an item only on its receipt, so one
    /// drained again after a crash is the box's already, never a second message.
    func drainHeld(_ held: [LayoutHeld]) -> [LayoutReceipt.Item] {
        held.map { item in
            let outcome = HostLayoutStore.heldOutcome(item, has: { chat($0) != nil }, holds: { heldRecord($0)?.holds($1) ?? false })
            guard outcome.outcome == .take, let hc = chat(item.chatId) else { return outcome }
            guard let live = live(hc) else {
                return .init(kind: "held", ref: item.id, outcome: .refuse, why: "Too many CLIs are running on this box: try again.")
            }
            guard live.takeDrained(item.send) else { return .init(kind: "held", ref: item.id, outcome: .keepBox, why: "On the box already.") }
            HostJournal.note("held drained", ["chat": hc.id, "id": item.id])
            broadcast(chats: [hc])
            return outcome
        }
    }
}
