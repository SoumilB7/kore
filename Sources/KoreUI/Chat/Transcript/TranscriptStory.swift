import AppKit
import Foundation
import src

@MainActor
package struct StoryTranscript {
    package struct Entry: Sendable {
        package enum Kind: String, Sendable { case user, answer, thinking, plan, tool, agent, notice, peer, divider, mode, summary }
        package let id: UUID
        package let kind: Kind
        package let text: String
        package let turn: String?
        package let toolID: String?
        package let toolName: String?
        package let agentID: String?
        package let agentName: String?
        package let inTurn: Bool
    }

    let store: TranscriptStore

    package func rebuildScrollView() { store.storyRebuild?() }
    package func readerScrolled() {
        if let view = scrollView { ScrollShift.readerMoved(view) }
    }

    package var scrollView: NSScrollView? { store.storyScrollView?() }

    package var sentAt: Date? { store.sentAt }

    package var entries: [Entry] {
        store.entries.map { e in
            Entry(
                id: e.id, kind: Entry.Kind(rawValue: "\(e.kind)") ?? .notice, text: e.text, turn: e.turn,
                toolID: e.toolId, toolName: e.toolName, agentID: e.agent?.id, agentName: e.agent?.name, inTurn: e.inTurn)
        }
    }

    package var turns: [String] {
        var seen = Set<String>()
        return store.entries.compactMap { e in e.turn.flatMap { seen.insert($0).inserted ? $0 : nil } }
    }

    package func isBuilt(_ entry: UUID) -> Bool { rowID(entry) != nil }

    @discardableResult
    package func show(_ entry: UUID) -> Bool {
        guard let index = store.entries.firstIndex(where: { $0.id == entry }) else { return false }
        var tries = 0
        while rowID(entry) == nil, store.hiddenTurns > 0, tries < 1000 {
            store.loadEarlier()
            tries += 1
        }
        if rowID(entry) == nil, let turn = store.entries[index].turn {
            store.toggle(turn: turn)
        }
        if let row = rowID(entry) { store.storyScroll?(row) }
        return true
    }

    package var railMarks: [String] {
        store.messageMarks.map {
            switch $0.place {
            case .built: "built"
            case .held: "held"
            case .earlier: "earlier"
            }
        }
    }

    package func railJump(_ index: Int) { store.storyRail?.jump(index) }
    package func railHover(_ index: Int?) { store.storyRail?.hover(index) }
    package var railCurrent: Int? { store.storyRail?.current() }
    package var railTicks: [(index: Int, y: CGFloat)] { store.storyRail?.ticks() ?? [] }
    package var railRoom: CGFloat { store.storyRail?.room() ?? 0 }
    package func railClick(atY y: CGFloat) { store.storyRail?.click(y) }
    package func railIndex(of entry: UUID) -> Int? {
        store.messageMarks.firstIndex { mark in
            switch mark.place {
            case .built(let section): section == "s-\(entry.uuidString)"
            case .held(let id): id == entry
            case .earlier: false
            }
        }
    }

    private func rowID(_ entry: UUID) -> String? {
        let id = entry.uuidString
        for section in store.sections {
            if section.id == id { return id }
            if let item = section.items.first(where: { $0.id == id || $0.id.hasPrefix(id) }) { return item.id }
        }
        return nil
    }
}

extension Chat {
    package var storyTranscript: StoryTranscript { StoryTranscript(store: transcript) }
}

extension StoryTranscript {
    package func textPoint(_ entry: UUID, _ path: [Int], offset: Int) -> CGPoint? {
        let selection = store.selection
        guard let slot = selection.slots[entry]?[path], let layout = selection.layout(entry, path), let p = layout.point(at: offset),
            let view = selection.responder
        else { return nil }
        return view.convert(CGPoint(x: slot.frame.minX + p.x + 1, y: slot.frame.minY + p.y), to: nil)
    }

    package var selectionResponder: NSView? { store.selection.responder }

    package func reportedPlaces(_ entry: UUID) -> String {
        let selection = store.selection
        let row = selection.rows[entry].map { "row \(Int($0.minY))–\(Int($0.maxY))" } ?? "no row"
        let texts = (selection.slots[entry] ?? [:]).sorted { $0.key.lexicographicallyPrecedes($1.key) }.map { "\($0.key)@\(Int($0.value.frame.minY))" }
        return "\(row), texts \(texts.joined(separator: " "))"
    }

    package func slotsDescription(near point: CGPoint) -> String {
        let selection = store.selection
        guard let view = selection.responder else { return "no responder" }
        let p = view.convert(point, from: nil)
        let frames = selection.slots.values.flatMap(\.values).map(\.frame)
        let ys = frames.map { "\(Int($0.minY))–\(Int($0.maxY))" }.prefix(8)  // not a short id
        return "point \(Int(p.x)),\(Int(p.y)) in \(frames.count) texts, e.g. \(ys.joined(separator: " "))"
    }

    package func textAt(_ point: CGPoint) -> (entry: UUID, path: [Int], offset: Int)? {
        let selection = store.selection
        guard let view = selection.responder else { return nil }
        let p = view.convert(point, from: nil)
        var best: (entry: UUID, path: [Int], frame: CGRect)?
        for (entry, texts) in selection.slots where selection.onScreen(entry) {
            for (path, slot) in texts where slot.frame.minY <= p.y && p.y <= slot.frame.maxY {
                let d = max(0, slot.frame.minX - p.x, p.x - slot.frame.maxX)
                if best == nil || d < max(0, best!.frame.minX - p.x, p.x - best!.frame.maxX) { best = (entry, path, slot.frame) }
            }
        }
        guard let best, let layout = selection.layout(best.entry, best.path) else { return nil }
        let x = min(max(p.x, best.frame.minX), best.frame.maxX)
        return (best.entry, best.path, layout.offset(at: CGPoint(x: x - best.frame.minX, y: p.y - best.frame.minY)))
    }

    package func selectableTexts(_ entry: UUID) -> [[Int]] {
        (store.selection.slots[entry] ?? [:]).keys.sorted { $0.lexicographicallyPrecedes($1) }
    }

    var selectionDescription: String {
        guard let (a, b) = store.selection.range else { return "none" }
        return "\(a) – \(b)"
    }

    package var hasSelection: Bool { store.selection.hasSelection }
    package func selectAll() { store.selection.selectAll() }
    package func scrollContent(by dy: CGFloat) {
        guard let scroll = store.selection.responder?.enclosingScrollView, let document = scroll.documentView else { return }
        let clip = scroll.contentView
        let flipped = document.isFlipped
        let maxY = max(0, document.bounds.height - clip.bounds.height)
        let y = min(max(clip.bounds.origin.y + (flipped ? dy : -dy), 0), maxY)
        clip.scroll(to: CGPoint(x: clip.bounds.origin.x, y: y))
        scroll.reflectScrolledClipView(clip)
    }

    package func replay(_ turns: [(message: String, answer: String)]) {
        var events: [ChatEvent] = []
        for (i, turn) in turns.enumerated() {
            events.append(.userMessage(text: turn.message, attachments: [], id: "story-message-\(i)"))
            events.append(.turnStarted("story-turn-\(i)", origin: .user, at: Date()))
            events.append(.text("story-block-\(i)", .answer, turn.answer))
            events.append(.turnFinished("story-turn-\(i)", .completed, duration: nil))
        }
        store.replay(events)
    }
    package var selectionAnchorY: CGFloat? { store.selection.responder.map { $0.convert(CGPoint.zero, to: nil).y } }
    package var selectionMarkdown: String { store.selection.markdown() }
    package var agentName: String { store.agentName }
    package func highlightRects(_ entry: UUID) -> Int { store.selection.rects(entry).count }
    package func strayHighlights(_ entry: UUID) -> [CGRect] {
        let selection = store.selection
        guard let row = selection.rows[entry], let texts = selection.slots[entry] else { return [] }
        let frames = texts.compactMap { path, slot in
            selection.selected(entry, path) == nil ? nil : slot.frame.offsetBy(dx: -row.minX, dy: -row.minY).insetBy(dx: -1, dy: -1)
        }
        return selection.rects(entry).filter { rect in !frames.contains { $0.contains(rect) } }
    }

    package func highlightDescription(_ entry: UUID) -> String {
        let selection = store.selection
        guard let row = selection.rows[entry] else { return "row not built" }
        let rects = selection.rects(entry).map { "\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))×\(Int($0.height))" }
        let texts = (selection.slots[entry] ?? [:]).sorted { $0.key.lexicographicallyPrecedes($1.key) }.map { path, slot in
            let f = slot.frame.offsetBy(dx: -row.minX, dy: -row.minY)
            return "\(path) \(Int(f.minX)),\(Int(f.minY)) \(Int(f.width))×\(Int(f.height)) sel \(selection.selected(entry, path).map { "\($0.lowerBound)..<\($0.upperBound == .max ? "max" : "\($0.upperBound)")" } ?? "-")"
        }
        return "rects [\(rects.joined(separator: "; "))] texts [\(texts.joined(separator: "; "))]"
    }

    package var selectionWork: (hitTests: Int, laidOut: Int) { (store.selection.hitTests, store.selection.laidOut) }
    var selectionActive: Bool { store.selection.active }
    package var selectionFocused: Bool { store.selection.responder.map { $0.window?.firstResponder === $0 } ?? false }

    package static var copied: String? { TranscriptSelection.pasteboard.string(forType: .string) }
    package static func clearCopied() { TranscriptSelection.pasteboard.clearContents() }
    package static var openedLinks: [URL] { TranscriptSelection.opened }
    package static var linksOpenedInKore: [URL] { TranscriptSelection.openedInKore }
}

extension StoryTranscript {
    package var rowLines: [String] {
        store.sections.flatMap(\.items).map { item in
            switch item.row {
            case .entry(let e): "\(e.kind)|\(e.text)"
            case .message(let e, let open, let expanded): "message|\(e.text)|\(open)|\(expanded)"
            case .tool(let e, let open): "tool|\(e.toolName ?? "")|\(e.text)|\(e.result ?? "")|\(e.done)|\(e.isError)|\(open)"
            case .thinking(let e, let open): "thinking|\(e.text)|\(open)"
            case .file(let e, let open, _): "file|\(e.changes.map(\.path))|\(e.done)|\(open)"
            case .agent(let e, _, let open): "agent|\(e.agent?.id ?? "")|\(e.agent?.name ?? "")|\(e.agent?.index ?? -1)|\(e.agent.map { "\($0.status)" } ?? "")|\(e.agent?.result ?? "")|\(open)"
            case .fold(let f): "fold|\(f.label)|\(f.denied)|\(f.open)|\(f.count ?? "")|\(f.failed)"
            case .rule: "rule"
            case .outcome(_, let text, _, _, _, let refusal): "outcome|\(text)" + (refusal == nil ? "" : "|refused")
            case .signIn(_, let said): "signIn|\(said)"
            case .slept(_, let said): "slept|\(said)"
            case .changes(_, let files, let added, let removed): "changes|\(files)|\(added)|\(removed)"
            case .explored(let calls, let open): "explored|\(calls.count)|\(open)"
            case .summary(let e, let expanded): "summary|\(e.text)|\(expanded)"
            case .queued(let e): "queued|\(e.text)"
            case .spinner(_, _, _, let word, _): "spinner|\(word ?? "")"
            }
        }
    }

    package var sectionHeaders: [String] { store.sections.compactMap { $0.header?.text } }

    package var earlierAvailable: Bool { store.earlierAvailable }
    package var readerAtEnd: Bool { store.readerAtEnd?() ?? false }
    package var endWhy: String { "\(store.storyEndWhy?() ?? "-"); on screen \(store.isOnScreen) (views \(store.viewsOnScreen), covered \(store.covered), hidden \(store.hidden)), unloads \(store.unloads)" }
    package var showing: Bool { !store.hidden }
    package var drawPending: Bool { store.drawScheduled }
    package var drawnLayers: Int? { scrollView.flatMap(ScrollShift.drawn) }
    package func showAll() { store.showAll() }
    package var mapAgents: [String] {
        let tree = store.agentTree()
        return (tree.running + tree.done + tree.stopped).map(\.info.id).sorted()
    }
    package func agentRows(_ id: String) -> Int { store.agentItems(id).count }
    package var changesShown: [Int] {
        store.sections.flatMap(\.items).compactMap { item in
            if case .changes(let turn, _, _, _) = item.row { store.changes(ofTurn: turn).count } else { nil }
        }
    }
    package func offersRollBack(_ text: String) -> Bool {
        store.sections.flatMap(\.items).contains { item in
            if case .message(let e, _, _) = item.row, e.text == text { item.actions?.canRollBack == true } else { false }
        }
    }
    package func toggleTurn(of text: String) {
        guard let at = store.entries.firstIndex(where: { $0.kind == .user && $0.text == text }),
            let turn = store.entries[at...].lazy.compactMap(\.turn).first
        else { return }
        store.toggle(turn: turn)
    }
}

extension Chat {
    package func storyUnload() { unloadOld() }
    package func storyOpenAgent(_ id: String) { loadAgentIfNeeded(id) }
}

extension StoryTranscript {
    package var findOpen: Bool { store.find.isOpen }
    package var findQuery: String { store.find.query }
    package var findCount: String { store.find.countLabel }
    package var findToggles: (matchCase: Bool, wholeWord: Bool, regex: Bool) { (store.find.caseSensitive, store.find.wholeWord, store.find.regex) }
    package var findFieldFocused: Bool { store.find.fieldFocused }
    package var findSearching: Bool { store.find.searching }
    package var findInvalid: String? { store.find.invalid?.message }
    var findCurrentEntry: UUID? { store.find.currentHit?.entry }
    package var findCurrentShown: Bool {
        guard let hit = store.find.currentHit, let visible = store.findVisible() else { return false }
        if let place = store.selection.findPlace(hit.entry, hit.path, hit.range) { return !place.hidden && visible.contains(place.rect) }
        guard let opened = OpenedTexts.view(hit.entry, hit.path), let responder = store.selection.responder, opened.window != nil else { return false }
        return visible.intersects(responder.convert(opened.bounds, from: opened))
    }
    func findFills(_ entry: UUID) -> (all: Int, current: Int) {
        let marks = store.find.marks(entry)
        let rects = store.selection.findRects(entry, marks.ranges, current: marks.current)
        return (rects.all.count, rects.current.count)
    }
    func findEntry(containing text: String) -> UUID? { store.entries.first { $0.text.contains(text) }?.id }
    package var findStartDescription: String {
        let start = store.findStart().map { "\(store.index(of: $0.entry) ?? -1)\($0.path)@\($0.offset)" } ?? "none"
        let visible = store.findVisible().map { "\(Int($0.minY))..\(Int($0.maxY))" } ?? "none"
        let rows = store.selection.rowFrames.compactMap { id, frame in store.index(of: id).map { "\($0):\(Int(frame.minY))..\(Int(frame.maxY))" } }.sorted()
        return "start \(start), visible \(visible), rows \(rows.joined(separator: " "))"
    }
    package var findCurrentIndex: Int? { store.find.currentHit.flatMap { store.index(of: $0.entry) } }
    package var findFollowsEnd: Bool { store.readerAtEnd?() ?? false }
    package var followingEnd: Bool { store.storyEndWhy?().hasPrefix("following true") ?? false }
    package var findHistorySearching: Bool { store.find.historySearching }
    package var findHasSection: Bool { store.findSection != nil }
    package var findGapTurns: Int { store.findSection?.turns ?? 0 }
    package var findDebug: String {
        let find = store.find
        let held = find.hits.map { hit in "\(store.index(of: hit.entry) ?? -1)" }.joined(separator: ",")
        let open = store.entries.filter { $0.kind == .answer && !$0.done && $0.text.localizedCaseInsensitiveContains(find.query) }.count
        return "held [\(held)] of \(find.matches.count), current \(find.current.map(String.init) ?? "nil"), open answers with it \(open)"
    }
    package var findGapText: String? { store.findGapIndex.map { store.entries[$0].text } }
    package var userTurns: Int { store.userTurns }
    package static func flushScrollLog() { ScrollLog.flushNow() }
}
