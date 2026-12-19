import AppKit
import HostClient
import KoreCore
import src
import SwiftUI

struct ChatView: View {
    let workspace: Workspace
    let active: Chat?
    @Environment(\.chatColumn) private var column
    @Environment(\.terminalPanel) private var terminal
    @FocusState private var composerFocused: Bool
    private static var forkedOnce = false
    private static var importedOnce = false
    @StateObject private var kept = KeptChats()
    @StateObject private var occluded = Local(false)
    @StateObject private var viewer = Local<(chat: UUID, content: ViewerContent)?>(nil)
    @StateObject private var changesTurn = Local<(chat: UUID, turn: String)?>(nil)
    @StateObject private var stopKey = Held<Any?>(nil)
    @StateObject private var shown = Held<Chat?>(nil)
    @StateObject private var findKey = Held<Any?>(nil)
    @StateObject private var height = Local<CGFloat>(0)
    @StateObject private var composer = Held(ComposerGrowth())
    @StateObject private var links = ChatLinks()

    var body: some View {
        let chats = kept.update(active, tabs: workspace.tabs)
        let window = workspace.window
        if let chat = active ?? kept.latest {
            content(chat, chats: chats)
                .opacity(active == nil ? 0 : 1)
                .allowsHitTesting(active != nil)
                .accessibilityHidden(active == nil)
                .onChange(of: terminal?.focusSerial) { _, _ in
                    guard terminal?.isOpen == true else { return }
                    active?.closePopups()
                    composerFocused = false
                }
                .onChange(of: terminal?.isOpen) { _, open in
                    if open == false, active != nil, workspace.quickOpen == nil { composerFocused = true }
                }
                .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification)) { note in
                    guard let changed = note.object as? NSWindow, changed === window else { return }
                    let covered = !WindowSight.shows(changed)
                    if occluded.value != covered { occluded.value = covered }
                }
                .onAppear { syncCovered(window) }
                .onChange(of: window.map(ObjectIdentifier.init)) { _, _ in syncCovered(window) }
        }
    }

    static func replicaAction(_ chat: Chat, in workspace: Workspace) -> (title: String, run: () -> Void)? {
        if let back = sendBack(chat, in: workspace) { return ("Send back", back) }
        guard let services = chat.services as? BoxChatServices, services.mirror, !services.away else { return nil }
        return ("Continue here", { ChatMirrorTabs.continueHere(chat, in: workspace) })
    }

    static func sendBack(_ chat: Chat, in workspace: Workspace) -> (() -> Void)? {
        guard let services = chat.services as? BoxChatServices, let id = services.chatId,
            let moved = ChatPlaces.shared.moved(alias: services.connection.alias, chatId: id)
        else { return nil }
        return { ChatMoving.sendBack(moved, from: workspace) }
    }

    private func syncCovered(_ window: NSWindow?) {
        guard let window, window.isVisible else { return }
        let covered = !WindowSight.shows(window)
        if occluded.value != covered { occluded.value = covered }
    }

    private func content(_ chat: Chat, chats: [Chat]) -> some View {
        let window = workspace.window
        return VStack(spacing: 0) {
            ZStack {
                ForEach(chats) { kept in
                    let shown = kept === active
                    let seen = shown && !occluded.value
                    let held = self.kept.held(kept, shown: shown)
                    Color.clear.overlay(alignment: .topLeading) {
                        TranscriptTimeline(store: kept.transcript, actions: actions(kept)).equatable()
                            .frame(width: held?.width, height: held?.height)
                            .onChange(of: seen, initial: true) { _, seen in
                                kept.transcript.seen(shown, in: window)
                                kept.transcript.hidden = !seen
                                kept.transcript.covered = shown && !seen
                                if seen {
                                    kept.transcript.seenAgain()
                                } else if shown {
                                    kept.unloadOld()
                                }
                            }
                            .onDisappear { kept.transcript.covered = false }
                            .environment(\.spinnerTint, kept.controls.tint)
                            .environment(\.hiddenTab, !shown)
                            .opacity(shown ? 1 : 0)
                            .allowsHitTesting(shown)
                            .accessibilityHidden(!shown)
                    }
                }
            }
            .onGeometryChange(for: CGSize.self) { $0.size } action: { self.kept.area = $0 }
            .overlay(alignment: .topTrailing) {
                if let active {
                    ReminderDot(chat: active).padding(.top, Space.sm).padding(.trailing, Space.sm)
                        .animation(Motion.fade, value: active.reminderDue)
                }
            }
            .overlay(alignment: .topTrailing) {
                if let active, active.transcript.find.isOpen {
                    FindBar(find: active.transcript.find)
                        .padding(.top, Layout.Find.barTop)
                        .padding(.trailing, Layout.Find.barTrailing)
                        .onAppear { active.transcript.find.onClose = { composerFocused = true } }
                }
            }
            .overlay(alignment: .top) {
                if let active {
                    ReminderBanner(chat: active).padding(.top, Space.sm)
                        .animation(Motion.fade, value: active.reminder == nil)
                        .animation(Motion.fade, value: active.reminderDue)
                }
            }
            .onDrop(of: [.fileURL], delegate: ImportDrop(state: chat.importer, offered: Self.offersImport(chat)) { openImport(chat, file: $0) })
            VStack(spacing: Space.lg) {
                ApprovalsView(chat: chat, maxHeight: height.value > 0 ? height.value / 2 : .infinity) { composerFocused = $0 }
                if Self.offersImport(chat) {
                    ImportLine(state: chat.importer) { openImport(chat) }
                } else if let why = Self.importLocked(chat) {
                    ImportLine(state: chat.importer, open: {}, locked: why)
                }
                if chat.controls.planning {
                    PlanAllowLine(chat: chat)
                }
                if let line = chat.rollbackOrphansLine {
                    RollbackOrphansLine(chat: chat, line: line)
                }
                if let replica = ChatPlaces.shared.replica(chat) {
                    ReplicaLine(replica: replica, action: Self.replicaAction(chat, in: workspace), asOf: ChatMirrorTabs.asOf(chat))
                        .transition(.opacity)
                } else {
                    ComposerView(chat: chat, workspace: workspace, focused: $composerFocused) { view($0, of: chat, pending: true) }
                        .disabled(active == nil)
                }
            }
            .padding(.horizontal, column.composerPadding)
            .padding(.bottom, Space.xxxl)
            .frame(maxWidth: column.composerMaxWidth)
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
                let grown = composer.value.measured(size, chat: ObjectIdentifier(chat))
                if chat.transcript.composerGrowth != grown { chat.transcript.composerGrowth = grown }
            }
            .contextCard(chat)
            .usageCueCard()
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height.value = $0 }
        .environment(\.hiddenTab, active == nil)
        .overlay {
            if active != nil {
                MapLayer(chat: chat, focused: $composerFocused) { id in
                    chat.agentMap.close()
                    workspace.openAgent(id, of: chat)
                } under: {
                    overlay(chat)
                }
            }
        }
        .environment(\.openURL, links.action(workspace, chat: chat))
        .animation(Motion.fade, value: viewer.value?.content.id)
        .animation(Motion.fade, value: changesTurn.value?.turn)
        .animation(Motion.fade, value: chat.usage.extended)
        .onChange(of: chat.usage.extended) { _, open in composerFocused = !open && terminal?.focusPending != true && workspace.quickOpen == nil }
        .transaction(value: chat.id) { transaction in
            transaction.animation = nil
            transaction.disablesAnimations = true
        }
        .onChange(of: active?.id, initial: true) { last, _ in
            if viewer.value != nil { viewer.value = nil }
            if changesTurn.value != nil { changesTurn.value = nil }
            if let last, last != active?.id { kept.chats.first { $0.id == last }?.usage.closeExtended() }
            shown.value = active
            guard let active else { return }
            composerFocused = terminal?.focusPending != true && workspace.quickOpen == nil
            devHooks(active)
        }
        .task(id: chat.id) { await chat.startOnce() }
        .onAppear {
            watchStopKey()
            watchFindKeys()
        }
        .onDisappear {
            if let monitor = stopKey.value { NSEvent.removeMonitor(monitor) }
            stopKey.value = nil
            if let monitor = findKey.value { NSEvent.removeMonitor(monitor) }
            findKey.value = nil
        }
    }

    private func watchStopKey() {
        guard stopKey.value == nil else { return }
        let workspace = workspace, shown = shown
        stopKey.value = WindowEvents.monitor(.keyDown) { event in
            guard let window = workspace.window, event.window === window,
                event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command,
                event.charactersIgnoringModifiers == ".", let chat = shown.value, chat.isBusy
            else { return event }
            chat.stop()
            return nil
        }
    }

    private func watchFindKeys() {
        guard findKey.value == nil else { return }
        let workspace = workspace, shown = shown
        findKey.value = WindowEvents.monitor(.keyDown) { event in
            guard let window = workspace.window, event.window === window, let chat = shown.value, workspace.quickOpen == nil else { return event }
            let find = chat.transcript.find
            let responder = window.firstResponder
            let ours = find.fieldFocused || responder is ComposerTextView || responder is SelectionResponderView || responder is OpenedTextView
            let elsewhere = responder is NSText || responder is NSTextField
                || (responder as? NSView).map { String(describing: type(of: $0)).contains("Terminal") } == true
            guard ours || !elsewhere else { return event }
            let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
            let key = event.keyCode == FindKeyCode.escape ? "\u{1B}" : (event.charactersIgnoringModifiers ?? "").lowercased()
            switch (flags, key) {
            case (.command, "f"):
                find.open(selected: Self.selectedText(chat, responder))
            case (.command, "g"):
                find.next()
            case ([.command, .shift], "g"):
                find.previous()
            case ([.command, .option], "c") where find.isOpen:
                find.caseSensitive.toggle()
            case ([.command, .option], "w") where find.isOpen:
                find.wholeWord.toggle()
            case ([.command, .option], "r") where find.isOpen:
                find.regex.toggle()
            case ([], "\u{1B}") where find.isOpen && (find.fieldFocused || responder is SelectionResponderView):
                find.close()
            default:
                return event
            }
            return nil
        }
    }

    private static func selectedText(_ chat: Chat, _ responder: NSResponder?) -> String? {
        if let text = responder as? NSTextView, !(responder is ComposerTextView && chat.transcript.find.fieldFocused) {
            let range = text.selectedRange()
            if range.length > 0 { return (text.string as NSString).substring(with: range) }
        }
        let selection = chat.transcript.selection
        return selection.hasSelection ? selection.markdown() : nil
    }

    @ViewBuilder private func overlay(_ chat: Chat) -> some View {
        if let open = changesTurn.value, open.chat == chat.id {
            ChangesView(changes: chat.transcript.changes(ofTurn: open.turn), folder: chat.folder, close: closeChanges)
        } else if let open = viewer.value, open.chat == chat.id {
            let content = open.content
            ImageViewer(
                content: content, actionTitle: Self.pending(content) ? "Done" : "Add to message",
                finish: { if case .image(let editor) = content { finishViewing(editor, in: chat) } }, close: closeViewer
            )
        } else if chat.usage.extended {
            UsageModal(chat: chat, state: chat.usage, wording: chat.provider.usage)
        }
    }

    private static func offersImport(_ chat: Chat) -> Bool {
        !(chat.services is BoxChatServices) && !chat.status.hasConversation && !chat.status.isRunning
            && HandoffWriters.writer(chat.provider.id) != nil
    }

    private static func importLocked(_ chat: Chat) -> String? {
        guard let box = (chat.services as? BoxChatServices)?.connection, !chat.status.hasConversation, !chat.status.isRunning,
            HandoffWriters.writer(chat.provider.id) != nil
        else { return nil }
        return "Imports come from this Mac's chats, not \(NodeNames.name(box.alias))'s"
    }

    private func openImport(_ chat: Chat, file: URL? = nil) {
        let workspace = workspace
        Task {
            await chat.importer.load(chat, in: workspace)
            if file == nil, !chat.importer.hasOthers {
                ImportFilePanel.choose(for: chat.provider, in: workspace.window) { picked in
                    guard HandoffFormats.identify(picked, quick: true) != nil else { return }
                    chat.closePopups(keeping: .importer)
                    chat.importer.open()
                    chat.importer.add(file: picked)
                }
                return
            }
            chat.closePopups(keeping: .importer)
            chat.importer.open()
            if let file { chat.importer.add(file: file) }
        }
    }

    private func actions(_ chat: Chat) -> TranscriptActions {
        var actions = TranscriptActions.board(chat, workspace: workspace)
        actions.openImage = { view($0, of: chat, pending: false) }
        actions.viewChanges = { turn in
            changesTurn.value = (chat.id, turn)
            composerFocused = false
        }
        return actions
    }

    private func closeChanges() {
        changesTurn.value = nil
        composerFocused = true
    }

    private func view(_ attachment: Attachment, of chat: Chat, pending: Bool) {
        guard let content = ViewerContent.make(attachment, pending: pending) else { return }
        viewer.value = (chat.id, content)
        composerFocused = false
        if case .video = content { UILog.event("video-viewer", ["chat": chat.id.uuidString]) }
    }

    private static func pending(_ content: ViewerContent) -> Bool {
        if case .image(let editor) = content { return editor.pendingID != nil }
        return false
    }

    private func finishViewing(_ editor: ImageEditor, in chat: Chat) {
        if let id = editor.pendingID {
            if !editor.strokes.isEmpty {
                let made = editor.render()
                PendingRenders.add(chat) {
                    if let url = await made.value { chat.replaceAttachment(id, with: url) } else { chat.removeAttachment(id) }
                }
            }
        } else if editor.strokes.isEmpty, let url = editor.url {
            chat.attach([url])
        } else {
            let made = editor.render()
            PendingRenders.add(chat) { if let url = await made.value { chat.attach([url]) } }
        }
        closeViewer()
    }

    private func closeViewer() {
        viewer.value = nil
        composerFocused = true
    }

    private func devHooks(_ chat: Chat) {
        if DevSnapshot.viewImage, let first = chat.attachments.first { view(first, of: chat, pending: true) }
        if let file = DevSnapshot.importFile, !Self.importedOnce, !chat.hasConversation {
            Self.importedOnce = true
            let workspace = workspace
            Task { @MainActor in
                let refusal = await workspace.importChat(.file(file), into: chat)
                FileHandle.standardError.write(Data("KORE_IMPORT: \(refusal.map { $0.reason ?? "not importable" } ?? "imported")\n".utf8))
            }
        }
        if let n = ProcessInfo.processInfo.environment["KORE_FORK_ANSWER"].flatMap(Int.init), !Self.forkedOnce,
            !chat.title.hasSuffix(" (fork)")
        {
            Self.forkedOnce = true
            let actions = actions(chat)
            Task { @MainActor in
                for _ in 0..<40 {
                    let answers = chat.transcript.entries.filter { $0.kind == .answer && $0.done }
                    if answers.indices.contains(n - 1), !chat.controls.models.isEmpty {
                        actions.forkAfter(answers[n - 1])
                        return
                    }
                    try? await Task.sleep(for: .milliseconds(500))
                }
            }
        }
        if let n = DevSnapshot.forkMessage, !Self.forkedOnce, !chat.title.hasSuffix(" (fork)") {
            Self.forkedOnce = true
            let actions = actions(chat)
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(DevSnapshot.forkAfter))
                for _ in 0..<40 {
                    let users = chat.transcript.entries.filter { $0.kind == .user }
                    if users.indices.contains(n - 1), !chat.controls.models.isEmpty {
                        actions.fork(users[n - 1])
                        return
                    }
                    try? await Task.sleep(for: .milliseconds(500))
                }
            }
        }
    }
}

private struct MapLayer<Under: View>: View {
    @Environment(\.terminalPanel) private var terminal
    let chat: Chat
    var focused: FocusState<Bool>.Binding
    let openAgent: (String) -> Void
    @ViewBuilder let under: () -> Under

    var body: some View {
        let open = chat.agentMap.isOpen
        ZStack {
            if open { AgentMapView(chat: chat, openAgent: openAgent) } else { under() }
        }
        .animation(Motion.fade, value: open)
        .onChange(of: open) { _, open in
            if open {
                let chat = chat, focused = focused
                afterThisFrame { if chat.agentMap.isOpen { focused.wrappedValue = false } }
            } else {
                focused.wrappedValue = terminal?.focusPending != true
            }
        }
    }
}

struct ComposerGrowth {
    private var chat: ObjectIdentifier?
    private var width: CGFloat = 0
    private var base: CGFloat = 0

    mutating func measured(_ size: CGSize, chat: ObjectIdentifier) -> CGFloat {
        if chat != self.chat || abs(size.width - width) > 0.5 || size.height < base {
            self.chat = chat
            width = size.width
            base = size.height
        }
        return max(0, size.height - base)
    }
}

@MainActor
final class KeptChats: ObservableObject {
    static let limit = 3
    private(set) var chats: [Chat] = []
    private(set) var latest: Chat?
    private var shownAt: [UUID: Int] = [:]
    private var clock = 0
    var area: CGSize = .zero
    private var sizes: [UUID: CGSize] = [:]

    func held(_ chat: Chat, shown: Bool) -> CGSize? {
        if shown {
            sizes[chat.id] = nil
            return nil
        }
        if let size = sizes[chat.id] { return size }
        guard area.width > 0, area.height > 0 else { return nil }
        sizes[chat.id] = area
        return area
    }

    func update(_ active: Chat?, tabs: [ChatTab]) -> [Chat] {
        if let active, latest !== active {
            clock += 1
            shownAt[active.id] = clock
            latest = active
            if !chats.contains(where: { $0 === active }) { chats.append(active) }
        }
        let open = chats.filter { chat in tabs.contains { $0.chat === chat && $0.agent == nil } }
        if open.count != chats.count {
            chats = open
            sizes = sizes.filter { id, _ in chats.contains { $0.id == id } }
            if let latest, !chats.contains(where: { $0 === latest }) { self.latest = nil }
        }
        while chats.count > Self.limit {
            let idle = chats.filter { $0 !== latest && !$0.status.isRunning }
            guard let oldest = idle.min(by: { shownAt[$0.id, default: 0] < shownAt[$1.id, default: 0] }) else { break }
            chats.removeAll { $0 === oldest }
            shownAt[oldest.id] = nil
            sizes[oldest.id] = nil
        }
        return chats
    }
}

@MainActor
final class ChatLinks: ObservableObject {
    private weak var workspace: Workspace?
    private weak var chat: Chat?
    private var made: OpenURLAction?

    func action(_ workspace: Workspace, chat: Chat) -> OpenURLAction {
        self.workspace = workspace
        self.chat = chat
        if let made { return made }
        let made = OpenURLAction { [weak self] url in
            guard let self, let workspace = self.workspace else { return .discarded }
            workspace.openLink(url, from: self.chat?.folder)
            return .handled
        }
        self.made = made
        return made
    }
}

extension TranscriptActions {
    @MainActor static func board(_ chat: Chat, workspace: Workspace) -> TranscriptActions {
        var actions = TranscriptActions()
        let store = chat.transcript
        if store.findHistory == nil {
            store.findHistory = { [weak chat] before, turns in await chat?.history(before: before, turns: turns) }
            store.findHeldFrom = { [weak chat] in chat?.historyHeld(from: $0) }
        }
        actions.toggleTurn = { chat.transcript.toggle(turn: $0) }
        actions.chips = { chat.transcript.chips($0) }
        actions.retry = { chat.retryStalled() }
        actions.retryTurn = { chat.retryTurn($0) }
        actions.fallback = { $0.fallback(in: chat.controls.models) }
        actions.retryOn = { chat.retryOn($0, model: $1) }
        actions.addContext = { chat.addContext($0) }
        actions.stop = { chat.stop() }
        actions.toggle = { key in
            chat.transcript.toggle(key)
            if let agent = chat.transcript.agentID(forCard: key) { chat.loadAgentIfNeeded(agent) }
        }
        actions.stopAgent = { chat.stopAgent($0) }
        actions.openAgent = { workspace.openAgent($0, of: chat) }
        actions.fork = { entry in
            Task {
                if let start = await chat.forkStart(entry) { workspace.fork(chat, start, text: entry.text) }
            }
        }
        actions.forkAfter = { entry in
            Task {
                if let start = await chat.forkStart(after: entry) { workspace.fork(chat, start, text: "") }
            }
        }
        actions.rollBack = { chat.rollBack($0) }
        actions.rollBackAfter = { chat.rollBack(after: $0) }
        actions.held = { entry in
            guard let id = chat.transcript.log.queued.first(where: { $0.entry.id == entry.id })?.id, let item = chat.held(id) else { return nil }
            return (id, item.sender == nil)
        }
        actions.sendHeldNow = { chat.sendHeldNow($0) }
        actions.editHeld = { chat.editHeld($0) }
        actions.deleteHeld = { chat.deleteHeld($0) }
        actions.restoreOffer = { chat.restoreOffer(on: $0.id) }
        actions.restoreFiles = { FileRestoreAsk.ask(chat, in: workspace.window) }
        actions.loadEarlierConversation = {
            if chat.transcript.findSection != nil {
                Task { await chat.transcript.loadAboveSection() }
            } else {
                chat.loadEarlierConversation()
            }
        }
        actions.loadEarlierTurns = {
            chat.transcript.dropSection()
            await chat.loadEarlier(turns: $0)
        }
        actions.loadGap = { Task { await chat.transcript.loadGap() } }
        actions.unloadOld = { chat.unloadOld() }
        actions.readEarlierMessages = { await chat.readEarlierMessages() }
        actions.openOriginal = workspace.openOriginal(of: chat)
        let folder = chat.folder
        actions.openLink = { [weak workspace] in workspace?.openLink($0, from: folder) }
        actions.showSender = { Workspace.showSender($0) }
        actions.device = (chat.services as? BoxChatServices)?.connection.alias
        actions.folder = chat.folder
        actions.provider = chat.provider
        actions.signIn = { chat.signInAgain() }
        actions.cancelContinue = { chat.cancelContinue() }
        actions.continueTurn = { chat.continueTurn() }
        return actions
    }
}

@MainActor
enum PendingRenders {
    private static var running: [ObjectIdentifier: Task<Void, Never>] = [:]

    static func add(_ chat: Chat, _ work: @escaping @MainActor () async -> Void) {
        let key = ObjectIdentifier(chat)
        let before = running[key]
        let task = Task { @MainActor in
            await before?.value
            await work()
        }
        running[key] = task
        Task { @MainActor in
            await task.value
            if running[key] == task { running[key] = nil }
        }
    }

    static func after(_ chat: Chat, _ go: @escaping @MainActor () -> Void) {
        guard let task = running[ObjectIdentifier(chat)] else { return go() }
        Task { @MainActor in
            await task.value
            go()
        }
    }
}
