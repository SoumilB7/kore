import AppKit
import SwiftUI

struct TextPoint: Equatable, CustomStringConvertible {
    var entry: UUID
    var path: [Int]
    var offset: Int

    var description: String { "\(entry.uuidString.prefix(8))\(path)@\(offset)" }  // not a short id
}

@MainActor protocol SelectionSource: AnyObject {
    func index(of entry: UUID) -> Int?
    var selectionBounds: (first: UUID, last: UUID)? { get }
    func selectionMarkdown(from start: TextPoint, to end: TextPoint) -> String
    func selectionHTML(from start: TextPoint, to end: TextPoint) -> String?
}

struct SelectionSlot {
    var frame: CGRect
    var text: AttributedString
    var style: SelectionStyle
    var shown: CGFloat? = nil
    var click: (() -> Void)? = nil

    var visible: CGRect { shown.map { CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: min(frame.height, $0)) } ?? frame }
}

@MainActor
package final class TranscriptSelection: ObservableObject {
    nonisolated static let space = "transcript-selection"

    weak var store: (any SelectionSource)?
    var responder: NSView? {
        get { responders.allObjects.first { $0.window != nil } ?? responders.allObjects.first }
        set { if let newValue { responders.add(newValue) } }
    }
    private let responders = NSHashTable<NSView>.weakObjects()
    @Published private(set) var anchor: TextPoint?
    @Published private(set) var focus: TextPoint?
    var active = false {
        willSet { if newValue != active, anchor != nil { objectWillChange.send() } }
    }

    private(set) var rows: [UUID: CGRect] = [:]
    private(set) var slots: [UUID: [[Int]: SelectionSlot]] = [:]
    // SwiftUI briefly builds a second zero-width copy of a row's text far off screen; ignore its stale reports.
    private var reports: [UUID: [[Int]: [UUID: Report]]] = [:]
    private var stamp = 0

    private struct Report {
        var slot: SelectionSlot
        var stamp: Int
        var here: Bool
    }
    private var blockers: [String: CGRect] = [:]

    private var layouts: [LayoutKey: SlotLayout] = [:]
    private var layoutOrder: [LayoutKey] = []

    enum Unit { case character, word, paragraph }
    private var unit = Unit.character
    private var anchorRange: (start: TextPoint, end: TextPoint)?

    private(set) var hitTests = 0
    package private(set) var laidOut = 0

    init(store: (any SelectionSource)?) { self.store = store }

    func rowMoved(_ entry: UUID, _ frame: CGRect) {
        rows[entry] = frame
        for path in reports[entry].map({ Array($0.keys) }) ?? [] { pick(entry, path) }
    }

    func textMoved(_ entry: UUID, _ path: [Int], _ slot: SelectionSlot, by view: UUID) {
        stamp &+= 1
        var mine = (reports[entry]?[path] ?? [:]).filter(\.value.here)
        mine[view] = Report(slot: slot, stamp: stamp, here: true)
        reports[entry, default: [:]][path] = mine
        pick(entry, path)
    }

    func textAppeared(_ entry: UUID, _ path: [Int], by view: UUID) {
        guard reports[entry]?[path]?[view]?.here == false else { return }
        reports[entry]?[path]?[view]?.here = true
        pick(entry, path)
    }

    func textLeft(_ entry: UUID, _ path: [Int], by view: UUID) {
        guard var mine = reports[entry]?[path], mine[view] != nil else { return }
        if mine.contains(where: { $0.key != view && $0.value.here }) { mine[view] = nil } else { mine[view]?.here = false }
        reports[entry]?[path] = mine
        pick(entry, path)
    }

    private func pick(_ entry: UUID, _ path: [Int]) {
        guard let mine = reports[entry]?[path]?.values, !mine.isEmpty else { return }
        let here = mine.filter(\.here)
        var pool = here.isEmpty ? Array(mine) : here
        if let row = rows[entry] {
            let on = pool.filter { Self.on(row, $0.slot.frame) }
            if !on.isEmpty { pool = on }
        }
        if let chosen = pool.max(by: { $0.stamp < $1.stamp }) {
            let was = slots[entry]?[path]
            slots[entry, default: [:]][path] = chosen.slot
            if was?.frame != chosen.slot.frame || was?.text != chosen.slot.text {
                textLaidOut?(entry)
                placeLaidOut?()
            }
        }
    }

    var textLaidOut: ((UUID) -> Void)?
    var placeLaidOut: (() -> Void)?

    func place(at p: CGPoint) -> (text: TextPoint, y: CGFloat, size: CGSize)? {
        guard let text = hit(p), let at = y(of: text), let slot = slots[text.entry]?[text.path] else { return nil }
        return (text, at, slot.frame.size)
    }

    func y(of text: TextPoint, laidOutFrom size: CGSize? = nil) -> CGFloat? {
        guard let slot = slots[text.entry]?[text.path], slot.frame.size != size, let p = layout(text.entry, text.path)?.point(at: text.offset) else { return nil }
        return slot.frame.minY + p.y
    }
    weak var find: TranscriptFind?

    private static func on(_ row: CGRect, _ text: CGRect) -> Bool { text.minY >= row.minY - 1 && text.minY <= row.maxY + 1 }

    func rowAppeared(_ entry: UUID) {
        offscreen.removeAll { $0 == entry }
        shown[entry, default: 0] += 1
    }

    func rowLeft(_ entry: UUID) {
        let left = (shown[entry] ?? 1) - 1
        shown[entry] = left > 0 ? left : nil
        guard left <= 0 else { return }
        offscreen.append(entry)
        while offscreen.count > Layout.Selection.offscreenRows {
            let gone = offscreen.removeFirst()
            rows[gone] = nil
            slots[gone] = nil
            reports[gone] = nil
        }
    }

    private var shown: [UUID: Int] = [:]
    private var offscreen: [UUID] = []

    func blocker(_ id: String, _ frame: CGRect?) { blockers[id] = frame }

    func isBlocked(_ p: CGPoint) -> Bool { blockers.values.contains { $0.contains(p) } }

    var range: (start: TextPoint, end: TextPoint)? {
        guard let anchor, let focus, anchor != focus, index(anchor.entry) != nil, index(focus.entry) != nil else { return nil }
        return less(focus, anchor) ? (focus, anchor) : (anchor, focus)
    }

    var hasSelection: Bool { range != nil }

    func clear() {
        if anchor != nil { anchor = nil }
        if focus != nil { focus = nil }
        unit = .character
        anchorRange = nil
        layouts = [:]
        layoutOrder = []
    }

    func press(at p: CGPoint, clicks: Int, extend: Bool) {
        guard let point = hit(p) else { return }
        if extend, anchor != nil {
            focus = point
            return
        }
        switch clicks {
        case 2: take(point, .word)
        case 3...: take(point, .paragraph)
        default:
            unit = .character
            anchorRange = nil
            anchor = point
            focus = point
        }
    }

    func begin(at p: CGPoint) {
        unit = .character
        anchorRange = nil
        anchor = hit(p)
        focus = anchor
    }

    func extend(to p: CGPoint) {
        guard let point = hit(p) else { return }
        guard unit != .character, let around = units(around: point), let anchorRange else {
            if point != focus { focus = point }
            return
        }
        if less(point, anchorRange.start) {
            anchor = anchorRange.end
            focus = around.start
        } else {
            anchor = anchorRange.start
            focus = less(around.end, anchorRange.end) ? anchorRange.end : around.end
        }
    }

    func selectAll() {
        guard let (first, last) = store?.selectionBounds else { return }
        unit = .character
        anchorRange = nil
        anchor = TextPoint(entry: first, path: [], offset: 0)
        focus = TextPoint(entry: last, path: [Int.max], offset: Int.max)
    }

    private func take(_ point: TextPoint, _ unit: Unit) {
        self.unit = unit
        guard let around = units(around: point) else { return }
        anchorRange = around
        anchor = around.start
        focus = around.end
    }

    private func units(around point: TextPoint) -> (start: TextPoint, end: TextPoint)? {
        guard let layout = layout(point.entry, point.path) else { return nil }
        let r = unit == .paragraph ? layout.paragraph(at: point.offset) : layout.word(at: point.offset)
        var start = point, end = point
        start.offset = r.lowerBound
        end.offset = r.upperBound
        return (start, end)
    }

    func index(_ entry: UUID) -> Int? { store?.index(of: entry) }

    func less(_ a: TextPoint, _ b: TextPoint) -> Bool {
        let (ia, ib) = (index(a.entry) ?? .max, index(b.entry) ?? .max)
        if ia != ib { return ia < ib }
        if a.path != b.path { return a.path.lexicographicallyPrecedes(b.path) }
        return a.offset < b.offset
    }

    func selected(_ entry: UUID, _ path: [Int]) -> Range<Int>? {
        guard let (start, end) = range, let here = index(entry) else { return nil }
        let (s, e) = (index(start.entry) ?? .max, index(end.entry) ?? .max)
        guard s <= here, here <= e else { return nil }
        let afterStart = here > s || !path.lexicographicallyPrecedes(start.path)
        let beforeEnd = here < e || !end.path.lexicographicallyPrecedes(path)
        guard afterStart, beforeEnd else { return nil }
        let lo = here == s && path == start.path ? start.offset : 0
        let hi = here == e && path == end.path ? end.offset : .max
        return lo < hi ? lo..<hi : nil
    }

    func touches(_ entry: UUID) -> Bool {
        guard let (start, end) = range, let here = index(entry), let s = index(start.entry), let e = index(end.entry) else { return false }
        return s <= here && here <= e
    }

    func hit(_ p: CGPoint) -> TextPoint? {
        hitTests += 1
        var best: (entry: UUID, path: [Int], frame: CGRect, score: CGFloat)?
        for (entry, texts) in slots where shown[entry] != nil {
            for (path, slot) in texts {
                let r = slot.visible
                let dy = p.y < r.minY ? r.minY - p.y : p.y > r.maxY ? p.y - r.maxY : 0
                let dx = p.x < r.minX ? r.minX - p.x : p.x > r.maxX ? p.x - r.maxX : 0
                let score = dy * 10_000 + dx
                if best == nil || score < best!.score || (score == best!.score && less(TextPoint(entry: entry, path: path, offset: 0), TextPoint(entry: best!.entry, path: best!.path, offset: 0))) {
                    best = (entry, path, r, score)
                }
            }
        }
        guard let (entry, path, frame, _) = best, let layout = layout(entry, path) else { return nil }
        return TextPoint(entry: entry, path: path, offset: layout.offset(at: CGPoint(x: p.x - frame.minX, y: p.y - frame.minY)))
    }

    func onScreen(_ entry: UUID) -> Bool { shown[entry] != nil }

    func text(at p: CGPoint) -> (entry: UUID, path: [Int])? {
        for (entry, texts) in slots where shown[entry] != nil {
            for (path, slot) in texts where slot.visible.contains(p) { return (entry, path) }
        }
        return nil
    }

    func click(at p: CGPoint) -> (() -> Void)? {
        guard let (entry, path) = text(at: p) else { return nil }
        return slots[entry]?[path]?.click
    }

    func textGone(_ entry: UUID, _ path: [Int]) {
        slots[entry]?[path] = nil
        reports[entry]?[path] = nil
    }

    func link(at p: CGPoint) -> URL? {
        guard let (entry, path) = text(at: p), let slot = slots[entry]?[path], let layout = layout(entry, path) else { return nil }
        let local = CGPoint(x: p.x - slot.frame.minX, y: p.y - slot.frame.minY)
        let offset = layout.offset(at: local)
        return layout.link(at: offset) ?? layout.link(at: offset - 1)
    }

    func layout(_ entry: UUID, _ path: [Int]) -> SlotLayout? {
        guard let slot = slots[entry]?[path] else { return nil }
        let key = LayoutKey(
            entry: entry, path: path, width: Int((slot.frame.width * 2).rounded()), height: Int((slot.frame.height * 2).rounded()),
            text: slot.text, zoom: Zoom.shared.scale)
        if let done = layouts[key] {
            if layoutOrder.last != key, let i = layoutOrder.lastIndex(of: key) {
                layoutOrder.remove(at: i)
                layoutOrder.append(key)
            }
            return done
        }
        let made = SlotLayout(slot.style.attributed(slot.text, zoom: Zoom.shared.scale), size: slot.frame.size, maximumLines: slot.style == .toolHeader ? 2 : 0)
        laidOut += 1
        layouts[key] = made
        layoutOrder.append(key)
        if layoutOrder.count > Layout.Selection.layoutCache { layouts[layoutOrder.removeFirst()] = nil }
        return made
    }

    struct LayoutKey: Hashable {
        let entry: UUID
        let path: [Int]
        let width: Int
        let height: Int
        let text: AttributedString
        let zoom: CGFloat
    }

    func rects(_ entry: UUID) -> [CGRect] {
        guard touches(entry), let row = rows[entry], let texts = slots[entry] else { return [] }
        var out: [CGRect] = []
        for (path, slot) in texts {
            guard let sel = selected(entry, path) else { continue }
            let dx = slot.frame.minX - row.minX, dy = slot.frame.minY - row.minY
            let shown = CGRect(origin: CGPoint(x: dx, y: dy), size: slot.visible.size)
            if sel.lowerBound == 0, sel.upperBound == .max {
                out.append(shown)
            } else if let layout = layout(entry, path) {
                out += layout.rects(sel).map { $0.offsetBy(dx: dx, dy: dy).intersection(shown) }.filter { !$0.isEmpty }
            }
        }
        return out
    }

    var selectionStart: TextPoint? { range?.start }

    var rowFrames: [UUID: CGRect] { rows }

    func findRects(_ entry: UUID, _ ranges: [[Int]: [Range<Int>]], current: FindRowMarks.Current?) -> (all: [CGRect], current: [CGRect]) {
        guard let row = rows[entry], let texts = slots[entry] else { return ([], []) }
        var all: [CGRect] = []
        var now: [CGRect] = []
        for (path, list) in ranges {
            guard let slot = texts[path], let layout = layout(entry, path) else { continue }
            let dx = slot.frame.minX - row.minX, dy = slot.frame.minY - row.minY
            let shown = CGRect(origin: CGPoint(x: dx, y: dy), size: slot.visible.size)
            for range in list {
                let rects = layout.rects(range).map { $0.offsetBy(dx: dx, dy: dy).intersection(shown) }.filter { !$0.isEmpty }
                if current == FindRowMarks.Current(path: path, range: range) { now += rects } else { all += rects }
            }
        }
        return (all, now)
    }

    func findPlace(_ entry: UUID, _ path: [Int], _ range: Range<Int>) -> (rect: CGRect, row: CGRect, hidden: Bool)? {
        guard let row = rows[entry], let slot = slots[entry]?[path], let layout = layout(entry, path) else { return nil }
        if range.upperBound > layout.length { return slot.shown == nil ? nil : (slot.frame, row, true) }
        let rects = layout.rects(range)
        guard let first = rects.first else { return nil }
        let local = rects.dropFirst().reduce(first) { $0.union($1) }
        let hidden = slot.shown.map { local.minY >= $0 - 1 } ?? false
        return (local.offsetBy(dx: slot.frame.minX, dy: slot.frame.minY), row, hidden)
    }

    var openLink: ((URL) -> Void)?
    var folder: URL?
    var draggedScroll: (() -> Void)?

    func fileMenu(_ url: URL) -> [OptionItem]? {
        MediaMenu.items(link: url, folder: folder) { [weak self] in self?.open($0) }
    }

    func open(_ url: URL) {
        if let openLink {
            openLink(url)
        } else if StoryHost.installed {
            Self.opened.append(url)
        } else {
            Workspace.followAnywhere(url)
        }
    }

    package static var opened: [URL] = []
    static var openedInKore: [URL] = []

    package static var pasteboard: NSPasteboard {
        StoryHost.installed ? NSPasteboard(name: StoryHost.board) : .general
    }

    func markdown() -> String {
        guard let store, let range else { return "" }
        return store.selectionMarkdown(from: range.start, to: range.end)
    }

    @discardableResult
    func copy() -> Bool {
        let text = markdown()
        guard !text.isEmpty else { return false }
        let board = Self.pasteboard
        board.clearContents()
        board.setString(text, forType: .string)
        if let store, let range, let html = store.selectionHTML(from: range.start, to: range.end) { board.setString(html, forType: .html) }
        return true
    }
}
