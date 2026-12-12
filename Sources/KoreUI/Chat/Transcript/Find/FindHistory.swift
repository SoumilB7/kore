import Foundation
import src

struct HistoryPlace: Sendable, Equatable {
    let before: String?
    let earlier: String?
    let gap: Int
    let turns: Int
}

struct HistoryHits: Sendable, Equatable {
    let place: HistoryPlace
    let count: Int
}

struct HistoryPageTexts: Sendable {
    let earlier: String?
    let turns: Int
    let texts: [(entry: UUID, texts: [FindText])]

    var size: Int { texts.reduce(0) { $0 + $1.texts.reduce(0) { $0 + $1.text.utf16.count } } }

    @MainActor static func sources(_ events: [ChatEvent]) -> (sources: [FindSource], turns: Int) {
        let log = TranscriptLog()
        events.forEach(log.apply)
        for i in log.entries.indices where log.entries[i].startedAt == nil && (log.entries[i].kind == .thinking || log.entries[i].kind == .answer) {
            log.entries[i].done = true
        }
        return (TranscriptStore.findSources(log.entries[...]), log.entries.count(where: TranscriptStore.startsTurn))
    }

    static func read(_ sources: [FindSource], earlier: String?, turns: Int) -> HistoryPageTexts {
        HistoryPageTexts(earlier: earlier, turns: turns, texts: sources.map { ($0.entry, FindIndex.texts($0)) })
    }
}

@MainActor
final class FindHistory {
    static let pageTurns = 10
    static let keptLimit = 8_000_000

    private var kept: [String: HistoryPageTexts] = [:]
    private var keptSize = 0
    private var base: String?

    func search(
        base: String, read: @escaping (String?, Int) async -> HistoryPage?, expression: NSRegularExpression, cap: Int,
        found: @escaping @MainActor (_ pages: [HistoryHits], _ capped: Bool, _ done: Bool) -> Void
    ) async {
        if base != self.base {
            if let first = kept.removeValue(forKey: "") { keptSize -= first.size }
            self.base = base
        }
        var cursor: String?
        var gap = 0
        var pages: [HistoryHits] = []
        var total = 0
        while !Task.isCancelled {
            let key = cursor ?? ""
            let page: HistoryPageTexts
            if let known = kept[key] {
                page = known
            } else {
                guard let read = await read(cursor, Self.pageTurns), !Task.isCancelled else { break }
                let (sources, turns) = HistoryPageTexts.sources(read.events)
                let earlier = read.earlier
                page = await Task.detached(priority: .userInitiated) { HistoryPageTexts.read(sources, earlier: earlier, turns: turns) }.value
                if Task.isCancelled { break }
                let size = page.size
                if keptSize + size <= Self.keptLimit {
                    kept[key] = page
                    keptSize += size
                }
            }
            let left = cap - total
            let count = await Task.detached(priority: .userInitiated) { FindIndex.search(page.texts, expression, cap: left).hits.count }.value
            if Task.isCancelled { break }
            if count > 0 {
                pages.insert(HistoryHits(place: HistoryPlace(before: cursor, earlier: page.earlier, gap: gap, turns: page.turns), count: count), at: 0)
                total += count
            }
            let capped = total >= cap
            guard !capped, let earlier = page.earlier, earlier != cursor else {
                found(pages, capped, true)
                return
            }
            found(pages, false, false)
            gap += page.turns
            cursor = earlier
        }
        if !Task.isCancelled { found(pages, total >= cap, true) }
    }

    func forget() {
        kept = [:]
        keptSize = 0
        base = nil
    }
}
