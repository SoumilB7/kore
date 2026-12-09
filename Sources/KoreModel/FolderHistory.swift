import Foundation
import KoreCore
import Observation
import src

/// A window's History: every chat the CLIs have for its folder, newest first, archived ones
/// flagged. The folder's chats live in the CLIs' own stores, so every app (Kore, the VS Code
/// extensions, the CLIs) sees the same list. A box window's list is the box's (`boxList`). No UI:
/// the Mac's `Workspace` holds one, and kore-host can hold the same.
@MainActor @Observable
package final class FolderHistory {
    /// The rows, newest first.
    package private(set) var chats: [SessionSummary] = []
    /// A first read is done.
    package private(set) var loaded = false
    private var refreshing: Task<Void, Never>?
    @ObservationIgnored private var readAgain = false

    /// The folder, and where it was before renames in this run (its chats stay under those).
    @ObservationIgnored private let place: @MainActor () -> (folder: URL, earlier: [URL])
    /// A box window's: the closed chats the box keeps for its folder.
    @ObservationIgnored private let boxList: (@MainActor () async -> [SessionSummary])?
    /// Storylines: a CLI's list in a folder as scripted (`own: false`, none of its own), and the
    /// CLI's archive in its place. Read as each is used.
    @ObservationIgnored private let scripted: @MainActor () -> ((_ provider: String, _ folder: URL) -> (own: Bool, extra: [SessionSummary]))?
    @ObservationIgnored private let archiveSeam: @MainActor () -> ((_ provider: String, _ id: String, _ archived: Bool) -> Void)?
    /// The first read's lists are in (the CLIs whose list was read), before it counts as loaded.
    @ObservationIgnored package var firstLists: (@MainActor (_ listed: Set<String>) -> Void)?
    /// Each read of this Mac's CLIs, once done, before it ends.
    @ObservationIgnored package var afterRead: (@MainActor () async -> Void)?

    package init(
        place: @escaping @MainActor () -> (folder: URL, earlier: [URL]),
        boxList: (@MainActor () async -> [SessionSummary])? = nil,
        scripted: @escaping @MainActor () -> ((_ provider: String, _ folder: URL) -> (own: Bool, extra: [SessionSummary]))? = { nil },
        archiveSeam: @escaping @MainActor () -> ((_ provider: String, _ id: String, _ archived: Bool) -> Void)? = { nil }
    ) {
        self.place = place
        self.boxList = boxList
        self.scripted = scripted
        self.archiveSeam = archiveSeam
    }

    /// A read is under way.
    package var reading: Bool { refreshing != nil }

    /// Re-reads both CLIs' chats for the folder. Asked while a read is under way, it reads once
    /// more after it: that read may have looked before a chat came.
    package func refresh() async {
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
        if let boxList {
            chats = await boxList()
            loaded = true
            return
        }
        let (folder, earlier) = place()
        // The folder's earlier paths too: a renamed folder's chats stay under its old path.
        var lists: [String: [SessionSummary]] = [:]
        let scripted = scripted()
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
        if !loaded { firstLists?(Set(lists.keys)) }
        loaded = true
        await afterRead?()
    }

    // MARK: - Changes the window makes

    /// Archived in its CLI, or back (a storyline host's archive in its place). Claude has no
    /// archive of its own, so Kore keeps a hidden list, as the Claude Code extension does.
    package func cliArchive(_ session: SessionSummary, _ on: Bool) async {
        let provider = Registry.provider(for: session.agent)
        if let seam = archiveSeam() { return seam(provider.id, session.id, on) }
        await provider.setArchived(session.id, on, place().folder)
    }

    /// Its row flagged archived, or not.
    package func setArchived(_ id: String, _ archived: Bool) {
        guard let index = chats.firstIndex(where: { $0.id == id }) else { return }
        chats[index].archived = archived
    }

    /// Its row under a new name, until the CLI's list is read again.
    package func retitle(_ id: String, to name: String) {
        guard let index = chats.firstIndex(where: { $0.id == id }) else { return }
        let old = chats[index]
        chats[index] = SessionSummary(id: old.id, agent: old.agent, title: name, updated: old.updated, archived: old.archived)
    }

    /// Its row gone (opened, a fork let go, deleted for good).
    package func remove(_ id: String) {
        chats.removeAll { $0.id == id }
    }

    /// A new row first (a fork its CLI doesn't list yet), unless it's there.
    package func addFirst(_ row: SessionSummary) {
        if !chats.contains(where: { $0.id == row.id }) { chats.insert(row, at: 0) }
    }

    /// The rows, an open chat's under the name its tab shows (`names`, by the id it's listed
    /// under): a rename in the tab shows there at once, before the list is read again.
    package static func titled(_ rows: [SessionSummary], names: [String: String]) -> [SessionSummary] {
        guard !names.isEmpty else { return rows }
        return rows.map { row in
            guard let name = names[row.id], name != row.title else { return row }
            return SessionSummary(id: row.id, agent: row.agent, title: name, updated: row.updated, archived: row.archived, file: row.file)
        }
    }
}
