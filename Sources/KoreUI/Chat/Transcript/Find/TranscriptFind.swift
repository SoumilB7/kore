import AppKit
import Observation
import src
import SwiftUI

struct FindText: Sendable, Equatable {
    let path: [Int]
    let text: String
}

struct FindHit: Sendable, Hashable {
    let entry: UUID
    let path: [Int]
    let range: Range<Int>
}

struct FindSource: Sendable {
    enum Kind: Sendable {
        case plain(String)
        case answer(String, done: Bool)
        case tool(header: String?, parts: [String])
        case texts([FindText])
    }

    let entry: UUID
    let kind: Kind
    let signature: Int
}

struct FindQuery: Sendable, Equatable {
    var text = ""
    var caseSensitive = false
    var wholeWord = false
    var regex = false

    func expression() -> Result<NSRegularExpression, FindError>? {
        guard !text.isEmpty else { return nil }
        var pattern = regex ? text : NSRegularExpression.escapedPattern(for: text)
        if wholeWord { pattern = "\\b(?:" + pattern + ")\\b" }
        do {
            return .success(try NSRegularExpression(pattern: pattern, options: caseSensitive ? [] : [.caseInsensitive]))
        } catch {
            return .failure(FindError())
        }
    }
}

struct FindError: Error, Equatable {
    var message = "Invalid regular expression"
}

enum FindIndex {
    static func texts(_ source: FindSource) -> [FindText] {
        switch source.kind {
        case .plain(let text):
            return [FindText(path: [0], text: text)]
        case .texts(let texts):
            return texts
        case .tool(let header, let parts):
            return (header.map { [FindText(path: [-1], text: $0)] } ?? []) + parts.enumerated().map { FindText(path: [$0.offset], text: $0.element) }
        case .answer(let text, let done):
            var blocks = MarkdownParser.parse(done ? Substring(text) : MarkdownParser.settled(text), base: 0, zoom: 1)
            if !done, blocks.last?.isOpen == true { blocks.removeLast() }
            var out: [FindText] = []
            walk(blocks, [], &out)
            return out
        }
    }

    private static func walk(_ blocks: [MarkdownBlock], _ prefix: [Int], _ out: inout [FindText]) {
        for (i, block) in blocks.enumerated() {
            let path = prefix + [i]
            switch block.kind {
            case .heading(_, let text), .paragraph(let text): out.append(FindText(path: path, text: String(text.characters)))
            case .code(_, let text): out.append(FindText(path: path, text: text))
            case .rule: break
            case .quote(let inner): walk(inner, path, &out)
            case .list(let list):
                for (n, item) in list.items.enumerated() { walk(item.blocks, path + [n], &out) }
            case .table(let table):
                for (c, cell) in table.header.enumerated() { out.append(FindText(path: path + [0, c], text: String(cell.characters))) }
                for (r, row) in table.rows.enumerated() {
                    for (c, cell) in row.enumerated() { out.append(FindText(path: path + [r + 1, c], text: String(cell.characters))) }
                }
            }
        }
    }

    static func search(_ texts: [(entry: UUID, texts: [FindText])], _ expression: NSRegularExpression, cap: Int) -> (hits: [FindHit], capped: Bool) {
        var hits: [FindHit] = []
        for (entry, list) in texts {
            for text in list {
                let string = text.text as NSString
                var stop = false
                expression.enumerateMatches(in: text.text, range: NSRange(location: 0, length: string.length)) { result, _, halt in
                    guard let range = result?.range, range.length > 0 else { return }
                    hits.append(FindHit(entry: entry, path: text.path, range: range.location..<(range.location + range.length)))
                    if hits.count >= cap {
                        stop = true
                        halt.pointee = true
                    }
                }
                if stop { return (hits, true) }
                if Task.isCancelled { return (hits, false) }
            }
        }
        return (hits, false)
    }
}

@MainActor @Observable
final class FindRowMarks {
    var ranges: [[Int]: [Range<Int>]] = [:]
    var current: Current?
    var laidOut = 0

    struct Current: Equatable {
        let path: [Int]
        let range: Range<Int>
    }
}

enum FindMatch: Equatable {
    case loaded(Int)
    case unloaded(page: Int, ordinal: Int)
}

@MainActor @Observable
final class TranscriptFind {
    var isOpen = false
    var query = "" {
        didSet { if query != oldValue { searchSoon(reveal: true) } }
    }
    var caseSensitive = false {
        didSet { if caseSensitive != oldValue { searchSoon(reveal: true) } }
    }
    var wholeWord = false {
        didSet { if wholeWord != oldValue { searchSoon(reveal: true) } }
    }
    var regex = false {
        didSet { if regex != oldValue { searchSoon(reveal: true) } }
    }
    private(set) var hits: [FindHit] = []
    private(set) var historyPages: [HistoryHits] = []
    private(set) var matches: [FindMatch] = []
    private(set) var current: Int?
    private(set) var historySearching = false
    private(set) var invalid: FindError?
    private(set) var capped = false
    private(set) var focusRequest = 0
    @ObservationIgnored var fieldFocused = false
    @ObservationIgnored var onClose: (() -> Void)?

    @ObservationIgnored weak var store: TranscriptStore?
    @ObservationIgnored private var cache: [UUID: (signature: Int, texts: [FindText])] = [:]
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var marks: [UUID: FindRowMarks] = [:]
    @ObservationIgnored private var marked: Set<UUID> = []
    @ObservationIgnored private var changeQueued = false
    @ObservationIgnored private var searchFrom: TextPoint?
    @ObservationIgnored private(set) var searches = 0
    @ObservationIgnored private(set) var searching = false

    @ObservationIgnored private let history = FindHistory()
    @ObservationIgnored private var historyTask: Task<Void, Never>?
    @ObservationIgnored private var historyRun = 0
    @ObservationIgnored private var historyKey: String?
    @ObservationIgnored private var historyBase: String?
    @ObservationIgnored private var historyCapped = false
    @ObservationIgnored private var going: Held?
    @ObservationIgnored private var goingTo = 0
    @ObservationIgnored private var revealLanded = false

    enum Held: Equatable {
        case hit(FindHit)
        case page(before: String?, ordinal: Int)
        case landed(Set<UUID>, ordinal: Int)
    }

    static let cap = FindModel.cap
    static var settle: Duration = .milliseconds(250)

    init(store: TranscriptStore?) { self.store = store }

    var countLabel: String {
        if query.isEmpty { return "" }
        if invalid != nil || matches.isEmpty { return "No results" }
        let total = capped || historyCapped || matches.count >= Self.cap ? "\(Self.cap)+" : "\(matches.count)"
        return "\(current.map { "\($0 + 1)" } ?? "?") of \(total)"
    }

    var currentHit: FindHit? {
        guard let current, current < matches.count, case .loaded(let i) = matches[current] else { return nil }
        return hits[i]
    }

    func open(selected: String? = nil) {
        if let selected, !selected.isEmpty, !selected.contains("\n") { query = selected }
        let opening = !isOpen
        searchFrom = store?.findStart()
        isOpen = true
        focusRequest += 1
        if opening {
            Self.openFinds.add(self)
            searchSoon(reveal: true)
        }
    }

    func close() {
        guard isOpen else { return }
        isOpen = false
        fieldFocused = false
        task?.cancel()
        generation += 1
        searching = false
        Self.openFinds.remove(self)
        apply([], current: nil)
        hits = []
        matches = []
        current = nil
        stopHistory()
        historyPages = []
        historyKey = nil
        history.forget()
        going = nil
        goingTo += 1
        onClose?()
    }

    func next() { step(1) }
    func previous() { step(-1) }

    private func step(_ delta: Int) {
        if !isOpen {
            open()
            return
        }
        guard !matches.isEmpty else { return }
        let count = matches.count
        let next: Int
        if let current {
            next = (current + delta + count) % count
        } else if let from = searchFrom {
            next = delta > 0
                ? matches.indices.first { !precedes(position(matches[$0]), from) } ?? 0
                : matches.indices.last { precedes(position(matches[$0]), from) } ?? count - 1
        } else {
            next = delta > 0 ? 0 : count - 1
        }
        go(next)
    }

    private func go(_ index: Int) {
        current = index
        goingTo += 1
        going = nil
        switch matches[index] {
        case .loaded:
            searchFrom = currentHit.map { TextPoint(entry: $0.entry, path: $0.path, offset: $0.range.lowerBound) }
            paint()
            reveal()
        case .unloaded(let page, let ordinal):
            paint()
            let place = historyPages[page].place
            going = .page(before: place.before, ordinal: ordinal)
            let run = goingTo
            Task { @MainActor [weak self] in
                guard let store = self?.store, let landed = await store.loadFindPage(place) else { return }
                guard let self, run == goingTo, isOpen else { return }
                going = .landed(landed, ordinal: ordinal)
                revealLanded = true
                searchSoon(reveal: false)
            }
        }
    }

    private func position(_ match: FindMatch) -> (index: Int, path: [Int], offset: Int) {
        switch match {
        case .loaded(let i):
            let hit = hits[i]
            return (store?.index(of: hit.entry) ?? 0, hit.path, hit.range.lowerBound)
        case .unloaded(let page, _):
            guard let store, let section = store.findSection, let gap = store.findGapIndex, historyPages[page].place.gap < section.turns else {
                return (-1, [], 0)
            }
            return (gap, [], 0)
        }
    }

    private func precedes(_ a: (index: Int, path: [Int], offset: Int), _ point: TextPoint) -> Bool {
        let at = store?.index(of: point.entry) ?? 0
        if a.index != at { return a.index < at }
        if a.path != point.path { return a.path.lexicographicallyPrecedes(point.path) }
        return a.offset < point.offset
    }

    func contentChanged() {
        guard isOpen, !query.isEmpty, !changeQueued else { return }
        changeQueued = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.settle)
            guard let self else { return }
            changeQueued = false
            searchSoon(reveal: false)
        }
    }

    func searchSoon(reveal: Bool) {
        guard isOpen, let store else { return }
        generation += 1
        let run = generation
        task?.cancel()
        let options = FindQuery(text: query, caseSensitive: caseSensitive, wholeWord: wholeWord, regex: regex)
        switch options.expression() {
        case nil:
            invalid = nil
            searchHistory(nil, store)
            take([], capped: false, keep: nil, reveal: false)
            return
        case .failure(let error)?:
            invalid = error
            searchHistory(nil, store)
            take([], capped: false, keep: nil, reveal: false)
            return
        case .success(let expression)?:
            invalid = nil
            searchHistory((options, expression), store)
        }
        let sources = store.findSources()
        let known = cache
        let start = reveal ? searchFrom : nil
        searches += 1
        searching = true
        let cap = Self.cap
        task = Task.detached(priority: .userInitiated) { [weak self] in
            var read: [UUID: (signature: Int, texts: [FindText])] = [:]
            var texts: [(entry: UUID, texts: [FindText])] = []
            texts.reserveCapacity(sources.count)
            for source in sources {
                if Task.isCancelled { return }
                if let done = known[source.entry], done.signature == source.signature {
                    texts.append((source.entry, done.texts))
                } else {
                    let list = FindIndex.texts(source)
                    read[source.entry] = (source.signature, list)
                    texts.append((source.entry, list))
                }
            }
            guard case .success(let expression)? = options.expression() else { return }
            let (hits, capped) = FindIndex.search(texts, expression, cap: cap)
            if Task.isCancelled { return }
            let alive = Set(sources.map(\.entry))
            await MainActor.run { [weak self] in
                guard let self, run == generation, isOpen else { return }
                cache.merge(read) { $1 }
                if cache.count > alive.count { cache = cache.filter { alive.contains($0.key) } }
                take(hits, capped: capped, keep: reveal ? nil : held, start: start, reveal: reveal)
            }
        }
    }

    private var held: Held? {
        if let going { return going }
        guard let current, current < matches.count else { return nil }
        switch matches[current] {
        case .loaded(let i): return .hit(hits[i])
        case .unloaded(let page, let ordinal): return .page(before: historyPages[page].place.before, ordinal: ordinal)
        }
    }

    private func take(_ found: [FindHit], capped: Bool, keep: Held?, start: TextPoint? = nil, reveal: Bool) {
        searching = false
        hits = found
        self.capped = capped
        merge(keep: keep, start: start, reveal: reveal)
    }

    private func merge(keep: Held?, start: TextPoint?, reveal: Bool) {
        let section = store?.findSection
        let gapAt = store?.findGapIndex
        let stale = historyBase != store?.findHistoryBase
        var above: [FindMatch] = []
        var end: [FindMatch] = []
        for i in hits.indices {
            if let gapAt, let at = store?.index(of: hits[i].entry), at < gapAt { above.append(.loaded(i)) } else { end.append(.loaded(i)) }
        }
        var all: [FindMatch] = []
        var placed = section == nil
        for (p, page) in historyPages.enumerated() {
            if let section, let before = page.place.before, section.pages.contains(before) {
                if !stale, before == section.page { store?.findSectionGap(page.place.gap) }
                continue
            }
            if stale, page.place.before == nil { continue }
            if !placed, let section, page.place.gap < section.turns {
                all += above
                placed = true
            }
            all += (0..<page.count).map { FindMatch.unloaded(page: p, ordinal: $0) }
        }
        if !placed { all += above }
        all += end
        if all.count > Self.cap { all.removeLast(all.count - Self.cap) }
        matches = all
        current = resolve(keep, start: start)
        if case .landed? = keep, currentHit != nil { going = nil }
        paint()
        if reveal || (revealLanded && going == nil) {
            if currentHit != nil {
                revealLanded = false
                self.reveal()
            }
        }
    }

    private func resolve(_ keep: Held?, start: TextPoint?) -> Int? {
        guard !matches.isEmpty else { return nil }
        let loaded = matches.indices.filter { if case .loaded = matches[$0] { true } else { false } }
        switch keep {
        case .hit(let hit)?:
            if let at = loaded.first(where: { currentIs(hit, $0) }) { return at }
            guard let store, let from = store.index(of: hit.entry) else { return loaded.first }
            return loaded.first { position(matches[$0]).index >= from } ?? loaded.last
        case .page(let before, let ordinal)?:
            return matches.indices.first { index in
                guard case .unloaded(let page, let n) = matches[index] else { return false }
                return n == ordinal && historyPages[page].place.before == before
            }
        case .landed(let ids, let ordinal)?:
            let came = loaded.filter { index in
                guard case .loaded(let i) = matches[index] else { return false }
                return ids.contains(hits[i].entry)
            }
            return came.isEmpty ? current : came[min(ordinal, came.count - 1)]
        case nil:
            guard let start else { return loaded.first }
            return loaded.first { !precedes(position(matches[$0]), start) } ?? loaded.first
        }
    }

    private func currentIs(_ hit: FindHit, _ index: Int) -> Bool {
        guard case .loaded(let i) = matches[index] else { return false }
        return hits[i] == hit
    }

    private func searchHistory(_ query: (options: FindQuery, expression: NSRegularExpression)?, _ store: TranscriptStore) {
        let base = store.findHistoryBase
        guard let query, let base, let read = store.findHistory else {
            stopHistory()
            if !historyPages.isEmpty { historyPages = [] }
            historyKey = nil
            return
        }
        let options = query.options
        let key = "\(options.text)\u{0}\(options.caseSensitive)\(options.wholeWord)\(options.regex)"
        guard key != historyKey || base != historyBase else { return }
        let fresh = key != historyKey
        historyKey = key
        stopHistory()
        if fresh {
            historyPages = []
            historyCapped = false
            historyBase = base
        }
        historyRun += 1
        let run = historyRun
        historySearching = true
        let expression = query.expression
        historyTask = Task { @MainActor [weak self, history] in
            await history.search(base: base, read: read, expression: expression, cap: Self.cap) { [weak self] pages, capped, done in
                guard let self, run == historyRun else { return }
                guard fresh || done else { return }
                let keep = held
                historyPages = pages
                historyBase = base
                historyCapped = capped
                if done { historySearching = false }
                merge(keep: keep, start: nil, reveal: false)
            }
        }
    }

    private func stopHistory() {
        historyTask?.cancel()
        historyTask = nil
        historyRun += 1
        historySearching = false
    }


    func marks(_ entry: UUID) -> FindRowMarks {
        if let known = marks[entry] { return known }
        let made = FindRowMarks()
        marks[entry] = made
        return made
    }

    func laidOut(_ entry: UUID) {
        guard marked.contains(entry), let row = marks[entry] else { return }
        row.laidOut &+= 1
    }

    private func paint() { apply(hits, current: currentHit) }

    private func apply(_ found: [FindHit], current: FindHit?) {
        var byEntry: [UUID: [[Int]: [Range<Int>]]] = [:]
        for hit in found.prefix(FindModel.highlightCap) { byEntry[hit.entry, default: [:]][hit.path, default: []].append(hit.range) }
        if let current { byEntry[current.entry, default: [:]][current.path, default: []].append(current.range) }
        for entry in marked.union(byEntry.keys) {
            let row = marks(entry)
            let ranges = byEntry[entry] ?? [:]
            if row.ranges != ranges { row.ranges = ranges }
            let now = current?.entry == entry ? current.map { FindRowMarks.Current(path: $0.path, range: $0.range) } : nil
            if row.current != now { row.current = now }
        }
        marked = Set(byEntry.keys)
        for view in OpenedTexts.all { paint(view) }
    }

    func paint(_ view: OpenedMessageView) {
        guard let (entry, path) = OpenedTexts.place(view.key), let layout = view.textView.layoutManager else { return }
        let length = view.textView.string.utf16.count
        layout.removeTemporaryAttribute(.backgroundColor, forCharacterRange: NSRange(location: 0, length: length))
        guard isOpen, let row = marks[entry], let ranges = row.ranges[path] else { return }
        for range in ranges where range.upperBound <= length {
            let isCurrent = row.current == FindRowMarks.Current(path: path, range: range)
            layout.addTemporaryAttribute(
                .backgroundColor, value: NSColor(isCurrent ? Theme.Editor.findCurrent : Theme.Editor.findMatch),
                forCharacterRange: NSRange(location: range.lowerBound, length: range.count))
        }
    }

    func reveal() {
        guard let hit = currentHit, let store else { return }
        store.revealForFind(hit.entry, path: hit.path)
        place(hit, tries: 0, inputs: store.findReaderInputs?())
    }

    private func place(_ hit: FindHit, tries: Int, inputs: Int?) {
        guard isOpen, currentHit == hit, let store, store.findReaderInputs?() == inputs else { return }
        switch store.placeFindMatch(hit) {
        case .shown:
            return
        case .moved:
            break
        case .missing:
            return
        }
        guard tries < 6 else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(tries < 2 ? 16 : 60))
            self?.place(hit, tries: tries + 1, inputs: inputs)
        }
    }

    static var barFrame = CGRect.zero

    static let openFinds = NSHashTable<TranscriptFind>.weakObjects()
}

@MainActor
enum OpenedTexts {
    private static let views = NSMapTable<NSString, OpenedMessageView>.strongToWeakObjects()

    static var all: [OpenedMessageView] { views.objectEnumerator()?.allObjects.compactMap { $0 as? OpenedMessageView } ?? [] }

    static func shown(_ view: OpenedMessageView) {
        guard !view.key.isEmpty else { return }
        views.setObject(view, forKey: view.key as NSString)
        for find in TranscriptFind.openFinds.allObjects { find.paint(view) }
    }

    static func gone(_ view: OpenedMessageView) {
        if views.object(forKey: view.key as NSString) === view { views.removeObject(forKey: view.key as NSString) }
    }

    static func view(_ entry: UUID, _ path: [Int]) -> OpenedMessageView? {
        all.first { view in place(view.key).map { $0.entry == entry && $0.path == path } ?? false }
    }

    static func place(_ key: String) -> (entry: UUID, path: [Int])? {
        if key.hasPrefix("tool-") {
            let rest = key.dropFirst(5)
            guard let slash = rest.lastIndex(of: "/"), let entry = UUID(uuidString: String(rest[..<slash])),
                let row = Int(rest[rest.index(after: slash)...])
            else { return nil }
            return (entry, [row])
        }
        guard key.hasSuffix("/all"), let entry = UUID(uuidString: String(key.dropLast(4))) else { return nil }
        return (entry, [0])
    }
}

enum FindKeyCode {
    static let escape: UInt16 = 53
}
