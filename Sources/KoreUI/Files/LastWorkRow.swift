import AppKit
import HostClient
import KoreCore
import src

@MainActor
package final class LastWork {
    static let shared = LastWork()

    let file: LastWorkFile
    private var edits: [ObjectIdentifier: EditPaths] = [:]
    private var titles: [String: (title: String, at: Date)] = [:]
    private var reading: Set<String> = []
    private var boxSeen: [String: (seen: LastWorkSeen?, at: Date)] = [:]
    private var asking: Set<String> = []
    private var menuFor: String?
    static let source = "explorer"

    init(file: LastWorkFile = LastWorkFile(url: KoreFolders.support.appendingPathComponent("last-work.json"), home: NSHomeDirectory())) {
        self.file = file
        file.loadLater()
    }

    func tap(_ chat: Chat, _ event: ChatEvent) {
        guard EditPaths.matters(event), !(chat.services is BoxChatServices) else { return }
        let key = ObjectIdentifier(chat)
        var watch = edits[key] ?? EditPaths()
        let files = watch.edited(event)
        edits[key] = watch
        guard !files.isEmpty, let id = chat.listedId else { return }
        file.note(files, chat: id, cli: chat.provider.id, folder: chat.folder.path)
    }

    func forget(cli: String, chat: String) { file.forget(chat: chat, cli: cli) }

    func macRow(_ folder: String, workspace: Workspace, rebuild: @escaping @MainActor () -> [OptionItem]) -> [OptionItem] {
        menuFor = folder
        guard let entry = file.entry(folder) else { return [] }
        let title = title(entry, folder: folder, rebuild: rebuild)
        return [OptionItem(Self.line(title, at: entry.at)) { Self.open(entry, title: title, from: workspace) }, .rule]
    }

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

    nonisolated static func line(_ title: String?, at: Int64, now: Date = Date()) -> String {
        let ago = LastWorkSeen.ago(at, now: now)
        guard let title, !title.isEmpty else { return "Last work · \(ago)" }
        return "Last work — \(title) · \(ago)"
    }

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

    static func tab(_ entry: LastWorkEntry) -> (tab: ChatTab, window: Workspace, chat: Chat?)? {
        for window in Workspace.openWindows() where window.box == nil {
            if let tab = window.openTab(for: entry.chat), tab.chat?.provider.id == entry.cli { return (tab, window, tab.chat) }
        }
        return nil
    }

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

    static func openOnBox(_ seen: LastWorkSeen, in workspace: Workspace) {
        let agent: SessionSummary.Agent = seen.cli == "codex" ? .codex : .claude
        workspace.open(SessionSummary(id: seen.chat, agent: agent, title: seen.title, updated: Date(timeIntervalSince1970: TimeInterval(seen.at))))
    }

    package static func storyEntry(_ folder: String) -> LastWorkEntry? { shared.file.entry(folder) }
}

extension Workspace {
    package var storyActiveBoxChat: String? { (activeTab.chat?.services as? BoxChatServices)?.chatId }
    package func storyNewTab() { newTab() }
}
