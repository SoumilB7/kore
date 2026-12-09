import AppKit
import HostClient
import KoreCore
import src
import SwiftUI

/// The chat tabs: the transcripts of the last chats shown, kept as they were, under one set of
/// approval cards, composer and overlays bound to the active chat. Switching between kept chats
/// shows another transcript and puts another chat in the composer; nothing is built again and
/// focus stays where it is. Each part is its own view reading only its own store, so typing
/// re-renders the composer alone and a streamed token re-renders one row.
struct ChatView: View {
    let workspace: Workspace
    /// The active tab's chat; nil while another kind of tab shows, and this view waits hidden.
    let active: Chat?
    @Environment(\.chatColumn) private var column
    @Environment(\.terminalPanel) private var terminal
    @FocusState private var composerFocused: Bool
    /// KORE_FORK forks once per run, KORE_IMPORT imports once.
    private static var forkedOnce = false
    private static var importedOnce = false
    @StateObject private var kept = KeptChats()
    /// The window is covered or minimised: its chats draw as hidden ones do.
    @StateObject private var occluded = Local(false)
    /// The picture or video open in the viewer, and the turn whose changes are open in the
    /// modal: the active chat's, by its id, so a switch never shows them over another chat.
    @StateObject private var viewer = Local<(chat: UUID, content: ViewerContent)?>(nil)
    @StateObject private var changesTurn = Local<(chat: UUID, turn: String)?>(nil)
    /// ⌘. stops the shown chat's turn from anywhere in it: the monitor, and the chat it reads.
    @StateObject private var stopKey = Held<Any?>(nil)
    @StateObject private var shown = Held<Chat?>(nil)
    /// ⌘F, ⌘G and the find bar's toggles for the shown chat (`TranscriptFind`).
    @StateObject private var findKey = Held<Any?>(nil)
    /// The chat's height: a question card takes at most half of it.
    @StateObject private var height = Local<CGFloat>(0)
    /// The composer's smallest height for the shown chat at this width.
    @StateObject private var composer = Held(ComposerGrowth())
    /// What opens the links over the shown chat: one action for the view's life (`ChatLinks`).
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
                // The notification only says when it changes: a chat that opens in a window
                // already covered (an agent's new chat while another app is in front) would draw
                // its stream 30 times a second, unseen, until the window next changed.
                .onAppear { syncCovered(window) }
                .onChange(of: window.map(ObjectIdentifier.init)) { _, _ in syncCovered(window) }
        }
    }

    /// A replica's one action: Send back (this Mac holds it), or Continue here (a mirror).
    static func replicaAction(_ chat: Chat, in workspace: Workspace) -> (title: String, run: () -> Void)? {
        if let back = sendBack(chat, in: workspace) { return ("Send back", back) }
        guard (chat.services as? BoxChatServices)?.mirror == true else { return nil }
        return ("Continue here", { ChatMirrorTabs.continueHere(chat, in: workspace) })
    }

    /// A replica this Mac holds: Send back, from its line.
    static func sendBack(_ chat: Chat, in workspace: Workspace) -> (() -> Void)? {
        guard let services = chat.services as? BoxChatServices, let id = services.chatId,
            let moved = ChatPlaces.shared.moved(alias: services.connection.alias, chatId: id)
        else { return nil }
        return { ChatMoving.sendBack(moved, from: workspace) }
    }

    /// Whether the window is covered, read from the window itself (one ordered in; a window
    /// still opening says so by notification once it shows).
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
                    // Hidden, it keeps the size it last showed at: a resize lays out the chat shown only.
                    Color.clear.overlay(alignment: .topLeading) {
                        TranscriptTimeline(store: kept.transcript, actions: actions(kept)).equatable()
                            .frame(width: held?.width, height: held?.height)
                            // Off screen, its stream draws a couple of times a second, not 30.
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
                            // No view left on it here: it stays hidden (its window's tab switch says
                            // when it shows), and it isn't covered.
                            .onDisappear { kept.transcript.covered = false }
                            // The spinner's glyph takes the mode's colour, as the composer outline does.
                            .environment(\.spinnerTint, kept.controls.tint)
                            .environment(\.hiddenTab, !shown)
                            .opacity(shown ? 1 : 0)
                            .allowsHitTesting(shown)
                            .accessibilityHidden(!shown)
                    }
                }
            }
            .onGeometryChange(for: CGSize.self) { $0.size } action: { self.kept.area = $0 }
            // A come reminder's dot at the top of the right side, by the message rail; one still to
            // come says when, over the transcript's top, taking no clicks but its Clear's. Over the
            // transcript, never in it: each fades on its own, and nothing of the transcript's
            // layout or scroll moves as they come and go (an animation over the whole of it moved
            // a reader's place by thousands of points mid-answer, MessageRailTracksReader).
            .overlay(alignment: .topTrailing) {
                if let active {
                    ReminderDot(chat: active).padding(.top, Space.sm).padding(.trailing, Space.sm)
                        .animation(Motion.fade, value: active.reminderDue)
                }
            }
            // ⌘F's bar at the transcript's top right, as VS Code's find widget (over it, never in it).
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
                    // A box chat that lives elsewhere: one line where the composer was.
                    ReplicaLine(replica: replica, action: Self.replicaAction(chat, in: workspace), asOf: ChatMirrorTabs.asOf(chat))
                        .transition(.opacity)
                } else {
                    ComposerView(chat: chat, workspace: workspace, focused: $composerFocused) { view($0, of: chat, pending: true) }
                        // Hidden under another tab, it takes no focus.
                        .disabled(active == nil)
                }
            }
            .padding(.horizontal, column.composerPadding)
            .padding(.bottom, Space.xxxl)
            .frame(maxWidth: column.composerMaxWidth)
            // Its growth keeps the message rail still (`TranscriptStore.composerGrowth`).
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
                let grown = composer.value.measured(size, chat: ObjectIdentifier(chat))
                if chat.transcript.composerGrowth != grown { chat.transcript.composerGrowth = grown }
            }
            // The composer's cards rise over the transcript from here: read over the composer's
            // views alone, not every transcript row.
            .contextCard(chat)
            .usageCueCard()
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height.value = $0 }
        .environment(\.hiddenTab, active == nil)
        .overlay {
            // None while hidden: the agent map's keys would reach it from under a file.
            if active != nil {
                MapLayer(chat: chat, focused: $composerFocused) { id in
                    chat.agentMap.close()
                    workspace.openAgent(id, of: chat)
                } under: {
                    overlay(chat)
                }
            }
        }
        // The approvals' and the changes modal's files open in Kore, as the transcript's do (after
        // the overlay: one set before it isn't the overlay's).
        .environment(\.openURL, links.action(workspace, chat: chat))
        .animation(Motion.fade, value: viewer.value?.content.id)
        .animation(Motion.fade, value: changesTurn.value?.turn)
        .animation(Motion.fade, value: chat.usage.extended)
        // The composer gives up its focus to the usage card and takes it back after.
        .onChange(of: chat.usage.extended) { _, open in composerFocused = !open && terminal?.focusPending != true && workspace.quickOpen == nil }
        // A switch shows the other chat as it is: its mode's outline, its context, its overlays
        // appear at once, not animated from the last chat's.
        .transaction(value: chat.id) { transaction in
            transaction.animation = nil
            transaction.disablesAnimations = true
        }
        .onChange(of: active?.id, initial: true) { last, _ in
            // The viewer, the changes modal and the usage card belonged to the last chat.
            if viewer.value != nil { viewer.value = nil }
            if changesTurn.value != nil { changesTurn.value = nil }
            if let last, last != active?.id { kept.chats.first { $0.id == last }?.usage.closeExtended() }
            shown.value = active
            guard let active else { return }
            // Not over Quick Open: a chat shown just after ⌘P (a folder still opening) would take
            // the typing meant for its field.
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

    /// ⌘. stops the turn or the compaction, wherever the keys are in the window (the composer,
    /// the transcript, a popup), as Stop does: Claude's interrupt, Codex's turn interrupt.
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

    /// VS Code's find keys over the shown chat, while its keys are the chat's (its composer, its
    /// transcript, an opened message, the find field): ⌘F opens the bar (with the selected text)
    /// or selects its field; ⌘G and ⇧⌘G go to the next and previous match; ⌥⌘C, ⌥⌘W and ⌥⌘R
    /// toggle Match Case, Whole Word and Regex while it's open; Escape in it closes it.
    private func watchFindKeys() {
        guard findKey.value == nil else { return }
        let workspace = workspace, shown = shown
        findKey.value = WindowEvents.monitor(.keyDown) { event in
            guard let window = workspace.window, event.window === window, let chat = shown.value, workspace.quickOpen == nil else { return event }
            let find = chat.transcript.find
            let responder = window.firstResponder
            // Another field's keys (Quick Open, the explorer's, a file's editor) or the terminal's
            // aren't the chat's.
            let ours = find.fieldFocused || responder is ComposerTextView || responder is SelectionResponderView || responder is OpenedTextView
            let elsewhere = responder is NSText || responder is NSTextField
                || (responder as? NSView).map { String(describing: type(of: $0)).contains("Terminal") } == true
            guard ours || !elsewhere else { return event }
            let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
            // By character, as the menus' shortcuts are (with ⌥ held, still the letter).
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

    /// The text ⌘F starts from: what's selected in the composer or an opened message, or in the
    /// transcript.
    private static func selectedText(_ chat: Chat, _ responder: NSResponder?) -> String? {
        if let text = responder as? NSTextView, !(responder is ComposerTextView && chat.transcript.find.fieldFocused) {
            let range = text.selectedRange()
            if range.length > 0 { return (text.string as NSString).substring(with: range) }
        }
        let selection = chat.transcript.selection
        return selection.hasSelection ? selection.markdown() : nil
    }

    /// The changes modal, the image viewer or the usage card, over the active chat (under the
    /// agent map).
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

    // MARK: Import

    /// An empty chat of a CLI Kore can import into, until its first message.
    private static func offersImport(_ chat: Chat) -> Bool {
        // A chat on a box takes no import from this Mac's files.
        !(chat.services is BoxChatServices) && !chat.status.hasConversation && !chat.status.isRunning
            && HandoffWriters.writer(chat.provider.id) != nil
    }

    /// An empty box chat: import reads this Mac's chats and writes the session here, so it shows
    /// dim, saying why.
    private static func importLocked(_ chat: Chat) -> String? {
        guard let box = (chat.services as? BoxChatServices)?.connection, !chat.status.hasConversation, !chat.status.isRunning,
            HandoffWriters.writer(chat.provider.id) != nil
        else { return nil }
        return "Imports come from this Mac's chats, not \(NodeNames.name(box.alias))'s"
    }

    /// The picker over the composer, with `file` picked when one was dropped. With no other
    /// agent's chat in this folder, Choose file… opens at once.
    private func openImport(_ chat: Chat, file: URL? = nil) {
        let workspace = workspace
        Task {
            await chat.importer.load(chat, in: workspace)
            if file == nil, !chat.importer.hasOthers {
                ImportFilePanel.choose(for: chat.provider, in: workspace.window) { picked in
                    // The panel greys unknown files; one that isn't a chat opens nothing.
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

    /// What the rows of a chat's transcript do.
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

    // MARK: Image viewer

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

    /// A composer image takes its markup in place; a sent image (marked up or not) is added to
    /// the next message.
    private func finishViewing(_ editor: ImageEditor, in chat: Chat) {
        // The markup is drawn off the main actor; the viewer closes now.
        if let id = editor.pendingID {
            if !editor.strokes.isEmpty {
                let made = editor.render()
                Task { if let url = await made.value { chat.replaceAttachment(id, with: url) } }
            }
        } else if editor.strokes.isEmpty, let url = editor.url {
            chat.attach([url])
        } else {
            let made = editor.render()
            Task { if let url = await made.value { chat.attach([url]) } }
        }
        closeViewer()
    }

    private func closeViewer() {
        viewer.value = nil
        composerFocused = true
    }

    // MARK: Dev hooks

    /// KORE_VIEW_IMAGE, KORE_FORK_ANSWER and KORE_FORK_MESSAGE, as a chat is shown.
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
        // KORE_FORK_ANSWER=<n>: fork through the nth answer's turn, the same way.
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
            // Test hook: fork from the nth user message once the history and the CLI's
            // controls are in (the fork takes the model and effort from them).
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

/// The agent map over the chat, in place of the changes modal or the image viewer. Its own view,
/// so opening or closing the map renders this layer alone: the transcripts and the composer
/// under it aren't asked again.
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
                // The composer gives up focus under the map once the map's first frame is out:
                // the field resigning is work that frame doesn't need.
                let chat = chat, focused = focused
                afterThisFrame { if chat.agentMap.isOpen { focused.wrappedValue = false } }
            } else {
                focused.wrappedValue = terminal?.focusPending != true
            }
        }
    }
}

/// The composer's growth past the smallest it's been for the chat shown, at this width: a new
/// chat or another width (its lines wrap again) starts from what it is then.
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

/// The chats whose transcripts stay mounted: each from the first time it's shown, until it's
/// one of more than `limit` and the longest unseen, or its tab closes. A running chat stays
/// whatever its age. Their views keep the order the chats were first shown in, so a switch
/// moves none of them.
@MainActor
final class KeptChats: ObservableObject {
    static let limit = 3
    private(set) var chats: [Chat] = []
    /// The chat shown last: the composer's while another kind of tab shows.
    private(set) var latest: Chat?
    private var shownAt: [UUID: Int] = [:]
    private var clock = 0
    /// The transcripts' area, and the size each hidden one last showed at.
    var area: CGSize = .zero
    private var sizes: [UUID: CGSize] = [:]

    /// The size a kept transcript holds: none while shown; hidden, the area it hid at.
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

    /// The chats to keep, `active` among them. Asked on every render: without a change, it
    /// changes nothing.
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

/// Opens the links over a chat tab's approvals, composer and modals from the chat shown, read as
/// one is clicked. One action for the view's life: a new one with each render was a change every
/// kept transcript under it read, so each of them, hidden ones too, drew all its texts again on
/// every tab switch.
@MainActor
final class ChatLinks: ObservableObject {
    private weak var workspace: Workspace?
    private weak var chat: Chat?
    private var made: OpenURLAction?

    /// The one action, opening from now on in `workspace` from `chat`'s folder.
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
    /// What a chat's rows do wherever its transcript shows (a tab, a board's full tile): all
    /// but the image viewer and the changes modal, which the chat tab adds over its own view.
    @MainActor static func board(_ chat: Chat, workspace: Workspace) -> TranscriptActions {
        var actions = TranscriptActions()
        // Find reads what isn't loaded through the chat's backend (`Chat.history`).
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
        // Over find's section, the page above it; the message scroller's jump lets it go first.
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
        // Held by the chat's selection: neither the chat nor the window is kept by it.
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
