import Foundation
import HostClient
import KoreCore
import LinkProtocol
import src
import SwiftUI

struct BoxPlace: Codable, Hashable {
    var alias: String
    var folder: String?
}

extension BoxPlace {
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        alias = NodeRenames().map(try c.decode(String.self, forKey: .alias))
        folder = try c.decodeIfPresent(String.self, forKey: .folder)
    }
}

@MainActor
final class BoxBinding {
    let alias: String
    let folder: String
    let connection: HostConnection
    let linkCard: LinkDownCard
    let layoutState = BoxLayoutState()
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

    static func grant(_ alias: String) -> String { BoxSetup.grant(for: alias) }

    static func command(_ alias: String) -> String { BoxSetup.command(for: alias) }

    var key: String { "box:" + alias + ":" + folder }

    var folderURL: URL { URL(fileURLWithPath: "/" + NodeNames.name(alias) + "/" + folder.replacingOccurrences(of: "~", with: "home")) }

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
    private(set) lazy var search = BoxSearchStore(root: folder, source: connection)
    private(set) var filesMade = false

    func adopt(_ store: BoxExplorerStore) {
        files = store
        filesMade = true
    }

    private(set) lazy var git: BoxGitStatus = makeGit()

    func standIn(_ path: String) -> URL {
        let inside = path.hasPrefix(folder + "/") ? String(path.dropFirst(folder.count)) : "/" + BoxFolder.lastPart(path)
        return URL(fileURLWithPath: folderURL.standardizedFileURL.path + inside)
    }

    func boxPath(_ path: String) -> String? {
        if path == folder || path.hasPrefix(folder + "/") { return path }
        let base = folderURL.standardizedFileURL.path
        if path.hasPrefix(base + "/") { return folder + path.dropFirst(base.count) }
        return nil
    }

    weak var workspace: Workspace?
    private var closedIds: Set<String> = []

    var shownFolder: String {
        let window = connection.windowId(of: folder)
        return connection.windows.first { $0.id == window }?.path ?? folder
    }

    private(set) var sync: HostSync?
    private var focus: NSObjectProtocol?
    private var occlusion: NSObjectProtocol?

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
        connection.onTabs(key) { [weak self] in
            self?.dropClosed()
            self?.adoptChats()
            if let self, let tab = self.workspace?.activeTab { self.tabShown(tab) }
        }
        connection.onSelect(connection.windowId(of: folder)) { [weak self] chatId in self?.show(chatId) }
        connection.onAttention(key) { [weak self] chatId, ended in
            guard let self else { return }
            self.seenInFront(chatId)
            guard let tap = self.attentionTap(), let chat = self.shownChat(chatId) else { return }
            tap(chat, ended)
        }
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

    var syncedTo: String? { SyncPairList.shared.pair(alias: alias, box: folder).map { SyncPairs.shown(mac: $0.mac) } }

    func followPair() {
        let pair = SyncPairList.shared.pair(alias: alias, box: folder)
        guard pair?.mac != sync?.pair.mac || pair?.box != sync?.pair.box || sync?.isRunning == false else { return }
        stopSync()
        guard let pair, let sync = LocalCopy.takeSync(key, pair) ?? SyncPairList.shared.acquire(pair, connection: connection) else { return }
        self.sync = sync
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

    static func pairsChanged() {
        SyncPairList.shared.keep()
        for workspace in Workspace.all.allObjects where !workspace.isClosed {
            workspace.box?.followPair()
            workspace.followPairedBox()
            workspace.adoptMirrors()
        }
    }

    func dropClosed() {
        guard let workspace, !workspace.isClosed, connection.isOnline else { return }
        let open = Set(connection.chats.keys)
        let gone = workspace.tabs.filter { tab in
            guard tab.agent == nil, let services = tab.chat?.services as? BoxChatServices, !services.creating, let id = services.chatId else { return false }
            return !open.contains(id) && ChatPlaces.shared.moved(alias: connection.alias, chatId: id) == nil
        }
        for tab in gone { workspace.dropGone(tab) }
    }

    func adoptChats() {
        guard let workspace, !workspace.isClosed else { return }
        defer { workspace.followBoxLayout() }
        let services = workspace.tabs.flatMap { tab in
            ([tab.chat] + (tab.board.map { Array($0.chats.values) } ?? [])).compactMap { $0?.services as? BoxChatServices }
        }
        guard !services.contains(where: \.creating) else { return }
        let shown = Set(services.compactMap(\.chatId))
        let tabs: [ChatTab] = connection.chats(in: folder).filter { !shown.contains($0.id) && !closedIds.contains($0.id) }.compactMap { meta in
            guard let provider = Registry.provider(meta.provider) else { return nil }
            let tab = ChatTab()
            tab.chat = chat(provider, id: meta.id, title: meta.title)
            return tab
        }
        guard let first = tabs.first else { return }
        if workspace.boxLaysOut { layoutState.unplaced.formUnion(tabs.compactMap { Workspace.boxChatId($0.chat) }) }
        if workspace.tabs.count == 1, workspace.tabs[0].isEmpty {
            workspace.tabs = tabs
            workspace.select(first)
        } else {
            workspace.tabs += tabs
        }
        for tab in tabs {
            guard let id = (tab.chat?.services as? BoxChatServices)?.chatId, let wanted = placeAfter.removeValue(forKey: id) else { continue }
            if let anchor = wanted.tab { workspace.move(tab, after: anchor) }
            workspace.select(tab)
        }
    }

    private final class Anchor {
        weak var tab: ChatTab?
        init(_ tab: ChatTab) { self.tab = tab }
    }
    private var placeAfter: [String: Anchor] = [:]

    func show(_ chatId: String, after anchor: ChatTab? = nil) {
        closedIds.remove(chatId)
        adoptChats()
        guard let workspace, let tab = workspace.tabs.first(where: { ($0.chat?.services as? BoxChatServices)?.chatId == chatId }) else {
            if let anchor { placeAfter[chatId] = Anchor(anchor) }
            return
        }
        if let anchor { workspace.move(tab, after: anchor) }
        workspace.select(tab)
    }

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

    func tabShown(_ tab: ChatTab) {
        let chatId = tab.agent == nil ? (tab.chat?.services as? BoxChatServices)?.chatId : nil
        connection.sayShown(connection.windowId(of: folder), chatId: chatId)
        for id in [chatId].compactMap(\.self) + (tab.board?.orderedChats.compactMap { Workspace.boxChatId($0) } ?? []) { connection.sawAttention(id) }
    }

    private func seenInFront(_ chatId: String) {
        guard let workspace, NSApp.isActive, workspace.window?.isKeyWindow == true, Workspace.boxChatId(workspace.activeTab.chat) == chatId
                || workspace.activeTab.board?.orderedChats.contains(where: { Workspace.boxChatId($0) == chatId }) == true
        else { return }
        connection.sawAttention(chatId)
    }

    var label: String { name + (syncedTo.map { " · synced locally to " + $0 } ?? "") }

    var name: String { NodeNames.name(alias) + " · " + shownFolder }

    static func when(_ date: Date) -> String {
        Calendar.current.isDateInToday(date)
            ? date.formatted(date: .omitted, time: .shortened) : date.formatted(.dateTime.day().month(.abbreviated).hour().minute())
    }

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

    func newChat(_ provider: Provider) -> Chat { chat(provider, id: nil, title: nil) }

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
        if let id { chat.restoreReminder(BoxReminders.kept(alias: alias, id: id)) }
        return chat
    }

    func mirrorChat(_ provider: Provider, id: String, title: String?) -> Chat {
        let services = BoxChatServices(binding: self, chatId: id)
        services.mirror = true
        let chat = Chat(
            provider: provider, folder: folderURL, modeMemory: ModeMemory(defaults: nil), compactMemory: AutoCompactMemory(defaults: nil),
            services: services)
        if let title, !title.isEmpty { chat.adoptName(title) }
        return chat
    }

    private var closedTabs: [(id: String, provider: Provider, title: String, index: Int, batch: UUID?)] = []

    var canReopen: Bool { !closedTabs.isEmpty }

    func rememberClosed(_ chat: Chat, at index: Int, batch: UUID? = nil) {
        guard let id = (chat.services as? BoxChatServices)?.chatId else { return }
        closedTabs.append((id, chat.provider, chat.title, index, batch))
        if closedTabs.count > 20 { closedTabs.removeFirst(closedTabs.count - 20) }
    }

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

    func reopen(_ id: String, provider: Provider, title: String) async -> Chat? {
        guard case .success(let chatId) = await connection.reopen(id) else { return nil }
        closedIds.remove(chatId)
        return chat(provider, id: chatId, title: title)
    }

    private var windowId: String? { connection.windowId(of: folder) }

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

    var historyLocked: String? { connection.keepsHistory ? nil : "Update kore-host on \(NodeNames.name(alias)) to rename or archive here" }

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

    func shownChat(_ id: String) -> Chat? {
        for tab in workspace?.tabs ?? [] where tab.agent == nil {
            for chat in [tab.chat].compactMap({ $0 }) + (tab.board?.orderedChats ?? []) {
                guard let services = chat.services as? BoxChatServices, !services.mirror else { continue }
                if services.chatId == id || chat.sessionId == id { return chat }
            }
        }
        return nil
    }

    func renameSession(_ id: String, to title: String) async -> Bool {
        if case .success = await connection.history(.historyRename, ControlArgs(windowId: windowId, title: title, sessionId: id)) { return true }
        return false
    }

    func archiveSession(_ id: String, _ on: Bool, force: Bool = false) async -> Bool {
        var args = ControlArgs(windowId: windowId, on: on, sessionId: id)
        if force { args.force = true }
        if case .success = await connection.history(.historyArchive, args) { return true }
        return false
    }

    func tabClosed(_ chat: Chat) {
        guard let id = (chat.services as? BoxChatServices)?.chatId else { return }
        let connection = connection
        closedIds.insert(id)
        Task {
            let result = await connection.call(id, .close)
            if result.ok || result.code == .goneChat {
                connection.cache.closed(chat: id, open: Set(connection.chats.keys))
            } else {
                closedIds.remove(id)
            }
        }
    }
}

@MainActor
final class BoxChatServices: ChatServices {
    private let app = AppChatServices.shared
    private weak var binding: BoxBinding?
    let connection: HostConnection
    let folder: String
    private(set) var chatId: String?
    var mirror = false
    var away = false
    private weak var chat: Chat?
    let making: LinkChatBackend.Making?
    private weak var backend: LinkChatBackend?
    var link: LinkChatBackend? { backend }
    var creating: Bool { backend?.creating ?? false }
    private var boxDraft = ""
    private var boxFiles: [DraftFile] = []
    var agentTools: Bool { true }
    var instructions: URL? { nil }

    init(binding: BoxBinding, chatId: String?, making: LinkChatBackend.Making? = nil) {
        self.binding = binding
        connection = binding.connection
        folder = binding.folder
        self.chatId = chatId
        self.making = making
    }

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
        backend.onSender = { [weak self] id, text, sender in self?.chat?.heardSender(sender, id: id, text: text) }
        backend.onTitle = { [weak self] title in
            guard let chat = self?.chat, chat.title != title else { return }
            chat.adoptName(title)
        }
        backend.onCreated = { [weak self, weak backend] id in
            self?.chatId = id
            if let chat = self?.chat { Arsenal.shared.identified(chat) }
            self?.binding?.adoptChats()
            if let chat = self?.chat, chat.context.autoCompactAt != nil { backend?.keepAutoCompact(chat.context.autoCompactAt) }
        }
        backend.onAutoCompact = { [weak self] point in
            guard let chat = self?.chat, chat.context.autoCompactAt != point else { return }
            chat.setAutoCompact(point)
        }
        backend.onDraft = { [weak self, weak backend] text in
            guard let self, let chat else { return }
            let mine = Self.draftText(chat)
            defer { boxDraft = text }
            if mine.isEmpty || mine == boxDraft {
                if mine != text { chat.restoreDraft(text, commands: chat.controls.commands) }
            } else if text.isEmpty {
                backend?.keepDraft(mine)
            }
        }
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
        if let binding {
            let folder = binding.folder
            backend.localPath = { [weak binding] path in path.hasPrefix(folder + "/") ? binding?.standIn(path).path ?? path : path }
        }
        backend.arsenal = { [weak self] in self?.chat?.arsenal?.rawValue }
        backend.arsenalUntil = { [weak self] in self?.chat.flatMap(Arsenal.shared.deviceEnds) }
        backend.opener = { [weak self] in self?.chat?.opener }
        backend.keptOpener = { [weak self, weak backend] in
            guard let alias = self?.connection.alias, let id = backend?.chatId else { return nil }
            return BoxOpeners.kept(alias: alias, id: id)
        }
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

    func reread() {
        guard mirror, let backend else { return }
        Task { await backend.reread() }
    }

    static func draftText(_ chat: Chat) -> String {
        guard let command = chat.command else { return chat.draft }
        return "/" + command.name + (chat.draft.isEmpty ? "" : " " + chat.draft)
    }

    func draftChanged(_ chat: Chat) {
        let text = Self.draftText(chat)
        if text != boxDraft {
            boxDraft = text
            backend?.keepDraft(text)
        }
        let pictures = DraftPictures.pictures(chat.attachments)
        let files = pictures.map(\.file)
        if files != boxFiles {
            boxFiles = files
            backend?.keepDraftFiles(pictures)
        }
    }

    func arsenalChanged(_ chat: Chat) { backend?.sayArsenal(chat.arsenal?.rawValue) }

    func register(_ chat: Chat) {
        self.chat = chat
        if let chatId, let line = ChatPlaces.shared.takeNote(connection.alias, chatId) { chat.note(line) }
        if let chatId, let context = ChatPlaces.shared.takeContext(connection.alias, chatId) { chat.context.seedFork(context, filled: true) }
        chat.ownPopups()
        chat.controls.levelCap = LinkPolicy.raiseCap.rawValue
        chat.controls.levelCapNote = LinkPolicy.boxCapLine
        chat.controls.levelCapLifted = { [connection] in connection.takesFullAccess }
        chat.controls.arsenalCap = LinkPolicy.raiseCap.rawValue
    }
    func closed(_ chat: Chat) { app.closed(chat) }
    func planWindows(_ cli: String, _ snapshot: PlanSnapshot?) {}
    func makeTranscript() -> any ChatTranscript { app.makeTranscript() }
    func makeViewState() -> AnyObject { app.makeViewState() }
    func refreshAccount(_ cli: String) {}
    func modelsListed(_ cli: String, _ models: [ModelOption]) {}
    var modelScope: String? { connection.alias }
    var watchesStall: Bool { false }
    var onBox: Bool { true }
    func arsenalFollowMode(_ chat: Chat) { app.arsenalFollowMode(chat) }
    func alwaysKept(_ chat: Chat) { Workspace.alwaysKept(chat) }
    func tap(_ chat: Chat, _ event: ChatEvent) {
        app.tap(chat, event)
        if case .turnFinished = event {
            binding?.sync?.refresh()
            binding?.workspace?.boxTurnEnded()
        }
    }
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

struct BoxWindow: View {
    @Binding var place: BoxPlace
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if let folder = place.folder {
            FolderWindow(box: BoxBinding(alias: place.alias, folder: folder))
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
    package enum BoxClose: Equatable {
        case closed
        case asks
        case refused(String)
    }

    package func closeOnBox(force: Bool, holds: Bool = false) async -> BoxClose? {
        if holds, let why = arsenalWindowHold() { return .refused(why) }
        return await box?.closeOnBox(force: force)
    }

    package var boxName: String? { box.map { NodeNames.name($0.alias) } }
}

extension Chat {
    package var boxAway: String? {
        guard let box = services as? BoxChatServices, !box.connection.isOnline else { return nil }
        return box.connection.alias
    }
}
