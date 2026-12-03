import AppKit
import KoreCore
import src
import SwiftUI

/// The clock in the title row. It opens the history panel, which is drawn inside the window
/// (see FolderWindow), not as a popover: a popover can hang outside the window, and the click
/// that closes it is swallowed instead of reaching what was clicked.
struct HistoryButton: View {
    @Binding var isOpen: Bool
    /// Where the clock is, so a click on it isn't also taken as "click outside the panel".
    @Binding var frame: CGRect
    let size: CGFloat
    @StateObject private var hovered = Local(false)

    var body: some View {
        Button {
            isOpen.toggle()
        } label: {
            Image(systemName: "clock")
                .font(Chrome.bodyMedium)
                .foregroundStyle(hovered.value || isOpen ? Theme.text : Theme.secondary)
                .frame(width: size, height: size)
                .background(hovered.value || isOpen ? Theme.surface : .clear, in: RoundedRectangle(cornerRadius: Radius.control))
                .contentShape(RoundedRectangle(cornerRadius: Radius.control))
        }
        .buttonStyle(.plain)
        .onHover { hovered.value = $0 }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame = $0 }
        .tip("History")
    }
}

/// Search, chats (newest first), rename, archive. Sizes itself to the space it's given, so it
/// fits a small window or tile. ↑ ↓ move the lit row and Return opens it. Closes on Esc or a
/// click anywhere else, and that click still does what it was aimed at. It stays mounted while closed (hidden): removing a view that
/// holds focus makes SwiftUI reset the window's focus, which undid the click's focus.
struct HistoryPanel: View {
    let workspace: Workspace
    let isOpen: Bool
    let anchor: CGRect
    let close: () -> Void
    @StateObject private var query = Local("")
    @StateObject private var showArchived = Local(false)
    @StateObject private var renaming = Local<String?>(nil)
    @StateObject private var frame = Local(CGRect.zero)
    /// The list's height as its rows make it: the panel hugs a short list and scrolls a long one.
    @StateObject private var listHeight = Local<CGFloat>(0)
    @StateObject private var monitor = Local<Any?>(nil)
    /// The one lit row, by its place in `matches`: the pointer's or the keys'. Nil until either
    /// moves it, when the first row is lit and Return opens it.
    @StateObject private var lit = Local<Int?>(nil)
    @StateObject private var window = Held<NSWindow?>(nil)
    @StateObject private var search = Held(ChatSearch())
    /// Every chat's kept Arsenal tier (`ArsenalMemory`), read once per list load: a closed chat's
    /// row shows its Arsenal as its tab did, with no read while scrolling.
    @StateObject private var kept = Local<[String: ArsenalTier]>([:])
    @FocusState private var searchFocused: Bool

    /// Chats named by the query, then those whose words hold it, each newest first.
    private var matches: [SessionSummary] {
        let q = query.value.trimmingCharacters(in: .whitespaces).lowercased()
        let listed = workspace.historyChats.filter { $0.archived == showArchived.value }
        guard !q.isEmpty else { return listed }
        let hits = search.value.hits
        let named = listed.filter { $0.title.lowercased().contains(q) }
        return named + listed.filter { hits[$0.id] != nil && !$0.title.lowercased().contains(q) }
    }

    /// A row's open chat, else its kept tier. Hidden, the panel reads no tabs: it stays mounted
    /// while closed.
    private func arsenal(_ row: SessionSummary, on alias: String?) -> (live: Chat?, kept: ArsenalTier?) {
        guard isOpen else { return (nil, nil) }
        return workspace.historyArsenal(row, on: alias, kept: kept.value)
    }

    /// What the search reads: the panel's list, whatever the query.
    private func searchChats() {
        search.value.update(query: query.value, chats: workspace.historyChats.filter { $0.archived == showArchived.value })
    }

    private var archivedCount: Int { workspace.chats.count { $0.archived } }

    var body: some View {
        let matches = matches
        return VStack(spacing: Space.md) {
            searchBar
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: Space.xxs) {
                        ForEach(Array(matches.enumerated()), id: \.element.id) { index, chat in
                            let elsewhere = workspace.boxRowPlace(chat.id)
                            let arsenal = arsenal(chat, on: elsewhere)
                            HistoryRow(
                                session: chat,
                                hit: search.value.hits[chat.id],
                                lit: (lit.value ?? 0) == index,
                                tinted: lit.value == index,
                                current: isOpen && workspace.historyIsCurrent(chat),
                                showsActions: lit.value == index,
                                isRenaming: renaming.value == chat.id,
                                open: { open(chat) },
                                startRename: { renaming.value = chat.id },
                                finishRename: { name in
                                    renaming.value = nil
                                    if let name, name != chat.title { Task { await workspace.rename(chat, to: name) } }
                                },
                                toggleArchive: {
                                    Task { chat.archived ? await workspace.unarchive(chat) : await workspace.archive(chat) }
                                },
                                delete: deletable(chat) ? { delete([chat]) } : nil,
                                locked: workspace.historyLocked(chat),
                                elsewhere: elsewhere,
                                live: arsenal.live,
                                kept: arsenal.kept,
                                clip: { cut in ChatPasting.clip(chat, in: workspace, cut: cut) },
                                paste: ChatClipboard.shared.clip == nil ? nil : { paste() })
                            .highlightRow(StoryID.History.row(chat.id), lit: (lit.value ?? 0) == index) { lit.value = index }
                        }
                    }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { listHeight.value = $0 }
                }
                .onChange(of: lit.value) { _, index in
                    if let index, matches.indices.contains(index) { proxy.scrollTo(matches[index].id) }
                }
            }
            // Up to the room the window gives it, never its whole height laid out at once (a big
            // folder's hundreds of rows made the panel overflow the window, laggy and unscrollable).
            .frame(maxHeight: max(listHeight.value, 1))

            if matches.isEmpty {
                Text(emptyLine)
                    .font(Chrome.label)
                    .foregroundStyle(Theme.tertiary)
                    .padding(.vertical, Space.xl)
            }
        }
        .padding(Space.lg)
        .panel(.panel)
        .cornerMarks(Theme.cornerOption, shown: isOpen)
        .shadow(color: Elevation.floating.color, radius: Elevation.floating.radius, y: Elevation.floating.y)  // lint:allow the one shadow (Elevation.floating)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame.value = $0 }
        .background(WindowReader { window.value = $0 })
        .opacity(isOpen ? 1 : 0)
        .allowsHitTesting(isOpen)
        .onChange(of: query.value) {
            lit.value = nil
            searchChats()
        }
        .onChange(of: showArchived.value) {
            lit.value = nil
            searchChats()
        }
        .onChange(of: workspace.chats) {
            guard isOpen else { return }
            kept.value = ArsenalMemory.all()
            searchChats()
        }
        .onChange(of: isOpen, initial: true) { _, open in
            lit.value = nil
            if open {
                PointerGate.keyed()
                searchFocused = true
                monitor.value = WindowEvents.monitor([.leftMouseDown, .rightMouseDown, .keyDown]) { event in
                    handle(event)
                }
                kept.value = ArsenalMemory.all()
                searchChats()
                Task { await workspace.refresh() }
                workspace.historyOpened()
            } else {
                workspace.historyClosed()
                if let m = monitor.value { NSEvent.removeMonitor(m) }
                monitor.value = nil
                renaming.value = nil
                search.value.stop()
            }
        }
        .onDisappear {
            if let m = monitor.value { NSEvent.removeMonitor(m) }
            monitor.value = nil
        }
    }

    private var emptyLine: String {
        if !workspace.loaded { return "Loading…" }
        if !query.value.trimmingCharacters(in: .whitespaces).isEmpty { return search.value.reading ? "Searching chats…" : "No chats match" }
        return showArchived.value ? "No archived chats" : "No chats yet"
    }

    private var searchBar: some View {
        HStack(spacing: Space.md) {
            Image(systemName: "magnifyingglass")
                .font(Chrome.label)
                .foregroundStyle(Theme.tertiary)
            TextField(showArchived.value ? "Search archived…" : "Search chats…", text: $query.value)
                .textFieldStyle(.plain)
                .storyID(StoryID.History.search)
                .font(Chrome.body)
                .focused($searchFocused)
                // Hidden, it takes no keys (and focus is left alone: clearing it resets the window's).
                .disabled(!isOpen)
                .onSubmit(openLit)
            Button {
                showArchived.value.toggle()
            } label: {
                HStack(spacing: Space.xs) {
                    Image(systemName: "archivebox")
                    if archivedCount > 0 { Text("\(archivedCount)") }
                }
                .font(Chrome.label)
                .foregroundStyle(showArchived.value ? Theme.text : Theme.tertiary)
                .padding(.horizontal, Space.sm)
                .padding(.vertical, Space.xs)
                .hoverFill(showArchived.value)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .tip(showArchived.value ? "Show chats" : "Show archived chats")
            .storyID(StoryID.History.archived)
            if showArchived.value, !deletableArchive.isEmpty {
                // Every archived chat of this Mac's, for good, after one confirm.
                Button { delete(deletableArchive) } label: {
                    Image(systemName: "trash")
                        .font(Chrome.label)
                        .foregroundStyle(Theme.tertiary)
                        .padding(.horizontal, Space.sm)
                        .padding(.vertical, Space.xs)
                        .hoverFill(false)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .tip("Delete all archived chats")
                .storyID(StoryID.History.deleteAll)
            }
        }
        .padding(Inset.search)
        .panel(.well)
    }

    /// An archived chat of this Mac's (a box's stay on the box): the owner may delete it for good.
    private func deletable(_ chat: SessionSummary) -> Bool {
        chat.archived && workspace.box == nil && workspace.boxRowPlace(chat.id) == nil
    }

    /// The archive's chats Delete all would take: this Mac's.
    private var deletableArchive: [SessionSummary] { workspace.historyChats.filter(deletable) }

    /// Delete (a row's) or Delete all: History steps aside for the one confirm, which names the
    /// count and the space (`Workspace.deleteArchived`).
    private func delete(_ chats: [SessionSummary]) {
        let window = window.value
        close()
        Task { await workspace.deleteArchived(chats, in: window) }
    }

    /// Return: the lit row, the first until the pointer or the keys move.
    private func openLit() {
        let list = matches
        if list.indices.contains(lit.value ?? 0) { open(list[lit.value ?? 0]) }
    }

    /// ↑ ↓ from the lit row, stopping at the ends; from none, the first row is lit already.
    private func move(_ step: Int) {
        let count = matches.count
        guard count > 0 else { return }
        lit.value = min(max((lit.value ?? 0) + step, 0), count - 1)
        PointerGate.keyed()
    }

    private func open(_ chat: SessionSummary) {
        close()
        if chat.archived {
            Task { await workspace.unarchive(chat) }
        } else {
            workspace.open(chat)
            // Found by what it says: there, not at its end.
            let words = query.value.trimmingCharacters(in: .whitespacesAndNewlines)
            if search.value.hits[chat.id] != nil, !chat.title.lowercased().contains(words.lowercased()) {
                workspace.activeTab.chat?.transcript.goToMessage(saying: words)
            }
        }
    }

    /// The held chat into this window: History closes, the chat opens in a tab.
    private func paste() {
        close()
        ChatPasting.paste(into: workspace)
    }

    /// ⌘C / ⌘X the lit row's chat, ⌘V the held one here. Text selected in the search field, or
    /// text copied since the chat, keeps the keys for the field.
    private func clipKeys(_ event: NSEvent, in window: NSWindow) -> Bool {
        guard renaming.value == nil, window === self.window.value, event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command
        else { return false }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "c", "x":
            if let editor = window.firstResponder as? NSTextView, editor.selectedRange().length > 0 { return false }
            let list = matches
            guard list.indices.contains(lit.value ?? 0) else { return false }
            ChatPasting.clip(list[lit.value ?? 0], in: workspace, cut: event.charactersIgnoringModifiers?.lowercased() == "x")
            return true
        case "v":
            guard ChatClipboard.shared.pastesChat else { return false }
            paste()
            return true
        default:
            return false
        }
    }

    /// Esc closes (or cancels a rename first); ↑ ↓ and Return go to the list, whatever has
    /// focus in the panel. A click outside the panel and the clock closes the panel and is passed
    /// on, so it lands on whatever it was aimed at.
    private func handle(_ event: NSEvent) -> NSEvent? {
        guard let window = event.window, let content = window.contentView else { return event }
        if event.type == .keyDown {
            if clipKeys(event, in: window) { return nil }
            // The row's field has the keys during a rename: it cancels on Esc.
            guard renaming.value == nil, window === self.window.value,
                event.modifierFlags.intersection([.command, .control, .option]).isEmpty
            else { return event }
            switch event.keyCode {
            case 53: close()
            case 125: move(1)
            case 126: move(-1)
            case 36, 76: openLit()
            default: return event
            }
            return nil
        }
        let location = CGPoint(x: event.locationInWindow.x, y: content.bounds.height - event.locationInWindow.y)
        // A row's own popup (its right-click), wherever it shows, is the panel's.
        if OptionsMenu.shared.covers(event) { return event }
        if !frame.value.contains(location) && !anchor.contains(location) {
            // Let go of the search field now, before the click is handled: if SwiftUI still
            // thinks it's focused when the panel hides, it resets the window's focus and undoes
            // whatever focus the click gave.
            window.makeFirstResponder(nil)
            close()
        }
        return event
    }
}

private struct HistoryRow: View {
    let session: SessionSummary
    /// Where the search found the query in what the chat says.
    let hit: ChatTextIndex.Hit?
    /// The panel's one highlight: the pointer's row, or the keys'.
    let lit: Bool
    /// Lit by the pointer or the keys (not only Return's first row): its faint accent tint.
    var tinted = false
    /// Its chat is the one this tab shows: raised, its name in light blue, while the panel is open.
    var current = false
    /// Rename and Archive: on the row the pointer or the keys moved to.
    let showsActions: Bool
    let isRenaming: Bool
    let open: () -> Void
    let startRename: () -> Void
    /// The new name, or nil when cancelled.
    let finishRename: (String?) -> Void
    let toggleArchive: () -> Void
    /// An archived chat's Delete, for good (nil: none here, a box's or one not archived).
    var delete: (() -> Void)? = nil
    /// Why Rename and Archive can't be done here (a box too old to keep its history); nil when
    /// they can. They show dim, saying so.
    var locked: String? = nil
    /// A paired box's chat: the box it's on.
    var elsewhere: String? = nil
    /// Its chat while a tab has it open: the logo shows its Arsenal.
    var live: Chat? = nil
    /// Its Arsenal tier kept since its tab closed (`ArsenalMemory`): the logo shows it too.
    var kept: ArsenalTier? = nil
    /// Copy (false) or Cut (true) the row's chat; Paste the held one into this window.
    var clip: (Bool) -> Void = { _ in }
    var paste: (() -> Void)? = nil
    @StateObject private var draft = Local("")
    /// The row's button is held down: its fill one step stronger.
    @StateObject private var pressed = Local(false)
    /// Return and the focus loss that follows it both end a rename; only the first counts.
    @StateObject private var finished = Local(false)
    @FocusState private var fieldFocused: Bool

    var body: some View {
        HStack(spacing: 0) {
            if isRenaming { renameField } else { title.storyID(StoryID.History.row(session.id)) }
            if showsActions && !isRenaming {
                iconButton("pencil", help: locked ?? "Rename", action: startRename)
                    .storyID(StoryID.History.rename(session.id))
                iconButton(session.archived ? "tray.and.arrow.up" : "archivebox", help: locked ?? (session.archived ? "Unarchive" : "Archive"), action: toggleArchive)
                    .storyID(StoryID.History.row(session.id).part(.archive))
                    .padding(.trailing, delete == nil ? Space.xs : 0)
                if let delete {
                    iconButton("trash", help: "Delete for good", action: delete)
                        .storyID(StoryID.History.row(session.id).part(.delete))
                        .padding(.trailing, Space.xs)
                }
            }
        }
        // Archive is built only on hover: pressed through its action meanwhile.
        .storyAction(StoryID.History.row(session.id).part(.archive)) { if locked == nil { toggleArchive() } }
        .storyAction(StoryID.History.row(session.id).part(.delete)) { delete?() }
        .hoverFill(fill != nil, fill ?? .clear)
        .background(StoryAnchor(id: current ? StoryID.History.row(session.id).part(.selected).raw : nil, press: nil))
        .koreContextMenu("history") {
            HistoryMenu.items(session, locked: locked, open: open, rename: startRename, archive: toggleArchive, delete: delete, clip: clip, paste: paste)
        }
        // Built only on the lit row: VoiceOver and the keyboard reach them on any row.
        .accessibilityAction(named: "Rename", startRename)
        .accessibilityAction(named: session.archived ? "Unarchive" : "Archive", toggleArchive)
    }

    private var fill: Color? {
        Theme.Row.Current.fill(current: current, lit: tinted || isRenaming, pressed: pressed.value)
    }

    @ViewBuilder private var logo: some View {
        let story = StoryID.History.row(session.id)
        if let live {
            ChatLogo(chat: live, size: Size.logoRow, story: story)
        } else {
            ProviderLogo(provider: Registry.provider(for: session.agent), size: Size.logoRow, arsenal: kept)
                .overlay { if ProviderLogo.tint(kept) != nil { Color.clear.storyMark(story.part(.arsenal)) } }
        }
    }

    private var title: some View {
        Button(action: open) {
            HStack(spacing: Space.md) {
                logo
                VStack(alignment: .leading, spacing: Space.xxs) {
                    titleLine
                    if let hit { snippet(hit) }
                }
            }
            .padding(.leading, Space.lg)
            .padding(.trailing, showsActions ? 4 : 10)
            .padding(.vertical, Space.md)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressFill(pressed: { pressed.value = $0 }))
        .tip(session.title)
    }

    private var titleLine: some View {
        HStack(spacing: Space.md) {
            Text(session.title)
                .font(Chrome.body)
                .foregroundStyle(current ? Theme.Row.Current.name : session.archived ? Theme.secondary : Theme.text)
                .lineLimit(1)
                .truncationMode(.tail)
            // A chat Kore made by an import names where it came from.
            if let source = HandoffRecords.record(target: session.id)?.sourceProduct {
                Text("from \(source)").font(Chrome.label).foregroundStyle(Theme.tertiary).fixedSize()
            }
            if let elsewhere {
                Text("on \(elsewhere)").font(Chrome.label).foregroundStyle(Theme.tertiary).fixedSize()
            }
            Spacer(minLength: Space.md)
            if !showsActions {
                Text(session.updated.historyAge)
                    .font(Chrome.label)
                    .foregroundStyle(Theme.secondary)
                    .fixedSize()
            }
        }
    }

    /// The words around the match, the match itself lit.
    private func snippet(_ hit: ChatTextIndex.Hit) -> some View {
        let text = hit.snippet as NSString
        var line = AttributedString(text.substring(to: hit.match.lowerBound))
        var found = AttributedString(text.substring(with: NSRange(hit.match)))
        found.foregroundColor = Theme.text
        line += found
        line += AttributedString(text.substring(from: hit.match.upperBound))
        return Text(line)
            .font(Chrome.label)
            .foregroundStyle(Theme.tertiary)
            .lineLimit(1)
            .truncationMode(.tail)
    }

    private var renameField: some View {
        HStack(spacing: Space.md) {
            logo
            TextField("Name", text: $draft.value)
                .textFieldStyle(.plain)
                .font(Chrome.body)
                .focused($fieldFocused)
                .selectsName(session.title, focused: fieldFocused)
                .onSubmit { finish(draft.value) }
                .onKeyPress(.escape) {
                    finish(nil)
                    return .handled
                }
                .onChange(of: fieldFocused) { _, focused in if !focused { finish(draft.value) } }
                .storyID(StoryID.History.rename(session.id).part(.field))
        }
        .padding(Inset.row)

        .overlay(RoundedRectangle(cornerRadius: Radius.chip).strokeBorder(Theme.accentLine))
        .onAppear {
            draft.value = session.title
            finished.value = false
            fieldFocused = true
        }
    }

    private func finish(_ name: String?) {
        guard !finished.value else { return }
        finished.value = true
        finishRename(name)
    }

    private func iconButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(Chrome.label)
                .foregroundStyle(locked == nil ? Theme.secondary : Theme.tertiary)
                .frame(width: Size.iconButtonSmall, height: Size.iconButtonSmall)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(locked != nil)
        .tip(help)
    }
}

extension Date {
    /// "now", "5m", "3h", "2d", then the date: a history row's age.
    var historyAge: String {
        let seconds = Date().timeIntervalSince(self)
        switch seconds {
        case ..<60: return "now"
        case ..<3600: return "\(Int(seconds / 60))m"
        case ..<86400: return "\(Int(seconds / 3600))h"
        case ..<(7 * 86400): return "\(Int(seconds / 86400))d"
        default: return formatted(.dateTime.month(.abbreviated).day())
        }
    }
}

@MainActor
enum HistoryMenu {
    /// The row's right-click: Open, Rename, Archive (an archived one's Delete beside Unarchive);
    /// dim with why when they can't be done here.
    static func items(
        _ session: SessionSummary, locked: String?, open: @escaping () -> Void, rename: @escaping () -> Void, archive: @escaping () -> Void,
        delete: (() -> Void)? = nil, clip: @escaping (Bool) -> Void = { _ in }, paste: (() -> Void)? = nil
    ) -> [OptionItem] {
        var items = [
            OptionItem("Open", action: open), OptionItem("Rename…", enabled: locked == nil, action: rename),
            OptionItem(session.archived ? "Unarchive" : "Archive", enabled: locked == nil, action: archive),
        ]
        if let delete { items.append(OptionItem("Delete…", action: delete)) }
        items += [
            .rule,
            OptionItem("Copy", key: "⌘C") { clip(false) }, OptionItem("Cut", key: "⌘X") { clip(true) },
        ]
        if let paste { items.append(OptionItem("Paste Chat", key: "⌘V", action: paste)) }
        if let locked { items += [.rule, OptionItem(locked, enabled: false)] }
        return items
    }
}

/// A plain button that says when it's held down, for its row's pressed fill.
private struct PressFill: ButtonStyle {
    let pressed: (Bool) -> Void

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.onChange(of: configuration.isPressed) { _, down in pressed(down) }
    }
}

extension StoryID.History {
    /// The search bar's archive button: archived chats, or back to the rest.
    package static let archived = StoryID(.history, "archived")
    /// Beside it in the archive: Delete all, for good.
    package static let deleteAll = StoryID(.history, "deleteall")
    /// A lit row's pencil (`.part(.field)` its name field while renaming).
    package static func rename(_ session: String) -> StoryID { StoryID(.history, "rename", key: session) }
}
