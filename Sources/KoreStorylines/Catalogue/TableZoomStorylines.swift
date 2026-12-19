import AppKit
import KoreUI

class TableScrollsWhenZoomed: ChatStoryline {
    override class var isFamily: Bool { self == TableScrollsWhenZoomed.self }
    override class var tags: Set<Tag> { [.chat, .gate] }
    override class var variants: [Variant] { [.claude, .codex] }
    override class var needs: Needs { Needs(window: CGSize(width: 1000, height: 760)) }
    static let columns = 7
    static let block = 12
    static func heading(_ c: Int) -> String { "Heading \(c)" }
    static func cell(_ r: Int, _ c: Int) -> String { "row \(r) col \(c) text" }
    @MainActor static func tableFrame() -> CGRect? { StoryRegistry.entry(StoryID.Transcript.table([block]).raw)?.frame }
    static var table: String {
        let head = "| " + (0..<columns).map(heading).joined(separator: " | ") + " |"
        let rule = "|" + String(repeating: "---|", count: columns)
        let rows = (1...3).map { r in "| " + (0..<columns).map { cell(r, $0) }.joined(separator: " | ") + " |" }
        return ([head, rule] + rows).joined(separator: "\n")
    }
    static var answer: String {
        (1...block).map { "Paragraph \($0) before the table, long enough to wrap once in the chat's column at this size." }
            .joined(separator: "\n\n") + "\n\n" + table + "\n\nAfter the table."
    }
    override class var script: CLIScript { CLIScript(turns: [CLIScript.reply(answer)]) }

    class var zoom: [any Step] { [] }

    @MainActor static func scroll(_ s: StoryContext) throws -> NSScrollView { try PinchZoomNewLineHolds.scroll(s) }

    @MainActor static func visible(_ s: StoryContext) throws -> CGRect {
        let clip = try scroll(s).contentView
        return clip.convert(clip.bounds, to: nil)
    }

    @MainActor static func lastEnd(_ s: StoryContext) throws -> CGPoint? {
        let entry = try Spot.answer(1).entry(s)
        let last = columns - 1
        return try s.activeChat().storyTranscript.textPoint(entry, [block, 0, last], offset: heading(last).utf16.count - 1)
    }

    @MainActor static func lastShown(_ s: StoryContext) throws -> Bool {
        guard let end = try lastEnd(s) else { return false }
        let page = try visible(s)
        return end.x > page.minX && end.x < page.maxX - 1
    }

    @MainActor static func sideways() -> CGRect? { StoryRegistry.entry(StoryID.Transcript.table([block]).part(.sideways).raw)?.frame }

    @MainActor static func tableScroll(_ s: StoryContext) throws -> NSScrollView? {
        guard let window = s.window, let content = window.contentView, let frame = sideways() else { return nil }
        let transcript = try scroll(s)
        var found: NSScrollView?
        func walk(_ v: NSView) {
            if found == nil, let sv = v as? NSScrollView, sv !== transcript, sv.convert(sv.bounds, to: nil).intersects(frame) { found = sv }
            v.subviews.forEach(walk)
        }
        walk(content)
        return found
    }

    @MainActor static func place(_ s: StoryContext) -> String {
        let end = (try? lastEnd(s)).flatMap { $0 }.map { "\(Int($0.x))" } ?? "none"
        let page = (try? visible(s)).map { "\(Int($0.minX))–\(Int($0.maxX))" } ?? "none"
        let transcript = try? scroll(s)
        let table = tableFrame().map { "\(Int($0.minX))–\(Int($0.maxX))" } ?? "none"
        let side = sideways().map { "\(Int($0.minX))–\(Int($0.maxX))" } ?? "none"
        let inner = (try? tableScroll(s)).flatMap { $0 }.map { "x \(Int($0.contentView.bounds.minX)) of \(Int($0.documentView?.frame.width ?? -1)), bar \($0.hasHorizontalScroller)" } ?? "none"
        return "last heading ends at \(end); page \(page); page x \(Int(transcript?.contentView.bounds.minX ?? -1)), bar \(transcript?.hasHorizontalScroller ?? false), \(transcript?.magnification ?? 0)×; table \(table); sideways \(side) (\(inner))"
    }

    @MainActor static func slide(_ scroll: NSScrollView, toEnd: Bool) {
        let clip = scroll.contentView
        let width = scroll.documentView?.frame.width ?? 0
        let center = NotificationCenter.default
        center.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        let place = CGRect(origin: CGPoint(x: toEnd ? width : 0, y: clip.bounds.minY), size: clip.bounds.size)
        clip.scroll(to: clip.constrainBoundsRect(place).origin)
        scroll.reflectScrolledClipView(clip)
        center.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
        center.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
    }

    class func cue() -> [any Step] { [] }

    override func steps() -> [any Step] {
        let id = StoryID.Transcript.table([Self.block])
        return super.steps() + [
            Send("Show the table"), TurnFinished(1), WaitIdle(), WaitForElement(.id(id)),
            Expect("at 100% the table fits: its last column in view, no sideways scroll", found: { Self.place($0) }) { s in
                try Self.lastShown(s) && Self.sideways() == nil && !Self.scroll(s).hasHorizontalScroller
            },
        ] + Self.zoom + [
            WaitIdle(),
            Expect("zoomed, the table is wider than the page: its last column past the edge", found: { Self.place($0) }) { s in
                try !Self.lastShown(s)
            },
        ] + Self.cue() + [
            Expect("its last column brought into view", found: { Self.place($0) }) { try Self.lastShown($0) },
            Snapshot("table-end-\(Self.self)"),
            DragSelect(from: .answer(1, [Self.block, 1, Self.columns - 2], at: Self.cell(1, Self.columns - 2), "row"),
                       to: .answer(1, [Self.block, 1, Self.columns - 1], at: Self.cell(1, Self.columns - 1), "text")),
            Do("⌘C the cells") { _ in StoryTranscript.clearCopied() },
            Key(KeyChord(.character("c"), .command)),
            Expect("the cells' text copied", found: { _ in StoryTranscript.copied.debugDescription }) { _ in
                guard let copied = StoryTranscript.copied else { return false }
                return copied.contains(Self.cell(1, Self.columns - 2)) && copied.contains("row 1 col \(Self.columns - 1)")
            },
            Key(.escape),
        ] + Self.unzoom + [
            WaitIdle(),
            Expect("back at 100%, the table fits again with no sideways scroll", found: { Self.place($0) }) { s in
                try Self.sideways() == nil && !Self.scroll(s).hasHorizontalScroller
            },
        ]
    }

    class var unzoom: [any Step] { [] }
}

final class TableScrollsWhenZoomedByKeys: TableScrollsWhenZoomed {
    override class var zoom: [any Step] {
        Array(repeating: [Key(KeyChord(.character("="), .command)), WaitIdle()] as [any Step], count: 6).flatMap { $0 }
    }
    override class var unzoom: [any Step] {
        Array(repeating: [Key(KeyChord(.character("-"), .command)), WaitIdle()] as [any Step], count: 6).flatMap { $0 }
    }
    override class func cue() -> [any Step] {
        [
            Expect("the table scrolls sideways on its own, faded at the chat's edge with a scroll bar", found: { Self.place($0) }) { s in
                guard let side = Self.sideways(), let table = Self.tableFrame(), let end = try Self.lastEnd(s),
                      let inner = try Self.tableScroll(s), let doc = inner.documentView else { return false }
                return abs(side.maxX - table.maxX) <= 1 && end.x > side.maxX - 1 && inner.hasHorizontalScroller
                    && doc.frame.width > inner.contentView.bounds.width + 1
            },
            Snapshot("table-cut-keys"),
            Do("scroll the table to its end") { s in
                guard let inner = try Self.tableScroll(s) else { throw StoryFailure.modelMissing("the table's scroll view") }
                Self.slide(inner, toEnd: true)
            },
            WaitIdle(),
            Expect("the page itself didn't move sideways", found: { Self.place($0) }) { s in abs(try Self.scroll(s).contentView.bounds.minX) <= 0.5 },
        ]
    }
}

final class TableScrollsWhenPinched: TableScrollsWhenZoomed {
    override class var zoom: [any Step] { [Pinch(amount: 0.6)] }
    override class var unzoom: [any Step] { [Pinch(amount: -1)] }
    override class func cue() -> [any Step] {
        [
            Expect("the magnified page shows its sideways scroll bar", found: { Self.place($0) }) { s in
                let page = try Self.scroll(s)
                return page.hasHorizontalScroller && page.magnification > 1.5
            },
            Snapshot("table-cut-pinched"),
            Do("pan the page to its right end") { s in Self.slide(try Self.scroll(s), toEnd: true) },
            WaitIdle(),
        ]
    }
}

private struct Pinch: Step {
    let amount: CGFloat
    var label: String { "Pinch the chat by \(amount)" }

    func run(_ story: StoryContext) async throws {
        try await PinchZoomNewLineHolds.pinch(story, try TableScrollsWhenZoomed.scroll(story), at: CGPoint(x: 0.3, y: 0.7), amount: amount)
    }
}
