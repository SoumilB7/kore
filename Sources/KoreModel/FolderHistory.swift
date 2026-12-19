import Foundation
import KoreCore
import Observation
import src

@MainActor @Observable
package final class FolderHistory {
    package private(set) var chats: [SessionSummary] = []
    package private(set) var loaded = false
    private var refreshing: Task<Void, Never>?
    @ObservationIgnored private var readAgain = false

    @ObservationIgnored private let place: @MainActor () -> (folder: URL, earlier: [URL])
    @ObservationIgnored private let boxList: (@MainActor () async -> [SessionSummary])?
    @ObservationIgnored private let scripted: @MainActor () -> ((_ provider: String, _ folder: URL) -> (own: Bool, extra: [SessionSummary]))?
    @ObservationIgnored private let archiveSeam: @MainActor () -> ((_ provider: String, _ id: String, _ archived: Bool) -> Void)?
    @ObservationIgnored package var firstLists: (@MainActor (_ listed: Set<String>) -> Void)?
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

    package var reading: Bool { refreshing != nil }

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
        if let boxList {
            chats = await boxList()
            loaded = true
            return
        }
        let (folder, earlier) = place()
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
                    return (provider.id, own.map { list in
                        var seen = Set(list.map(\.id))
                        let all = list + older.filter { seen.insert($0.id).inserted }
                        return KoreForks.shared.merged(all + (stand?.extra ?? []), cli: provider.id, agent: provider.historyAgent, folder: folder)
                    })
                }
            }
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

    @discardableResult
    package func cliArchive(_ session: SessionSummary, _ on: Bool) async -> Bool {
        let provider = Registry.provider(for: session.agent)
        if let seam = archiveSeam() {
            seam(provider.id, session.id, on)
            return true
        }
        return await provider.setArchived(session.id, on, place().folder)
    }

    package func setArchived(_ id: String, _ archived: Bool) {
        guard let index = chats.firstIndex(where: { $0.id == id }) else { return }
        chats[index].archived = archived
    }

    package func retitle(_ id: String, to name: String) {
        guard let index = chats.firstIndex(where: { $0.id == id }) else { return }
        let old = chats[index]
        chats[index] = SessionSummary(id: old.id, agent: old.agent, title: name, updated: old.updated, archived: old.archived)
    }

    package func remove(_ id: String) {
        chats.removeAll { $0.id == id }
    }

    package func addFirst(_ row: SessionSummary) {
        if !chats.contains(where: { $0.id == row.id }) { chats.insert(row, at: 0) }
    }

    package static func titled(_ rows: [SessionSummary], names: [String: String]) -> [SessionSummary] {
        guard !names.isEmpty else { return rows }
        return rows.map { row in
            guard let name = names[row.id], name != row.title else { return row }
            return SessionSummary(id: row.id, agent: row.agent, title: name, updated: row.updated, archived: row.archived, file: row.file)
        }
    }
}
