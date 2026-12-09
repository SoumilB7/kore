import AppKit
import Foundation
import HostClient
import KoreCore
import Observation
import src

/// A tab: empty (provider picker), showing a chat, one of a chat's sub-agents, a file, or a
/// board of chats.
/// An agent tab holds its parent's chat and reads its stores, so it can't drift from it.
@MainActor @Observable
package final class ChatTab: Identifiable {
    package let id = UUID()
    package var chat: Chat? {
        didSet { if chat !== oldValue { onChatChanged?(oldValue, chat) } }
    }
    @ObservationIgnored var onChatChanged: ((Chat?, Chat?) -> Void)?
    /// Set for an agent tab: the sub-agent of `chat` it shows.
    var agent: String?
    /// The sub-agent an agent tab shows, for a storyline's check.
    package var storyAgent: String? { agent }
    /// Set for a file tab.
    var file: FileDocument?
    /// A file opened by a single click in the tree: the next one replaces it (italic title).
    var isPreview = false
    /// A storyline's check of it.
    package var storyPreview: Bool { isPreview }
    /// Set for a board tab: its sections and the chats in them.
    package var board: BoardModel?

    var isEmpty: Bool { chat == nil && file == nil && board == nil }

    /// What the tab shows, for logs: "board", "file", "agent", "chat" or "picker".
    var kind: String { board != nil ? "board" : file != nil ? "file" : agent != nil ? "agent" : chat != nil ? "chat" : "picker" }

    package var title: String {
        if let board { return board.name }
        if let file { return file.name }
        if let agent, let name = chat?.transcript.agent(agent)?.name { return name }
        return chat?.title ?? "New tab"
    }
}

/// The tabs of one folder window. The folder's chats live in the CLIs' own stores, so every
/// app (Kore, the VS Code extensions, the CLIs) sees the same list, shown in the history
/// popover. The tabs are what was open in this folder last time, restored as they were.
@MainActor @Observable
package final class Workspace {
    /// The window's folder. It follows the folder when it's renamed or moved
    /// (`followFolder()`), so it changes only then.
    package private(set) var folder: URL
    /// The folder by identity, to find it again after a rename (FolderIdentity).
    @ObservationIgnored private var identity: FolderIdentity
    /// Where this folder was before renames in this run, oldest first: the CLIs keep its
    /// earlier chats under those paths, so history lists them too.
    private(set) var earlierFolders: [URL] = []
    /// The folder is gone (deleted, in the Trash, or its volume ejected): the explorer offers
    /// Locate….
    package private(set) var folderLost = false
    /// Tells the window its folder moved, so its scene value (and restore) follows.
    @ObservationIgnored var onFolderMoved: ((URL) -> Void)?
    @ObservationIgnored private var activation: NSObjectProtocol?
    let terminals: TerminalPanel
    package internal(set) var tabs: [ChatTab] {
        didSet {
            bindTabs(previous: oldValue)
            // Only when tabs open, close or move (a switch leaves the array alone): O(tabs).
            files?.watch(open: Set(tabs.compactMap { $0.file?.path }))
            if !tabHistory.ids.isEmpty { tabHistory.prune(open: Set(tabs.map(\.id)), selected: activeID) }
            if !tabGroups.isEmpty { tabGroups.normalize(order: tabs.map(\.id)) }
            if keptBoxGroups != nil { adoptBoxGroups() }
            if box != nil, boxLaysOut { boxLayoutSoon() }
            if !selection.isEmpty { keepSelectionTrue() }
            if resumeOffer != nil { keepResumeTrue() }
        }
    }
    /// The tabs this window selected, newest last: closing the selected one goes back to the one
    /// before it (TabHistory.swift).
    @ObservationIgnored private(set) var tabHistory = TabHistory()
    /// Browser-style groups of the tabs (TabGroups.swift).
    package internal(set) var tabGroups = TabGroups() {
        didSet { if box != nil, oldValue != tabGroups, boxLaysOut { boxLayoutSoon() } }
    }
    /// A box window's groups as kept here, and the box chats that have taken theirs up.
    @ObservationIgnored private var keptBoxGroups: KeptTabGroups?
    @ObservationIgnored private var takenBoxGroups: Set<String> = []
    /// Tabs picked together (TabSelection.swift): ⇧-click a range, ⌘-click one at a time. Empty
    /// while the active tab is the only one; else two or more, the active tab among them.
    package internal(set) var selection: Set<UUID> = []
    /// A close of many tabs in progress: each one remembered closed is part of it, so ⇧⌘T
    /// brings them all back.
    @ObservationIgnored var closingBatch: UUID?
    /// The local link's mark while a companion is linked; nil otherwise.
    var linkMark: LinkMark?
    /// A window whose chats live on a box (`BoxBinding`); nil for a folder on this Mac.
    @ObservationIgnored let box: BoxBinding?
    /// A chat move's sheet (Bring to this Mac, Send back), over the window while it's open.
    var moveSheet: MoveSheet?
    /// A chat paste's one line (1.11): copying, its one ask, or why it failed.
    var chatPaste: ChatPasteLine?
    /// The group whose popup is open, and whether its name field takes the keys.
    package internal(set) var groupEdit: TabGroupEdit?
    /// Chats that were working when this window last went, offered once to carry on (`askResume`).
    package internal(set) var resumeOffer: ResumeOffer?
    /// When this window was last saved before it went: the popup's "Kore closed at".
    @ObservationIgnored var resumeClosedAt: Date?
    /// The popup was put up (once a window, whatever it's answered).
    @ObservationIgnored var resumeAsked = false
    /// Trust's card is up in this window (`askTrust`).
    @ObservationIgnored var trustAsking = false
    /// What was working as a quit began, kept for every save after it (`Workspace.ending`).
    @ObservationIgnored var workAtEnd: [UUID: SavedWork]?
    /// The folder's window, once it's on screen (a storyline host sizes and snapshots it). Its
    /// close, not its view's, ends the chats.
    @ObservationIgnored package weak var window: NSWindow? {
        didSet {
            if window !== oldValue, LinkTaps.on { LinkTaps.layout?() }
            guard let window, window !== oldValue else { return }
            terminals.window = window
            // A folder new to Kore: whether to trust it, asked once (`askTrust`); then chats that
            // were working when it last went, asked once, in this window.
            Task { @MainActor [weak self] in
                await self?.askTrust()
                if let self, self.resumeOffer != nil, !self.resumeAsked { await self.askResume() }
            }
            // A box keeps its copy of the folder's trust for its own launches.
            tellBoxTrust()
            // A box window's link is checked while the window shows.
            box?.watchScreen(window)
            // Opened quietly (an agent's `--silent`): behind, the window that was key stays key.
            if Self.quietOpens.remove(windowKey) != nil { ArsenalWindows.lower(window) }
            // Opened by an agent: beside the windows in the space it's shown in, never a full-screen
            // space of its own (a window opened while Kore's front one was full screen took one).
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

    /// Each open folder's workspace. SwiftUI may build a window's content again (switching to
    /// another app and back has), and the chats in it must outlive that: only the window's
    /// close ends them.
    private static var open: [String: Workspace] = [:]
    private static var pendingRestores: [String: Saved] = [:]

    /// A closed window's snapshot is consumed once; an existing window is never replaced.
    @discardableResult
    static func restoreOnNextOpen(folder: URL, snapshot: Saved) -> Bool {
        let key = folder.standardizedFileURL.path
        guard open[key]?.isClosed != false else { return false }
        pendingRestores[key] = snapshot
        return true
    }

    /// Windows asked to open quietly, by `windowKey`: behind, not key, once they're on screen.
    static var quietOpens: Set<String> = []

    /// Windows an agent asked to open, by `windowKey`: kept out of full-screen spaces of their own.
    static var agentOpens: Set<String> = []

    /// Its key among the open workspaces: a box's, or this Mac's folder path.
    var windowKey: String { box?.key ?? folder.standardizedFileURL.path }

    /// The folder's workspace while its window is open, else a new one with its saved tabs.
    static func forWindow(_ folder: URL, restore: Bool) -> Workspace {
        let key = folder.standardizedFileURL.path
        if let workspace = open[key], !workspace.isClosed { return workspace }
        let workspace = Workspace(folder: folder, restore: restore)
        open[key] = workspace
        // A chat brought from a box, waiting for this window.
        workspace.landPending()
        SessionLog.shared.window("opened", folder: folder, tabs: workspace.tabs.count)
        return workspace
    }

    /// A box folder's workspace while its window is open, else a new one with the box's tabs.
    static func forBox(_ box: BoxBinding) -> Workspace {
        if let workspace = open[box.key], !workspace.isClosed { return workspace }
        let workspace = Workspace(folder: box.folderURL, restore: false, box: box)
        open[box.key] = workspace
        box.workspace = workspace
        // Its terminals run on the box, in its folder.
        workspace.terminals.remote = { box.terminal($0, draft: $1, history: $2) }
        workspace.terminals.left = { await box.leftShells() }
        // This runs while SwiftUI makes the window (a StateObject's init, inside a view update):
        // linking up and picking a chat change observed state, so they wait for the next turn.
        DispatchQueue.main.async {
            box.windowOpened()
            box.tabShown(workspace.activeTab)
            // Opened from a chat's row on the Welcome: that chat in front.
            if let chat = BoxBinding.pendingChat.removeValue(forKey: box.key) { box.select(chat) }
        }
        return workspace
    }

    /// The key window's active tab kind (`ChatTab.kind`), for a stall's line.
    static var frontTab: String? {
        open.values.first { $0.window?.isKeyWindow == true }?.activeTab.kind
    }

    private func windowClosed() {
        // History open as the window went: the box's link isn't held for it any more.
        paired?.letGo()
        if let closer { NotificationCenter.default.removeObserver(closer) }
        closer = nil
        if let activation { NotificationCenter.default.removeObserver(activation) }
        activation = nil
        SessionLog.shared.window("closed", folder: folder, tabs: tabs.count)
        if box == nil { AppModel.shared?.rememberClosedWorkspace(folder: folder, snapshot: persistenceSnapshot()) }
        closeAll()
        box?.windowClosed()
        if LinkTaps.on { LinkTaps.layout?() }
        let key = box?.key ?? folder.standardizedFileURL.path
        if Self.open[key] === self { Self.open[key] = nil }
    }
    private(set) var activeID: UUID {
        // A tab's close question goes with a switch.
        didSet {
            guard activeID != oldValue else { return }
            // The tab it was on first, if it's still here (a window's first selection is never pushed).
            if tabHistory.ids.last != oldValue, tabs.contains(where: { $0.id == oldValue }) { tabHistory.push(oldValue) }
            tabHistory.push(activeID)
            // End a native pinch before SwiftUI hides the old page; the host restores
            // the newly mounted page after layout.
            PinchZoom.selectTab(in: window, id: activeID, openTabs: tabs.map(\.id))
            if closing != nil { closing = nil }
            // So does the explorer or Devices floating over a narrow window, here as the switch
            // happens: the window's onChange heard of it only at its next redraw, and that was
            // the pane opening, so it closed again at once (the icon's first press did nothing).
            if explorerFloats {
                if explorerOpen { explorerOpen = false }
                if devicesOpen { devicesOpen = false }
            }
            if !selection.isEmpty { selection = [] }
            markShown()
            box?.tabShown(activeTab)
        }
    }

    /// The chat this window shows is the only one of its tabs that draws while it streams: the
    /// rest build their rows as they show (`TranscriptStore.unseen`), drawn or not under it.
    private func markShown() {
        let shown = activeTab.agent == nil ? activeTab.chat : nil
        for tab in tabs where tab.agent == nil {
            guard let chat = tab.chat else { continue }
            chat.transcript.hidden = chat !== shown
        }
    }
    /// Every chat the CLIs have for this folder, newest first, archived ones flagged.
    private(set) var chats: [SessionSummary] = []
    /// A Mac folder synced with a box folder: the box's chats there (the cue, History's rows).
    private(set) var paired: PairedBox?
    /// Sync level 2: the paired box folder's chats, as mirrors here (`ChatMirrorTabs`).
    @ObservationIgnored var mirrorBinding: BoxBinding?
    /// The paired box's chats in History, while it's open, and which of them are open there.
    private(set) var boxRows: [SessionSummary] = []
    @ObservationIgnored private var boxOpen: Set<String> = []
    private(set) var loaded = false
    private var refreshing: Task<Void, Never>?
    @ObservationIgnored private var readAgain = false
    /// A running chat's tab asking before its close ends the turn (`requestClose`).
    var closing: CloseAsk?
    /// The explorer floats over the content (a narrow window), so Esc closes it.
    @ObservationIgnored var explorerFloats = false
    /// The explorer's files; made when the explorer first opens or a file first shows.
    private(set) var files: FilesStore?
    package var explorerOpen = false {
        didSet {
            // One leading pane at a time: the explorer or Devices.
            if explorerOpen, devicesOpen { devicesOpen = false }
            // A box's window never reads this Mac's disk for it.
            if explorerOpen, !oldValue, box == nil {
                // Opened: the tree shows the active tab's file, as VS Code's auto-reveal does.
                let files = filesStore()
                if let path = activeTab.file?.path { Task { await files.reveal(path) } }
            }
            saveExplorer()
        }
    }
    /// The menu bar's view of the window (`watchMenu`).
    var menu = MenuState()
    var explorerWidth = Layout.Explorer.width {
        didSet { if !paneDragging { saveExplorer() } }
    }
    /// A leading pane's sash is being dragged: its width is saved once, as the drag ends.
    @ObservationIgnored var paneDragging = false {
        didSet { if oldValue, !paneDragging { saveExplorer() } }
    }
    /// KoreNet's devices as the window's leading pane (the network icon, Kore ▸ Devices…), in the
    /// explorer's place: opening one closes the other. Kept with the explorer's state.
    package var devicesOpen = false {
        didSet {
            if devicesOpen, explorerOpen { explorerOpen = false }
            if devicesOpen != oldValue { saveExplorer() }
        }
    }
    package var devicesWidth = Layout.Devices.width {
        didSet { if !paneDragging { saveExplorer() } }
    }
    /// The title row's Sync button: a box's window only.
    var hasBoxButton: Bool { box != nil }
    /// The box a window's chats live on, by its alias; nil for a folder on this Mac (storylines).
    package var boxAlias: String? { box?.alias }
    /// ⌘P: files, or go to line (⌃G).
    var quickOpen: QuickOpenMode?
    /// What the sidebar shows: the tree, or Search (⇧⌘F).
    var sidebar = SidebarMode.explorer
    /// The Search view's state; made when Search first shows.
    private(set) var search: SearchStore?
    /// Files opened, most recent first (quick open's empty state).
    private(set) var recentFiles: [String] = []
    @ObservationIgnored private var saveQueued = false
    @ObservationIgnored private var saveGeneration = 0
    @ObservationIgnored package private(set) var isClosed = false
    @ObservationIgnored private var drafts: [String: ChatDraft] = [:]
    @ObservationIgnored private var retainedAttachments: [UUID: [Attachment]] = [:]
    private(set) var closedTabs: [Saved.Closed] = []
    /// The chats restored from last time: only these are checked against the CLIs' first lists
    /// (a chat opened before the lists came isn't closed for being missing from them).
    @ObservationIgnored private var restoredChats: Set<ObjectIdentifier> = []

    init(folder: URL, restore: Bool = true, box: BoxBinding? = nil) {
        Self.keepsSenders()
        self.folder = folder
        self.box = box
        identity = FolderIdentity(folder)
        terminals = TerminalPanel(folder: folder)
        let pending = Self.pendingRestores.removeValue(forKey: folder.standardizedFileURL.path)
        let saved = pending ?? (restore ? Self.saved(for: folder) : nil)
        drafts = saved?.drafts ?? [:]
        closedTabs = Array((saved?.closed ?? []).suffix(20))
        let savedTabs = saved?.tabs ?? []
        var restored = box?.openTabs() ?? savedTabs.map { Self.tab($0, in: folder) }
        var groups = TabGroups()
        for group in saved?.groups ?? [] { groups.add(group) }
        for (tab, savedTab) in zip(restored, savedTabs) where savedTab.group != nil { groups.set(tab.id, to: savedTab.group) }
        let resume = box == nil ? Self.resumeItems(restored, savedTabs) : []
        // A file open twice (saved under two spellings of its path) comes back once.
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
        // A box keeps the tabs, this Mac their groups: taken up as the box's chats come.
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
        // A box's window opens on its panel: the box folder's files.
        if box != nil { explorerOpen = true }
        bindTabs(previous: [])
        trimDrafts()
        Self.made += 1
        openedOrder = Self.made
        Self.all.add(self)
        watchMenu()
        // Restored file tabs follow the disk too.
        if tabs.contains(where: { $0.file != nil }) { _ = filesStore() }
        // Coming back to Kore checks the folder is still where it was (one lookup, no polling).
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

    // MARK: The paired box

    /// The folder's pair was made or stopped: its cue and History follow.
    func followPairedBox() {
        guard box == nil else { return }
        let pair = PairedBox.pairFor(folder)
        guard pair?.alias != paired?.alias || pair?.box != paired?.folder else { return }
        paired?.letGo()
        paired = pair.map { PairedBox(alias: $0.alias, folder: $0.box) }
        boxRows = []
        adoptMirrors()
    }

    /// A box's link came or went (its window opened or closed): the paired windows' cues read it again.
    /// Called while a box window is being made (inside a SwiftUI update), so the cues change on the
    /// next turn of the run loop: setting observed state mid-update aborts the app.
    static func boxLinkChanged(_ alias: String) {
        DispatchQueue.main.async {
            for workspace in all.allObjects where !workspace.isClosed && workspace.paired?.alias == alias { workspace.paired?.refresh() }
        }
    }

    /// History opened: the paired box's open chats at once, then its closed ones once linked.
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

    /// History closed: the link goes unless a box window holds it.
    func historyClosed() { paired?.letGo() }

    /// A History row of the paired box's ("on mybox"), and why it can't be renamed here.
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
        // A tab of a folded group, picked from elsewhere (⌘P, History, the »N list): the group opens.
        if tab.id != activeID, let group = tabGroups.group(of: tab.id), group.folded {
            tabGroups.update(group.id) { $0.folded = false }
        }
        activeID = tab.id
        // A file the tree's own click opened shows there already: nothing to reveal or redraw.
        if let file = tab.file, explorerOpen, let files, !files.shows(file.path) {
            Task { await files.reveal(file.path) }
        }
        // A box file: shown in the box's tree too.
        if let path = tab.file?.box?.path, explorerOpen, let box, box.filesMade, box.files.selection != path {
            Task { await box.files.reveal(path) }
        }
    }

    func newTab() { newTab(after: nil) }

    /// A new empty tab in front: right after `anchor` (past its group) when it's still here,
    /// else where new tabs go.
    func newTab(after anchor: ChatTab?) {
        let tab = ChatTab()
        if let anchor, let index = tabs.firstIndex(where: { $0 === anchor }) {
            tabs.insert(tab, at: newTabIndex(index + 1, from: anchor))
        } else {
            tabs.insert(tab, at: newTabIndex(tabs.count, from: activeTab))
        }
        activeID = tab.id
    }

    /// A tab moved to right after `anchor` (past its group); nothing when either has gone.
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

    /// Starts a chat of the provider with that id ("claude", "codex") in the active tab, or a new
    /// tab when the active one has a chat. False for an unknown id.
    package func start(provider id: String, model: String? = nil) -> Bool {
        start(provider: id, model: model, select: true) != nil
    }

    /// `start`, and the chat; with `select` false, a new tab at the end that leaves the tab in
    /// front where it is (a window's one empty tab takes it, as it shows nothing else).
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
        // Before its view appears and starts the CLI: it launches with this model.
        if let model { tab.chat?.launchModel = model }
        return tab.chat
    }

    /// A new chat of the provider in a tab of its own at the end (past the front tab's group, as
    /// `newTabIndex` puts new tabs), from outside the window (the
    /// local link): the tab the owner is on stays selected, and the chat starts in the
    /// provider's first mode (Manual). Nil for an unknown provider.
    package func startChatFromLink(provider id: String) -> Chat? {
        guard let provider = Registry.provider(id) else { return nil }
        let tab = ChatTab()
        let chat = Chat(provider: provider, folder: folder)
        Self.linkStarts(chat)
        tab.chat = chat
        tabs.insert(tab, at: newTabIndex(tabs.count, from: activeTab))
        return chat
    }

    /// A box's chat back in a tab, at `index` (where it was), selected unless `quiet`.
    private func place(_ chat: Chat, at index: Int, quiet: Bool = false) {
        // A chat a tab shows already (History's open row), or a box chat its window adopted
        // already (the box listed it before this answer came).
        if let shown = tab(showing: chat) ?? (chat.services as? BoxChatServices)?.chatId.flatMap({ boxTab($0) }) {
            if !quiet { select(shown) }
            return
        }
        let tab = ChatTab()
        tab.chat = chat
        let lone = tabs.count == 1 && tabs[0].isEmpty
        if lone { tabs.removeAll() }
        // At the end (a new one): as any new tab, past the front tab's group; else where it was,
        // never splitting a group.
        tabs.insert(tab, at: index >= tabs.count ? newTabIndex(tabs.count, from: lone ? nil : activeTab) : newTabIndex(index))
        if !quiet || lone { activeID = tab.id }
    }

    /// A past chat of this Mac's in a tab of its own at the end (past the front tab's group), the
    /// tab in front left there
    /// (`kore open --silent`); its tab when it's open already.
    func openQuietly(_ session: SessionSummary) {
        if tab(for: session.id, provider: Registry.provider(for: session.agent).id) != nil { return }
        if activeTab.isEmpty {
            activeTab.chat = chat(session)
            return
        }
        let tab = ChatTab()
        tab.chat = chat(session)
        tabs.insert(tab, at: newTabIndex(tabs.count, from: activeTab))
    }

    /// Shows a chat: its tab if already open, else the empty active tab or a new one (right
    /// after `anchor`, past its group, when given).
    package func open(_ session: SessionSummary, after anchor: ChatTab? = nil) {
        // The paired box's: in its window there.
        if let paired, boxRowPlace(session.id) != nil {
            let isOpen = boxOpen.contains(session.id)
            Task { await paired.open(session, isOpen: isOpen) }
            return
        }
        // On a box: an open chat's tab in front; a closed chat it keeps, back on the box and in a
        // tab here.
        if box != nil {
            if let tab = boxTab(session.id) {
                select(tab)
                return
            }
            Task { _ = await openBoxSession(session) }
            return
        }
        if let tab = tab(for: session.id, provider: Registry.provider(for: session.agent).id) {
            select(tab)
            return
        }
        if !activeTab.isEmpty { newTab(after: anchor) }
        activeTab.chat = chat(session)
    }

    /// A box window's past chat in a tab, as History opens it: its tab in front when it's shown
    /// (`opened` false), else a closed chat back on the box, or a past session its CLI keeps, as a
    /// box chat (1.9). Nil when the box didn't open it (or this isn't a box's window).
    /// `ceiling`: how high its mode may go before its owner raises it (`ModeCeilings`), kept on the box.
    func openBoxSession(_ session: SessionSummary, quiet: Bool = false, ceiling: Int? = nil) async -> (chat: Chat, opened: Bool)? {
        guard let box else { return nil }
        if let shown = box.shownChat(session.id) {
            if !quiet, let tab = tab(showing: shown) { select(tab) }
            return (shown, false)
        }
        guard let chat = await box.openSession(session, ceiling: ceiling) else { return nil }
        // The box answered with a chat a tab shows already (the session it holds): that tab.
        if let tab = tab(showing: chat) {
            if !quiet { select(tab) }
            return (chat, false)
        }
        place(chat, at: tabs.count, quiet: quiet)
        chats.removeAll { $0.id == session.id }
        return (chat, true)
    }

    /// The tab showing a chat itself, or the board it's on.
    private func tab(showing chat: Chat) -> ChatTab? {
        tabs.first { $0.agent == nil && ($0.chat === chat || $0.board?.orderedChats.contains { $0 === chat } == true) }
    }

    /// The tab showing a box chat (by its id, or the CLI session it holds), or the board it's on.
    private func boxTab(_ id: String) -> ChatTab? { box?.shownChat(id).flatMap { tab(showing: $0) } }

    /// Shows a chat's sub-agent in its own tab: its tab if already open, else a new one right
    /// after the parent's tab (or the parent's last agent tab), so the family sits together.
    func openAgent(_ id: String, of chat: Chat) {
        if let tab = tabs.first(where: { $0.chat === chat && $0.agent == id }) {
            select(tab)
            return
        }
        let tab = ChatTab()
        tab.chat = chat
        tab.agent = id
        let family = tabs.indices.filter { tabs[$0].chat === chat }
        // In its chat's group, if it has one: beside its chat, the group whole.
        if let parent = family.first, let group = tabGroups.member[tabs[parent].id] { tabGroups.set(tab.id, to: group) }
        tabs.insert(tab, at: (family.last ?? tabs.count - 1) + 1)
        activeID = tab.id
    }

    /// A fork of `chat` from one of its user messages, in a new tab right after it: the history
    /// before that message, the message itself in the composer (not sent), the same mode, and
    /// "<title> (fork)" (the Claude Code extension's fork), then "(fork 2)" and on
    /// (`forkTitle`). Its settings are its original's (`open(_:of:)`); `arsenal` false: its
    /// Arsenal stays off (an agent's fork).
    @discardableResult
    func fork(_ chat: Chat, _ start: ForkStart, text: String, arsenal: Bool = true) -> Chat? {
        let title = Self.forkTitle(of: chat.title, taken: chats.map(\.title) + tabs.compactMap { $0.chat?.title })
        let fork: Chat
        // A box's chat forks on the box: its fork is a new chat there, made from the same point.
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
            // Listed in the history at once, under an id of its own, though its CLI may make it
            // only on its first message (`KoreForks`).
            let id = UUID().uuidString.lowercased()
            point.id = id
            KoreForks.shared.add(
                KoreForks.Fork(cli: chat.provider.id, folder: folder, key: id, title: title, from: point.from, at: point.at, source: chat.title))
            if !chats.contains(where: { $0.id == id }) {
                chats.insert(SessionSummary(id: id, agent: chat.provider.historyAgent, title: title, updated: .now), at: 0)
            }
            fork = Chat(
                provider: chat.provider, folder: folder,
                resume: SessionSummary(id: point.from, agent: chat.provider.historyAgent, title: title, updated: .now),
                fork: point, forkedFrom: chat.title)
        case .fresh:
            // Nothing of its own before the message, but an imported chat has the carried part:
            // it's carried again into the fork's new session (Codex's injected history isn't a
            // turn its fork could start after).
            if let imported = chat.imported {
                Task { await recarry(imported, from: chat, text: text, title: title) }
                return nil
            }
            fork = Chat(provider: chat.provider, folder: folder)
        }
        open(fork, of: chat, text: text, arsenal: arsenal, filled: start.filled)
        return fork
    }

    /// A fork's name: its chat's base title (a fork's own, without its "(fork n)") and the first
    /// "(fork)", "(fork 2)", … that no chat of the folder has.
    nonisolated static func forkTitle(of title: String, taken: [String]) -> String {
        let base = forkBase(title) ?? title
        let used = Set(taken)
        var n = 1
        while used.contains(n == 1 ? "\(base) (fork)" : "\(base) (fork \(n))") { n += 1 }
        return n == 1 ? "\(base) (fork)" : "\(base) (fork \(n))"
    }

    /// A fork's title without its "(fork)" / "(fork n)"; nil when it isn't one.
    nonisolated static func forkBase(_ title: String) -> String? {
        guard title.hasSuffix(")"), let open = title.range(of: " (fork", options: .backwards) else { return nil }
        let number = title[open.upperBound..<title.index(before: title.endIndex)]
        guard number.isEmpty || (number.first == " " && Int(number.dropFirst()).map { $0 > 1 } == true) else { return nil }
        return String(title[..<open.lowerBound])
    }

    /// The fork of an imported chat from its first own message: the history kept with its
    /// import written again as a new session of its CLI, fitted to its window now.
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
        // Its carried history has its own estimate (`seedImportedContext`), not the original's.
        open(fork, of: chat, text: text, filled: false)
    }

    /// `filled`: the fork has history before its first message (its original's reading shows).
    private func open(_ fork: Chat, of chat: Chat, text: String, arsenal: Bool = true, filled: Bool = true) {
        fork.controls.mode = chat.controls.mode
        // Its original's ceiling, whatever its CLI says the history ended in.
        if let ceiling = chat.modeCeiling, fork.modeCeiling == nil { fork.setModeCeiling(ceiling) }
        fork.controls.planMode = chat.controls.planMode
        // Kept under its session once its CLI names one.
        fork.controls.planAllow = chat.controls.planAllow
        // Its model and effort shown as its original's from the start, not its CLI's defaults.
        fork.startOn(
            model: chat.controls.modelId ?? chat.launchModel, effort: chat.controls.effort ?? chat.launchEffort,
            models: chat.controls.models.isEmpty ? ArsenalModels.seen[chat.provider.id] ?? [] : chat.controls.models)
        fork.launchFastMode = chat.launchFastMode ?? (chat.controls.fastKnown ? chat.controls.fastMode : nil)
        fork.inheritAutoCompact(from: chat)
        // Its wheel from the start, filled as its original's, the same point marked on it.
        fork.seedForkContext(from: chat, filled: filled)
        fork.original = chat
        fork.restoreDraft(text, commands: chat.controls.commands)
        if let probe = DevSnapshot.forkSend {
            // Test hook: send a probe in the fork, once its CLI is up.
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

    /// Switches to the tab of the chat `chat` was forked from; nil when that tab is closed.
    func openOriginal(of chat: Chat) -> (() -> Void)? {
        // An imported chat's source, when it's one of this folder's chats.
        if chat.original == nil, let source = chat.imported?.record.source.session,
            let session = chats.first(where: { $0.id == source })
        {
            return { [weak self] in self?.open(session) }
        }
        guard let original = chat.original, tab(of: original) != nil else { return nil }
        return { [weak self, weak original] in
            // Checked again on the click: the tab may have closed since.
            guard let self, let original, let tab = self.tab(of: original) else { return }
            self.select(tab)
        }
    }

    /// The tab showing a chat itself (not one of its agents).
    func tab(of chat: Chat) -> ChatTab? {
        tabs.first { $0.chat === chat && $0.agent == nil }
    }

    /// Tabs whose unsaved file is being asked about.
    @ObservationIgnored private var askingClose: Set<UUID> = []

    /// Ends the tab's chat, and closes its agents' tabs with it. Closing an agent tab only
    /// closes the view. Closing the last tab leaves a fresh empty one.
    func close(_ tab: ChatTab, remember: Bool = true, asked: Bool = false) {
        guard let index = tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        // A box chat's tab closes its chat there (D7): not while a box that lays out its
        // windows is away.
        if tab.chat?.services is BoxChatServices, boxLayoutHeld() { return }
        if tab.board != nil, boxBoardHeld() { return }
        tab.file?.flushAutoSave()
        // Unsaved edits ask first (Kore's own question); the tab closes once it's answered.
        if !asked, let file = tab.file, file.isDirty {
            // Asked already: a second question, answered Save, would write what the first let go.
            guard askingClose.insert(tab.id).inserted else { return }
            Task { @MainActor in
                defer { self.askingClose.remove(tab.id) }
                if await Self.confirmClose(file, in: self.window) { self.close(tab, remember: remember, asked: true) }
            }
            return
        }
        // Closing a board gives its chats back to the strip, where it was.
        if let board = tab.board {
            // The box keeps its boards: this one stays away here while it's empty there.
            if let box, let id = box.layoutState.boards.removeValue(forKey: tab.id) { box.layoutState.closedBoards.insert(id) }
            let chats = board.orderedChats
            board.close()
            returnToStrip(chats, after: tab, select: false)
        } else if remember, box == nil, !tab.isMirror {
            rememberClosed(tab, at: index)
        } else if remember, let box, tab.agent == nil, let chat = tab.chat {
            // On a box: the box keeps the chat, and ⇧⌘T asks for it back.
            box.rememberClosed(chat, at: index, batch: closingBatch)
        }
        if tab.agent == nil, let chat = tab.chat {
            for agentTab in tabs where agentTab.chat === chat && agentTab.agent != nil { remove(agentTab) }
            box?.tabClosed(chat)
            // A Mac chat's kept files for a restore go with it (a box drops its own).
            if box == nil, !tab.isMirror, let session = chat.sessionId { FileHistory.drop(session) }
        }
        remove(tab, at: tabs.firstIndex(where: { $0.id == tab.id }) ?? index)
        save()
    }

    /// A box chat's tab whose chat the box no longer has open (closed or archived elsewhere): it
    /// leaves with its agents' tabs, nothing said to the box and nothing kept to reopen here.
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
        // The selected tab closed: back to the one selected just before it, as a browser goes
        // back; else (none, or it's folded away in a group, never unfolded for this) its neighbour.
        if activeID == tab.id { activeID = backTo(closing: tab.id) ?? tabs[min(index, tabs.count - 1)].id }
    }

    /// The tab selected just before `closing`, if it's still here and not hidden in a folded group.
    private func backTo(closing: UUID) -> UUID? {
        guard let id = tabHistory.previous(closing: closing), tabs.contains(where: { $0.id == id }),
            tabGroups.group(of: id)?.folded != true
        else { return nil }
        return id
    }

    // MARK: - Reload

    /// ⇧⌘R: every tab read again, and the history list too.
    func reload() {
        reload(tabs)
        // Only a list already read: a first read also settles the restored tabs, and would
        // close a chat just reopened that its CLI's list leaves out.
        if loaded { Task { await refresh() } }
    }

    /// ⌘R (the active tab) or ⇧⌘R (all of them): a chat closes its CLI and opens again from its
    /// saved history, on the same model with its draft; one with a turn, an agent or a command
    /// running waits for the last to end, unless the reload comes again. A file reads its disk
    /// again, unless it has unsaved edits.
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

    // MARK: - Tab keys

    /// A close that would end a running turn asks first, as sign-out does: the tab turns into the
    /// question, and its Yes or a second ⌘W, a double click's time later, closes it. `window`:
    /// it was the window's last tab, so the window closes with it.
    struct CloseAsk: Equatable {
        let tab: UUID
        let window: Bool
        let at: TimeInterval
        /// Asked for a close of many tabs (`requestClose(_:)`): Stop closes them all.
        var many: [UUID]? = nil
    }

    enum CloseStep: Equatable { case ask, wait, close, closeWindow }

    /// What closing `tab` does now: ask while its chat's turn runs, then (once asked, and past a
    /// double click's time) close it, or the window when `window`.
    func closeStep(_ tab: ChatTab, window: Bool, now: TimeInterval) -> CloseStep {
        if tab.agent == nil, tab.chat?.isBusy == true {
            guard let closing, closing.tab == tab.id else { return .ask }
            if now - closing.at < NSEvent.doubleClickInterval { return .wait }
        }
        return window ? .closeWindow : .close
    }

    /// Closing `tab` would leave no other: its chat's agent tabs go with it.
    func isLast(_ tab: ChatTab) -> Bool {
        tabs.allSatisfy { $0.id == tab.id || (tab.agent == nil && tab.chat != nil && $0.chat === tab.chat) }
    }

    /// The tab's ×, its menu's Close Tab, and ⌘W (`window`: on the last tab, as the window's
    /// close does).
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

    /// The question's Stop: closes at once. (Only the × and ⌘W wait out a double click's time: the
    /// question's Cancel is where the × was, Stop isn't.)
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

    /// The tab showing the close question: asked, and its turn still running.
    func asking(_ tab: ChatTab) -> Bool { closing?.tab == tab.id && tab.chat?.isBusy == true }

    /// ⌃⇥ / ⌃⇧⇥: the next or previous tab, round from the last to the first; a folded group's
    /// tabs are passed over.
    func selectAdjacent(_ step: Int) {
        let shown = stripTabs
        guard let index = shown.firstIndex(where: { $0.id == activeID }) else { return }
        let count = shown.count
        select(shown[((index + step) % count + count) % count])
    }

    /// ⌘1–8: that tab, when there is one; ⌘9: the last, as in Safari. Counted along the strip.
    func selectNumber(_ n: Int) {
        let shown = stripTabs
        let index = n == 9 ? shown.count - 1 : n - 1
        guard shown.indices.contains(index) else { return }
        select(shown[index])
    }

    /// Open over the window, and closed by Esc before anything in the chat: a tab's close
    /// question, quick open, the explorer or Devices floating over a narrow window.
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

    // MARK: - Files

    enum SidebarMode { case explorer, search }

    func searchStore() -> SearchStore {
        if let search { return search }
        let store = SearchStore(folder: folder)
        search = store
        return store
    }

    /// ⇧⌘F: the sidebar on Search, with the caret in its field and any one-line editor
    /// selection as the query.
    func showSearch() {
        explorerOpen = true
        sidebar = .search
        // A box folder's Search is the box's (`fs.search`): this Mac's disk isn't read for it.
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

    /// Shows a file: its tab if open, else the preview tab (single click in the tree) or a
    /// new tab after the active one.
    /// `select`: a place to select once the editor shows (a search hit).
    func openFile(_ url: URL, preview: Bool = false, select place: FileDocument.Place? = nil) {
        // A box window's file (a link in a chat, a recent): the box's, never this Mac's disk.
        if let box {
            guard let path = box.boxPath(url.path) else { return }
            openBoxFile(path, preview: preview)
            if let place { activeFile?.reveal(place) }
            return
        }
        _ = filesStore()
        // The real path, as the watcher and the tree see it.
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
            // A lone empty tab gives its place to the file.
            tabs = [tab]
        } else {
            let index = tabs.firstIndex { $0.id == activeID } ?? tabs.count - 1
            tabs.insert(tab, at: newTabIndex(index + 1, from: activeTab))
        }
        select(tab)
    }

    func keep(_ tab: ChatTab) { tab.isPreview = false }

    // MARK: - Order

    /// Puts a tab at `index` among the tabs (a drag in the tab bar). A preview tab that's moved is
    /// kept, as in VS Code: placing it says it's wanted. The order is saved with the folder.
    /// In groups, the tab joins a group it lands inside, keeps its own while it still touches it,
    /// and otherwise leaves it.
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
                // Still beside its own group.
            } else {
                tabGroups.set(tab.id, to: nil)
            }
        }
        tabs = order
    }

    /// Moves the active tab one place right (`+1`) or left (`-1`): ⌃⇧⇟ / ⌃⇧⇞.
    func moveActive(by step: Int) {
        guard let from = tabs.firstIndex(where: { $0.id == activeID }) else { return }
        moveTab(tabs[from], to: from + step)
    }

    // MARK: - Files the agents' turns changed

    /// A file changed by the running or latest turn of this window's chats (look §8): the
    /// counts add up across chats, and each chat that wrote it is named.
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
            /// "Claude", "Codex": who to name in the editor's notice.
            var provider = ""
            /// That chat's turn is still running.
            var running = false
        }

        var help: String { sources.map(\.chat).joined(separator: ", ") }
    }

    /// By real path; reading it tracks every open chat's turn.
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

    /// The folders above changed files, for the tree's change points.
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

    /// The changes a turn made to one file, for the changes modal.
    func changes(of path: String, in source: Touch.Source) -> [FileChange] {
        guard let chat = tabs.first(where: { $0.id == source.tab })?.chat else { return [] }
        return chat.transcript.changes(ofTurn: source.turn).filter { realPath($0.path) == path }
    }

    /// A file or folder was renamed in the explorer: open files under it follow.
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

    /// A path inside the folder, relative to it (resolving /tmp-style links).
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

    /// ⌘,: the active chat's Account popup. A tab with no chat (the picker) or an agent's has no
    /// composer for it: nothing happens.
    func openAccount() {
        guard activeTab.agent == nil else { return }
        activeTab.chat?.openAccount()
    }

    /// ⌥⌘K: the active chat tab's Arsenal, as its right-click row. A board, an agent's tab or a
    /// file has none.
    func toggleArsenal() {
        guard activeTab.agent == nil, let chat = activeTab.chat else { return }
        Arsenal.shared.flip(chat)
    }

    /// Chats with work a quit would end: a turn or an agent running, or a background command
    /// (or an armed scheduled job) live.
    package var workingChats: Int {
        // A box's chats run on there: quitting here doesn't stop them.
        guard box == nil else { return 0 }
        return (tabs.filter { $0.agent == nil }.compactMap(\.chat) + tabs.flatMap { $0.board?.orderedChats ?? [] })
            .filter { $0.isWorking || $0.commands.summary.total > 0 }.count
    }

    /// Every open folder window's workspace, for the quit check.
    package static let all = NSHashTable<Workspace>.weakObjects()

    /// Workspaces made so far: each one's place in the order its window opened.
    private static var made = 0
    /// Its place in the order windows opened (a phone lists them so, not in `all`'s hash order).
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

    /// Open files in a work tree whose `HEAD` or index moved re-diff against the new `HEAD`.
    private func gitMoved(_ trees: [String]) {
        for tab in tabs {
            guard let file = tab.file, file.loaded, file.isText else { continue }
            if trees.contains(where: { file.path.hasPrefix($0 + "/") }) { file.editor.refreshChanges() }
        }
    }

    /// Save, don't save, or cancel; true when the tab may close.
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
        /// The Devices pane, on the other side: nil in what an earlier version kept.
        var devices: Bool?
        var devicesWidth: CGFloat?
    }

    private static let explorerKey = "explorer"
    /// The panes of folders that leave nothing behind (temporary folders, dev runs), by path: a
    /// window closed and opened again in the same run comes back as it was, nothing written.
    private static var unsavedExplorer: [String: ExplorerState] = [:]

    private func saveExplorer() {
        guard box == nil else { return }
        let state = ExplorerState(open: explorerOpen, width: explorerWidth, devices: devicesOpen, devicesWidth: devicesWidth)
        guard Self.persists(folder) else {
            Self.unsavedExplorer[folder.standardizedFileURL.path] = state
            return
        }
        UserDefaults.standard.set(try? JSONEncoder().encode(state), forKey: Self.key(Self.explorerKey, folder))
    }

    private static func savedExplorer(for folder: URL) -> ExplorerState? {
        // Kept this run where nothing is written; else what was saved (a dev run reads it too).
        if !persists(folder), let kept = unsavedExplorer[folder.standardizedFileURL.path] { return kept }
        let data = stored(explorerKey, folder)
        return data.flatMap { try? JSONDecoder().decode(ExplorerState.self, from: $0) }
    }

    // MARK: - The folder's chats

    /// Re-reads both CLIs' chats for the folder (for the history popover). Asked while a read is
    /// under way, it reads once more after it: that read may have looked before a chat came.
    func refresh() async {
        if let refreshing {
            readAgain = true
            return await refreshing.value
        }
        let task = Task {
            await load()
            while readAgain {
                readAgain = false
                await load()
            }
        }
        refreshing = task
        await task.value
        refreshing = nil
    }

    private func load() async {
        // A box's history: the closed chats it keeps for this folder.
        if let box {
            chats = await box.closedHistory()
            loaded = true
            return
        }
        let folder = folder
        // The folder's earlier paths too: a renamed folder's chats stay under its old path.
        let earlier = earlierFolders
        var lists: [String: [SessionSummary]] = [:]
        let scripted = StorylineSeams.sessions
        await withTaskGroup(of: (String, [SessionSummary]?).self) { group in
            for provider in Registry.all {
                let stand = scripted?(provider.id, folder)
                let earlierStands = earlier.map { scripted?(provider.id, $0) }
                group.addTask {
                    let own: [SessionSummary]? = stand?.own == false ? [] : await provider.sessions(folder)
                    var older: [SessionSummary] = []
                    for (path, earlierStand) in zip(earlier, earlierStands) {
                        if earlierStand?.own != false, let listed = await provider.sessions(path) { older += listed }
                        older += earlierStand?.extra ?? []
                    }
                    // Kore's forks its CLI doesn't list yet, or lists under another title.
                    return (provider.id, own.map { list in
                        var seen = Set(list.map(\.id))
                        let all = list + older.filter { seen.insert($0.id).inserted }
                        return KoreForks.shared.merged(all + (stand?.extra ?? []), cli: provider.id, agent: provider.historyAgent, folder: folder)
                    })
                }
            }
            // Each CLI's list shows as it comes (Claude's is a quick file read; Codex asks its
            // app-server). A CLI that hasn't answered keeps what was shown.
            for await (id, list) in group {
                if let list { lists[id] = list }
                let shown = chats
                chats = Registry.all.flatMap { provider in
                    lists[provider.id] ?? shown.filter { $0.agent == provider.historyAgent }
                }
                .sorted { $0.updated > $1.updated }
            }
        }
        if !loaded { reconcileRestored(listed: Set(lists.keys)) }
        loaded = true
        if let hold = storyReadHold {
            storyReadHold = nil
            await hold()
        }
    }

    /// Storylines: run once when a read of the folder's chats is done, before it ends (a read
    /// still under way while the storyline acts).
    @ObservationIgnored package var storyReadHold: (@MainActor () async -> Void)?
    /// Storylines: a read of the folder's chats, not waited for.
    package func storyStartRefresh() { Task { await refresh() } }
    /// Storylines: the History's rows by id, and whether a read is under way.
    package var storyHistoryRead: (ids: [String], reading: Bool) { (historyChats.map(\.id), refreshing != nil) }

    /// Restored tabs against the CLIs' lists: chats archived or deleted elsewhere since last
    /// time are dropped, and titles renamed elsewhere are taken up. (Tabs of a CLI whose list
    /// couldn't be read are left alone.)
    private func reconcileRestored(listed: Set<String>) {
        let byId = Dictionary(chats.map { (Self.draftKey(Registry.provider(for: $0.agent).id, $0.id), $0) }, uniquingKeysWith: { first, _ in first })
        for entry in closedTabs {
            guard let provider = entry.tab.provider, let id = entry.tab.session, listed.contains(provider) else { continue }
            if byId[Self.draftKey(provider, id)]?.archived != false { discardRecovery(provider: provider, session: id) }
        }
        for tab in tabs where tab.agent == nil {
            guard let chat = tab.chat, restoredChats.contains(ObjectIdentifier(chat)), chat.resumed, let id = chat.sessionId else { continue }
            if let session = byId[Self.draftKey(chat.provider.id, id)] {
                if session.archived { discardRecovery(provider: chat.provider.id, session: id); close(tab, remember: false) } else { chat.adoptName(session.title) }
            } else if listed.contains(chat.provider.id) {
                discardRecovery(provider: chat.provider.id, session: id)
                close(tab, remember: false)
            }
        }
    }

    /// Archives a chat in its CLI (Codex: `thread/archive`; Claude has no archive of its own, so
    /// Kore keeps a hidden list, as the Claude Code extension does) and closes its tab.
    func archive(_ session: SessionSummary) async {
        // A box keeps its folder's history (1.9): archived there; an open tab of it closes.
        if let box {
            guard await box.archiveSession(session.id, true) else { return }
            if let tab = tabs.first(where: { ($0.chat?.services as? BoxChatServices)?.chatId == session.id && $0.agent == nil }) {
                close(tab, remember: false)
            }
            return setArchived(session.id, true)
        }
        let provider = Registry.provider(for: session.agent).id
        discardRecovery(provider: provider, session: session.id)
        if let tab = tab(for: session.id, provider: provider) { close(tab, remember: false) }
        // A fork its CLI never made has nothing to archive: it's let go.
        if KoreForks.shared.find(cli: provider, id: session.id)?.made == false {
            KoreForks.shared.forget(cli: provider, id: session.id)
            chats.removeAll { $0.id == session.id }
            return
        }
        await providerArchive(session, true)
        setArchived(session.id, true)
    }

    /// The CLI's own archive (a storyline host's, in its place).
    private func providerArchive(_ session: SessionSummary, _ on: Bool) async {
        let provider = Registry.provider(for: session.agent)
        if let seam = StorylineSeams.setArchived { return seam(provider.id, session.id, on) }
        await provider.setArchived(session.id, on, folder)
    }

    /// Renames a chat through its CLI. An open tab's chat does it directly; a chat that isn't
    /// open is resumed just long enough to rename it.
    func rename(_ session: SessionSummary, to name: String) async {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        if let index = chats.firstIndex(where: { $0.id == session.id }) {
            let old = chats[index]
            chats[index] = SessionSummary(id: old.id, agent: old.agent, title: name, updated: old.updated, archived: old.archived)
        }
        // A box keeps its folder's history (1.9): renamed there. An open tab of it takes the name
        // at once, and its chat on the box through its own call (`chat.call rename`).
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
        if let chat = tab(for: session.id)?.chat {
            await chat.applyRename(name)
        } else if KoreForks.shared.find(cli: provider, id: session.id)?.made == false {
            // A fork its CLI hasn't made: it takes the name when it's opened and made.
        } else {
            let chat = chat(session)
            await chat.applyRename(name)
            chat.close()
        }
    }

    /// Brings an archived chat back and opens it.
    /// `open`: History's unarchive opens it; Arsenal's leaves it in History.
    func unarchive(_ session: SessionSummary, open opening: Bool = true) async {
        if let box {
            guard await box.archiveSession(session.id, false) else { return }
            setArchived(session.id, false)
            if opening { open(session) }
            return
        }
        await providerArchive(session, false)
        setArchived(session.id, false)
        if opening { open(session) }
    }

    private func setArchived(_ id: String, _ archived: Bool) {
        guard let index = chats.firstIndex(where: { $0.id == id }) else { return }
        chats[index].archived = archived
    }

    /// The open tab showing a History row's chat: by the id its CLI lists it under, or on a box
    /// by its box chat id (a chat the box lists as closed while a tab here still shows it).
    func openTab(for id: String) -> ChatTab? {
        if let tab = tab(for: id) { return tab }
        guard box != nil else { return nil }
        return tabs.first { $0.agent == nil && ($0.chat?.services as? BoxChatServices)?.chatId == id }
    }

    /// The History's rows, an open chat's under the name its tab shows: a rename in the tab shows
    /// there at once, before the CLI's (or the box's) list is read again.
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
        guard !names.isEmpty else { return rows }
        return rows.map { row in
            guard let name = names[row.id], name != row.title else { return row }
            return SessionSummary(id: row.id, agent: row.agent, title: name, updated: row.updated, archived: row.archived, file: row.file)
        }
    }

    private func tab(for sessionId: String, provider: String? = nil) -> ChatTab? {
        tabs.first { tab in
            guard let chat = tab.chat, tab.agent == nil, provider == nil || chat.provider.id == provider else { return false }
            return chat.listedId == sessionId || chat.fork?.id == sessionId
        }
    }

    /// A history row's chat while a tab has it open: its logo shows the chat's Arsenal. On a box,
    /// also by its box chat id (a chat the box lists as closed while a tab here still shows it).
    func openChat(_ session: SessionSummary) -> Chat? {
        if let chat = tab(for: session.id, provider: Registry.provider(for: session.agent).id)?.chat { return chat }
        guard box != nil else { return nil }
        return tabs.first { $0.agent == nil && ($0.chat?.services as? BoxChatServices)?.chatId == session.id }?.chat
    }

    /// A History row whose chat is the one this window's tab shows (its current row).
    func historyIsCurrent(_ row: SessionSummary) -> Bool {
        guard let open = openChat(row), let shown = activeTab.chat else { return false }
        return open === shown
    }

    /// What a History row's logo shows of Arsenal: its open tab's chat (the logo reads its tier,
    /// so it follows the tab), else the tier kept for it in `kept` (`ArsenalMemory.all()`, read
    /// once per list load). `on`: the paired box the row is on.
    func historyArsenal(_ row: SessionSummary, on alias: String?, kept: [String: ArsenalTier]) -> (live: Chat?, kept: ArsenalTier?) {
        if let chat = openChat(row) { return (chat, nil) }
        return (nil, kept[arsenalKey(row, on: alias)])
    }

    /// Where `ArsenalMemory` keeps a History row's tier: a box's chat (this box window's, or the
    /// paired box's row, `on`) by its box and id there, else by its CLI and session.
    func arsenalKey(_ row: SessionSummary, on alias: String?) -> String {
        if let alias = alias ?? box?.alias { return ArsenalMemory.key(box: alias, chat: row.id) }
        return ArsenalMemory.key(cli: Registry.provider(for: row.agent).id, session: row.id)
    }

    private func chat(_ session: SessionSummary) -> Chat {
        let chat = Self.chat(session, provider: Registry.provider(for: session.agent), in: folder)
        if let draft = drafts[Self.draftKey(chat.provider.id, session.id)] {
            let closed = closedTabs.last { $0.tab.provider == chat.provider.id && $0.tab.session == session.id }
            chat.restoreComposerDraft(draft, keeping: closed.flatMap { retainedAttachments[$0.id] } ?? [])
        }
        return chat
    }

    // MARK: - Open tabs

    /// The folder's open tabs, kept so its window reopens with what was open last time, not
    /// every chat. A restored chat starts its CLI only once its tab is shown.
    struct Saved: Codable, Equatable {
        struct Tab: Codable, Equatable {
            /// `Provider` raw value; nil for an empty tab.
            var provider: String?
            /// nil for a chat with nothing in it yet: it comes back as a fresh chat.
            var session: String?
            var title: String?
            /// A file tab's path.
            var file: String?
            var draft: ChatDraft? = nil
            /// A board tab's layout and chats.
            var board: SavedBoard? = nil
            /// The tab group it's in.
            var group: UUID? = nil
            /// When its chat's settings last changed here (`Chat.settingsChangedAt`): a box chat
            /// held here says on its send back whether they changed since it came, after a relaunch too.
            var settingsAt: Date? = nil
            /// Its chat was working as the window went (`ResumeAfterClose.swift`).
            var working: SavedWork? = nil
            /// Its chat's reminder (`ChatReminder`), due or not.
            var reminder: ChatReminder? = nil
            /// The chat whose agent opened it, and in which turn (`ArsenalOpener`).
            var opener: ArsenalOpener? = nil
        }

        struct Closed: Codable, Equatable {
            var id = UUID()
            var tab: Tab
            var index: Int
            var agent: String? = nil
            var parent: UUID? = nil
            /// Closed with others at once: ⇧⌘T reopens the whole batch.
            var batch: UUID? = nil
        }

        var tabs: [Tab]
        var active: Int
        var closed: [Closed]? = nil
        var drafts: [String: ChatDraft]? = nil
        var groups: [TabGroup]? = nil
        /// When it was saved, while a chat in it was working: Resume's "Kore closed at".
        var savedAt: Date? = nil
    }

    /// Agent tabs and preview tabs aren't saved: they come back by opening them again.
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

    /// Builds the persistence value outside SwiftUI observation: typing never changes `saved`.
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

    /// Quit and window close flush even when the debounce has not been queued yet.
    func persistNow() {
        saveGeneration += 1
        saveQueued = false
        guard !isClosed, Self.persists(folder) else { return }
        if let box { return boxLaysOut ? sayBoxLayout() : saveBoxGroups(box.key) }
        UserDefaults.standard.set(try? JSONEncoder().encode(persistenceSnapshot()), forKey: Self.key(Self.savedKey, folder))
    }

    /// Saves this folder's tabs, once for a burst of changes.
    func save() {
        guard !isClosed, Self.persists(folder), !saveQueued else { return }
        saveQueued = true
        let generation = saveGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, !isClosed, saveQueued, generation == saveGeneration else { return }
            persistNow()
        }
    }

    // MARK: - A box window's groups

    /// Each tab with the box chat it shows (none for an agent's tab).
    private var boxTabChats: [(id: UUID, chat: String?)] {
        tabs.map { tab in (tab.id, tab.agent == nil ? (tab.chat?.services as? BoxChatServices)?.chatId : nil) }
    }

    /// The kept groups taken up by the tabs that show their chats now.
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

    /// The open windows of a box.
    static func boxWindows(_ alias: String) -> [Workspace] {
        open.values.filter { !$0.isClosed && $0.box?.alias == alias }.sorted { ($0.box?.folder ?? "") < ($1.box?.folder ?? "") }
    }

    /// A box chat shown in one of its box's windows, on a tab or a board.
    static func boxChat(alias: String, id: String) -> Chat? {
        for workspace in boxWindows(alias) {
            for tab in workspace.tabs {
                for chat in [tab.chat] + (tab.board.map { Array($0.chats.values) } ?? []) {
                    if let chat, (chat.services as? BoxChatServices)?.chatId == id { return chat }
                }
            }
        }
        return nil
    }

    /// Each folder of a box with groups kept here.
    static func keptBoxGroups(alias: String) -> [(folder: String, groups: KeptTabGroups)] {
        let prefix = boxGroupsKey + "." + boxKey(alias, "")
        return UserDefaults.standard.dictionaryRepresentation().keys.filter { $0.hasPrefix(prefix) }.sorted().compactMap { key in
            let folder = String(key.dropFirst(prefix.count))
            return keptGroups(boxKey(alias, folder)).map { (folder, $0) }
        }
    }

    /// A box window's groups into this Mac's key for it (the box's layout written back).
    static func keepBoxGroups(_ kept: KeptTabGroups, alias: String, folder: String) {
        let key = boxGroupsKey + "." + boxKey(alias, folder)
        if kept.isEmpty { UserDefaults.standard.removeObject(forKey: key) } else { UserDefaults.standard.set(try? JSONEncoder().encode(kept), forKey: key) }
    }

    /// When this Mac last changed a box window's layout (ms), for the switch's precedence: 0 for
    /// never.
    static func boxEditedAt(alias: String, folder: String) -> Int64 {
        Int64(UserDefaults.standard.double(forKey: "boxLayoutEdited." + boxKey(alias, folder)))
    }

    /// A box window's key, as `BoxBinding.key` builds it.
    private static func boxKey(_ alias: String, _ folder: String) -> String {
        "box:" + alias + ":" + folder
    }

    /// The groups now, and the kept ones of chats not shown yet; none kept once no group is left.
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
                // A box's chat's stays on this Mac, by its id there.
                if chat.services is BoxChatServices { return BoxReminders.keep(chat) }
                save()
            }
            chat.onOpenerChanged = { [weak self, weak chat] in
                guard let self, let chat else { return }
                if chat.services is BoxChatServices { return BoxOpeners.keep(chat) }
                save()
            }
            chat.onDraftChanged = { [weak self, weak chat] in
                guard let self, let chat else { return }
                if LinkTaps.on { LinkTaps.draft?(chat) }
                // A box keeps its chats' drafts (1.9).
                if let services = chat.services as? BoxChatServices { return services.draftChanged(chat) }
                rememberDraft(chat)
                save()
            }
        }
    }

    private static func draftKey(_ provider: String, _ session: String) -> String { provider + ":" + session }

    /// The draft kept for a session whose tab is closed, as one line of text (its command, then
    /// its words): what a cut or a move of it carries.
    func keptDraft(cli: String, session: String) -> String? {
        guard let draft = drafts[Self.draftKey(cli, session)], !draft.isEmpty else { return nil }
        guard let command = draft.command else { return draft.text }
        return "/" + command.name + (draft.text.isEmpty ? "" : " " + draft.text)
    }

    private func rememberDraft(_ chat: Chat) {
        guard let session = chat.listedId else { return }
        let key = Self.draftKey(chat.provider.id, session)
        let draft = chat.composerDraft
        // A clear supersedes an older closed snapshot, so sending a recovered draft cannot resurrect it.
        let hasClosed = closedTabs.contains { $0.tab.provider == chat.provider.id && $0.tab.session == session }
        drafts[key] = !draft.isEmpty || hasClosed ? draft : nil
        trimDrafts()
    }

    private func trimDrafts() {
        guard drafts.count > 100 else { return }
        let protected = Set(tabs.compactMap { tab -> String? in
            guard let chat = tab.chat, let id = chat.listedId else { return nil }
            return Self.draftKey(chat.provider.id, id)
        } + closedTabs.compactMap { entry -> String? in
            guard let provider = entry.tab.provider, let id = entry.tab.session else { return nil }
            return Self.draftKey(provider, id)
        })
        for key in drafts.keys.sorted() where drafts.count > max(100, protected.count) && !protected.contains(key) {
            drafts[key] = nil
        }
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
        if closedTabs.count > 20 { closedTabs.removeFirst(closedTabs.count - 20) }
        let ids = Set(closedTabs.map(\.id))
        retainedAttachments = retainedAttachments.filter { ids.contains($0.key) }
    }

    var canReopenClosedTab: Bool {
        if let box { return box.canReopen }
        return closedTabs.contains { entry in
            entry.agent == nil || tabs.contains { $0.agent == nil && $0.id == entry.parent }
        }
    }

    /// Reopens the last closed tab at its old position without retaining its previous CLI or views;
    /// tabs closed together come back together, each where it was.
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

    /// One closed tab back, or shown if it's open already; false when it can't come back (an
    /// agent whose chat is gone).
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
                let existing = self.tab(for: id, provider: provider) { select(existing); return true }
            var value = entry.tab
            if let provider = value.provider, let id = value.session,
                let latest = drafts[Self.draftKey(provider, id)] { value.draft = latest }
            tab = Self.tab(value, in: folder)
            if let draft = value.draft { tab.chat?.restoreComposerDraft(draft, keeping: attachments) }
        }
        if tabs.count == 1, tabs[0].isEmpty { tabs.removeAll() }
        tabs.insert(tab, at: newTabIndex(entry.index))
        activeID = tab.id
        if tab.file != nil { _ = filesStore() }
        return true
    }

    /// A chat gone for good (`deleteForGood`): its History row, and its closed tab's draft and
    /// attachments.
    func forgetDeleted(provider: String, session: String) {
        chats.removeAll { $0.id == session }
        discardRecovery(provider: provider, session: session)
    }

    private func discardRecovery(provider: String, session: String) {
        closedTabs.removeAll { $0.tab.provider == provider && $0.tab.session == session }
        let ids = Set(closedTabs.map(\.id))
        retainedAttachments = retainedAttachments.filter { ids.contains($0.key) }
        drafts[Self.draftKey(provider, session)] = nil
    }

    private static let savedKey = "openTabs"

    private static func saved(for folder: URL) -> Saved? {
        let data = stored(savedKey, folder)
        return data.flatMap { try? JSONDecoder().decode(Saved.self, from: $0) }
    }

    // MARK: - Where it's kept

    /// One small key per folder ("openTabs./path/to/folder"), not one dictionary of every
    /// folder rewritten on each change.
    private static func key(_ base: String, _ folder: URL) -> String { base + "." + folder.standardizedFileURL.path }

    /// The folder's own key, else its entry in the dictionary older builds kept.
    private static func stored(_ base: String, _ folder: URL) -> Data? {
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: key(base, folder)) { return data }
        return defaults.dictionary(forKey: base)?[folder.standardizedFileURL.path] as? Data
    }

    /// Temporary folders and dev runs (any KORE_ hook) leave nothing behind: agents' scratch
    /// folders would otherwise pile up in the shared defaults.
    static func persists(_ folder: URL) -> Bool {
        if let storyLaunch { return !KoreReach.isDevRun(storyLaunch) }
        let path = folder.standardizedFileURL.path
        let temporary = ["/private/tmp/", "/tmp/", "/private/var/folders/", "/var/folders/", NSTemporaryDirectory()]
        if temporary.contains(where: { path.hasPrefix($0) }) { return false }
        return !devRun
    }

    /// Read once: the environment is copied at each read.
    private static let devRun = KoreReach.isDevRun(ProcessInfo.processInfo.environment)

    /// A storyline's stand-in for the owner's launch: the environment Kore started with, and its
    /// folder taken as a real one (the gate's hooks and scratch folders would keep nothing).
    package static var storyLaunch: [String: String]?

    static func tab(_ saved: Saved.Tab, in folder: URL) -> ChatTab {
        let tab = ChatTab()
        if let board = saved.board {
            // Its chats come back as tabs' do, each starting its CLI once it shows.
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

    /// A past chat as it opens again: a fork its CLI hasn't made yet opens as that fork (its
    /// history from the original), one it has made under its CLI's id.
    private static func chat(_ session: SessionSummary, provider: Provider, in folder: URL) -> Chat {
        guard let fork = KoreForks.shared.find(cli: provider.id, id: session.id) else {
            let chat = Chat(provider: provider, folder: folder, resume: session)
            // A pasted copy: where it came from, above its history.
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

// MARK: - Boards

extension Workspace {
    /// Why a box window has no boards yet (T15): a box window's tabs come from the box, and a board
    /// there would be gone after a relaunch.
    package static let boxBoardLine = "Boards are for Mac windows for now: a box window's board wouldn't be kept."

    /// A new board after the tabs: one empty section, its name field up and its picker below. In a
    /// box window only while the box lays it out (`boxBoardLine`), and is there.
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

    /// The window's chat tabs (not agents), which a board can take in.
    package var stripChats: [ChatTab] { tabs.filter { $0.chat != nil && $0.agent == nil } }

    /// The window's boards.
    package var boardTabs: [ChatTab] { tabs.filter { $0.board != nil } }

    /// Moves a strip tab's chat onto a board: its tab closes (its agents' tabs with it) and the
    /// chat goes on as it was, its draft and turn with it. Into a slot, beside a drop point, or
    /// into a section by auto placement. On a tile's middle it takes the tile, and the tile's
    /// chat comes to the strip in the tab's place.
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
        chat.onDraftChanged = nil
        tabs.removeAll { $0 === tab }
        if tabs.isEmpty { tabs = [ChatTab()] }
        if activeID == tab.id || !tabs.contains(where: { $0.id == activeID }) { activeID = boardTab.id }
        UILog.event("board-attach", ["provider": chat.provider.id])
        save()
    }

    /// A new chat of the provider on a board.
    func startChat(_ provider: Provider, on boardTab: ChatTab, section: UUID?, slot: UUID?, drop: BoardDrop? = nil) {
        guard let board = boardTab.board, !boxBoardHeld() else { return }
        place(box?.newChat(provider) ?? Chat(provider: provider, folder: folder), on: board, section: section, slot: slot, drop: drop)
        save()
    }

    private func place(_ chat: Chat, on board: BoardModel, section: UUID?, slot: UUID?, drop: BoardDrop?) {
        // Dropped on a slot's middle: into the slot.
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

    /// A tile's chat back in the strip as its own tab, right after the board: the tile goes and
    /// its neighbour takes the room. `select`: the tab shows (Move to Its Own Tab).
    func detach(_ tile: UUID, from boardTab: ChatTab, select: Bool = true) {
        guard let board = boardTab.board, !boxBoardHeld() else { return }
        let chats = board.edit { $0.remove(tile) }
        returnToStrip(chats, after: boardTab, select: select)
    }

    /// A section out: its chats merge into its neighbour; the last section's go to the strip.
    func removeSection(_ id: UUID, from boardTab: ChatTab) {
        guard let board = boardTab.board, !boxBoardHeld() else { return }
        returnToStrip(board.edit { $0.removeSection(id) }, after: boardTab, select: false)
    }

    /// Chats a board let go of, as strip tabs after it: a running chat never disappears.
    func returnToStrip(_ chats: [Chat], after boardTab: ChatTab, select: Bool = false) {
        guard !chats.isEmpty else { return }
        var index = (tabs.firstIndex { $0 === boardTab } ?? tabs.count - 1) + 1
        for chat in chats {
            let tab = ChatTab()
            tab.chat = chat
            tabs.insert(tab, at: min(index, tabs.count))
            index += 1
            if select { activeID = tab.id }
        }
        save()
    }

    /// Storylines: what the window saves, in its saved form, and the folder opened from it again
    /// as a relaunch opens it.
    package func storySaved() throws -> Data { try JSONEncoder().encode(persistenceSnapshot()) }
    /// The CLIs' lists read once (restored tabs checked against them).
    package var storyListsLoaded: Bool { loaded }

    package static func storyRestore(folder: URL, saved: Data) -> Bool {
        guard let snapshot = try? JSONDecoder().decode(Saved.self, from: saved) else { return false }
        return restoreOnNextOpen(folder: folder, snapshot: snapshot)
    }

    /// Saving follows the board's edits and its chats' drafts.
    func bindBoard(_ tab: ChatTab) {
        tab.board?.onChange = { [weak self] in
            self?.save()
            if self?.boxLaysOut == true { self?.boxLayoutSoon() }
        }
    }

    /// A chat as a saved tab, with its draft.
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

// MARK: - The folder moving

extension Workspace {
    /// Checks the folder is where the window thinks: after a rename or move it follows it, and
    /// once it's gone it says so (Locate…). Runs on the explorer's root event, a root that
    /// can't be read, and Kore coming to the front.
    func followFolder() {
        guard !isClosed, box == nil else { return }
        guard let now = identity.current() else {
            if !FileManager.default.fileExists(atPath: folder.path) { folderLost = true }
            return
        }
        folderLost = false
        if realPath(now.path) != realPath(folder.path) { move(to: now) }
    }

    /// Locate…: a folder picked for a lost one becomes this window's folder.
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

    /// Everything that holds the folder's path takes the new one: the window's key and saved
    /// state, the explorer and Search, file tabs under it, terminals and chats (running CLIs
    /// keep their place: their working folder is the same folder).
    func move(to new: URL) {
        let old = folder
        let oldKey = old.standardizedFileURL.path
        guard new.standardizedFileURL.path != oldKey else { return }
        let defaults = UserDefaults.standard
        for base in [Self.savedKey, Self.explorerKey] { defaults.removeObject(forKey: Self.key(base, old)) }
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
    /// "<title> (fork)" or "<title> (fork n)" (`Workspace.forkTitle`).
    package var isForkTitle: Bool { Workspace.forkBase(self) != nil }
}
