import AppKit
import HostClient
import KoreCore
import src

/// A folder's "last work" (the owner, 2026-12-04): one row atop its right-click menu, "Last work —
/// <chat> · 2h ago", that opens the chat that last edited a file in it or under it: its tab if one
/// shows it, else from History (archived too). None when no chat has edited there.
///
/// This Mac keeps its own chats' edits (`last-work.json` in Kore's support folder); a box keeps its
/// own, and the Mac only asks it (`fs.work`). The title is the chat's as the row shows: an open
/// tab's name, else its History row's.
@MainActor
package final class LastWork {
    static let shared = LastWork()

    let file: LastWorkFile
    /// Each of this Mac's chats' edit calls under way.
    private var edits: [ObjectIdentifier: EditPaths] = [:]
    /// Titles read from a closed chat's History, by CLI and id, and when: kept a minute.
    private var titles: [String: (title: String, at: Date)] = [:]
    private var reading: Set<String> = []
    /// A box's answers by box and folder, and when: shown at once on the next open within a few seconds.
    private var boxSeen: [String: (seen: LastWorkSeen?, at: Date)] = [:]
    private var asking: Set<String> = []
    /// The folder whose menu was built last: an answer that comes after goes into it only.
    private var menuFor: String?
    /// The menus' source (`koreContextMenu`).
    static let source = "explorer"

    init(file: LastWorkFile = LastWorkFile(url: KoreFolders.support.appendingPathComponent("last-work.json"), home: NSHomeDirectory())) {
        self.file = file
        file.loadLater()
    }

    // MARK: Edits

    /// A chat's event: its edits, as each call ends well. A box's chats keep theirs on the box.
    func tap(_ chat: Chat, _ event: ChatEvent) {
        guard EditPaths.matters(event), !(chat.services is BoxChatServices) else { return }
        let key = ObjectIdentifier(chat)
        var watch = edits[key] ?? EditPaths()
        let files = watch.edited(event)
        edits[key] = watch
        guard !files.isEmpty, let id = chat.listedId else { return }
        file.note(files, chat: id, cli: chat.provider.id, folder: chat.folder.path)
    }

    /// A chat deleted for good: no folder names it again.
    func forget(cli: String, chat: String) { file.forget(chat: chat, cli: cli) }

    // MARK: The row

    /// A Mac folder's row (and a rule under it), or none. `rebuild`: the menu again, for a title
    /// read after it opened.
    func macRow(_ folder: String, workspace: Workspace, rebuild: @escaping @MainActor () -> [OptionItem]) -> [OptionItem] {
        menuFor = folder
        guard let entry = file.entry(folder) else { return [] }
        let title = title(entry, folder: folder, rebuild: rebuild)
        return [OptionItem(Self.line(title, at: entry.at)) { Self.open(entry, title: title, from: workspace) }, .rule]
    }

    /// A box folder's row, as the box last said it (a few seconds old at most), or none; the box
    /// is asked again, and its answer goes into the menu if it's still this folder's.
    func boxRow(_ folder: String, box: any BoxFileSource, workspace: Workspace, rebuild: @escaping @MainActor () -> [OptionItem]) -> [OptionItem] {
        menuFor = folder
        let key = box.alias + ":" + folder
        let known = boxSeen[key]
        if (known.map { Date().timeIntervalSince($0.at) > 2 } ?? true), asking.insert(key).inserted {
            Task {
                let seen = await box.lastWork(folder)
                asking.remove(key)
                boxSeen[key] = (seen, Date())
                if seen != known?.seen, menuFor == folder { OptionsMenu.shared.update(rebuild(), source: Self.source) }
            }
        }
        guard let seen = known?.seen else { return [] }
        return [OptionItem(Self.line(seen.title, at: seen.at)) { Self.openOnBox(seen, in: workspace) }, .rule]
    }

    /// "Last work — Fix the login · 2h ago"; before its title is read, "Last work · 2h ago".
    nonisolated static func line(_ title: String?, at: Int64, now: Date = Date()) -> String {
        let ago = LastWorkSeen.ago(at, now: now)
        guard let title, !title.isEmpty else { return "Last work · \(ago)" }
        return "Last work — \(title) · \(ago)"
    }

    /// Its title now: an open tab's name, a window's History row's, else read from its folder's
    /// History (the row fills in when it's read).
    private func title(_ entry: LastWorkEntry, folder: String, rebuild: @escaping @MainActor () -> [OptionItem]) -> String? {
        if let chat = Self.tab(entry)?.chat { return chat.title }
        for window in Workspace.openWindows() where window.box == nil {
            if let row = window.historyChats.first(where: { $0.id == entry.chat }) { return row.title }
        }
        let key = entry.cli + ":" + entry.chat
        if let known = titles[key], Date().timeIntervalSince(known.at) < 60 { return known.title }
        if let provider = Registry.provider(entry.cli), reading.insert(key).inserted {
            let place = URL(fileURLWithPath: entry.folder, isDirectory: true)
            Task {
                let rows = await provider.sessions(place) ?? []
                reading.remove(key)
                guard let row = rows.first(where: { $0.id == entry.chat }) else { return }
                titles[key] = (row.title, Date())
                if menuFor == folder { OptionsMenu.shared.update(rebuild(), source: Self.source) }
            }
        }
        return titles[key]?.title
    }

    // MARK: Opening

    /// The tab showing the chat, in any of this Mac's windows, and its window.
    static func tab(_ entry: LastWorkEntry) -> (tab: ChatTab, window: Workspace, chat: Chat?)? {
        for window in Workspace.openWindows() where window.box == nil {
            if let tab = window.openTab(for: entry.chat), tab.chat?.provider.id == entry.cli { return (tab, window, tab.chat) }
        }
        return nil
    }

    /// Its tab in front, else its folder's window (opened if it isn't) with the chat from History.
    static func open(_ entry: LastWorkEntry, title: String?, from workspace: Workspace) {
        if let shown = tab(entry) {
            shown.window.select(shown.tab)
            ArsenalWindows.front(shown.window)
            return
        }
        let agent: SessionSummary.Agent = entry.cli == "codex" ? .codex : .claude
        let session = SessionSummary(id: entry.chat, agent: agent, title: title ?? "", updated: Date(timeIntervalSince1970: TimeInterval(entry.at)))
        if workspace.box == nil, workspace.folder.standardizedFileURL.path == URL(fileURLWithPath: entry.folder).standardizedFileURL.path {
            workspace.open(session)
            return
        }
        Task {
            guard case .success(let found) = await ArsenalWindows.window(entry.folder, from: workspace, quiet: false) else { return }
            found.window.open(session)
            ArsenalWindows.front(found.window)
        }
    }

    /// A box chat: its tab in this box window, else back from the box.
    static func openOnBox(_ seen: LastWorkSeen, in workspace: Workspace) {
        let agent: SessionSummary.Agent = seen.cli == "codex" ? .codex : .claude
        workspace.open(SessionSummary(id: seen.chat, agent: agent, title: seen.title, updated: Date(timeIntervalSince1970: TimeInterval(seen.at))))
    }

    // MARK: Storylines

    /// Storylines: a folder's last work on this Mac.
    package static func storyEntry(_ folder: String) -> LastWorkEntry? { shared.file.entry(folder) }
}

extension Workspace {
    /// Storylines: the box chat id of the tab in front (a box window's), if it shows one.
    package var storyActiveBoxChat: String? { (activeTab.chat?.services as? BoxChatServices)?.chatId }
    /// Storylines: a new tab in front in this window, as its + makes one.
    package func storyNewTab() { newTab() }
}
