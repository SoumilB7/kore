import AppKit
import KoreCore
import src
import SwiftUI

// A popover can hang outside the window and swallows the click that closes it.
struct HistoryButton: View {
    @Binding var isOpen: Bool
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

// Stays mounted while hidden: removing a focused view makes SwiftUI reset the window's focus.
struct HistoryPanel: View {
    let workspace: Workspace
    let isOpen: Bool
    let anchor: CGRect
    let close: () -> Void
    @StateObject private var query = Local("")
    @StateObject private var showArchived = Local(false)
    @StateObject private var renaming = Local<String?>(nil)
    @StateObject private var frame = Local(CGRect.zero)
    @StateObject private var listHeight = Local<CGFloat>(0)
    @StateObject private var monitor = Local<Any?>(nil)
    @StateObject private var lit = Local<Int?>(nil)
    @StateObject private var window = Held<NSWindow?>(nil)
    @StateObject private var search = Held(ChatSearch())
    @StateObject private var kept = Local<[String: ArsenalTier]>([:])
    @FocusState private var searchFocused: Bool

    private var matches: [SessionSummary] {
        let q = query.value.trimmingCharacters(in: .whitespaces).lowercased()
        let listed = workspace.historyChats.filter { $0.archived == showArchived.value }
        guard !q.isEmpty else { return listed }
        let hits = search.value.hits
        let named = listed.filter { $0.title.lowercased().contains(q) }
        return named + listed.filter { hits[$0.id] != nil && !$0.title.lowercased().contains(q) }
    }

    private func arsenal(_ row: SessionSummary, on alias: String?) -> (live: Chat?, kept: ArsenalTier?) {
        guard isOpen else { return (nil, nil) }
        return workspace.historyArsenal(row, on: alias, kept: kept.value)
    }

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
                                    Task { if chat.archived { await workspace.unarchive(chat) } else { await workspace.archive(chat) } }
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
        .background(StoryAnchor(id: isOpen ? StoryID.History.search.part(.open).raw : nil, press: nil))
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

    private func deletable(_ chat: SessionSummary) -> Bool {
        chat.archived && workspace.box == nil && workspace.boxRowPlace(chat.id) == nil
    }

    private var deletableArchive: [SessionSummary] { workspace.historyChats.filter(deletable) }

    private func delete(_ chats: [SessionSummary]) {
        let window = window.value
        close()
        Task { await workspace.deleteArchived(chats, in: window) }
    }

    private func openLit() {
        let list = matches
        if list.indices.contains(lit.value ?? 0) { open(list[lit.value ?? 0]) }
    }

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
            let words = query.value.trimmingCharacters(in: .whitespacesAndNewlines)
            if search.value.hits[chat.id] != nil, !chat.title.lowercased().contains(words.lowercased()) {
                workspace.activeTab.chat?.transcript.goToMessage(saying: words)
            }
        }
    }

    private func paste() {
        close()
        ChatPasting.paste(into: workspace)
    }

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

    private func handle(_ event: NSEvent) -> NSEvent? {
        guard let window = event.window, let content = window.contentView else { return event }
        if event.type == .keyDown {
            if clipKeys(event, in: window) { return nil }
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
        if OptionsMenu.shared.covers(event) { return event }
        if !frame.value.contains(location) && !anchor.contains(location) {
            // Resign first: if SwiftUI still thinks the field is focused when hidden, it resets the window's focus.
            window.makeFirstResponder(nil)
            close()
        }
        return event
    }
}

private struct HistoryRow: View {
    let session: SessionSummary
    let hit: ChatTextIndex.Hit?
    let lit: Bool
    var tinted = false
    var current = false
    let showsActions: Bool
    let isRenaming: Bool
    let open: () -> Void
    let startRename: () -> Void
    let finishRename: (String?) -> Void
    let toggleArchive: () -> Void
    var delete: (() -> Void)? = nil
    var locked: String? = nil
    var elsewhere: String? = nil
    var live: Chat? = nil
    var kept: ArsenalTier? = nil
    var clip: (Bool) -> Void = { _ in }
    var paste: (() -> Void)? = nil
    @StateObject private var draft = Local("")
    @StateObject private var pressed = Local(false)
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
        .storyAction(StoryID.History.row(session.id).part(.archive)) { if locked == nil { toggleArchive() } }
        .storyAction(StoryID.History.row(session.id).part(.delete)) { delete?() }
        .hoverFill(fill != nil, fill ?? .clear)
        .background(StoryAnchor(id: current ? StoryID.History.row(session.id).part(.selected).raw : nil, press: nil))
        .koreContextMenu("history") {
            HistoryMenu.items(session, locked: locked, open: open, rename: startRename, archive: toggleArchive, delete: delete, clip: clip, paste: paste)
        }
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
                .needsYou(live.needsYou, story: story)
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

private struct PressFill: ButtonStyle {
    let pressed: (Bool) -> Void

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.onChange(of: configuration.isPressed) { _, down in pressed(down) }
    }
}

extension StoryID.History {
    package static let archived = StoryID(.history, "archived")
    package static let deleteAll = StoryID(.history, "deleteall")
    package static func rename(_ session: String) -> StoryID { StoryID(.history, "rename", key: session) }
}
