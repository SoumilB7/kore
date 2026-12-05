import Foundation
import src

/// Where a page of history not loaded is: read `before` its cursor (nil: right above what the
/// chat holds), the cursor above it, how many user turns lie between it and what's held (the gap
/// it would leave as the section), and its own.
struct HistoryPlace: Sendable, Equatable {
    let before: String?
    let earlier: String?
    let gap: Int
    let turns: Int
}

/// A page of history with matches: where it is and how many.
struct HistoryHits: Sendable, Equatable {
    let place: HistoryPlace
    let count: Int
}

/// What find reads of a page of history not loaded: its texts, as the rows would show them once
/// it loads (the same entries, `TranscriptStore.findSources`), so its count doesn't change then.
struct HistoryPageTexts: Sendable {
    let earlier: String?
    let turns: Int
    let texts: [(entry: UUID, texts: [FindText])]

    var size: Int { texts.reduce(0) { $0 + $1.texts.reduce(0) { $0 + $1.text.utf16.count } } }

    /// The page's entries as the store's would be (a log of its own, no view, the page's thinking
    /// and answers done as a loaded page's are), their sources, and its user turns. Main actor:
    /// the log is; the texts are worked out off it.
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

/// The search of what isn't loaded: the history read a page at a time back from what's held, off
/// the main actor (only a page's entries are put together on it), each page's texts searched and
/// let go, only their counts kept. Pages read once are kept for the next query while their texts
/// stay under `keptLimit` (an open bar typing on doesn't read the history again).
@MainActor
final class FindHistory {
    /// User turns a page holds: as the "Load earlier" page.
    static let pageTurns = 10
    /// UTF-16 units of page texts kept between queries (about 16 MB).
    static let keptLimit = 8_000_000

    /// Pages read, by the cursor they were read before ("" for the first, right above what's held).
    private var kept: [String: HistoryPageTexts] = [:]
    private var keptSize = 0
    /// What's held began here when the pages were read: the first page is read again past it.
    private var base: String?

    /// Pages back from what's held, newest first, each searched as it comes; `found` hears the
    /// pages with matches so far (oldest first) after each, and once more at the end (`done`).
    func search(
        base: String, read: @escaping (String?, Int) async -> HistoryPage?, expression: NSRegularExpression, cap: Int,
        found: @escaping @MainActor (_ pages: [HistoryHits], _ capped: Bool, _ done: Bool) -> Void
    ) async {
        if base != self.base {
            // The first page is another one now; the rest are the same pages.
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
        // Nothing more to read (no history, or it couldn't be read).
        if !Task.isCancelled { found(pages, total >= cap, true) }
    }

    /// The bar closed: what was read goes.
    func forget() {
        kept = [:]
        keptSize = 0
        base = nil
    }
}
