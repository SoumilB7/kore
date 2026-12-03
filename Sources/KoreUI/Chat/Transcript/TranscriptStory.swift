import AppKit
import Foundation
import src

/// A chat's transcript as a storyline reads it (phase 12, §3): its entries in order, in the
/// user's terms, and a way to bring one into view from the model side. Only the storyline host
/// uses it; the timeline hands over its scroll only when `StoryHost.installed`.
@MainActor
package struct StoryTranscript {
    package struct Entry: Sendable {
        package enum Kind: String, Sendable { case user, answer, thinking, plan, tool, agent, notice, peer, divider, mode, summary }
        package let id: UUID
        package let kind: Kind
        package let text: String
        /// The CLI's turn id, for entries a turn produced.
        package let turn: String?
        package let toolID: String?
        package let toolName: String?
        package let agentID: String?
        package let agentName: String?
        /// A message sent while a turn ran, so it belongs to that turn.
        package let inTurn: Bool
    }

    let store: TranscriptStore

    /// Builds the transcript's scroll view again, as for a blank one.
    package func rebuildScrollView() { store.storyRebuild?() }
    /// A move a storyline makes stands for the reader's own (`ScrollShift.readerInputs`): only
    /// those take up the end again, never one of Kore's.
    package func readerScrolled() {
        if let view = scrollView { ScrollShift.readerMoved(view) }
    }

    /// The scroll view the timeline knows it's in.
    package var scrollView: NSScrollView? { store.storyScrollView?() }

    /// When the last message went out.
    package var sentAt: Date? { store.sentAt }

    /// Every entry, including those above the built window.
    package var entries: [Entry] {
        store.entries.map { e in
            Entry(
                id: e.id, kind: Entry.Kind(rawValue: "\(e.kind)") ?? .notice, text: e.text, turn: e.turn,
                toolID: e.toolId, toolName: e.toolName, agentID: e.agent?.id, agentName: e.agent?.name, inTurn: e.inTurn)
        }
    }

    /// Turn ids in the order the turns began.
    package var turns: [String] {
        var seen = Set<String>()
        return store.entries.compactMap { e in e.turn.flatMap { seen.insert($0).inserted ? $0 : nil } }
    }

    /// Whether the entry has a row built (inside the window, under an open fold).
    package func isBuilt(_ entry: UUID) -> Bool { rowID(entry) != nil }

    /// Brings an entry's row into the built transcript and scrolls to it: loads earlier turns
    /// until the window holds it, opens its turn's fold if it's folded away, then asks the
    /// timeline to show it. False when the transcript doesn't have it.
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

    /// The message scroller's marks, in the user's terms: "built", "held" or "earlier".
    package var railMarks: [String] {
        store.messageMarks.map {
            switch $0.place {
            case .built: "built"
            case .held: "held"
            case .earlier: "earlier"
            }
        }
    }

    /// A click on the scroller's mark, and the pointer over it.
    package func railJump(_ index: Int) { store.storyRail?.jump(index) }
    package func railHover(_ index: Int?) { store.storyRail?.hover(index) }
    /// The bright mark.
    package var railCurrent: Int? { store.storyRail?.current() }
    /// The drawn ticks: each one's mark, and how far down the rail it is.
    package var railTicks: [(index: Int, y: CGFloat)] { store.storyRail?.ticks() ?? [] }
    /// The height the rail may fill.
    package var railRoom: CGFloat { store.storyRail?.room() ?? 0 }
    /// A click this far down the rail.
    package func railClick(atY y: CGFloat) { store.storyRail?.click(y) }
    /// A user message's place among the marks, while it's in memory.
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

// The transcript's selection as a storyline aims at it and reads it.
extension StoryTranscript {
    /// Where the glyph at `offset` of an entry's text starts, a point in and halfway down its
    /// line, in its window's base coordinates; nil until the text's row is built.
    package func textPoint(_ entry: UUID, _ path: [Int], offset: Int) -> CGPoint? {
        let selection = store.selection
        guard let slot = selection.slots[entry]?[path], let layout = selection.layout(entry, path), let p = layout.point(at: offset),
            let view = selection.responder
        else { return nil }
        return view.convert(CGPoint(x: slot.frame.minX + p.x + 1, y: slot.frame.minY + p.y), to: nil)
    }

    /// The selection's view, which takes the presses on text: none, and no text can be selected.
    package var selectionResponder: NSView? { store.selection.responder }

    /// An entry's row and texts as reported (content space tops), for a check's failure.
    package func reportedPlaces(_ entry: UUID) -> String {
        let selection = store.selection
        let row = selection.rows[entry].map { "row \(Int($0.minY))–\(Int($0.maxY))" } ?? "no row"
        let texts = (selection.slots[entry] ?? [:]).sorted { $0.key.lexicographicallyPrecedes($1.key) }.map { "\($0.key)@\(Int($0.value.frame.minY))" }
        return "\(row), texts \(texts.joined(separator: " "))"
    }

    /// The texts reported and where (a check's failure says).
    package func slotsDescription(near point: CGPoint) -> String {
        let selection = store.selection
        guard let view = selection.responder else { return "no responder" }
        let p = view.convert(point, from: nil)
        let frames = selection.slots.values.flatMap(\.values).map(\.frame)
        let ys = frames.map { "\(Int($0.minY))–\(Int($0.maxY))" }.prefix(8)  // not a short id
        return "point \(Int(p.x)),\(Int(p.y)) in \(frames.count) texts, e.g. \(ys.joined(separator: " "))"
    }

    /// The text at a window point's height nearest it, and the place in it.
    package func textAt(_ point: CGPoint) -> (entry: UUID, path: [Int], offset: Int)? {
        let selection = store.selection
        guard let view = selection.responder else { return nil }
        let p = view.convert(point, from: nil)
        // The text whose lines take in the point's height (left or right of it), the nearest.
        var best: (entry: UUID, path: [Int], frame: CGRect)?
        for (entry, texts) in selection.slots {
            for (path, slot) in texts where slot.frame.minY <= p.y && p.y <= slot.frame.maxY {
                let d = max(0, slot.frame.minX - p.x, p.x - slot.frame.maxX)
                if best == nil || d < max(0, best!.frame.minX - p.x, p.x - best!.frame.maxX) { best = (entry, path, slot.frame) }
            }
        }
        guard let best, let layout = selection.layout(best.entry, best.path) else { return nil }
        let x = min(max(p.x, best.frame.minX), best.frame.maxX)
        return (best.entry, best.path, layout.offset(at: CGPoint(x: x - best.frame.minX, y: p.y - best.frame.minY)))
    }

    /// The paths of an entry's texts its built row reports.
    package func selectableTexts(_ entry: UUID) -> [[Int]] {
        (store.selection.slots[entry] ?? [:]).keys.sorted { $0.lexicographicallyPrecedes($1) }
    }

    /// The selection's ends, as "entry[path]@offset – …", or "none".
    package var selectionDescription: String {
        guard let (a, b) = store.selection.range else { return "none" }
        return "\(a) – \(b)"
    }

    package var hasSelection: Bool { store.selection.hasSelection }
    /// Everything the timeline shows selected, as ⌘A does.
    package func selectAll() { store.selection.selectAll() }
    /// Moves the transcript by `dy` points (positive: towards its end), as a scroll would.
    package func scrollContent(by dy: CGFloat) {
        guard let scroll = store.selection.responder?.enclosingScrollView, let document = scroll.documentView else { return }
        let clip = scroll.contentView
        let flipped = document.isFlipped
        let maxY = max(0, document.bounds.height - clip.bounds.height)
        let y = min(max(clip.bounds.origin.y + (flipped ? dy : -dy), 0), maxY)
        clip.scroll(to: CGPoint(x: clip.bounds.origin.x, y: y))
        scroll.reflectScrolledClipView(clip)
    }

    /// Loads past turns as a resumed session's history (it opens on its last turns, the earlier
    /// ones behind "Load earlier turns"): each a message and its answer.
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
    /// Where the rows' content sits in the window (it moves as the transcript scrolls).
    package var selectionAnchorY: CGFloat? { store.selection.responder.map { $0.convert(CGPoint.zero, to: nil).y } }
    package var selectionMarkdown: String { store.selection.markdown() }
    /// The tag a copy puts on the agent's messages.
    package var agentName: String { store.agentName }
    /// The rects a built row draws for the selection now.
    package func highlightRects(_ entry: UUID) -> Int { store.selection.rects(entry).count }
    /// What a built row draws for the selection outside every selected text's frame (a line
    /// the drawn text doesn't have).
    package func strayHighlights(_ entry: UUID) -> [CGRect] {
        let selection = store.selection
        guard let row = selection.rows[entry], let texts = selection.slots[entry] else { return [] }
        let frames = texts.compactMap { path, slot in
            selection.selected(entry, path) == nil ? nil : slot.frame.offsetBy(dx: -row.minX, dy: -row.minY).insetBy(dx: -1, dy: -1)
        }
        return selection.rects(entry).filter { rect in !frames.contains { $0.contains(rect) } }
    }

    /// The selection's rects in a built row and its texts' frames (row coordinates), for a failure.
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

    /// Hit-tests made and texts laid out again, so far.
    package var selectionWork: (hitTests: Int, laidOut: Int) { (store.selection.hitTests, store.selection.laidOut) }
    package var selectionActive: Bool { store.selection.active }
    /// The transcript's responder holds focus.
    package var selectionFocused: Bool { store.selection.responder.map { $0.window?.firstResponder === $0 } ?? false }

    /// What the selection's copies left on the storylines' pasteboard.
    package static var copied: String? { TranscriptSelection.pasteboard.string(forType: .string) }
    package static func clearCopied() { TranscriptSelection.pasteboard.clearContents() }
    package static var openedLinks: [URL] { TranscriptSelection.opened }
    package static var linksOpenedInKore: [URL] { TranscriptSelection.openedInKore }
}

// What's in memory of a transcript as a storyline checks it (`UnloadStorylines`).
extension StoryTranscript {
    /// The built rows in words, with nothing that differs between a row and the same row read
    /// back (its ids): equal lines are equal rows.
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

    /// The built sections' headers, top to bottom: each message as the transcript shows it.
    package var sectionHeaders: [String] { store.sections.compactMap { $0.header?.text } }

    package var earlierAvailable: Bool { store.earlierAvailable }
    package var readerAtEnd: Bool { store.readerAtEnd?() ?? false }
    package var endWhy: String { "\(store.storyEndWhy?() ?? "-"); on screen \(store.isOnScreen) (views \(store.viewsOnScreen), covered \(store.covered), hidden \(store.hidden)), unloads \(store.unloads)" }
    /// Its tab is the one shown, its window aside.
    package var showing: Bool { !store.hidden }
    /// The layers drawing in the visible part of the transcript: none is a blank view.
    package var drawnLayers: Int? { scrollView.flatMap(ScrollShift.drawn) }
    /// Builds every turn the store holds.
    package func showAll() { store.showAll() }
    /// The agents the map lists, by id.
    package var mapAgents: [String] {
        let tree = store.agentTree()
        return (tree.running + tree.done + tree.stopped).map(\.info.id).sorted()
    }
    /// An agent's own work, in rows.
    package func agentRows(_ id: String) -> Int { store.agentItems(id).count }
    /// Each changes row's files in the changes view.
    package var changesShown: [Int] {
        store.sections.flatMap(\.items).compactMap { item in
            if case .changes(let turn, _, _, _) = item.row { store.changes(ofTurn: turn).count } else { nil }
        }
    }
    /// Whether a message's row offers a rollback.
    package func offersRollBack(_ text: String) -> Bool {
        store.sections.flatMap(\.items).contains { item in
            if case .message(let e, _, _) = item.row, e.text == text { item.actions?.canRollBack == true } else { false }
        }
    }
    /// A message's row is built.
    package func toggleTurn(of text: String) {
        guard let at = store.entries.firstIndex(where: { $0.kind == .user && $0.text == text }),
            let turn = store.entries[at...].lazy.compactMap(\.turn).first
        else { return }
        store.toggle(turn: turn)
    }
}

extension Chat {
    /// What `unloadOld`'s moments call.
    package func storyUnload() { unloadOld() }
    /// As a card, the map or an agent tab opening does.
    package func storyOpenAgent(_ id: String) { loadAgentIfNeeded(id) }
}

// MARK: - Find (`TranscriptFind`)

extension StoryTranscript {
    /// ⌘F's bar: open, its query and count ("3 of 12"), its toggles, and whether its field has the keys.
    package var findOpen: Bool { store.find.isOpen }
    package var findQuery: String { store.find.query }
    package var findCount: String { store.find.countLabel }
    package var findToggles: (matchCase: Bool, wholeWord: Bool, regex: Bool) { (store.find.caseSensitive, store.find.wholeWord, store.find.regex) }
    package var findFieldFocused: Bool { store.find.fieldFocused }
    package var findSearching: Bool { store.find.searching }
    package var findInvalid: String? { store.find.invalid?.message }
    /// The current match's entry, and whether it's on screen: in a built row's text inside the
    /// visible part, or in an opened text view's visible part.
    package var findCurrentEntry: UUID? { store.find.currentHit?.entry }
    package var findCurrentShown: Bool {
        guard let hit = store.find.currentHit, let visible = store.findVisible() else { return false }
        if let place = store.selection.findPlace(hit.entry, hit.path, hit.range) { return !place.hidden && visible.contains(place.rect) }
        guard let opened = OpenedTexts.view(hit.entry, hit.path), let responder = store.selection.responder, opened.window != nil else { return false }
        return visible.intersects(responder.convert(opened.bounds, from: opened))
    }
    /// The fills a built row draws for find now: every match's and the current one's.
    package func findFills(_ entry: UUID) -> (all: Int, current: Int) {
        let marks = store.find.marks(entry)
        let rects = store.selection.findRects(entry, marks.ranges, current: marks.current)
        return (rects.all.count, rects.current.count)
    }
    /// The entry of a row by its kind and text, for a storyline's checks.
    package func findEntry(containing text: String) -> UUID? { store.entries.first { $0.text.contains(text) }?.id }
    /// Where a search starts now (the entry's place and offset) and the visible part, for a failure.
    package var findStartDescription: String {
        let start = store.findStart().map { "\(store.index(of: $0.entry) ?? -1)\($0.path)@\($0.offset)" } ?? "none"
        let visible = store.findVisible().map { "\(Int($0.minY))..\(Int($0.maxY))" } ?? "none"
        let rows = store.selection.rowFrames.compactMap { id, frame in store.index(of: id).map { "\($0):\(Int(frame.minY))..\(Int(frame.maxY))" } }.sorted()
        return "start \(start), visible \(visible), rows \(rows.joined(separator: " "))"
    }
    /// The current match's entry's place.
    package var findCurrentIndex: Int? { store.find.currentHit.flatMap { store.index(of: $0.entry) } }
    /// Whether the end is followed (find moves the reader off it, as any scroll of Kore's does).
    package var findFollowsEnd: Bool { store.readerAtEnd?() ?? false }
    /// The timeline follows the end itself (not only at it now).
    package var followingEnd: Bool { store.storyEndWhy?().hasPrefix("following true") ?? false }
    /// The search of what isn't loaded is on its way.
    package var findHistorySearching: Bool { store.find.historySearching }
    /// Find's section is in, and the turns not loaded between it and the end.
    package var findHasSection: Bool { store.findSection != nil }
    package var findGapTurns: Int { store.findSection?.turns ?? 0 }
    /// For a failure: the matches held and where each is, the current one's, and the answers
    /// with the query not done.
    package var findDebug: String {
        let find = store.find
        let held = find.hits.map { hit in "\(store.index(of: hit.entry) ?? -1)" }.joined(separator: ",")
        let open = store.entries.filter { $0.kind == .answer && !$0.done && $0.text.localizedCaseInsensitiveContains(find.query) }.count
        return "held [\(held)] of \(find.matches.count), current \(find.current.map(String.init) ?? "nil"), open answers with it \(open)"
    }
    package var findGapText: String? { store.findGapIndex.map { store.entries[$0].text } }
    /// The user messages the chat holds.
    package var userTurns: Int { store.userTurns }
    /// The scroll log written out now, for a storyline that reads it.
    package static func flushScrollLog() { ScrollLog.flushNow() }
}
