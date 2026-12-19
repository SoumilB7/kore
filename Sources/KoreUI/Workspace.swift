import AppKit
import Foundation
import HostClient
import KoreCore
import KoreModel
import Observation
import src

@MainActor @Observable
package final class ChatTab: Identifiable {
    package let id = UUID()
    package var chat: Chat? {
        didSet { if chat !== oldValue { onChatChanged?(oldValue, chat) } }
    }
    @ObservationIgnored var onChatChanged: ((Chat?, Chat?) -> Void)?
    var agent: String?
    package var storyAgent: String? { agent }
    var file: FileDocument?
    var isPreview = false
    package var storyPreview: Bool { isPreview }
    package var board: BoardModel?

    var isEmpty: Bool { chat == nil && file == nil && board == nil }

    var kind: String { board != nil ? "board" : file != nil ? "file" : agent != nil ? "agent" : chat != nil ? "chat" : "picker" }

    package var title: String {
        if let board { return board.name }
        if let file { return file.name }
        if let agent, let name = chat?.transcript.agent(agent)?.name { return name }
        return chat?.title ?? "New tab"
    }
}

@MainActor @Observable
package final class Workspace {
    package private(set) var folder: URL
    @ObservationIgnored private var identity: FolderIdentity
    private(set) var earlierFolders: [URL] = []
    package private(set) var folderLost = false
    @ObservationIgnored var onFolderMoved: ((URL) -> Void)?
    @ObservationIgnored private var activation: NSObjectProtocol?
    let terminals: TerminalPanel
    package internal(set) var tabs: [ChatTab] {
        didSet {
            bindTabs(previous: oldValue)
            files?.watch(open: Set(tabs.compactMap { $0.file?.path }))
            if !tabHistory.ids.isEmpty { tabHistory.prune(open: Set(tabs.map(\.id)), selected: activeID) }
            if !tabGroups.isEmpty { tabGroups.normalize(order: tabs.map(\.id)) }
            if keptBoxGroups != nil { adoptBoxGroups() }
            if box != nil, boxLaysOut { boxLayoutSoon() }
            if !selection.isEmpty { keepSelectionTrue() }
            if resumeOffer != nil { keepResumeTrue() }
        }
    }
    @ObservationIgnored private(set) var tabHistory = TabHistory()
    package internal(set) var tabGroups = TabGroups() {
        didSet { if box != nil, oldValue != tabGroups, boxLaysOut { boxLayoutSoon() } }
    }
    @ObservationIgnored private var keptBoxGroups: KeptTabGroups?
    @ObservationIgnored private var takenBoxGroups: Set<String> = []
    package internal(set) var selection: Set<UUID> = []
    @ObservationIgnored var closingBatch: UUID?
    var linkMark: LinkMark?
    @ObservationIgnored let box: BoxBinding?
    var moveSheet: MoveSheet?
    var chatPaste: ChatPasteLine?
    package internal(set) var groupEdit: TabGroupEdit?
    package internal(set) var resumeOffer: ResumeOffer?
    @ObservationIgnored var resumeClosedAt: Date?
    @ObservationIgnored var resumeAsked = false
    @ObservationIgnored var trustAsking = false
    @ObservationIgnored var workAtEnd: [UUID: SavedWork]?
    @ObservationIgnored package weak var window: NSWindow? {
        didSet {
            if window !== oldValue, LinkTaps.on { LinkTaps.layout?() }
            guard let window, window !== oldValue else { return }
            terminals.window = window
            Task { @MainActor [weak self] in
                await self?.askTrust()
                if let self, self.resumeOffer != nil, !self.resumeAsked { await self.askResume() }
            }
            tellBoxTrust()
            placeFromLocalCopy(window)
            box?.watchScreen(window)
            if Self.quietOpens.remove(windowKey) != nil { ArsenalWindows.lower(window) }
            if Self.agentOpens.remove(windowKey) != nil {
                window.collectionBehavior.remove(.fullScreenPrimary)
                window.collectionBehavior.insert(.fullScreenAuxiliary)
            }
            if let closer { NotificationCenter.default.removeObserver(closer) }
            closer = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) {
                [weak self] _ in MainActor.assumeIsolated { self?.windowClosed() }
            }
        }
    }
    @ObservationIgnored private var closer: NSObjectProtocol?

    // SwiftUI may rebuild a window's content (e.g. on app switch); chats must outlive it until the window closes.
    private static var open: [String: Workspace] = [:]
    private static var pendingRestores: [String: Saved] = [:]

    @discardableResult
    static func restoreOnNextOpen(folder: URL, snapshot: Saved) -> Bool {
        let key = folder.standardizedFileURL.path
        guard open[key]?.isClosed != false else { return false }
        pendingRestores[key] = snapshot
        return true
    }

    static var quietOpens: Set<String> = []

    static var agentOpens: Set<String> = []

    var windowKey: String { box?.key ?? folder.standardizedFileURL.path }

    static func forWindow(_ folder: URL, restore: Bool) -> Workspace {
        let key = folder.standardizedFileURL.path
        if let workspace = open[key], !workspace.isClosed { return workspace }
        let workspace = Workspace(folder: folder, restore: restore)
        open[key] = workspace
        workspace.landPending()
        workspace.adoptLocalCopy()
        SessionLog.shared.window("opened", folder: folder, tabs: workspace.tabs.count)
        return workspace
    }

    static func forBox(_ box: BoxBinding) -> Workspace {
        if let workspace = open[box.key], !workspace.isClosed { return workspace }
        let workspace = Workspace(folder: box.folderURL, restore: false, box: box)
        open[box.key] = workspace
        box.workspace = workspace
        workspace.terminals.remote = { box.terminal($0, draft: $1, history: $2) }
        workspace.terminals.left = { await box.leftShells() }
        // Runs inside a SwiftUI view update; changing observed state here must wait for the next run-loop turn.
        DispatchQueue.main.async {
            box.windowOpened()
            box.tabShown(workspace.activeTab)
            if let chat = BoxBinding.pendingChat.removeValue(forKey: box.key) { box.select(chat) }
        }
        return workspace
    }

    static var frontTab: String? {
        open.values.first { $0.window?.isKeyWindow == true }?.activeTab.kind
    }

    private func windowClosed() {
        paired?.letGo()
        if let closer { NotificationCenter.default.removeObserver(closer) }
        closer = nil
        if let activation { NotificationCenter.default.removeObserver(activation) }
        activation = nil
        SessionLog.shared.window("closed", folder: folder, tabs: tabs.count)
        if box == nil { AppModel.shared?.rememberClosedWorkspace(folder: folder, snapshot: persistenceSnapshot()) }
        closeAll()
        endLocalCopy()
        box?.windowClosed()
        if LinkTaps.on { LinkTaps.layout?() }
        let key = box?.key ?? folder.standardizedFileURL.path
        if Self.open[key] === self { Self.open[key] = nil }
    }
    private(set) var activeID: UUID {
        didSet {
            guard activeID != oldValue else { return }
            if tabHistory.ids.last != oldValue, tabs.contains(where: { $0.id == oldValue }) { tabHistory.push(oldValue) }
            tabHistory.push(activeID)
            PinchZoom.selectTab(in: window, id: activeID, openTabs: tabs.map(\.id))
            if closing != nil { closing = nil }
            if explorerFloats {
                if explorerOpen { explorerOpen = false }
                if devicesOpen { devicesOpen = false }
            }
            if !selection.isEmpty { selection = [] }
            markShown()
            box?.tabShown(activeTab)
        }
    }

    private func markShown() {
        let shown = activeTab.agent == nil ? activeTab.chat : nil
        for tab in tabs where tab.agent == nil {
            guard let chat = tab.chat else { continue }
            chat.transcript.hidden = chat !== shown
        }
    }
    @ObservationIgnored private(set) var history: FolderHistory!
    var chats: [SessionSummary] { history.chats }
    private(set) var paired: PairedBox?
    @ObservationIgnored var mirrorBinding: BoxBinding?
    var localCopy: LocalCopy?
    private(set) var boxRows: [SessionSummary] = []
    @ObservationIgnored private var boxOpen: Set<String> = []
    var loaded: Bool { history.loaded }
    var closing: CloseAsk?
    @ObservationIgnored var explorerFloats = false
    private(set) var files: FilesStore?
    package var explorerOpen = false {
        didSet {
            if explorerOpen, devicesOpen { devicesOpen = false }
            if explorerOpen, !oldValue, box == nil {
                let files = filesStore()
                if let path = activeTab.file?.path { Task { await files.reveal(path) } }
            }
            saveExplorer()
        }
    }
    var menu = MenuState()
    var explorerWidth = Layout.Explorer.width {
        didSet { if !paneDragging { saveExplorer() } }
    }
    @ObservationIgnored var paneDragging = false {
        didSet { if oldValue, !paneDragging { saveExplorer() } }
    }
    package var devicesOpen = false {
        didSet {
            if devicesOpen, explorerOpen { explorerOpen = false }
            if devicesOpen != oldValue { saveExplorer() }
        }
    }
    package var devicesWidth = Layout.Devices.width {
        didSet { if !paneDragging { saveExplorer() } }
    }
    var hasBoxButton: Bool { box != nil }
    package var boxAlias: String? { box?.alias }
    var quickOpen: QuickOpenMode?
    var sidebar = SidebarMode.explorer
    private(set) var search: SearchStore?
    private(set) var recentFiles: [String] = []
    @ObservationIgnored private var saveQueued = false
    @ObservationIgnored private var saveGeneration = 0
    @ObservationIgnored package private(set) var isClosed = false
    @ObservationIgnored private var drafts: [String: ChatDraft] = [:]
    @ObservationIgnored private var retainedAttachments: [UUID: [Attachment]] = [:]
    private(set) var closedTabs: [Saved.Closed] = []
    @ObservationIgnored private var restoredChats: Set<ObjectIdentifier> = []

    init(folder: URL, restore: Bool = true, box: BoxBinding? = nil) {
        Self.keepsSenders()
        self.folder = folder
        self.box = box
        identity = FolderIdentity(folder)
        terminals = TerminalPanel(folder: folder)
        let pending = Self.pendingRestores.removeValue(forKey: folder.standardizedFileURL.path)
        let saved = pending ?? (restore ? SavedTabs.load(for: folder) : nil)
        drafts = saved?.drafts ?? [:]
        closedTabs = Array((saved?.closed ?? []).suffix(20))
        let savedTabs = saved?.tabs ?? []
        var restored = box?.openTabs() ?? savedTabs.map { Self.tab($0, in: folder) }
        var groups = TabGroups()
        for group in saved?.groups ?? [] { groups.add(group) }
        for (tab, savedTab) in zip(restored, savedTabs) where savedTab.group != nil { groups.set(tab.id, to: savedTab.group) }
        let resume = box == nil ? Self.resumeItems(restored, savedTabs) : []
        var seen: Set<String> = []
        restored.removeAll { tab in
            guard let path = tab.file?.path else { return false }
            return !seen.insert(path).inserted
        }
        if restored.isEmpty { restored = [ChatTab()] }
        tabs = restored
        if !resume.isEmpty {
            resumeOffer = ResumeOffer(items: resume)
            resumeClosedAt = saved?.savedAt
        }
        groups.normalize(order: restored.map(\.id))
        tabGroups = groups
        restoredChats = Set(restored.compactMap { $0.chat.map(ObjectIdentifier.init) })
        activeID = restored[min(max(saved?.active ?? 0, 0), restored.count - 1)].id
        if let box, !BoxLayouts.active(box.alias) {
            keptBoxGroups = Self.keptGroups(box.key)
            adoptBoxGroups()
        }
        if restore, let explorer = Self.savedExplorer(for: folder) {
            explorerWidth = explorer.width
            explorerOpen = explorer.open
            devicesWidth = min(max(explorer.devicesWidth ?? Layout.Devices.width, Layout.Devices.minWidth), Layout.Devices.maxWidth)
            devicesOpen = explorer.devices ?? false
        }
        if box != nil { explorerOpen = true }
        let first = folder
        let place: @MainActor () -> (folder: URL, earlier: [URL]) = { [weak self] in
            guard let self else { return (first, []) }
            return (self.folder, self.earlierFolders)
        }
        var boxList: (@MainActor () async -> [SessionSummary])?
        if let box { boxList = { await box.closedHistory() } }
        history = FolderHistory(place: place, boxList: boxList, scripted: { StorylineSeams.sessions }, archiveSeam: { StorylineSeams.setArchived })
        history.firstLists = { [weak self] listed in self?.reconcileRestored(listed: listed) }
        history.afterRead = { [weak self] in
            if let self, let hold = self.storyReadHold {
                self.storyReadHold = nil
                await hold()
            }
        }
        bindTabs(previous: [])
        trimDrafts()
        Self.made += 1
        openedOrder = Self.made
        Self.all.add(self)
        watchMenu()
        if tabs.contains(where: { $0.file != nil }) { _ = filesStore() }
        guard box == nil else { return }
        paired = PairedBox.of(folder)
        adoptMirrors()
        activation = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.followFolder()
                self?.paired?.refresh()
            }
        }
    }

    func followPairedBox() {
        guard box == nil else { return }
        let pair = PairedBox.pairFor(folder)
        guard pair?.alias != paired?.alias || pair?.box != paired?.folder else { return }
        paired?.letGo()
        paired = pair.map { PairedBox(alias: $0.alias, folder: $0.box) }
        boxRows = []
        adoptMirrors()
    }

    // Called inside a SwiftUI update; setting observed state mid-update aborts the app, so defer it.
    static func boxLinkChanged(_ alias: String) {
        DispatchQueue.main.async {
            for workspace in all.allObjects where !workspace.isClosed && workspace.paired?.alias == alias { workspace.paired?.refresh() }
        }
    }

    func historyOpened() {
        guard let paired else { return }
        paired.hold()
        boxRows = paired.chats.compactMap { meta in
            Registry.provider(meta.provider).map { SessionSummary(id: meta.id, agent: $0.historyAgent, title: meta.title.isEmpty ? "New chat" : meta.title, updated: .now) }
        }
        boxOpen = Set(boxRows.map(\.id))
        Task {
            let (rows, open) = await paired.rows()
            guard self.paired === paired else { return }
            boxRows = rows
            boxOpen = open
        }
    }

    func historyClosed() { paired?.letGo() }

    func boxRowPlace(_ id: String) -> String? {
        guard let paired, boxRows.contains(where: { $0.id == id }) else { return nil }
        return paired.alias
    }

    func historyLocked(_ row: SessionSummary) -> String? {
        if let alias = boxRowPlace(row.id) { return "Rename or archive it in \(NodeNames.name(alias))'s window" }
        return box?.historyLocked
    }

    package var activeTab: ChatTab { tabs.first { $0.id == activeID } ?? tabs[0] }

    func select(_ tab: ChatTab) {
        if !selection.isEmpty { selection = [] }
        if tab.id != activeID, let group = tabGroups.group(of: tab.id), group.folded {
            tabGroups.update(group.id) { $0.folded = false }
        }
        activeID = tab.id
        if let file = tab.file, explorerOpen, let files, !files.shows(file.path) {
            Task { await files.reveal(file.path) }
        }
        if let path = tab.file?.box?.path, explorerOpen, let box, box.filesMade, box.files.selection != path {
            Task { await box.files.reveal(path) }
        }
    }

    func newTab() { newTab(after: nil) }

    func newTab(after anchor: ChatTab?) {
        let tab = ChatTab()
        if let anchor, let index = tabs.firstIndex(where: { $0 === anchor }) {
            tabs.insert(tab, at: newTabIndex(index + 1, from: anchor))
        } else {
            tabs.insert(tab, at: newTabIndex(tabs.count, from: activeTab))
        }
        activeID = tab.id
    }

    func move(_ tab: ChatTab, after anchor: ChatTab) {
        guard tab !== anchor, tabGroups.member[tab.id] == nil, let from = tabs.firstIndex(where: { $0 === tab }),
            tabs.contains(where: { $0 === anchor })
        else { return }
        tabs.remove(at: from)
        guard let index = tabs.firstIndex(where: { $0 === anchor }) else { return tabs.insert(tab, at: from) }
        tabs.insert(tab, at: newTabIndex(index + 1, from: anchor))
    }

    func start(_ provider: Provider, in tab: ChatTab) {
        tab.chat = box?.newChat(provider) ?? Chat(provider: provider, folder: folder)
    }

    package func start(provider id: String, model: String? = nil) -> Bool {
        start(provider: id, model: model, select: true) != nil
    }

    package func start(provider id: String, model: String?, select: Bool) -> Chat? {
        guard let provider = Registry.provider(id) else { return nil }
        let tab: ChatTab
        if activeTab.isEmpty {
            tab = activeTab
        } else if select {
            newTab()
            tab = activeTab
        } else {
            tab = ChatTab()
            tabs.insert(tab, at: newTabIndex(tabs.count, from: activeTab))
        }
        start(provider, in: tab)
        if let model { tab.chat?.launchModel = model }
        return tab.chat
    }

    package func startChatFromLink(provider id: String) -> Chat? {
        guard let provider = Registry.provider(id) else { return nil }
        let tab = ChatTab()
        let chat = Chat(provider: provider, folder: folder)
        Self.linkStarts(chat)
        tab.chat = chat
        tabs.insert(tab, at: newTabIndex(tabs.count, from: activeTab))
        return chat
    }

    private func place(_ chat: Chat, at index: Int, quiet: Bool = false) {
        if let shown = tab(showing: chat) ?? (chat.services as? BoxChatServices)?.chatId.flatMap({ boxTab($0) }) {
            if !quiet { select(shown) }
            return
        }
        let tab = ChatTab()
        tab.chat = chat
        let lone = tabs.count == 1 && tabs[0].isEmpty
        if lone { tabs.removeAll() }
        tabs.insert(tab, at: index >= tabs.count ? newTabIndex(tabs.count, from: lone ? nil : activeTab) : newTabIndex(index))
        if !quiet || lone { activeID = tab.id }
    }

    func openQuietly(_ session: SessionSummary) {
        if shown(session.id, provider: Registry.provider(for: session.agent).id) != nil { return }
        if activeTab.isEmpty {
            activeTab.chat = chat(session)
            return
        }
        let tab = ChatTab()
        tab.chat = chat(session)
        tabs.insert(tab, at: newTabIndex(tabs.count, from: activeTab))
    }

    package func open(_ session: SessionSummary, after anchor: ChatTab? = nil) {
        if let paired, boxRowPlace(session.id) != nil {
            let isOpen = boxOpen.contains(session.id)
            Task { await paired.open(session, isOpen: isOpen) }
            return
        }
        if box != nil {
            if let chat = box?.shownChat(session.id), let tab = tab(showing: chat) {
                show((tab, chat))
                return
            }
            Task { _ = await openBoxSession(session) }
            return
        }
        if let found = shown(session.id, provider: Registry.provider(for: session.agent).id) {
            show(found)
            return
        }
        if !activeTab.isEmpty { newTab(after: anchor) }
        activeTab.chat = chat(session)
    }

    func openBoxSession(_ session: SessionSummary, quiet: Bool = false, ceiling: Int? = nil) async -> (chat: Chat, opened: Bool)? {
        guard let box else { return nil }
        if let shown = box.shownChat(session.id) {
            if !quiet, let tab = tab(showing: shown) { show((tab, shown)) }
            return (shown, false)
        }
        guard let chat = await box.openSession(session, ceiling: ceiling) else { return nil }
        if let tab = tab(showing: chat) {
            if !quiet { select(tab) }
            return (chat, false)
        }
        place(chat, at: tabs.count, quiet: quiet)
        history.remove(session.id)
        return (chat, true)
    }

    func tab(showing chat: Chat) -> ChatTab? {
        tabs.first { $0.agent == nil && ($0.chat === chat || $0.board?.orderedChats.contains { $0 === chat } == true) }
    }

    private func boxTab(_ id: String) -> ChatTab? { box?.shownChat(id).flatMap { tab(showing: $0) } }

    func openAgent(_ id: String, of chat: Chat) {
        if let tab = tabs.first(where: { $0.chat === chat && $0.agent == id }) {
            select(tab)
            return
        }
        let tab = ChatTab()
        tab.chat = chat
        tab.agent = id
        let family = tabs.indices.filter { tabs[$0].chat === chat }
        if let parent = family.first, let group = tabGroups.member[tabs[parent].id] { tabGroups.set(tab.id, to: group) }
        tabs.insert(tab, at: (family.last ?? tabs.count - 1) + 1)
        activeID = tab.id
    }

    @discardableResult
    func fork(_ chat: Chat, _ start: ForkStart, text: String, arsenal: Bool = true) -> Chat? {
        let title = Self.forkTitle(of: chat.title, taken: chats.map(\.title) + tabs.compactMap { $0.chat?.title })
        let fork: Chat
        if let box {
            switch start {
            case .pending(let point): fork = box.forkChat(of: chat, from: point.from, at: point.at, title: title, arsenal: arsenal)
            case .fresh: fork = box.newChat(chat.provider)
            }
            open(fork, of: chat, text: text, arsenal: arsenal, filled: start.filled)
            return fork
        }
        switch start {
        case .pending(var point):
            let id = UUID().uuidString.lowercased()
            point.id = id
            KoreForks.shared.add(
                KoreForks.Fork(cli: chat.provider.id, folder: folder, key: id, title: title, from: point.from, at: point.at, source: chat.title))
            history.addFirst(SessionSummary(id: id, agent: chat.provider.historyAgent, title: title, updated: .now))
            fork = Chat(
                provider: chat.provider, folder: folder,
                resume: SessionSummary(id: point.from, agent: chat.provider.historyAgent, title: title, updated: .now),
                fork: point, forkedFrom: chat.title)
        case .fresh:
            // Codex's injected history isn't a turn a fork can start after, so it is carried again into the new session.
            if let imported = chat.imported {
                Task { await recarry(imported, from: chat, text: text, title: title) }
                return nil
            }
            fork = Chat(provider: chat.provider, folder: folder)
        }
        open(fork, of: chat, text: text, arsenal: arsenal, filled: start.filled)
        return fork
    }

    nonisolated static func forkTitle(of title: String, taken: [String]) -> String {
        let base = forkBase(title) ?? title
        let used = Set(taken)
        var n = 1
        while used.contains(n == 1 ? "\(base) (fork)" : "\(base) (fork \(n))") { n += 1 }
        return n == 1 ? "\(base) (fork)" : "\(base) (fork \(n))"
    }

    nonisolated static func forkBase(_ title: String) -> String? {
        guard title.hasSuffix(")"), let open = title.range(of: " (fork", options: .backwards) else { return nil }
        let number = title[open.upperBound..<title.index(before: title.endIndex)]
        guard number.isEmpty || (number.first == " " && Int(number.dropFirst()).map { $0 > 1 } == true) else { return nil }
        return String(title[..<open.lowerBound])
    }

    private func recarry(_ imported: ImportedHistory, from chat: Chat, text: String, title: String) async {
        let record = imported.record
        let model = chat.controls.modelId ?? chat.launchModel
        var written: (HandoffRecord, HandoffPlan)?
        if let writer = HandoffWriters.writer(chat.provider.id) {
            let session = record.target.session
            let (turns, summary) = await Task.detached {
                (HandoffRecords.history(target: session) ?? [], record.carried.summary ? HandoffRecords.summary(target: session) : nil)
            }.value
            var segment = HandoffSegment(
                source: record.source.cli, product: record.sourceProduct, sessionId: record.source.session, model: record.sourceModel,
                summary: summary, turns: turns)
            segment.title = record.sourceTitle
            let plan = HandoffBudget.plan(segment, window: writer.window(model: model))
            var target = HandoffTarget(
                folder: folder, title: title, model: model, effort: chat.controls.effort, mode: chat.controls.mode,
                planMode: chat.controls.planMode, instructions: record.instructions.map { URL(fileURLWithPath: $0) })
            target.untrusted = FolderTrust.shared.isRestricted(folder)
            if !plan.isEmpty,
                let made = try? await HandoffImport.write(segment, plan, file: URL(fileURLWithPath: record.sourceFile), into: target, writer: writer)
            {
                written = (made, plan)
            }
        }
        let fork = written.map { record, plan in
            Chat(
                provider: chat.provider, folder: folder,
                resume: SessionSummary(id: record.target.session, agent: chat.provider.historyAgent, title: title, updated: .now),
                forkedFrom: chat.title, imported: ImportedHistory(record: record, turns: plan.entries.map(\.turn)))
        } ?? Chat(provider: chat.provider, folder: folder)
        open(fork, of: chat, text: text, filled: false)
    }

    private func open(_ fork: Chat, of chat: Chat, text: String, arsenal: Bool = true, filled: Bool = true) {
        fork.controls.mode = chat.controls.mode
        if let ceiling = chat.modeCeiling, fork.modeCeiling == nil { fork.setModeCeiling(ceiling) }
        fork.controls.planMode = chat.controls.planMode
        fork.controls.planAllow = chat.controls.planAllow
        fork.startOn(
            model: chat.controls.modelId ?? chat.launchModel, effort: chat.controls.effort ?? chat.launchEffort,
            models: chat.controls.models.isEmpty ? ArsenalModels.seen[chat.provider.id] ?? [] : chat.controls.models)
        fork.launchFastMode = chat.launchFastMode ?? (chat.controls.fastKnown ? chat.controls.fastMode : nil)
        fork.inheritAutoCompact(from: chat)
        fork.seedForkContext(from: chat, filled: filled)
        fork.original = chat
        fork.restoreDraft(text, commands: chat.controls.commands)
        if let probe = DevSnapshot.forkSend {
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
                fork.draft = probe
                fork.send()
            }
        }
        let tab = ChatTab()
        tab.chat = fork
        let from = tabs.firstIndex { $0.chat === chat && $0.agent == nil }
        let index = from ?? tabs.count - 1
        tabs.insert(tab, at: newTabIndex(index + 1, from: from.map { tabs[$0] }))
        activeID = tab.id
        if arsenal, let tier = chat.arsenal { Self.carryArsenal(tier, to: fork) }
    }

    func openOriginal(of chat: Chat) -> (() -> Void)? {
        if chat.original == nil, let source = chat.imported?.record.source.session,
            let session = chats.first(where: { $0.id == source })
        {
            return { [weak self] in self?.open(session) }
        }
        guard let original = chat.original, tab(of: original) != nil else { return nil }
        return { [weak self, weak original] in
            guard let self, let original, let tab = self.tab(of: original) else { return }
            self.select(tab)
        }
    }

    func tab(of chat: Chat) -> ChatTab? {
        tabs.first { $0.chat === chat && $0.agent == nil }
    }

    @ObservationIgnored private var askingClose: Set<UUID> = []

    func close(_ tab: ChatTab, remember: Bool = true, asked: Bool = false) {
        guard let index = tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        if tab.chat?.services is BoxChatServices, boxLayoutHeld() { return }
        if tab.board != nil, boxBoardHeld() { return }
        tab.file?.flushAutoSave()
        if !asked, let file = tab.file, file.isDirty {
            guard askingClose.insert(tab.id).inserted else { return }
            Task { @MainActor in
                defer { self.askingClose.remove(tab.id) }
                if await Self.confirmClose(file, in: self.window) { self.close(tab, remember: remember, asked: true) }
            }
            return
        }
        if let board = tab.board {
            if let box, let id = box.layoutState.boards.removeValue(forKey: tab.id) { box.layoutState.closedBoards.insert(id) }
            let chats = board.orderedChats
            board.close()
            returnToStrip(chats, after: tab, select: false)
        } else if remember, box == nil, !tab.isMirror {
            rememberClosed(tab, at: index)
        } else if remember, let box, tab.agent == nil, let chat = tab.chat {
            box.rememberClosed(chat, at: index, batch: closingBatch)
        }
        if tab.agent == nil, let chat = tab.chat {
            for agentTab in tabs where agentTab.chat === chat && agentTab.agent != nil { remove(agentTab) }
            if let id = Self.boxChatId(chat) { localCopy?.closedAway(id) }
            box?.tabClosed(chat)
            if box == nil, !tab.isMirror, let session = chat.sessionId { FileHistory.drop(session) }
        }
        remove(tab, at: tabs.firstIndex(where: { $0.id == tab.id }) ?? index)
        save()
    }

    func dropGone(_ tab: ChatTab) {
        guard let chat = tab.chat, tabs.contains(where: { $0.id == tab.id }) else { return }
        for agentTab in tabs where agentTab.chat === chat && agentTab.agent != nil { remove(agentTab) }
        remove(tab)
        UILog.event("box-tab-gone", ["chat": (chat.services as? BoxChatServices)?.chatId])
        save()
    }

    private func remove(_ tab: ChatTab, at index: Int? = nil) {
        guard let index = index ?? tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        tab.file?.closeAutoSave()
        if closing?.tab == tab.id { closing = nil }
        if tab.agent == nil, tab.file == nil, let chat = tab.chat {
            terminals.detach(chat)
            chat.close()
        }
        tabs.remove(at: index)
        if tabs.isEmpty { tabs = [ChatTab()] }
        if activeID == tab.id { activeID = backTo(closing: tab.id) ?? tabs[min(index, tabs.count - 1)].id }
    }

    private func backTo(closing: UUID) -> UUID? {
        guard let id = tabHistory.previous(closing: closing), tabs.contains(where: { $0.id == id }),
            tabGroups.group(of: id)?.folded != true
        else { return nil }
        return id
    }

    func reload() {
        reload(tabs)
        if loaded { Task { await refresh() } }
    }

    func reload(_ targets: [ChatTab]) {
        for tab in targets where tab.agent == nil {
            if let file = tab.file {
                if !file.isDirty { file.reloadInPlace() }
                continue
            }
            guard let chat = tab.chat, chat.hasConversation else { continue }
            chat.whenFree { [weak self, weak tab, weak chat] in
                guard let self, let tab, let chat else { return }
                self.reopen(chat, in: tab)
            }
        }
    }

    private func reopen(_ chat: Chat, in tab: ChatTab) {
        guard tab.chat === chat, tabs.contains(where: { $0 === tab }) else { return }
        for agentTab in tabs where agentTab.chat === chat && agentTab.agent != nil { remove(agentTab) }
        let fresh = Self.tab(Saved.Tab(provider: chat.provider.rawValue, session: chat.listedId, title: chat.title), in: folder).chat
        fresh?.restoreComposerDraft(chat.composerDraft, keeping: chat.attachments)
        fresh?.launchModel = chat.controls.modelId
        terminals.detach(chat)
        chat.close(reason: "reload")
        tab.chat = fresh
    }

    struct CloseAsk: Equatable {
        let tab: UUID
        let window: Bool
        let at: TimeInterval
        var many: [UUID]? = nil
    }

    enum CloseStep: Equatable { case ask, wait, close, closeWindow }

    func closeStep(_ tab: ChatTab, window: Bool, now: TimeInterval) -> CloseStep {
        if tab.agent == nil, tab.chat?.isBusy == true {
            guard let closing, closing.tab == tab.id else { return .ask }
            if now - closing.at < NSEvent.doubleClickInterval { return .wait }
        }
        return window ? .closeWindow : .close
    }

    func isLast(_ tab: ChatTab) -> Bool {
        tabs.allSatisfy { $0.id == tab.id || (tab.agent == nil && tab.chat != nil && $0.chat === tab.chat) }
    }

    func requestClose(_ tab: ChatTab, window closesWindow: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        switch closeStep(tab, window: closesWindow, now: now) {
        case .ask: closing = CloseAsk(tab: tab.id, window: closesWindow, at: now)
        case .wait: break
        case .close:
            closing = nil
            close(tab)
        case .closeWindow:
            closing = nil
            window?.performClose(nil)
        }
    }

    func confirmClose() {
        guard let closing, let tab = tabs.first(where: { $0.id == closing.tab }) else { return }
        if let many = closing.many {
            self.closing = nil
            close(tabs.filter { many.contains($0.id) })
            return
        }
        self.closing = CloseAsk(tab: closing.tab, window: closing.window, at: -.infinity)
        requestClose(tab, window: closing.window)
    }

    func cancelClose() { closing = nil }

    func asking(_ tab: ChatTab) -> Bool { closing?.tab == tab.id && tab.chat?.isBusy == true }

    func selectAdjacent(_ step: Int) {
        let shown = stripTabs
        guard let id = TabSelection.adjacent(step, from: activeID, in: shown.map(\.id)), let tab = shown.first(where: { $0.id == id }) else { return }
        select(tab)
    }

    func selectNumber(_ n: Int) {
        let shown = stripTabs
        guard let id = TabSelection.numbered(n, in: shown.map(\.id)), let tab = shown.first(where: { $0.id == id }) else { return }
        select(tab)
    }

    package var hasOverlay: Bool {
        tabs.contains(where: asking) || quickOpen != nil || ((explorerOpen || devicesOpen) && explorerFloats)
    }

    func closeOverlay() {
        if tabs.contains(where: asking) {
            closing = nil
        } else if quickOpen != nil {
            quickOpen = nil
        } else if explorerFloats {
            explorerOpen = false
            devicesOpen = false
        }
    }

    func closeAll() {
        for tab in tabs { tab.file?.closeAutoSave() }
        guard !isClosed else { return }
        persistNow()
        isClosed = true
        terminals.shutdown()
        for tab in tabs {
            tab.onChatChanged = nil
            for chat in tab.board?.orderedChats ?? [] { chat.close(reason: "window closed") }
            if tab.agent == nil, tab.file == nil {
                tab.chat?.onDraftChanged = nil
                tab.chat?.close(reason: "window closed")
            }
        }
        files?.stop()
    }

    enum SidebarMode { case explorer, search }

    func searchStore() -> SearchStore {
        if let search { return search }
        let store = SearchStore(folder: folder)
        search = store
        return store
    }

    func showSearch() {
        explorerOpen = true
        sidebar = .search
        if let box {
            if let text = activeFile?.editor.textView, text.selectedRange().length > 0, text.selectedRange().length < 200 {
                let selected = (text.string as NSString).substring(with: text.selectedRange())
                if !selected.contains("\n") { box.search.query = selected }
            }
            box.search.focusToken += 1
            return
        }
        let store = searchStore()
        if let text = activeFile?.editor.textView, text.selectedRange().length > 0, text.selectedRange().length < 200 {
            let selected = (text.string as NSString).substring(with: text.selectedRange())
            if !selected.contains("\n") { store.text = selected }
        }
        store.focus()
    }

    func filesStore() -> FilesStore {
        if let files { return files }
        let store = FilesStore(folder: folder)
        store.onChange = { [weak self] paths in self?.diskChanged(paths) }
        store.onGitMove = { [weak self] trees in self?.gitMoved(trees) }
        store.onRootMoved = { [weak self] in self?.followFolder() }
        store.watch(open: Set(tabs.compactMap { $0.file?.path }))
        files = store
        return store
    }

    func openFile(_ url: URL, preview: Bool = false, select place: FileDocument.Place? = nil) {
        if let box {
            guard let path = box.boxPath(url.path) else { return }
            openBoxFile(path, preview: preview)
            if let place { activeFile?.reveal(place) }
            return
        }
        _ = filesStore()
        let path = realPath(url.path)
        remember(path)
        if let tab = tabs.first(where: { $0.file?.path == path }) {
            if !preview { tab.isPreview = false }
            if let place, let file = tab.file { file.reveal(place) }
            select(tab)
            return
        }
        let document = FileDocument(url: URL(fileURLWithPath: path))
        if let place { document.reveal(place) }
        if preview, let tab = tabs.first(where: { $0.isPreview && $0.file?.isDirty != true }) {
            tab.file = document
            select(tab)
            return
        }
        let tab = ChatTab()
        tab.file = document
        tab.isPreview = preview
        if tabs.count == 1, activeTab.isEmpty {
            tabs = [tab]
        } else {
            let index = tabs.firstIndex { $0.id == activeID } ?? tabs.count - 1
            tabs.insert(tab, at: newTabIndex(index + 1, from: activeTab))
        }
        select(tab)
    }

    func keep(_ tab: ChatTab) { tab.isPreview = false }

    func moveTab(_ tab: ChatTab, to index: Int) {
        guard let from = tabs.firstIndex(where: { $0.id == tab.id }), !boxLayoutHeld() else { return }
        let to = min(max(index, 0), tabs.count - 1)
        keep(tab)
        guard to != from else { return }
        var order = tabs
        order.move(fromOffsets: IndexSet(integer: from), toOffset: to > from ? to + 1 : to)
        if !tabGroups.isEmpty {
            let left = to > 0 ? tabGroups.member[order[to - 1].id] : nil
            let right = to + 1 < order.count ? tabGroups.member[order[to + 1].id] : nil
            let own = tabGroups.member[tab.id]
            if let left, left == right {
                tabGroups.set(tab.id, to: left)
            } else if let own, own == left || own == right {
            } else {
                tabGroups.set(tab.id, to: nil)
            }
        }
        tabs = order
    }

    func moveActive(by step: Int) {
        guard let from = tabs.firstIndex(where: { $0.id == activeID }) else { return }
        moveTab(tabs[from], to: from + step)
    }

    struct Touch: Equatable {
        var added = 0
        var removed = 0
        var writing = false
        var agentIndex: Int?
        var agentName: String?
        var sources: [Source] = []

        struct Source: Equatable {
            let chat: String
            let turn: String
            let tab: UUID
            var provider = ""
            var running = false
        }

        var help: String { sources.map(\.chat).joined(separator: ", ") }
    }

    var turnTouches: [String: Touch] {
        var touches: [String: Touch] = [:]
        for tab in tabs where tab.agent == nil && tab.file == nil {
            guard let chat = tab.chat else { continue }
            for (path, file) in chat.transcript.turnChanges() {
                var touch = touches[path] ?? Touch()
                touch.added += file.added
                touch.removed += file.removed
                touch.writing = touch.writing || file.writing
                if let index = file.agentIndex {
                    touch.agentIndex = index
                    touch.agentName = file.agentName
                }
                touch.sources.append(
                    Touch.Source(
                        chat: "\(chat.provider.name) · \(chat.title)", turn: file.turn, tab: tab.id,
                        provider: chat.provider.name, running: chat.status.isRunning))
                touches[path] = touch
            }
        }
        return touches
    }

    static func folders(of touches: [String: Touch]) -> Set<String> {
        var folders: Set<String> = []
        for path in touches.keys {
            var folder = (path as NSString).deletingLastPathComponent
            while folder.count > 1, folders.insert(folder).inserted {
                folder = (folder as NSString).deletingLastPathComponent
            }
        }
        return folders
    }

    func changes(of path: String, in source: Touch.Source) -> [FileChange] {
        guard let chat = tabs.first(where: { $0.id == source.tab })?.chat else { return [] }
        return chat.transcript.changes(ofTurn: source.turn).filter { realPath($0.path) == path }
    }

    func renamed(_ old: String, to new: String) {
        for tab in tabs {
            guard let file = tab.file else { continue }
            if file.path == old {
                file.moved(to: URL(fileURLWithPath: new))
            } else if file.path.hasPrefix(old + "/") {
                file.moved(to: URL(fileURLWithPath: new + file.path.dropFirst(old.count)))
            }
        }
    }

    var activeFile: FileDocument? { activeTab.file }

    func relativePath(_ path: String) -> String {
        for root in [realPath(folder.path), folder.standardizedFileURL.path]
        where path.hasPrefix(root + "/") {
            return String(path.dropFirst(root.count + 1))
        }
        return path
    }

    func flushAutoSaves() {
        for tab in tabs { tab.file?.flushAutoSave() }
    }

    func saveAll() {
        for tab in tabs { if let file = tab.file, file.isDirty { file.save() } }
    }

    var hasUnsavedFiles: Bool { tabs.contains { $0.file?.isDirty == true } }

    var unsavedFiles: [FileDocument] { tabs.compactMap { $0.file?.isDirty == true ? $0.file : nil } }

    func openAccount() {
        guard activeTab.agent == nil else { return }
        activeTab.chat?.openAccount()
    }

    func toggleArsenal() {
        guard activeTab.agent == nil, let chat = activeTab.chat else { return }
        Arsenal.shared.flip(chat)
    }

    package var workingChats: Int {
        guard box == nil else { return 0 }
        return (tabs.filter { $0.agent == nil }.compactMap(\.chat) + tabs.flatMap { $0.board?.orderedChats ?? [] })
            .filter { $0.isWorking || $0.commands.summary.total > 0 }.count
    }

    package static let all = NSHashTable<Workspace>.weakObjects()

    private static var made = 0
    @ObservationIgnored private(set) var openedOrder = 0

    func remember(_ path: String) {
        recentFiles.removeAll { $0 == path }
        recentFiles.insert(path, at: 0)
        if recentFiles.count > 20 { recentFiles.removeLast() }
    }

    private func diskChanged(_ paths: [String]) {
        let changed = Set(paths)
        for tab in tabs {
            guard let file = tab.file else { continue }
            if changed.contains(file.path) { file.diskChanged() }
        }
    }

    private func gitMoved(_ trees: [String]) {
        for tab in tabs {
            guard let file = tab.file, file.loaded, file.isText else { continue }
            if trees.contains(where: { file.path.hasPrefix($0 + "/") }) { file.editor.refreshChanges() }
        }
    }

    private static func confirmClose(_ file: FileDocument, in window: NSWindow?) async -> Bool {
        switch await KoreAsk.saveChanges({ file.isDirty ? [file.name] : [] }, key: "save-tab", in: window) {
        case .save: return file.save()
        case .discard: return true
        case .cancel: return false
        }
    }

    private struct ExplorerState: Codable {
        var open: Bool
        var width: CGFloat
        var devices: Bool?
        var devicesWidth: CGFloat?
    }

    private static let explorerKey = "explorer"
    private static var unsavedExplorer: [String: ExplorerState] = [:]

    private func saveExplorer() {
        guard box == nil else { return }
        let state = ExplorerState(open: explorerOpen, width: explorerWidth, devices: devicesOpen, devicesWidth: devicesWidth)
        guard Self.persists(folder) else {
            Self.unsavedExplorer[folder.standardizedFileURL.path] = state
            return
        }
        UserDefaults.standard.set(try? JSONEncoder().encode(state), forKey: FolderKeys.key(Self.explorerKey, folder))
    }

    private static func savedExplorer(for folder: URL) -> ExplorerState? {
        if !persists(folder), let kept = unsavedExplorer[folder.standardizedFileURL.path] { return kept }
        let data = FolderKeys.stored(explorerKey, folder)
        return data.flatMap { try? JSONDecoder().decode(ExplorerState.self, from: $0) }
    }

    func refresh() async { await history.refresh() }

    @ObservationIgnored package var storyReadHold: (@MainActor () async -> Void)?
    package func storyStartRefresh() { Task { await refresh() } }
    package var storyHistoryRead: (ids: [String], reading: Bool) { (historyChats.map(\.id), history.reading) }

    private func reconcileRestored(listed: Set<String>) {
        let byId = Dictionary(chats.map { (SavedTabs.draftKey(Registry.provider(for: $0.agent).id, $0.id), $0) }, uniquingKeysWith: { first, _ in first })
        for entry in closedTabs {
            guard let provider = entry.tab.provider, let id = entry.tab.session, listed.contains(provider) else { continue }
            if byId[SavedTabs.draftKey(provider, id)]?.archived == true { discardRecovery(provider: provider, session: id) }
        }
        for tab in tabs where tab.agent == nil {
            guard let chat = tab.chat, restoredChats.contains(ObjectIdentifier(chat)), chat.resumed, let id = chat.sessionId else { continue }
            guard let session = byId[SavedTabs.draftKey(chat.provider.id, id)] else { continue }
            if session.archived { discardRecovery(provider: chat.provider.id, session: id); close(tab, remember: false) } else { chat.adoptName(session.title) }
        }
    }

    @discardableResult
    func archive(_ session: SessionSummary, asked: Bool = false) async -> Bool {
        if let box {
            let busy = tabs.first { ($0.chat?.services as? BoxChatServices)?.chatId == session.id && $0.agent == nil }?.chat?.isBusy == true
            if !asked, busy, await !Self.archiveAsk(session.title) { return false }
            guard await box.archiveSession(session.id, true, force: busy) else { return false }
            if let tab = tabs.first(where: { ($0.chat?.services as? BoxChatServices)?.chatId == session.id && $0.agent == nil }) {
                close(tab, remember: false)
            }
            setArchived(session.id, true)
            return true
        }
        let provider = Registry.provider(for: session.agent).id
        let open = tab(for: session.id, provider: provider)
        if !asked, open?.chat?.isBusy == true, await !Self.archiveAsk(session.title) { return false }
        if let open { close(open) }
        if KoreForks.shared.find(cli: provider, id: session.id)?.made == false {
            discardRecovery(provider: provider, session: session.id)
            KoreForks.shared.forget(cli: provider, id: session.id)
            history.remove(session.id)
            return true
        }
        guard await history.cliArchive(session, true) else { return false }
        discardRecovery(provider: provider, session: session.id)
        setArchived(session.id, true)
        return true
    }


    func rename(_ session: SessionSummary, to name: String) async {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        history.retitle(session.id, to: name)
        if let box {
            if let chat = openTab(for: session.id)?.chat {
                chat.adoptName(name)
                Task { await chat.applyRename(name) }
            }
            if !(await box.renameSession(session.id, to: name)) { await refresh() }
            return
        }
        let provider = Registry.provider(for: session.agent).id
        KoreForks.shared.rename(cli: provider, id: session.id, to: name)
        if let chat = shown(session.id)?.chat {
            await chat.applyRename(name)
        } else if KoreForks.shared.find(cli: provider, id: session.id)?.made == false {
        } else {
            let chat = chat(session)
            await chat.applyRename(name)
            chat.close()
        }
    }

    func unarchive(_ session: SessionSummary, open opening: Bool = true) async {
        if let box {
            guard await box.archiveSession(session.id, false) else { return }
            setArchived(session.id, false)
            if opening { open(session) }
            return
        }
        await history.cliArchive(session, false)
        setArchived(session.id, false)
        if opening { open(session) }
    }

    private func setArchived(_ id: String, _ archived: Bool) { history.setArchived(id, archived) }

    func openTab(for id: String) -> ChatTab? {
        if let tab = tab(for: id) { return tab }
        guard box != nil else { return nil }
        return tabs.first { $0.agent == nil && ($0.chat?.services as? BoxChatServices)?.chatId == id }
    }

    var historyChats: [SessionSummary] {
        let own = historyTitles(chats)
        guard !boxRows.isEmpty else { return own }
        let ids = Set(own.map(\.id))
        return (own + boxRows.filter { !ids.contains($0.id) }).sorted { $0.updated > $1.updated }
    }

    func historyTitles(_ rows: [SessionSummary]) -> [SessionSummary] {
        var names: [String: String] = [:]
        for tab in tabs where tab.agent == nil {
            guard let chat = tab.chat, let name = chat.status.name, !name.isEmpty else { continue }
            if let id = chat.listedId { names[id] = name }
            if box != nil, let id = (chat.services as? BoxChatServices)?.chatId { names[id] = name }
        }
        return FolderHistory.titled(rows, names: names)
    }

    private func tab(for sessionId: String, provider: String? = nil) -> ChatTab? {
        tabs.first { tab in
            guard let chat = tab.chat, tab.agent == nil, provider == nil || chat.provider.id == provider else { return false }
            return chat.listedId == sessionId || chat.fork?.id == sessionId
        }
    }

    func openChat(_ session: SessionSummary) -> Chat? {
        if let chat = shown(session.id, provider: Registry.provider(for: session.agent).id)?.chat { return chat }
        guard let box else { return nil }
        return tabs.first { $0.agent == nil && ($0.chat?.services as? BoxChatServices)?.chatId == session.id }?.chat ?? box.shownChat(session.id)
    }

    func historyIsCurrent(_ row: SessionSummary) -> Bool {
        guard let open = openChat(row), let shown = activeTab.chat else { return false }
        return open === shown
    }

    func historyArsenal(_ row: SessionSummary, on alias: String?, kept: [String: ArsenalTier]) -> (live: Chat?, kept: ArsenalTier?) {
        if let chat = openChat(row) { return (chat, nil) }
        return (nil, kept[arsenalKey(row, on: alias)])
    }

    func arsenalKey(_ row: SessionSummary, on alias: String?) -> String {
        if let alias = alias ?? box?.alias { return ArsenalMemory.key(box: alias, chat: row.id) }
        return ArsenalMemory.key(cli: Registry.provider(for: row.agent).id, session: row.id)
    }

    private func chat(_ session: SessionSummary) -> Chat {
        let chat = Self.chat(session, provider: Registry.provider(for: session.agent), in: folder)
        if let draft = drafts[SavedTabs.draftKey(chat.provider.id, session.id)] {
            let closed = closedTabs.last { $0.tab.provider == chat.provider.id && $0.tab.session == session.id }
            chat.restoreComposerDraft(draft, keeping: closed.flatMap { retainedAttachments[$0.id] } ?? [])
        }
        return chat
    }

    package typealias Saved = SavedTabs

    var saved: Saved {
        let kept = tabs.filter { $0.agent == nil && !$0.isPreview && !$0.isMirror }
        let groups = tabGroups
        let savedGroups = groups.groups.filter { group in kept.contains { groups.member[$0.id] == group.id } }
        return Saved(
            tabs: kept.map { tab in
                var saved: Saved.Tab
                if let file = tab.file {
                    saved = Saved.Tab(file: file.path)
                } else if let board = tab.board {
                    saved = Saved.Tab(board: board.saved(Self.savedChat))
                } else if let chat = tab.chat {
                    let resumable = chat.hasConversation ? chat.listedId : nil
                    saved = Saved.Tab(provider: chat.provider.rawValue, session: resumable, title: resumable.map { _ in chat.title })
                    saved.settingsAt = resumable.flatMap { _ in chat.settingsChangedAt }
                    saved.reminder = chat.reminder
                    saved.opener = chat.opener
                } else {
                    saved = Saved.Tab()
                }
                saved.group = groups.member[tab.id]
                return saved
            },
            active: kept.firstIndex { $0.id == activeID } ?? kept.firstIndex { $0.chat === activeTab.chat } ?? 0,
            groups: savedGroups.isEmpty ? nil : savedGroups)
    }

    func persistenceSnapshot() -> Saved {
        var snapshot = saved
        let kept = tabs.filter { $0.agent == nil && !$0.isPreview && !$0.isMirror }
        for (index, tab) in kept.enumerated() {
            guard let chat = tab.chat else { continue }
            rememberDraft(chat)
            let draft = chat.composerDraft
            snapshot.tabs[index].draft = draft.isEmpty ? nil : draft
            if snapshot.tabs[index].session != nil { snapshot.tabs[index].working = work(of: tab) }
        }
        snapshot.closed = closedTabs.isEmpty ? nil : closedTabs
        snapshot.drafts = drafts.isEmpty ? nil : drafts
        snapshot.savedAt = snapshot.tabs.contains { $0.working != nil } ? Date() : nil
        return snapshot
    }

    func persistNow() {
        saveGeneration += 1
        saveQueued = false
        guard !isClosed, Self.persists(folder) else { return }
        if let box { return boxLaysOut ? sayBoxLayout() : saveBoxGroups(box.key) }
        localCopy?.keepStarted(tabs)
        SavedTabs.store(persistenceSnapshot(), for: folder)
    }

    func save() {
        guard !isClosed, Self.persists(folder), !saveQueued else { return }
        saveQueued = true
        let generation = saveGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, !isClosed, saveQueued, generation == saveGeneration else { return }
            persistNow()
        }
    }

    private var boxTabChats: [(id: UUID, chat: String?)] {
        tabs.map { tab in (tab.id, tab.agent == nil ? (tab.chat?.services as? BoxChatServices)?.chatId : nil) }
    }

    private func adoptBoxGroups() {
        guard let kept = keptBoxGroups, !kept.isEmpty, !boxLaysOut else { return }
        var groups = tabGroups
        let order = groups.adopt(kept, tabs: boxTabChats, taken: &takenBoxGroups)
        if groups != tabGroups { tabGroups = groups }
        guard let order else { return }
        let byId = Dictionary(tabs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        tabs = order.compactMap { byId[$0] }
    }

    private static let boxGroupsKey = "boxTabGroups"

    static func keptGroups(_ boxKey: String) -> KeptTabGroups? {
        UserDefaults.standard.data(forKey: boxGroupsKey + "." + boxKey).flatMap { try? JSONDecoder().decode(KeptTabGroups.self, from: $0) }
    }

    static func boxWindows(_ alias: String) -> [Workspace] {
        open.values.filter { !$0.isClosed && $0.box?.alias == alias }.sorted { ($0.box?.folder ?? "") < ($1.box?.folder ?? "") }
    }

    static func keptBoxGroups(alias: String) -> [(folder: String, groups: KeptTabGroups)] {
        let prefix = boxGroupsKey + "." + boxKey(alias, "")
        return UserDefaults.standard.dictionaryRepresentation().keys.filter { $0.hasPrefix(prefix) }.sorted().compactMap { key in
            let folder = String(key.dropFirst(prefix.count))
            return keptGroups(boxKey(alias, folder)).map { (folder, $0) }
        }
    }

    static func keepBoxGroups(_ kept: KeptTabGroups, alias: String, folder: String) {
        let key = boxGroupsKey + "." + boxKey(alias, folder)
        if kept.isEmpty { UserDefaults.standard.removeObject(forKey: key) } else { UserDefaults.standard.set(try? JSONEncoder().encode(kept), forKey: key) }
    }

    static func boxEditedAt(alias: String, folder: String) -> Int64 {
        Int64(UserDefaults.standard.double(forKey: "boxLayoutEdited." + boxKey(alias, folder)))
    }

    private static func boxKey(_ alias: String, _ folder: String) -> String {
        "box:" + alias + ":" + folder
    }

    private func saveBoxGroups(_ boxKey: String) {
        let waiting = keptBoxGroups?.members.filter { !takenBoxGroups.contains($0.chat) } ?? []
        let kept = KeptTabGroups(tabGroups, tabs: boxTabChats, waiting: waiting, waitingGroups: keptBoxGroups?.groups ?? [])
        let key = Self.boxGroupsKey + "." + boxKey
        let before = UserDefaults.standard.data(forKey: key)
        let data = kept.isEmpty ? nil : try? JSONEncoder().encode(kept)
        if let data { UserDefaults.standard.set(data, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
        if data != before { UserDefaults.standard.set(Date().timeIntervalSince1970 * 1000, forKey: "boxLayoutEdited." + boxKey) }
    }

    private func bindTabs(previous: [ChatTab]) {
        for tab in previous where !tabs.contains(where: { $0 === tab }) {
            tab.onChatChanged = nil
            if tab.agent == nil {
                tab.chat?.onDraftChanged = nil
                tab.chat?.onWorkChanged = nil
            }
        }
        for tab in tabs {
            if tab.board != nil { bindBoard(tab) }
            tab.onChatChanged = { [weak self] old, _ in
                guard let self else { return }
                old?.onDraftChanged = nil
                old?.onWorkChanged = nil
                old?.onReminderChanged = nil
                old?.onOpenerChanged = nil
                bindTabs(previous: [])
                save()
            }
            guard tab.agent == nil, let chat = tab.chat else { continue }
            chat.onWorkChanged = { [weak self, weak tab] in
                guard let self, let tab else { return }
                workChanged(tab)
            }
            chat.onReminderChanged = { [weak self, weak chat] in
                guard let self, let chat else { return }
                if chat.services is BoxChatServices { return BoxReminders.keep(chat) }
                save()
            }
            chat.onOpenerChanged = { [weak self, weak chat] in
                guard let self, let chat else { return }
                if chat.services is BoxChatServices { return BoxOpeners.keep(chat) }
                save()
            }
            watchDraft(chat)
        }
    }

    func keptDraft(cli: String, session: String) -> String? {
        guard let draft = drafts[SavedTabs.draftKey(cli, session)], !draft.isEmpty else { return nil }
        guard let command = draft.command else { return draft.text }
        return "/" + command.name + (draft.text.isEmpty ? "" : " " + draft.text)
    }

    func rememberDraft(_ chat: Chat) {
        guard let session = chat.listedId else { return }
        let key = SavedTabs.draftKey(chat.provider.id, session)
        let draft = chat.composerDraft
        let hasClosed = closedTabs.contains { $0.tab.provider == chat.provider.id && $0.tab.session == session }
        drafts[key] = !draft.isEmpty || hasClosed ? draft : nil
        trimDrafts()
    }

    private func trimDrafts() {
        guard drafts.count > SavedTabs.draftLimit else { return }
        let protected = Set(tabs.compactMap { tab -> String? in
            guard let chat = tab.chat, let id = chat.listedId else { return nil }
            return SavedTabs.draftKey(chat.provider.id, id)
        } + closedTabs.compactMap { entry -> String? in
            guard let provider = entry.tab.provider, let id = entry.tab.session else { return nil }
            return SavedTabs.draftKey(provider, id)
        })
        SavedTabs.trim(&drafts, protected: protected)
    }

    private func rememberClosed(_ tab: ChatTab, at index: Int) {
        var value = Saved.Tab()
        if let file = tab.file { value.file = file.path }
        if let chat = tab.chat {
            value.provider = chat.provider.id
            value.session = chat.hasConversation ? chat.listedId : nil
            value.title = chat.title
            value.draft = chat.composerDraft
        }
        let parent = tab.agent == nil ? nil : tabs.first { $0.chat === tab.chat && $0.agent == nil }?.id
        let entry = Saved.Closed(tab: value, index: index, agent: tab.agent, parent: parent, batch: closingBatch)
        closedTabs.append(entry)
        if let chat = tab.chat, tab.agent == nil {
            retainedAttachments[entry.id] = chat.attachments
            rememberDraft(chat)
        }
        if closedTabs.count > SavedTabs.closedLimit { closedTabs.removeFirst(closedTabs.count - SavedTabs.closedLimit) }
        let ids = Set(closedTabs.map(\.id))
        retainedAttachments = retainedAttachments.filter { ids.contains($0.key) }
    }

    var canReopenClosedTab: Bool {
        if let box { return box.canReopen }
        return closedTabs.contains { entry in
            entry.agent == nil || tabs.contains { $0.agent == nil && $0.id == entry.parent }
        }
    }

    func reopenClosedTab() {
        if let box {
            Task {
                for (chat, index) in await box.reopenLast() { place(chat, at: index) }
            }
            return
        }
        while let entry = closedTabs.popLast() {
            guard reopen(entry) else { continue }
            if let batch = entry.batch {
                while let next = closedTabs.last, next.batch == batch {
                    closedTabs.removeLast()
                    _ = reopen(next)
                }
            }
            break
        }
        save()
    }

    private func reopen(_ entry: Saved.Closed) -> Bool {
        let attachments = retainedAttachments.removeValue(forKey: entry.id) ?? []
        let tab: ChatTab
        if let agent = entry.agent {
            guard let parent = tabs.first(where: { $0.agent == nil && $0.id == entry.parent }), let chat = parent.chat else { return false }
            if let existing = tabs.first(where: { $0.chat === chat && $0.agent == agent }) { select(existing); return true }
            tab = ChatTab()
            tab.agent = agent
            tab.chat = chat
        } else {
            if let file = entry.tab.file, let existing = tabs.first(where: { $0.file?.path == realPath(file) }) {
                select(existing); return true
            }
            if let provider = entry.tab.provider, let id = entry.tab.session,
                let existing = shown(id, provider: provider) { show(existing); return true }
            var value = entry.tab
            if let provider = value.provider, let id = value.session,
                let latest = drafts[SavedTabs.draftKey(provider, id)] { value.draft = latest }
            tab = Self.tab(value, in: folder)
            if let draft = value.draft { tab.chat?.restoreComposerDraft(draft, keeping: attachments) }
        }
        if tabs.count == 1, tabs[0].isEmpty { tabs.removeAll() }
        tabs.insert(tab, at: newTabIndex(entry.index))
        activeID = tab.id
        if tab.file != nil { _ = filesStore() }
        return true
    }

    func forgetDeleted(provider: String, session: String) {
        history.remove(session)
        discardRecovery(provider: provider, session: session)
    }

    private func discardRecovery(provider: String, session: String) {
        closedTabs.removeAll { $0.tab.provider == provider && $0.tab.session == session }
        let ids = Set(closedTabs.map(\.id))
        retainedAttachments = retainedAttachments.filter { ids.contains($0.key) }
        drafts[SavedTabs.draftKey(provider, session)] = nil
    }

    static func persists(_ folder: URL) -> Bool {
        if let storyLaunch { return !KoreReach.isDevRun(storyLaunch) }
        let path = folder.standardizedFileURL.path
        let temporary = ["/private/tmp/", "/tmp/", "/private/var/folders/", "/var/folders/", NSTemporaryDirectory()]
        if temporary.contains(where: { path.hasPrefix($0) }) { return false }
        return !devRun
    }

    private static let devRun = KoreReach.isDevRun(ProcessInfo.processInfo.environment)

    package static var storyLaunch: [String: String]?

    static func tab(_ saved: Saved.Tab, in folder: URL) -> ChatTab {
        let tab = ChatTab()
        if let board = saved.board {
            var chats: [UUID: Chat] = [:]
            for (key, value) in board.chats {
                guard let id = UUID(uuidString: key), let chat = Self.tab(value, in: folder).chat else { continue }
                chats[id] = chat
            }
            tab.board = BoardModel(board.history, chats: chats)
            return tab
        }
        if let file = saved.file {
            tab.file = FileDocument(url: URL(fileURLWithPath: file))
            return tab
        }
        guard let provider = saved.provider.flatMap(Provider.init(rawValue:)) else { return tab }
        let session = saved.session.map {
            SessionSummary(
                id: $0, agent: provider.historyAgent, title: saved.title ?? provider.name, updated: .now)
        }
        tab.chat = session.map { chat($0, provider: provider, in: folder) } ?? Chat(provider: provider, folder: folder)
        if let draft = saved.draft { tab.chat?.restoreComposerDraft(draft) }
        if session != nil { tab.chat?.settingsChangedAt = saved.settingsAt }
        tab.chat?.restoreReminder(saved.reminder)
        tab.chat?.opener = saved.opener
        return tab
    }

    private static func chat(_ session: SessionSummary, provider: Provider, in folder: URL) -> Chat {
        guard let fork = KoreForks.shared.find(cli: provider.id, id: session.id) else {
            let chat = Chat(provider: provider, folder: folder, resume: session)
            chat.copiedFrom = ChatCopyMarks.shared.line(provider.id, session.id)
            return chat
        }
        guard !fork.made else {
            let own = SessionSummary(id: fork.id, agent: session.agent, title: session.title, updated: session.updated, file: session.file)
            return Chat(provider: provider, folder: folder, resume: own)
        }
        return Chat(
            provider: provider, folder: folder,
            resume: SessionSummary(id: fork.from, agent: provider.historyAgent, title: fork.title, updated: .now),
            fork: ForkPoint(from: fork.from, at: fork.at, id: fork.key), forkedFrom: fork.source)
    }
}

extension Workspace {
    package static let boxBoardLine = "Boards are for Mac windows for now: a box window's board wouldn't be kept."

    func newBoard() {
        guard box == nil || (boxLaysOut && !boxLayoutHeld()) else { return UILog.event("board-refused", ["box": "true"]) }
        let tab = ChatTab()
        tab.board = BoardModel()
        bindBoard(tab)
        if tabs.count == 1, tabs[0].isEmpty {
            tabs = [tab]
        } else {
            tabs.append(tab)
        }
        activeID = tab.id
        UILog.event("board-new", [:])
        save()
    }

    package var stripChats: [ChatTab] { tabs.filter { $0.chat != nil && $0.agent == nil } }

    package var boardTabs: [ChatTab] { tabs.filter { $0.board != nil } }

    package func attach(_ tab: ChatTab, to boardTab: ChatTab, section: UUID? = nil, slot: UUID? = nil, drop: BoardDrop? = nil) {
        guard !boxBoardHeld() else { return }
        guard let board = boardTab.board, let chat = tab.chat, tab.agent == nil, tab !== boardTab else { return }
        var displaced: ChatTab?
        if slot == nil, case .swap(let target)? = drop, let old = board.chats[target] {
            board.place(chat, in: target)
            board.focus(target)
            displaced = ChatTab()
            displaced?.chat = old
        } else {
            place(chat, on: board, section: section, slot: slot, drop: drop)
        }
        if let displaced, let index = tabs.firstIndex(where: { $0 === tab }) { tabs.insert(displaced, at: index) }
        for other in tabs where other.chat === chat && other.agent != nil { tabs.removeAll { $0 === other } }
        tab.onChatChanged = nil
        watchDraft(chat)
        tabs.removeAll { $0 === tab }
        if tabs.isEmpty { tabs = [ChatTab()] }
        if activeID == tab.id || !tabs.contains(where: { $0.id == activeID }) { activeID = boardTab.id }
        UILog.event("board-attach", ["provider": chat.provider.id])
        save()
    }

    func startChat(_ provider: Provider, on boardTab: ChatTab, section: UUID?, slot: UUID?, drop: BoardDrop? = nil) {
        guard let board = boardTab.board, !boxBoardHeld() else { return }
        place(box?.newChat(provider) ?? Chat(provider: provider, folder: folder), on: board, section: section, slot: slot, drop: drop)
        save()
    }

    private func place(_ chat: Chat, on board: BoardModel, section: UUID?, slot: UUID?, drop: BoardDrop?) {
        var slot = slot
        if slot == nil, case .swap(let target)? = drop, board.isSlot(target) { slot = target }
        if let slot, board.board.tiles.contains(where: { $0.id == slot }), board.chats[slot] == nil {
            board.place(chat, in: slot)
            board.focus(slot)
            return
        }
        let tile = UUID()
        let size = board.size
        board.edit { $0.put(tile, section: section, drop: drop, in: size) }
        board.place(chat, in: tile)
        board.focus(tile)
    }

    func detach(_ tile: UUID, from boardTab: ChatTab, select: Bool = true) {
        guard let board = boardTab.board, !boxBoardHeld() else { return }
        let chats = board.edit { $0.remove(tile) }
        returnToStrip(chats, after: boardTab, select: select)
    }

    func removeSection(_ id: UUID, from boardTab: ChatTab) {
        guard let board = boardTab.board, !boxBoardHeld() else { return }
        returnToStrip(board.edit { $0.removeSection(id) }, after: boardTab, select: false)
    }

    func returnToStrip(_ chats: [Chat], after boardTab: ChatTab, select: Bool = false) {
        guard !chats.isEmpty else { return }
        var index = newTabIndex((tabs.firstIndex { $0 === boardTab } ?? tabs.count - 1) + 1, from: boardTab)
        for chat in chats {
            let tab = ChatTab()
            tab.chat = chat
            tabs.insert(tab, at: min(index, tabs.count))
            index += 1
            if select { activeID = tab.id }
        }
        save()
    }

    package func storySaved() throws -> Data { try JSONEncoder().encode(persistenceSnapshot()) }
    package var storyListsLoaded: Bool { loaded }

    package static func storyRestore(folder: URL, saved: Data) -> Bool {
        guard let snapshot = try? JSONDecoder().decode(Saved.self, from: saved) else { return false }
        return restoreOnNextOpen(folder: folder, snapshot: snapshot)
    }

    func bindBoard(_ tab: ChatTab) {
        watchTiles(tab)
        tab.board?.onChange = { [weak self, weak tab] in
            if let tab { self?.watchTiles(tab) }
            self?.save()
            if self?.boxLaysOut == true { self?.boxLayoutSoon() }
        }
    }

    static func savedChat(_ chat: Chat) -> Saved.Tab {
        let resumable = chat.hasConversation ? chat.listedId : nil
        let draft = chat.composerDraft
        var saved = Saved.Tab(provider: chat.provider.rawValue, session: resumable, title: resumable.map { _ in chat.title }, draft: draft.isEmpty ? nil : draft)
        saved.settingsAt = resumable.flatMap { _ in chat.settingsChangedAt }
        saved.reminder = chat.reminder
        saved.opener = chat.opener
        return saved
    }
}

extension Workspace {
    func followFolder() {
        guard !isClosed, box == nil else { return }
        guard let now = identity.current() else {
            if !FileManager.default.fileExists(atPath: folder.path) { folderLost = true }
            return
        }
        folderLost = false
        if realPath(now.path) != realPath(folder.path) { move(to: now) }
    }

    func locateFolder() {
        let picked: URL?
        if StoryHost.installed {
            StoryHost.picks.append("Locate")
            picked = StoryHost.pickedFolder
        } else {
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.canCreateDirectories = true
            panel.allowsMultipleSelection = false
            panel.directoryURL = folder.deletingLastPathComponent()
            picked = panel.runModal() == .OK ? panel.url : nil
        }
        guard let url = picked else { return }
        identity = FolderIdentity(url)
        folderLost = false
        move(to: url)
    }

    func move(to new: URL) {
        let old = folder
        let oldKey = old.standardizedFileURL.path
        guard new.standardizedFileURL.path != oldKey else { return }
        let defaults = UserDefaults.standard
        for key in [SavedTabs.key(for: old), FolderKeys.key(Self.explorerKey, old)] { defaults.removeObject(forKey: key) }
        earlierFolders.append(old)
        folder = new
        if Self.open[oldKey] === self { Self.open[oldKey] = nil }
        Self.open[new.standardizedFileURL.path] = self
        files?.stop()
        files = nil
        search = nil
        let from = realPath(old.path), to = realPath(new.path)
        for tab in tabs {
            if let file = tab.file, let path = remapped(file.path, from: from, to: to) ?? remapped(file.path, from: old.path, to: new.path) {
                file.moved(to: URL(fileURLWithPath: path))
            }
            tab.chat?.folder = new
        }
        terminals.folder = new
        if tabs.contains(where: { $0.file != nil }) || explorerOpen { _ = filesStore() }
        SessionLog.shared.window("folder-moved", folder: new, tabs: tabs.count)
        persistNow()
        saveExplorer()
        onFolderMoved?(new)
        Task { await refresh() }
    }
}

extension String {
    package var isForkTitle: Bool { Workspace.forkBase(self) != nil }
}
