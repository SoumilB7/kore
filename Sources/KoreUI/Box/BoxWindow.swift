import Foundation
import HostClient
import KoreCore
import LinkProtocol
import src
import SwiftUI

// A window whose chats live on a box: the folder window as for this Mac, its chats run on the
// box. Nothing here runs until such a window opens.

/// The scene's value: the alias, and the box's folder once picked.
struct BoxPlace: Codable, Hashable {
    var alias: String
    var folder: String?
}

extension BoxPlace {
    /// A window restored from before its box was rekeyed opens under the box's id now.
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        alias = NodeRenames().map(try c.decode(String.self, forKey: .alias))
        folder = try c.decodeIfPresent(String.self, forKey: .folder)
    }
}

/// One box folder's window: its connection, its chats made and closed there, and the title row's
/// one cue.
@MainActor
final class BoxBinding {
    let alias: String
    /// As the box names it.
    let folder: String
    let connection: HostConnection
    /// When the window's link-down card shows (`BoxOfflineDialog`).
    let linkCard: LinkDownCard
    /// Its side of the box's layout (S6).
    let layoutState = BoxLayoutState()
    /// Where what the box says needs the user goes: the phones' feed (`LinkTaps`); a test's own.
    var attentionTap: () -> ((Chat, AttnTurn?) -> Void)? = { LinkTaps.boxAttention }

    init(alias: String, folder: String) {
        self.alias = alias
        self.folder = folder
        connection = Self.connection(alias)
        linkCard = LinkDownCard(stableAfter: connection.stableAfter)
        _ = BoxLayouts.of(connection)
    }

    static func connection(_ alias: String) -> HostConnection {
        HostConnection.named(alias, grant: grant(alias), command: command(alias))
    }

    /// The Mac's grant name on the box: the one its setup made, else this Mac's name.
    static func grant(_ alias: String) -> String { BoxSetup.grant(for: alias) }

    /// kore-host's path on the box: `defaults write <Kore> boxKoreHost.<alias> <path>`, else
    /// `~/.local/bin/kore-host`.
    static func command(_ alias: String) -> String { BoxSetup.command(for: alias) }

    /// The window's key among the open workspaces: never a folder on this Mac's.
    var key: String { "box:" + alias + ":" + folder }

    /// A stand-in path whose last part is the folder's name: the window's title and the chats'
    /// folder. Nothing on this Mac is read or written there.
    var folderURL: URL { URL(fileURLWithPath: "/" + NodeNames.name(alias) + "/" + folder.replacingOccurrences(of: "~", with: "home")) }

    /// The folder's files as the window's explorer shows them (made when it first shows).
    private(set) lazy var files: BoxExplorerStore = {
        filesMade = true
        let store = BoxExplorerStore(root: folder, source: connection)
        store.onMoved = { [weak self] old, new in self?.workspace?.boxMoved(old, to: new) }
        store.onTrashed = { [weak self] gone in
            for tab in self?.workspace?.tabs ?? [] {
                guard let file = tab.file, let path = file.box?.path, gone.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) else { continue }
                file.boxGone()
            }
        }
        store.onChanged = { [weak self] change in self?.workspace?.boxFoldersChanged(change) }
        return store
    }()
    /// Search in the box folder (the explorer's Search, Find in Folder…).
    private(set) lazy var search = BoxSearchStore(root: folder, source: connection)
    private(set) var filesMade = false

    /// A store made elsewhere (a snapshot's fake box) as this window's files.
    func adopt(_ store: BoxExplorerStore) {
        files = store
        filesMade = true
    }

    /// The folder's git (link 1.8): the explorer's colours, the editor's bars, the diffs.
    private(set) lazy var git: BoxGitStatus = makeGit()

    /// A box path's stand-in under `folderURL`, for a file tab's path row.
    func standIn(_ path: String) -> URL {
        let inside = path.hasPrefix(folder + "/") ? String(path.dropFirst(folder.count)) : "/" + BoxFolder.lastPart(path)
        return URL(fileURLWithPath: folderURL.standardizedFileURL.path + inside)
    }

    /// A path a box window's link or recent names, as the box's own: one under the box folder, or
    /// its stand-in here. Nil for anything else.
    func boxPath(_ path: String) -> String? {
        if path == folder || path.hasPrefix(folder + "/") { return path }
        let base = folderURL.standardizedFileURL.path
        if path.hasPrefix(base + "/") { return folder + path.dropFirst(base.count) }
        return nil
    }

    /// The window's workspace, for the chats the box opens in this folder meanwhile.
    weak var workspace: Workspace?
    /// Chats whose tabs closed here: never adopted again, even before the box confirms.
    private var closedIds: Set<String> = []

    /// The folder as the box's window names it ("~/Code"), else its path.
    var shownFolder: String {
        let window = connection.windowId(of: folder)
        return connection.windows.first { $0.id == window }?.path ?? folder
    }

    /// The folder's two-way sync with a Mac folder, while this window is open (shared with the
    /// one that keeps syncing with no window, `SyncPairList.keep`).
    private(set) var sync: HostSync?
    private var focus: NSObjectProtocol?
    private var occlusion: NSObjectProtocol?

    /// The window is on screen or not (shown, hidden, minimised, covered): while it shows, its
    /// link is checked on a beat (`HostConnection.onScreen`); off screen, nothing runs for it.
    func watchScreen(_ window: NSWindow) {
        if let occlusion { NotificationCenter.default.removeObserver(occlusion) }
        connection.onScreen(key, window.occlusionState.contains(.visible))
        occlusion = NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main) {
            [weak self, weak window] _ in
            MainActor.assumeIsolated {
                guard let self, let window else { return }
                self.connection.onScreen(self.key, window.occlusionState.contains(.visible))
            }
        }
    }

    func windowOpened() {
        BoxBinding.opened(alias: alias, folder: folder)
        // The folder's chats opened anywhere (the box, the phone, another Mac, an agent) as tabs,
        // as the box lists them: on each snapshot and each delta.
        connection.onTabs(key) { [weak self] in
            self?.dropClosed()
            self?.adoptChats()
            // A chat made here has the box's id now.
            if let self, let tab = self.workspace?.activeTab { self.tabShown(tab) }
        }
        // D1: a phone's "Show on the Mac" in this window, as in a Mac's own window.
        connection.onSelect(connection.windowId(of: folder)) { [weak self] chatId in self?.show(chatId) }
        // F30: what the box says needs the user in a chat this Mac doesn't follow, for the phones
        // this Mac serves (its tab's mark reads the connection itself).
        connection.onAttention(key) { [weak self] chatId, ended in
            guard let self else { return }
            self.seenInFront(chatId)
            guard let tap = self.attentionTap(), let chat = self.shownChat(chatId) else { return }
            tap(chat, ended)
        }
        // 1.10: where each chat lives (a replica's dimmed tab and pill).
        let alias = alias
        connection.onChatMeta(key) { [weak connection] ids in
            for id in ids { if let meta = connection?.chats[id] { ChatPlaces.shared.heard(alias, meta) } }
        }
        connection.retain(.window)
        followPair()
        Workspace.boxLinkChanged(alias)
    }

    func windowClosed() {
        BoxFileCache.shared.windowClosed(key)
        connection.onTabs(key, nil)
        connection.onChatMeta(key, nil)
        connection.onAttention(key, nil)
        connection.onSelect(connection.windowId(of: folder), nil)
        connection.forgetShown(connection.windowId(of: folder))
        if filesMade { files.stop() }
        stopSync()
        if let occlusion { NotificationCenter.default.removeObserver(occlusion) }
        occlusion = nil
        connection.onScreen(key, false)
        connection.release(.window)
        Workspace.boxLinkChanged(alias)
    }

    /// The Mac folder this one syncs with, as the panel and tooltip show it (`~/Desktop/app`).
    var syncedTo: String? { SyncPairList.shared.pair(alias: alias, box: folder).map { SyncPairs.shown(mac: $0.mac) } }

    /// The sync follows the folder's pair: started once it's made, stopped once it's gone.
    func followPair() {
        let pair = SyncPairList.shared.pair(alias: alias, box: folder)
        guard pair?.mac != sync?.pair.mac || pair?.box != sync?.pair.box || sync?.isRunning == false else { return }
        stopSync()
        guard let pair, let sync = SyncPairList.shared.acquire(pair, connection: connection) else { return }
        self.sync = sync
        // A box that can't watch its copy lists it again as the window comes forward.
        focus = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { [weak self] note in
            let window = ObjectIdentifier(note.object as AnyObject)
            MainActor.assumeIsolated {
                guard let self, let mine = self.workspace?.window, ObjectIdentifier(mine) == window else { return }
                self.sync?.refresh()
            }
        }
    }

    private func stopSync() {
        if let sync { SyncPairList.shared.relinquish(sync) }
        sync = nil
        if let focus { NotificationCenter.default.removeObserver(focus) }
        focus = nil
    }

    /// Every open box window's sync follows the pairs (one was made or stopped).
    static func pairsChanged() {
        SyncPairList.shared.keep()
        for workspace in Workspace.all.allObjects where !workspace.isClosed {
            workspace.box?.followPair()
            workspace.followPairedBox()
            workspace.adoptMirrors()
        }
    }

    /// Chats the box closed or archived (there, from a phone, from another Mac): their tabs here go
    /// too, nothing sent back (T11). A chat still being made, or held on this Mac by a move, stays;
    /// so does anything while the box's state isn't in.
    func dropClosed() {
        guard let workspace, !workspace.isClosed, connection.isOnline else { return }
        let open = Set(connection.chats.keys)
        let gone = workspace.tabs.filter { tab in
            guard tab.agent == nil, let services = tab.chat?.services as? BoxChatServices, !services.creating, let id = services.chatId else { return false }
            return !open.contains(id) && ChatPlaces.shared.moved(alias: connection.alias, chatId: id) == nil
        }
        for tab in gone { workspace.dropGone(tab) }
    }

    /// Chats in this folder the window doesn't show yet (opened on the box or elsewhere, or none
    /// known when the window opened) get tabs at the end; a lone empty tab gives way to them.
    func adoptChats() {
        guard let workspace, !workspace.isClosed else { return }
        // A box that lays out its windows: the tabs as it has them.
        defer { workspace.followBoxLayout() }
        let services = workspace.tabs.flatMap { tab in
            ([tab.chat] + (tab.board.map { Array($0.chats.values) } ?? [])).compactMap { $0?.services as? BoxChatServices }
        }
        // A chat made here that the box may list before its id comes back: adopted once it has it.
        guard !services.contains(where: \.creating) else { return }
        let shown = Set(services.compactMap(\.chatId))
        let tabs: [ChatTab] = connection.chats(in: folder).filter { !shown.contains($0.id) && !closedIds.contains($0.id) }.compactMap { meta in
            guard let provider = Registry.provider(meta.provider) else { return nil }
            let tab = ChatTab()
            tab.chat = chat(provider, id: meta.id, title: meta.title)
            return tab
        }
        guard let first = tabs.first else { return }
        // Not said to the box as they are here until they're where the box has them.
        if workspace.boxLaysOut { layoutState.unplaced.formUnion(tabs.compactMap { Workspace.boxChatId($0.chat) }) }
        if workspace.tabs.count == 1, workspace.tabs[0].isEmpty {
            workspace.tabs = tabs
            workspace.select(first)
        } else {
            workspace.tabs += tabs
        }
        // A pasted chat the box listed after the paste ended: beside the tab it was pasted at.
        for tab in tabs {
            guard let id = (tab.chat?.services as? BoxChatServices)?.chatId, let wanted = placeAfter.removeValue(forKey: id) else { continue }
            if let anchor = wanted.tab { workspace.move(tab, after: anchor) }
            workspace.select(tab)
        }
    }

    /// The tab a pasted chat goes after, until the box lists it.
    private final class Anchor {
        weak var tab: ChatTab?
        init(_ tab: ChatTab) { self.tab = tab }
    }
    private var placeAfter: [String: Anchor] = [:]

    /// A box chat in front here: its tab, made when the window doesn't show it yet (a chat that
    /// came back from this Mac as a new one).
    /// A paste's: right after `anchor` (past its group).
    func show(_ chatId: String, after anchor: ChatTab? = nil) {
        // Asked for by name (a paired folder's History opened it again): no longer closed here.
        closedIds.remove(chatId)
        adoptChats()
        guard let workspace, let tab = workspace.tabs.first(where: { ($0.chat?.services as? BoxChatServices)?.chatId == chatId }) else {
            if let anchor { placeAfter[chatId] = Anchor(anchor) }
            return
        }
        if let anchor { workspace.move(tab, after: anchor) }
        workspace.select(tab)
    }

    // MARK: Close on the box (D2)

    /// Closing this window closes it here only; "Close on <box>" closes it on the box, by the
    /// box's rules (its chats close as tabs there, reopenable; a working one asks first unless
    /// `force`), then here.
    func closeOnBox(force: Bool) async -> Workspace.BoxClose {
        guard connection.isOnline else { return .refused("\(NodeNames.name(alias)) can't be reached now.") }
        let windowId = connection.windowId(of: folder)
        let result = await connection.command { HostWire.command(id: $0, type: ControlKind.windowClose.rawValue, ["windowId": windowId, "force": force]) }
        if result.ok {
            workspace?.window?.performClose(nil)
            return .closed
        }
        if result.code == .confirmClose { return .asks }
        return .refused(result.message ?? "\(NodeNames.name(alias)) didn't close it.")
    }

    /// The menu's "Close on <box>": asks before stopping a working chat there.
    func closeOnBoxAsking() async {
        let window = workspace?.window
        var answer = await closeOnBox(force: false)
        if answer == .asks {
            guard await KoreAsk.confirm(
                "Close on \(NodeNames.name(alias))?", detail: "A chat in it is working there; closing stops it.", yes: "Close", danger: true, cancelFirst: true,
                key: "box.closeOnBox", in: window)
            else { return }
            answer = await closeOnBox(force: true)
        }
        if case .refused(let line) = answer { await KoreAsk.tell(line, key: "box.closeOnBox.refused", in: window) }
    }

    /// D1: the tab this window shows, said to the box (none of its chats for any other tab).
    func tabShown(_ tab: ChatTab) {
        let chatId = tab.agent == nil ? (tab.chat?.services as? BoxChatServices)?.chatId : nil
        connection.sayShown(connection.windowId(of: folder), chatId: chatId)
        // A board shows each of its chats.
        for id in [chatId].compactMap(\.self) + (tab.board?.orderedChats.compactMap { Workspace.boxChatId($0) } ?? []) { connection.sawAttention(id) }
    }

    /// A turn ended in the chat this window has in front while the user is at it: seen (F30).
    private func seenInFront(_ chatId: String) {
        guard let workspace, NSApp.isActive, workspace.window?.isKeyWindow == true, Workspace.boxChatId(workspace.activeTab.chat) == chatId
                || workspace.activeTab.board?.orderedChats.contains(where: { Workspace.boxChatId($0) == chatId }) == true
        else { return }
        connection.sawAttention(chatId)
    }

    /// The folder label's hover line: "mybox · ~/Code/app · synced locally to ~/Desktop/app".
    var label: String { name + (syncedTo.map { " · synced locally to " + $0 } ?? "") }

    /// The window's name: the box and its folder as the box shows it ("mybox · ~/Code/app"), never
    /// the folder's last part alone, which a folder on this Mac could have too.
    var name: String { NodeNames.name(alias) + " · " + shownFolder }

    static func when(_ date: Date) -> String {
        Calendar.current.isDateInToday(date)
            ? date.formatted(date: .omitted, time: .shortened) : date.formatted(.dateTime.day().month(.abbreviated).hour().minute())
    }

    // MARK: Chats

    /// The box's chats in this folder, a tab each, as it last said (from the local copy offline).
    func openTabs() -> [ChatTab]? {
        let chats = connection.chats(in: folder).compactMap { meta -> Chat? in
            guard let provider = Registry.provider(meta.provider) else { return nil }
            return chat(provider, id: meta.id, title: meta.title)
        }
        guard !chats.isEmpty else { return nil }
        return chats.map { chat in
            let tab = ChatTab()
            tab.chat = chat
            return tab
        }
    }

    /// A new chat, made on the box when its tab first starts it.
    func newChat(_ provider: Provider) -> Chat { chat(provider, id: nil, title: nil) }

    /// A fork of a chat here, made on the box from where it starts: its CLI shows the history
    /// before that point, as a fork on this Mac does, with its original's settings (its login,
    /// fast, plan, auto-compact point; its Arsenal tier unless `arsenal` is false: an agent's fork).
    func forkChat(of original: Chat, from: String, at: String, title: String, arsenal: Bool = true) -> Chat {
        let login = (original.services as? BoxChatServices)?.chatId.flatMap { connection.chats[$0]?.controls?.login }
        var settings = ChatSettings(of: original, draft: false, login: login)
        settings.at = nil
        settings.changed = nil
        if !arsenal { settings.arsenal = nil }
        settings.arsenal = BoxTools.said(settings.arsenal, caps: connection.caps)
        let making = LinkChatBackend.Making(
            model: original.controls.modelId ?? original.launchModel, forkFrom: from, forkAt: at, title: title, mode: original.controls.mode,
            effort: original.controls.effort, settings: settings)
        return chat(original.provider, id: nil, title: title, making: making, forkedFrom: original.title)
    }

    private func chat(_ provider: Provider, id: String?, title: String?, making: LinkChatBackend.Making? = nil, forkedFrom: String? = nil) -> Chat {
        let services = BoxChatServices(binding: self, chatId: id, making: making)
        let chat = Chat(
            provider: provider, folder: folderURL, forkedFrom: forkedFrom, modeMemory: ModeMemory(defaults: nil),
            compactMemory: AutoCompactMemory(defaults: nil), services: services)
        if let title, !title.isEmpty { chat.adoptName(title) }
        // Its opener isn't seeded from this Mac's copy: the box's comes with its first meta (L1),
        // and an older box that keeps none is told this Mac's then (`keptOpener`).
        if let id { chat.restoreReminder(BoxReminders.kept(alias: alias, id: id)) }
        return chat
    }

    /// A read-only mirror of a box chat, for the paired Mac folder's window (sync level 2).
    func mirrorChat(_ provider: Provider, id: String, title: String?) -> Chat {
        let services = BoxChatServices(binding: self, chatId: id)
        services.mirror = true
        let chat = Chat(
            provider: provider, folder: folderURL, modeMemory: ModeMemory(defaults: nil), compactMemory: AutoCompactMemory(defaults: nil),
            services: services)
        if let title, !title.isEmpty { chat.adoptName(title) }
        return chat
    }

    /// Its tab closed here: it closes on the box too.
    /// Box tabs closed in this window, last closed last: ⇧⌘T reopens them on the box.
    private var closedTabs: [(id: String, provider: Provider, title: String, index: Int, batch: UUID?)] = []

    var canReopen: Bool { !closedTabs.isEmpty }

    func rememberClosed(_ chat: Chat, at index: Int, batch: UUID? = nil) {
        guard let id = (chat.services as? BoxChatServices)?.chatId else { return }
        closedTabs.append((id, chat.provider, chat.title, index, batch))
        if closedTabs.count > 20 { closedTabs.removeFirst(closedTabs.count - 20) }
    }

    /// The last closed tab's chat, back on the box, and where its tab was; tabs closed together
    /// come back together, the last closed first, so each lands where it was.
    func reopenLast() async -> [(chat: Chat, index: Int)] {
        while let entry = closedTabs.popLast() {
            guard let chat = await reopen(entry.id, provider: entry.provider, title: entry.title) else { continue }
            var back = [(chat, entry.index)]
            if let batch = entry.batch {
                while let next = closedTabs.last, next.batch == batch {
                    closedTabs.removeLast()
                    if let chat = await reopen(next.id, provider: next.provider, title: next.title) { back.append((chat, next.index)) }
                }
            }
            return back
        }
        return []
    }

    /// A closed chat back on the box, as a chat for a tab here; nil when the box no longer keeps it.
    func reopen(_ id: String, provider: Provider, title: String) async -> Chat? {
        guard case .success(let chatId) = await connection.reopen(id) else { return nil }
        closedIds.remove(chatId)
        return chat(provider, id: chatId, title: title)
    }

    private var windowId: String? { connection.windowId(of: folder) }

    /// The folder's history on the box, for the History popup: its closed chats (by box chat id)
    /// and, from 1.9, the past sessions its CLIs keep there, archived ones too, and its open chats
    /// (a row of one brings its tab forward).
    func closedHistory() async -> [SessionSummary] {
        guard let window = windowId else { return [] }
        let keeps = connection.keepsHistory
        async let open = connection.closedChats(windowId: window)
        async let archived = keeps ? connection.closedChats(windowId: window, archived: true) : []
        return (await open + archived).compactMap { session in
            guard let provider = Registry.provider(session.provider) else { return nil }
            return SessionSummary(
                id: session.id, agent: provider.historyAgent, title: session.title,
                updated: Date(timeIntervalSince1970: Double(session.updatedAt) / 1000), archived: session.archived)
        }
    }

    /// Why the History popup can't rename or archive here: a box older than 1.9. Nil when it can.
    var historyLocked: String? { connection.keepsHistory ? nil : "Update kore-host on \(NodeNames.name(alias)) to rename or archive here" }

    /// A past chat back as a box chat (a closed one, or a session its CLI keeps), for a tab here.
    /// One a tab here shows already (an open chat's row, or a session an open chat holds) is that
    /// tab's chat: never a second chat following the same box chat.
    /// `ceiling`: the box holds its mode under it from its CLI's first start (`ModeCeilings`).
    func openSession(_ session: SessionSummary, ceiling: Int? = nil) async -> Chat? {
        if let shown = shownChat(session.id) { return shown }
        let provider = Registry.provider(for: session.agent)
        guard connection.keepsHistory else { return await reopen(session.id, provider: provider, title: session.title) }
        let args = ControlArgs(
            windowId: windowId, title: session.title, provider: provider.id, sessionId: session.id, settings: ceiling.map { ChatSettings(modeCeiling: $0) })
        guard case .success(let result) = await connection.history(.historyOpen, args), let chatId = result.chatId else { return nil }
        closedIds.remove(chatId)
        if let shown = shownChat(chatId) { return shown }
        return chat(provider, id: chatId, title: session.title)
    }

    /// The chat a tab of this window shows (on its own or on a board) for a box chat id, or for
    /// the CLI session it holds.
    func shownChat(_ id: String) -> Chat? {
        for tab in workspace?.tabs ?? [] where tab.agent == nil {
            for chat in [tab.chat].compactMap({ $0 }) + (tab.board?.orderedChats ?? []) {
                guard let services = chat.services as? BoxChatServices, !services.mirror else { continue }
                if services.chatId == id || chat.sessionId == id { return chat }
            }
        }
        return nil
    }

    /// Renames or archives a past chat on the box; false when the box refused.
    func renameSession(_ id: String, to title: String) async -> Bool {
        if case .success = await connection.history(.historyRename, ControlArgs(windowId: windowId, title: title, sessionId: id)) { return true }
        return false
    }

    func archiveSession(_ id: String, _ on: Bool) async -> Bool {
        if case .success = await connection.history(.historyArchive, ControlArgs(windowId: windowId, on: on, sessionId: id)) { return true }
        return false
    }

    func tabClosed(_ chat: Chat) {
        guard let id = (chat.services as? BoxChatServices)?.chatId else { return }
        let connection = connection
        closedIds.insert(id)
        Task {
            // Through the chat's own call: the box closes it for good, so it doesn't come back.
            let result = await connection.call(id, .close)
            // Its copy stays (a few closed ones are kept): a reopen catches up only what's new.
            if result.ok || result.code == .goneChat {
                connection.cache.closed(chat: id, open: Set(connection.chats.keys))
            } else {
                closedIds.remove(id)
            }
        }
    }
}

/// The app's services for a chat on a box: the link is its backend; the rest is the app's, less
/// what belongs to this Mac's own CLIs (their account, Stay awake).
@MainActor
final class BoxChatServices: ChatServices {
    private let app = AppChatServices.shared
    private weak var binding: BoxBinding?
    let connection: HostConnection
    /// Its folder on the box.
    let folder: String
    private(set) var chatId: String?
    /// Sync level 2: a mirror in the paired Mac folder's window (shows this Mac's copy, follows
    /// nothing; `ChatMirrorBatches` brings the copy up to date).
    var mirror = false
    /// Its chat, for the box's renames.
    private weak var chat: Chat?
    /// What a chat new from here is made with on the box (a fork's start).
    let making: LinkChatBackend.Making?
    /// Its backend, for what the box keeps with the chat (1.9), and the draft the box last had.
    private weak var backend: LinkChatBackend?
    /// Its link to the box's chat (the agents' rules it follows there: `ArsenalAgentRules`).
    var link: LinkChatBackend? { backend }
    /// Being made on the box: its id isn't known here yet.
    var creating: Bool { backend?.creating ?? false }
    private var boxDraft = ""
    /// D5: the draft's pictures as the box last had them.
    private var boxFiles: [DraftFile] = []
    /// The CLI runs on the box, which sets its own instructions and gives it the `kore_app` server
    /// while Arsenal is on; the tier and Arsenal's notes go with each message (`LinkChatBackend`).
    var agentTools: Bool { true }
    var instructions: URL? { nil }

    init(binding: BoxBinding, chatId: String?, making: LinkChatBackend.Making? = nil) {
        self.binding = binding
        connection = binding.connection
        folder = binding.folder
        self.chatId = chatId
        self.making = making
    }

    /// What the box makes it with. Under a ceiling (a phone's fork): the mode it has now, not its
    /// original's, and the box keeps the ceiling (`ModeCeilings`).
    func made(with options: BackendOptions) -> LinkChatBackend.Making {
        var making = making ?? LinkChatBackend.Making(mode: options.mode, effort: options.effort)
        making.model = making.model ?? options.model
        if let ceiling = options.modeCeiling {
            making.mode = options.mode
            making.settings = making.settings ?? ChatSettings()
            making.settings?.mode = options.mode
            making.settings?.modeCeiling = ceiling
        }
        return making
    }

    func makeBackend(_ provider: ProviderDescriptor, _ options: BackendOptions) -> any ChatBackend {
        let backend = LinkChatBackend(connection: connection, provider: provider, folder: folder, chatId: chatId, making: made(with: options))
        backend.mirror = mirror
        // A rename on the box (from another Mac, or its CLI's own title) shows in this tab.
        // Who sent a message, as the box's record says (a service, another box chat): its tag here.
        backend.onSender = { [weak self] id, text, sender in self?.chat?.heardSender(sender, id: id, text: text) }
        backend.onTitle = { [weak self] title in
            guard let chat = self?.chat, chat.title != title else { return }
            chat.adoptName(title)
        }
        backend.onCreated = { [weak self, weak backend] id in
            self?.chatId = id
            // Known on the box now: a tier on is kept under its id there.
            if let chat = self?.chat { Arsenal.shared.identified(chat) }
            // What the box listed meanwhile, now this chat is known.
            self?.binding?.adoptChats()
            // A chat made here (a fork) keeps the point it started with on the box.
            if let chat = self?.chat, chat.context.autoCompactAt != nil { backend?.keepAutoCompact(chat.context.autoCompactAt) }
        }
        // 1.9: what the box keeps with the chat, changed by another client (or kept from before).
        backend.onAutoCompact = { [weak self] point in
            guard let chat = self?.chat, chat.context.autoCompactAt != point else { return }
            chat.setAutoCompact(point)
        }
        backend.onDraft = { [weak self, weak backend] text in
            guard let self, let chat else { return }
            let mine = Self.draftText(chat)
            defer { boxDraft = text }
            // What's typed here and not yet said to the box stays; an empty composer takes the box's.
            if mine.isEmpty || mine == boxDraft {
                if mine != text { chat.restoreDraft(text, commands: chat.controls.commands) }
            } else if text.isEmpty {
                backend?.keepDraft(mine)
            }
        }
        // D5: the box's pictures, taken as its text is: a composer whose pictures weren't changed
        // here since takes the box's (those this Mac lacks read from the box); a box with none
        // takes this Mac's.
        backend.onDraftFiles = { [weak self, weak backend] files in
            guard let self, let chat, let backend else { return }
            let mine = DraftPictures.files(chat.attachments)
            let before = boxFiles
            boxFiles = files
            guard mine != files else { return }
            guard mine.isEmpty || mine == before else {
                if files.isEmpty { backend.keepDraftFiles(DraftPictures.pictures(chat.attachments)) }
                return
            }
            Task { @MainActor [weak self, weak backend] in
                var fetched: [String: URL] = [:]
                let held = Set(mine.map(\.sha256))
                for file in files where !held.contains(file.sha256) {
                    guard let data = await backend?.draftPicture(file), let url = DraftPictures.save(data, as: file) else { return }
                    fetched[file.sha256] = url
                }
                guard let self, let chat = self.chat, self.boxFiles == files, DraftPictures.files(chat.attachments) == mine,
                    let list = DraftPictures.taken(files, into: chat.attachments, fetched: { fetched[$0.sha256] })
                else { return }
                chat.attachments = list
            }
        }
        backend.onArsenal = { [weak self] tier in
            guard let chat = self?.chat, chat.arsenal?.rawValue != tier else { return }
            _ = Arsenal.shared.linkSet(tier.flatMap(ArsenalTier.init(rawValue:)), chat, fromBox: true)
        }
        self.backend = backend
        // A turn's changed files under the folder, named as this window's file tabs name them.
        if let binding {
            let folder = binding.folder
            backend.localPath = { [weak binding] path in path.hasPrefix(folder + "/") ? binding?.standIn(path).path ?? path : path }
        }
        backend.arsenal = { [weak self] in self?.chat?.arsenal?.rawValue }
        // Device's end goes with it: the box ends it then itself, this Mac linked or not.
        backend.arsenalUntil = { [weak self] in self?.chat.flatMap(Arsenal.shared.deviceEnds) }
        // A helper's opener: the box keeps it and guards its deletes; the box's, taken here.
        backend.opener = { [weak self] in self?.chat?.opener }
        backend.keptOpener = { [weak self, weak backend] in
            guard let alias = self?.connection.alias, let id = backend?.chatId else { return nil }
            return BoxOpeners.kept(alias: alias, id: id)
        }
        // An older box (no version): this Mac's kept tier, on its first state, as before.
        backend.keptArsenal = { [weak self] in
            guard let chat = self?.chat else { return }
            Arsenal.shared.restore(chat, kept: true)
        }
        backend.onReminder = { [weak self] reminder in
            self?.chat?.mirrorReminder(reminder?.chatReminder, due: reminder?.firedAt != nil)
        }
        backend.onReportsHeld = { [weak self] held in
            guard let chat = self?.chat, chat.boxReportsHeld != held else { return }
            chat.boxReportsHeld = held
        }
        backend.onBoxRuns = { [weak self] runs in
            guard let chat = self?.chat, chat.automatic == runs else { return }
            chat.automatic = !runs
        }
        backend.onOpener = { [weak self] opener in
            guard let chat = self?.chat, chat.opener != opener else { return }
            chat.opener = opener
        }
        return backend
    }

    /// A mirror's copy took a batch: shown.
    func reread() {
        guard mirror, let backend else { return }
        Task { await backend.reread() }
    }

    /// The composer as one line of text: its command, then the draft (its pictures go with
    /// `keepDraftFiles`; other files stay on this Mac).
    static func draftText(_ chat: Chat) -> String {
        guard let command = chat.command else { return chat.draft }
        return "/" + command.name + (chat.draft.isEmpty ? "" : " " + chat.draft)
    }

    /// The composer changed: the box keeps it (half a second after typing stops).
    func draftChanged(_ chat: Chat) {
        let text = Self.draftText(chat)
        if text != boxDraft {
            boxDraft = text
            backend?.keepDraft(text)
        }
        // D5: its pictures too, said only when the box doesn't have them so.
        let pictures = DraftPictures.pictures(chat.attachments)
        let files = pictures.map(\.file)
        if files != boxFiles {
            boxFiles = files
            backend?.keepDraftFiles(pictures)
        }
    }

    /// The chat's Arsenal tier changed here: the box says it to its other clients.
    func arsenalChanged(_ chat: Chat) { backend?.sayArsenal(chat.arsenal?.rawValue) }

    func register(_ chat: Chat) {
        self.chat = chat
        if let chatId, let line = ChatPlaces.shared.takeNote(connection.alias, chatId) { chat.note(line) }
        if let chatId, let context = ChatPlaces.shared.takeContext(connection.alias, chatId) { chat.context.seedFork(context, filled: true) }
        chat.ownPopups()
        // Box chats go up to Auto (`LinkPolicy.raiseCap`), or to Full access from a Mac with full
        // control of a box that takes it (owner, 2026-11-22); the picker dims the modes above.
        // Arsenal stays at Auto either way.
        chat.controls.levelCap = LinkPolicy.raiseCap.rawValue
        chat.controls.levelCapNote = LinkPolicy.boxCapLine
        chat.controls.levelCapLifted = { [connection] in connection.takesFullAccess }
        chat.controls.arsenalCap = LinkPolicy.raiseCap.rawValue
        // Its tier is the box's (S1's rest): it comes with the chat's first state (`onArsenal`),
        // or for an older box, this Mac's kept one then (`keptArsenal`).
    }
    func closed(_ chat: Chat) { app.closed(chat) }
    func planWindows(_ cli: String, _ snapshot: PlanSnapshot?) {}
    func makeTranscript() -> any ChatTranscript { app.makeTranscript() }
    func makeViewState() -> AnyObject { app.makeViewState() }
    func refreshAccount(_ cli: String) {}
    func modelsListed(_ cli: String, _ models: [ModelOption]) {}
    /// The box's own lists: its chats' pickers never take this Mac's, nor give it theirs.
    var modelScope: String? { connection.alias }
    /// The box runs the turn and watches it; a link that drops says so as the box's cue.
    var watchesStall: Bool { false }
    var onBox: Bool { true }
    func arsenalFollowMode(_ chat: Chat) { app.arsenalFollowMode(chat) }
    func alwaysKept(_ chat: Chat) { Workspace.alwaysKept(chat) }
    func tap(_ chat: Chat, _ event: ChatEvent) {
        app.tap(chat, event)
        // A turn may have changed files on a box that can't watch its copy, and in its explorer.
        if case .turnFinished = event {
            binding?.sync?.refresh()
            binding?.workspace?.boxTurnEnded()
        }
    }
    /// The box cut its own log as it rolled back: every follower takes it from there.
    func rolledBack(_ chat: Chat, to events: [ChatEvent], more: Bool) {}
    func log(_ name: String, _ fields: KeyValuePairs<String, String?>) { app.log(name, fields) }
    var timeReplay: Bool { app.timeReplay }
    func logReplay(_ took: Duration) { app.logReplay(took) }
    var isOnline: Bool { app.isOnline }
    var networkChanged: Notification.Name { app.networkChanged }
    func online() async { await app.online() }
    var awakeClock: (any AwakeClock)? { nil }
    var stayingAwake: Bool { false }
    func stayAwakeForReset() -> Bool { false }
    func releaseAwake(besides chat: Chat) {}
    func sleptThrough(since date: Date) -> Bool { false }
    func attachments(_ urls: [URL]) -> [Attachment] { app.attachments(urls) }
    func reattach(_ sent: [Attachment]) async -> [Attachment] { await app.reattach(sent) }
}

// MARK: - The window

/// A box folder's window. A place without a folder (none opens one now) closes.
struct BoxWindow: View {
    @Binding var place: BoxPlace
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if let folder = place.folder {
            FolderWindow(box: BoxBinding(alias: place.alias, folder: folder))
                // The box's stores moved to its KoreNet id: the window opens again under it.
                .onReceive(NotificationCenter.default.publisher(for: .koreNodeRekeyed)) { note in
                    guard let old = note.userInfo?["old"] as? String, let new = note.userInfo?["new"] as? String, old != new, place.alias == old
                    else { return }
                    place.alias = new
                }
        } else {
            Color.clear.onAppear { dismiss() }
        }
    }
}

extension Workspace {
    /// What "Close on <box>" did (D2).
    package enum BoxClose: Equatable {
        case closed
        /// A chat there is working: closed only when told to stop it.
        case asks
        case refused(String)
    }

    /// A box's window: closed on the box by its rules, then here (D2); nil for a window on this Mac.
    package func closeOnBox(force: Bool) async -> BoxClose? { await box?.closeOnBox(force: force) }

    /// The box this window's chats live on, by name ("mybox"); nil for a window on this Mac.
    package var boxName: String? { box.map { NodeNames.name($0.alias) } }
}
