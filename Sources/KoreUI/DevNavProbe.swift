import AppKit
import src
import SwiftUI

/// In-process navigation numbers for storylines: building answer rows (offscreen, never shown),
/// switching chat tabs and scrolling a transcript, each timed with the bench's frame clock
/// (`DevFramePacer`). The same code measures a change and the main it starts from.
@MainActor
package enum DevNavProbe {
    package struct Frames: Sendable {
        package var ms: [Double] = []
        package var frames = 0
        package var over33 = 0
        package var p95 = 0.0
        package var worst = 0.0
        package var px = 0.0
    }

    // MARK: Rows

    /// Builds `rows` answer rows as the timeline does (`TimelineRow`) in an offscreen window and
    /// lays them out: the time to the first layout and display.
    package static func buildRows(_ rows: Int, width: CGFloat = 760) -> Duration {
        let actions = rowActions()
        let items = (0..<rows).map { i in
            let entry = TranscriptStore.Entry(kind: .answer, text: sample(i), done: true)
            return TranscriptStore.Item(row: .entry(entry), dot: .plain, above: i > 0, below: i + 1 < rows, id: entry.id.uuidString)
        }
        let content = rowStack(VStack(alignment: .leading, spacing: 0) {
            ForEach(items) { TimelineRow(item: $0, actions: actions).equatable() }
        }
        .frame(width: width))
        let window = NSWindow(
            contentRect: CGRect(x: -20000, y: -20000, width: width, height: 800), styleMask: [.borderless], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        let clock = ContinuousClock()
        let began = clock.now
        let host = NSHostingView(rootView: content)
        window.contentView = host
        host.frame = CGRect(x: 0, y: 0, width: width, height: 800)
        host.layoutSubtreeIfNeeded()
        host.frame.size = host.fittingSize
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        CATransaction.flush()
        let took = clock.now - began
        window.contentView = nil
        window.close()
        return took
    }

    /// The actions a timeline hands its rows.
    private static func rowActions() -> TranscriptActions { TranscriptActions() }

    /// What the timeline puts around its rows: the selection they report to, in its space.
    private static func rowStack(_ rows: some View) -> some View {
        let selection = TranscriptSelection(store: nil)
        return rows
            .background(alignment: .topLeading) { SelectionResponder(selection: selection, hidden: false).frame(width: Stroke.hairline, height: Stroke.hairline) }
            .coordinateSpace(.named(TranscriptSelection.space))
            .environment(\.transcriptSelection, selection)
    }

    /// A typical answer: a heading, paragraphs with inline markup, a list, code and a table.
    package static func sample(_ i: Int) -> String {
        """
        ## Step \(i): what changes

        The **transcript** keeps its rows lazy, so a drag from one answer into the next has to \
        find text in rows that were built at different times. Inline `code`, *emphasis* and \
        [links](https://example.com/\(i)) keep their markup.

        - Rows report where their texts are.
        - The model holds the text: entry, block path, offset.
        - Copy rebuilds markdown from the entry's source, not from glyphs.
        - Item \(i) of a list long enough to wrap onto a second line in a column of normal width, as answers do.

        ```swift
        func hit(_ point: CGPoint) -> Int? {
            let row = rows.first { $0.frame.contains(point) }
            return row.map { $0.offset(at: point.x) }
        }
        ```

        | Option | Cost | Kept |
        |---|---|---|
        | frames per text | none | yes |
        | layouts per text | a third more | no |

        That's step \(i). The next one follows the same shape.
        """
    }

    // MARK: Tabs and scrolling

    /// Switches from each tab to the next `rounds` times; each switch timed to the first frame
    /// of three still ones with the new chat's rows on screen.
    package static func switchTabs(_ workspace: Workspace, rounds: Int) async -> Frames {
        guard let window = workspace.window, workspace.tabs.count > 1 else { return Frames() }
        let (pacer, scroll) = start(window, workspace)
        defer { pacer.stop() }
        var result = Frames()
        pacer.beginRecording()
        for _ in 0..<rounds {
            let index = workspace.tabs.firstIndex { $0 === workspace.activeTab } ?? 0
            let next = workspace.tabs[(index + 1) % workspace.tabs.count]
            let began = CACurrentMediaTime()
            workspace.select(next)
            scroll.value = nil
            guard let settled = await pacer.waitSettled(timeout: 10) else { break }
            result.ms.append((settled - began) * 1000)
            try? await Task.sleep(for: .milliseconds(150))
        }
        fill(&result, pacer.endRecording())
        return result
    }

    /// One switch to the tab at `index`: its main-thread work (the change, then the window's
    /// layout and drawing at once), and the time to the first of three still frames.
    package static func switchTo(_ workspace: Workspace, index: Int) async -> (sync: Double, settled: Double?) {
        guard let window = workspace.window, let content = window.contentView, workspace.tabs.indices.contains(index) else { return (0, nil) }
        let (pacer, scroll) = start(window, workspace)
        defer { pacer.stop() }
        _ = await pacer.waitSettled(timeout: 5)
        let began = CACurrentMediaTime()
        workspace.select(workspace.tabs[index])
        content.layoutSubtreeIfNeeded()
        content.displayIfNeeded()
        let sync = (CACurrentMediaTime() - began) * 1000
        scroll.value = nil
        let settled = await pacer.waitSettled(timeout: 10).map { ($0 - began) * 1000 }
        return (sync, settled)
    }

    /// The tab strip's own share of navigation, `rounds` times each: a switch to the next tab, a
    /// new tab, and closing it. Each is timed twice: its main-thread work (the change, then the
    /// window's layout and drawing at once), and to the first of three still frames.
    package static func tabCosts(_ workspace: Workspace, rounds: Int) async -> [(name: String, ms: [Double])] {
        guard let window = workspace.window, let content = window.contentView else { return [] }
        let (pacer, scroll) = start(window, workspace)
        defer { pacer.stop() }
        var sync: [String: [Double]] = [:]
        var settled: [String: [Double]] = [:]
        let names = ["switch", "open", "close"]
        for _ in 0..<rounds {
            for name in names {
                let began = CACurrentMediaTime()
                switch name {
                case "switch":
                    let index = workspace.tabs.firstIndex { $0 === workspace.activeTab } ?? 0
                    workspace.select(workspace.tabs[(index + 1) % workspace.tabs.count])
                case "open": workspace.newTab()
                default: workspace.close(workspace.activeTab)
                }
                content.layoutSubtreeIfNeeded()
                content.displayIfNeeded()
                sync[name, default: []].append((CACurrentMediaTime() - began) * 1000)
                scroll.value = nil
                if let end = await pacer.waitSettled(timeout: 10) { settled[name, default: []].append((end - began) * 1000) }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        return names.flatMap { [($0, sync[$0] ?? []), ($0 + " settled", settled[$0] ?? [])] }
    }

    /// Scrolls the active transcript to the top, then back to the bottom, at `speed` px/s (the
    /// clip view moved a frame at a time; rows build as they enter).
    package static func scroll(_ workspace: Workspace, speed: Double = 3000) async -> Frames {
        guard let window = workspace.window else { return Frames() }
        let (pacer, scroll) = start(window, workspace)
        defer { pacer.stop() }
        guard let view = scroll.value ?? DevScroller.transcript(in: window) else { return Frames() }
        var result = Frames()
        _ = await pacer.waitSettled(timeout: 5)
        pacer.beginRecording()
        let up = await DevScroller.run(view, toTop: true, speed: speed, mode: .clip)
        let down = await DevScroller.run(view, toTop: false, speed: speed, mode: .clip)
        fill(&result, pacer.endRecording())
        result.px = up.movedPX + down.movedPX
        return result
    }

    // MARK: Opening history

    /// Runs `open` (resuming a long chat, opening an agent's tab) and times it to the first of
    /// three still frames of the largest scroll view once `ready` holds; `worst` is the longest
    /// frame on the way, the main thread's longest stall.
    package static func open(_ workspace: Workspace, ready: @escaping () -> Bool, _ open: () -> Void) async -> (ms: Double, worst: Double)? {
        guard let window = workspace.window else { return nil }
        let pacer = DevFramePacer()
        pacer.start(on: window.contentView ?? NSView()) {
            guard let view = DevScroller.transcript(in: window), let document = view.documentView else { return nil }
            return DevFramePacer.Probe(height: document.frame.height, offset: DevScroller.offset(view), ready: ready())
        }
        defer { pacer.stop() }
        pacer.beginRecording()
        let began = CACurrentMediaTime()
        open()
        guard let settled = await pacer.waitSettled(timeout: 20) else { return nil }
        return ((settled - began) * 1000, pacer.endRecording().worstMS)
    }

    /// The folder's chats have been listed (resumed tabs are checked against the list then).
    package static func chatsListed(_ workspace: Workspace) -> Bool { workspace.loaded }

    /// Opens a chat's sub-agent in its tab, as the agent map's "Open in tab" does.
    package static func openAgent(_ id: String, of chat: Chat, in workspace: Workspace) { workspace.openAgent(id, of: chat) }

    /// The rows the chat's transcript has built models for (its window's), of all its entries.
    package static func modelRows(_ chat: Chat) -> (rows: Int, entries: Int) {
        (chat.transcript.sections.reduce(0) { $0 + $1.items.count }, chat.transcript.entries.count)
    }

    /// The active tab's scroll view, scrolled up to its top (or by `limit` px) at `speed` px/s.
    package static func scrollToTop(_ workspace: Workspace, speed: Double = 3000, limit: Double = 30_000) async -> Frames {
        guard let window = workspace.window, let view = DevScroller.transcript(in: window) else { return Frames() }
        let pacer = DevFramePacer()
        pacer.start(on: window.contentView ?? NSView()) { nil }
        defer { pacer.stop() }
        var result = Frames()
        pacer.beginRecording()
        let up = await DevScroller.run(view, toTop: true, speed: speed, mode: .clip, limit: limit)
        fill(&result, pacer.endRecording())
        result.px = up.movedPX
        return result
    }

    /// The active tab's scroll view: how far down it is, and its content's and its own height.
    package static func scrollPlace(_ workspace: Workspace) -> (offset: Double, height: Double, visible: Double)? {
        guard let window = workspace.window, let view = DevScroller.transcript(in: window) else { return nil }
        return (Double(DevScroller.offset(view)), Double(view.documentView?.frame.height ?? 0), Double(view.contentView.bounds.height))
    }

    /// The registered row nearest a quarter of the way down the active tab's scroll view (it stays
    /// on screen while the view scrolls up a little): its id and its top in window coordinates.
    package static func rowOnScreen(_ workspace: Workspace, prefix: String) -> (id: String, y: Double)? {
        guard let window = workspace.window, let view = DevScroller.transcript(in: window) else { return nil }
        let shown = view.convert(view.bounds, to: nil)
        let mark = shown.maxY - shown.height / 4
        return StoryRegistry.ids.lazy.filter { $0.hasPrefix(prefix) }
            .compactMap { id in StoryRegistry.entry(id)?.frame.flatMap { shown.contains($0) ? (id, Double($0.maxY)) : nil } }
            .min { abs($0.1 - mark) < abs($1.1 - mark) }
    }

    /// A registered row's top in window coordinates, while it's built.
    package static func rowY(_ id: String) -> Double? { StoryRegistry.entry(id)?.frame.map { Double($0.maxY) } }

    /// Scrolls the active tab's scroll view up by `px`, a frame at a time: the distance the content
    /// was moved by, whatever went in above on the way.
    package static func scrollUp(_ workspace: Workspace, by px: Double, speed: Double = 1500) async -> Double {
        guard let window = workspace.window, let view = DevScroller.transcript(in: window) else { return 0 }
        return await DevScroller.run(view, toTop: true, speed: speed, mode: .clip, limit: px).requestedPX
    }

    /// The window's content taken through `widths` (its height kept), a step every `pause` (two
    /// frames, as a fast drag goes; none runs the steps together into one layout): after each,
    /// the registered row `id`'s frame in window coordinates (nil while it isn't built) and how
    /// far the transcript's visible bottom is above its end, the first entry before any step.
    /// Then the size it had.
    package static func resize(_ workspace: Workspace, widths: [CGFloat], row id: String?, pause: Duration = .milliseconds(33)) async -> (steps: [(row: CGRect?, fromEnd: Double)], frames: Frames) {
        guard let window = workspace.window else { return ([], Frames()) }
        let (pacer, scroll) = start(window, workspace)
        defer { pacer.stop() }
        let original = window.contentRect(forFrameRect: window.frame).size
        func step() -> (row: CGRect?, fromEnd: Double) {
            let view = scroll.value ?? DevScroller.transcript(in: window)
            let fromEnd = view.map { v in Double((v.documentView?.frame.height ?? 0) - v.contentView.bounds.maxY) } ?? 0
            return (id.flatMap { StoryRegistry.entry($0)?.frame }, fromEnd)
        }
        var steps = [step()]
        pacer.beginRecording()
        for width in widths {
            let ticked = pacer.ticks
            window.setContentSize(NSSize(width: width, height: original.height))
            if pause > .zero {
                try? await Task.sleep(for: pause)
                // At least two frames drawn since the new width (what 33 ms is on a free Mac), one
                // of them after this wait: a busy one's late frames, or a stall in the middle,
                // don't read as the view leaving its place.
                await pacer.frames(max(1, 2 - (pacer.ticks - ticked)))
                // Spread out as a slow Mac lays them out: read once what it reads holds still
                // from one frame to the next (a busy Mac lays a new width out over several), not
                // mid-way through it. Where it comes to rest is where the reader is left.
                if pause >= .seconds(1) {
                    var last = step()
                    for _ in 0..<30 {
                        await pacer.frames(1)
                        let now = step()
                        if now.row == last.row, abs(now.fromEnd - last.fromEnd) < 0.5 { break }
                        last = now
                    }
                }
            }
            steps.append(step())
        }
        if pause == .zero {
            // Run together, it's measured once laid out.
            try? await Task.sleep(for: .milliseconds(100))
            steps.append(step())
        }
        var result = Frames()
        fill(&result, pacer.endRecording())
        window.setContentSize(original)
        return (steps, result)
    }

    /// The active tab's scroll view in window coordinates.
    package static func transcriptFrame(_ workspace: Workspace) -> CGRect? {
        guard let window = workspace.window, let view = DevScroller.transcript(in: window) else { return nil }
        return view.convert(view.bounds, to: nil)
    }

    /// How many layers draw in the visible part of the active tab's transcript.
    package static func transcriptDrawn(_ workspace: Workspace) -> Int? {
        guard let window = workspace.window, let view = DevScroller.transcript(in: window) else { return nil }
        return ScrollShift.drawn(in: view)
    }

    /// Frame times while `body` runs.
    package static func recording(_ workspace: Workspace, _ body: () async throws -> Void) async rethrows -> Frames {
        guard let window = workspace.window else { return Frames() }
        let (pacer, _) = start(window, workspace)
        defer { pacer.stop() }
        pacer.beginRecording()
        try await body()
        var result = Frames()
        fill(&result, pacer.endRecording())
        return result
    }

    private static func start(_ window: NSWindow, _ workspace: Workspace) -> (DevFramePacer, Held<NSScrollView?>) {
        let pacer = DevFramePacer()
        let scroll = Held<NSScrollView?>(nil)
        pacer.start(on: window.contentView ?? NSView()) {
            if scroll.value?.window !== window { scroll.value = DevScroller.transcript(in: window) }
            guard let view = scroll.value, let document = view.documentView else { return nil }
            let ready = workspace.activeTab.chat.map { !$0.hasConversation || !$0.transcript.sections.isEmpty } ?? true
            return DevFramePacer.Probe(height: document.frame.height, offset: DevScroller.offset(view), ready: ready)
        }
        return (pacer, scroll)
    }

    private static func fill(_ result: inout Frames, _ hitches: DevFramePacer.Hitches) {
        result.frames = hitches.frames
        result.over33 = hitches.over33
        result.p95 = hitches.p95MS
        result.worst = hitches.worstMS
    }
}
