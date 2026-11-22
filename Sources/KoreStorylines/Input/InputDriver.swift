import AppKit
import SwiftUI
import KoreUI

/// Where a scroll goes.
package enum ScrollTarget: Sendable, CustomStringConvertible {
    case top, bottom
    /// Points; positive moves down the content (towards its end).
    case by(CGFloat)

    package var description: String {
        switch self {
        case .top: "top"
        case .bottom: "bottom"
        case .by(let d): "\(Int(d)) pt"
        }
    }
}

/// How a storyline acts on Kore (phase 12, §4). Everything here stays inside the process: events
/// are built in Kore and handed to AppKit, nothing goes through the window server, and nothing
/// needs the app active or its window key, so the owner keeps their focus. Real input (the only
/// way to hover) is a separate mode, given only with `--real-input`.
@MainActor
package final class InputDriver {
    private let storyWindow: () -> NSWindow?
    package let real: RealInput?

    package init(window: @escaping () -> NSWindow?, real: RealInput?) {
        self.storyWindow = window
        self.real = real
    }

    // MARK: Pointer

    /// The element's registered action, with no pointer; without one, a click at its centre.
    package func press(_ element: StoryElement) async throws {
        StoryHost.touch(element.id.raw)
        guard let press = element.press else { return try await click(element) }
        press()
        await pass()
    }

    package func click(_ element: StoryElement, count: Int = 1, modifiers: NSEvent.ModifierFlags = []) async throws {
        let (window, point) = try await aim(element)
        for n in 1...max(count, 1) {
            click(.leftMouseDown, .leftMouseUp, at: point, in: window, clickCount: n, modifiers: modifiers)
        }
        await pass()
    }

    /// A right-click through the app's own dispatch, its event monitors first, whatever view is under it.
    package func pointerRightClick(_ element: StoryElement) async throws {
        let (window, point) = try await aim(element)
        for type in [NSEvent.EventType.rightMouseDown, .rightMouseUp] {
            if let event = mouseEvent(type, at: point, in: window) { NSApp.sendEvent(event) }
        }
        await pass()
    }

    /// Clicks at a window point, `count` times in a row (a double-click where an element was).
    package func click(at point: CGPoint, in window: NSWindow, count: Int = 1) async {
        for n in 1...max(count, 1) { click(.leftMouseDown, .leftMouseUp, at: point, in: window, clickCount: n) }
        await pass()
    }

    /// A right-click at a window point (an empty stretch no element names).
    package func rightClick(at point: CGPoint, in window: NSWindow) async {
        click(.rightMouseDown, .rightMouseUp, at: point, in: window)
        await pass()
    }

    package func rightClick(_ element: StoryElement) async throws {
        let (window, point) = try await aim(element)
        click(.rightMouseDown, .rightMouseUp, at: point, in: window)
        await pass()
    }

    /// A press and release at a point. The release is queued first, so a view that tracks the
    /// mouse in its press (a text view selecting) finds it, and is sent after when nothing took it.
    /// A window that isn't key keeps a first click for itself unless the view under it accepts
    /// the first mouse; a storyline's window is never key, so an AppKit view's click (the
    /// editor's text) goes to the view itself, which first becomes the window's first responder
    /// when it takes one, as the key window makes the view a click lands on.
    private func click(
        _ downType: NSEvent.EventType, _ upType: NSEvent.EventType, at point: CGPoint, in window: NSWindow,
        clickCount: Int = 1, modifiers: NSEvent.ModifierFlags = []
    ) {
        guard let down = mouseEvent(downType, at: point, in: window, clickCount: clickCount, modifiers: modifiers),
            let up = mouseEvent(upType, at: point, in: window, clickCount: clickCount, modifiers: modifiers)
        else { return }
        let hit = window.contentView?.hitTest(point)
        Self.lastRoute = "\(downType == .rightMouseDown ? "right" : "left") at \(point) on \(hit.map { String(describing: Swift.type(of: $0)) } ?? "nothing")"
        // A host outside the event loop (a test runner) with a SwiftUI view under the click: the
        // release straight after the press, nothing queued. A SwiftUI view never reads the queue
        // in its press, and reading it (`nextEvent`) sets AppKit pulling the window server's
        // events, each handed over with a stop of the main run loop, which can land in the
        // runner's own loop later and end the process mid-run.
        if !NSApp.isRunning, let view = hit, Self.isSwiftUI(view) {
            Self.lastRoute += ", released straight after"
            NSApp.sendEvent(down)
            NSApp.sendEvent(up)
            return
        }
        Self.enqueue(up)
        let mask: NSEvent.EventTypeMask = upType == .rightMouseUp ? .rightMouseUp : .leftMouseUp
        // A right-click never activates a window first: the app's dispatch (its monitors, the
        // context menus' routing) sees it as it sees a real one.
        if let view = hit, downType == .leftMouseDown, !window.isKeyWindow, !Self.isSwiftUI(view), !view.acceptsFirstMouse(for: down) {
            Self.lastRoute += ", straight to it"
            // Both halves to the view: the window, having kept no press, would drop the release.
            if view.acceptsFirstResponder, window.firstResponder !== view { window.makeFirstResponder(view) }
            if downType == .rightMouseDown { view.rightMouseDown(with: down) } else { view.mouseDown(with: down) }
            if let queued = NSApp.nextEvent(matching: mask, until: .distantPast, inMode: .default, dequeue: true) {
                if upType == .rightMouseUp { view.rightMouseUp(with: queued) } else { view.mouseUp(with: queued) }
            }
        } else {
            // Through the app, so local event monitors (outside-click handling) see it too.
            NSApp.sendEvent(down)
            if let queued = NSApp.nextEvent(matching: mask, until: .distantPast, inMode: .default, dequeue: true) {
                NSApp.sendEvent(queued)
            }
        }
    }

    /// Puts an event at the back of the app's queue. Posting one stops the main run loop's
    /// current run when the app isn't in its event loop (`NSApp.run`): AppKit's way to hand the
    /// event to a loop that isn't reading events. Kore's host is always in it. A host that isn't,
    /// such as a test runner on a plain run loop, would have its main loop end and the process
    /// exit mid-run, so there the event is posted inside a short nested run that takes the stop.
    /// The last click's point, the view under it, and whether it skipped the app's dispatch.
    @MainActor package static var lastRoute = ""

    private static func enqueue(_ event: NSEvent) {
        if NSApp.isRunning {
            NSApp.postEvent(event, atStart: false)
            return
        }
        let main = CFRunLoopGetMain()
        CFRunLoopPerformBlock(main, CFRunLoopMode.defaultMode.rawValue) { NSApp.postEvent(event, atStart: false) }
        _ = CFRunLoopRunInMode(.defaultMode, 1, false)
    }

    /// A press, a pointer moved in steps (a run-loop pass between each, so gestures see motion),
    /// and a release over `target`. It drives SwiftUI drag gestures and AppKit tracking; a system
    /// drag session (`.onDrag`) needs the window server, so drops go through the target's action.
    package func drag(_ element: StoryElement, to target: StoryElement, steps: Int = 8) async throws {
        let (window, start) = try await aim(element)
        let (_, end) = try await aim(target)
        mouse(.leftMouseDown, at: start, in: window)
        for i in 1...max(steps, 1) {
            let t = CGFloat(i) / CGFloat(max(steps, 1))
            await pass()
            mouse(.leftMouseDragged, at: CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t), in: window)
        }
        await pass()
        mouse(.leftMouseUp, at: end, in: window)
        await pass()
    }

    /// Presses and releases at a window point, `count` times in a row (a double or triple
    /// click), through the app as a person's clicks come.
    package func click(at point: CGPoint, in window: NSWindow, count: Int = 1, modifiers: NSEvent.ModifierFlags = [], apart: Bool = false) async {
        for n in 1...max(count, 1) {
            if let down = mouseEvent(.leftMouseDown, at: point, in: window, clickCount: n, modifiers: modifiers) { NSApp.sendEvent(down) }
            if let up = mouseEvent(.leftMouseUp, at: point, in: window, clickCount: n, modifiers: modifiers) { NSApp.sendEvent(up) }
            if apart, n < count { await pass() }
        }
        await pass()
    }

    /// A press at one window point, the pointer moved there in steps (a run-loop pass between
    /// each), and a release at another: a drag between two places that aren't elements.
    /// `hold`: how long the button stays down at the end before the release (a person holding a
    /// drag past an edge while the view scrolls). With `until`, release once that condition holds,
    /// or after `hold` at most; the button stays pressed while the app makes progress.
    package func drag(
        from start: CGPoint, to end: CGPoint, in window: NSWindow, steps: Int = 12, clicks: Int = 1, hold: Duration = .zero,
        until held: (@MainActor () -> Bool)? = nil
    ) async {
        if let down = mouseEvent(.leftMouseDown, at: start, in: window, clickCount: clicks) { NSApp.sendEvent(down) }
        for i in 1...max(steps, 1) {
            let t = CGFloat(i) / CGFloat(max(steps, 1))
            await pass()
            mouse(.leftMouseDragged, at: CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t), in: window)
        }
        await pass()
        let release = ContinuousClock.now + hold
        while ContinuousClock.now < release {
            if held?() == true { break }
            await pass()
        }
        if let up = mouseEvent(.leftMouseUp, at: end, in: window, clickCount: clicks) { NSApp.sendEvent(up) }
        await pass()
    }

    // MARK: Pointer, as a person's mouse

    /// Clicks at the element (its centre, or `offset` from it), as a person's mouse does: the
    /// point checked to be the element's, and every event through AppKit's own dispatch and
    /// hit-testing, none handed to a view directly. The window is made key and main first, but
    /// the app isn't activated (the owner keeps focus), and an inactive app's window doesn't
    /// become key: the press is then a first click, the stricter case (checked 2026-10-29).
    package func pointerClick(_ element: StoryElement, count: Int = 1, offset: CGVector = .zero) async throws {
        let (window, point) = try await pointerAim(element, offset)
        await click(at: point, in: window, count: count, apart: true)
    }

    /// The same press, moved by `delta` (window space: y up) in steps and released.
    package func pointerDrag(_ element: StoryElement, by delta: CGVector, offset: CGVector = .zero, steps: Int = 12) async throws {
        let (window, start) = try await pointerAim(element, offset)
        await drag(from: start, to: CGPoint(x: start.x + delta.dx, y: start.y + delta.dy), in: window, steps: steps)
    }

    /// A press on the element that stays down, the point it landed on, for a drag looked at
    /// between moves or never let go: `moved` and `release` carry it on.
    package func press(_ element: StoryElement, offset: CGVector = .zero) async throws -> (window: NSWindow, point: CGPoint) {
        let (window, point) = try await pointerAim(element, offset)
        mouse(.leftMouseDown, at: point, in: window)
        return (window, point)
    }

    /// The pressed pointer moved to a window point, a run-loop pass before it.
    package func moved(to point: CGPoint, in window: NSWindow) async {
        await pass()
        mouse(.leftMouseDragged, at: point, in: window)
    }

    /// The press let go at a window point.
    package func release(at point: CGPoint, in window: NSWindow) async {
        await pass()
        mouse(.leftMouseUp, at: point, in: window)
        await pass()
    }

    /// The pointer moved with no button down.
    package func movedFree(to point: CGPoint, in window: NSWindow) async {
        mouse(.mouseMoved, at: point, in: window)
        await pass()
    }

    /// What a press at the element's point would land on instead of it, or nil when it's the
    /// element's. AppKit sees SwiftUI's content as its hosting view, so a SwiftUI view counts as
    /// hit when the view under the point is a SwiftUI view holding it: an AppKit view, another
    /// hosting view or the titlebar over it is caught; a SwiftUI overlay inside one hosting
    /// view shows only in what the press then does.
    package func cover(_ element: StoryElement, offset: CGVector = .zero) -> String? {
        guard let window = element.window, let frame = element.frame, let mine = element.registeredView else {
            return "\(element.id) has no frame"
        }
        let point = CGPoint(x: frame.midX + offset.dx, y: frame.midY + offset.dy)
        guard let root = window.contentView?.superview ?? window.contentView, let hit = root.hitTest(point) else {
            return "nothing at \(Int(point.x)),\(Int(point.y))"
        }
        if hit === mine || hit.isDescendant(of: mine) || (Self.isSwiftUI(hit) && mine.isDescendant(of: hit)) { return nil }
        return "\(Swift.type(of: hit)) at \(Self.describe(hit.convert(hit.bounds, to: nil)))"
    }

    private func pointerAim(_ element: StoryElement, _ offset: CGVector) async throws -> (NSWindow, CGPoint) {
        var (window, point) = try await aim(element)
        point.x += offset.dx
        point.y += offset.dy
        if !window.isKeyWindow { window.makeKey() }
        if !window.isMainWindow { window.makeMain() }
        await pass()
        if let cover = cover(element, offset: offset) { throw StoryFailure.expectation("\(element.id) is covered by \(cover)") }
        return (window, point)
    }

    /// Scrolls the list the element sits in, wherever in it the element is, by moving its scroll
    /// view: where a scroll gesture ends up, without the gesture. (Wheel and trackpad events built
    /// in the process don't reach SwiftUI's scroll views; the spike behind this showed none
    /// moving one.) The list reacts as to any scroll: lazy rows build, paging loads.
    package func scroll(_ element: StoryElement, to target: ScrollTarget) async throws {
        guard let scrollView = Self.scrollView(holding: element.registeredView), let document = scrollView.documentView else {
            throw StoryFailure.other("\(element.id) isn't in a scroll view")
        }
        let clip = scrollView.contentView
        // The clip's range: from above the content by the top inset (under the title bar) to
        // the content's end plus the bottom inset. A flipped document's top is the low end.
        func range() -> (low: CGFloat, high: CGFloat) {
            let insets = scrollView.contentInsets
            let low = -(document.isFlipped ? insets.top : insets.bottom)
            let high = document.bounds.height - clip.bounds.height + (document.isFlipped ? insets.bottom : insets.top)
            return (low, max(high, low))
        }
        func place() -> CGFloat {
            let (low, high) = range()
            switch target {
            case .top: return document.isFlipped ? low : high
            case .bottom: return document.isFlipped ? high : low
            case .by(let delta): return min(max(clip.bounds.origin.y + (document.isFlipped ? delta : -delta), low), high)
            }
        }
        try await liveScroll(scrollView, to: place())
        // A lazy list grows as rows build at the new place: an end is reached when it stays put.
        if case .by = target { return }
        for _ in 0..<20 {
            let y = place()
            if abs(y - clip.bounds.origin.y) < 0.5 { return }
            try await liveScroll(scrollView, to: y)
        }
    }

    /// A wheel turn over the element's centre, to the AppKit view under it as the window hands
    /// one on: `points` positive moves down the content. A scroll view of AppKit's own (the
    /// composer's text) takes it; SwiftUI's lists don't (see `scroll`).
    package func wheel(_ element: StoryElement, by points: CGFloat) async throws {
        let (window, point) = try await aim(element)
        guard let view = window.contentView?.hitTest(point),
            let wheel = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: points.isFinite ? Int32(max(min(-points, 10_000), -10_000)) : 0, wheel2: 0, wheel3: 0),
            let event = NSEvent(cgEvent: wheel)
        else { throw StoryFailure.other("can't turn the wheel over \(element.id)") }
        view.scrollWheel(with: event)
        await pass()
    }

    /// A sideways (and/or vertical) scroll over what shows of the element: a few continuous
    /// wheel events, in-process, as a mouse's or trackpad's deltas arrive. `dx` > 0 moves the view
    /// right (the content left).
    package func scrollSideways(_ element: StoryElement, dx: CGFloat, dy: CGFloat = 0) async throws {
        // A scroll view's document is wider or taller than the window: aim at what shows of it.
        guard let window = element.window, let content = window.contentView, let frame = element.frame else {
            throw StoryFailure.modelMissing("\(element.id)'s window")
        }
        let shown = frame.intersection(content.bounds)
        guard !shown.isEmpty, let view = content.hitTest(CGPoint(x: shown.midX, y: shown.midY)) else {
            throw StoryFailure.expectation("\(element.id) on screen")
        }
        for share in [0.25, 0.25, 0.25, 0.25] as [CGFloat] {
            guard let event = CGEvent(
                scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                wheel1: Int32((-dy * share).rounded()), wheel2: Int32((-dx * share).rounded()), wheel3: 0),
                let ns = NSEvent(cgEvent: event)
            else { throw StoryFailure.other("can't make a scroll event") }
            view.scrollWheel(with: ns)
            await pass()
        }
    }

    /// Text pasted into the focused text view, as ⌘V pastes it, from a pasteboard of the
    /// storyline's own: the owner's clipboard is never touched.
    package func paste(_ text: String) async throws {
        guard let view = try keyWindow().firstResponder as? NSTextView else { throw StoryFailure.other("no text in focus to paste into") }
        let board = NSPasteboard(name: NSPasteboard.Name(StoryHost.board.rawValue + "-paste"))
        board.clearContents()
        board.setString(text, forType: .string)
        defer { board.releaseGlobally() }
        guard view.readSelection(from: board) else { throw StoryFailure.other("the text in focus took no paste") }
        await pass()
    }

    /// Centres the element in its scroll view's visible part.
    private func bringIntoView(_ element: StoryElement, in scrollView: NSScrollView) async throws {
        guard let document = scrollView.documentView, let frame = element.frame else { return }
        let clip = scrollView.contentView
        let inDocument = document.convert(frame, from: nil)
        let insets = scrollView.contentInsets
        let visible = clip.bounds.height - insets.top - insets.bottom
        let low = -(document.isFlipped ? insets.top : insets.bottom)
        let high = max(document.bounds.height - clip.bounds.height + (document.isFlipped ? insets.bottom : insets.top), low)
        let y = document.isFlipped
            ? inDocument.midY - insets.top - visible / 2
            : inDocument.midY - insets.bottom - visible / 2
        // Its middle past a sideways edge (a tab past the strip's end): scrolled along too, as a
        // person scrolls the strip to it, wholly in view where it can be. Otherwise the pan is left
        // as it is at the move (nil), as before.
        var x: CGFloat?
        if document.bounds.width > clip.bounds.width + 0.5, inDocument.midX < clip.bounds.minX || inDocument.midX > clip.bounds.maxX {
            var along = inDocument.maxX > clip.bounds.maxX ? inDocument.maxX - clip.bounds.width : clip.bounds.minX
            if inDocument.minX < along { along = inDocument.minX }
            x = min(max(along, 0), document.bounds.width - clip.bounds.width)
        }
        try await liveScroll(scrollView, to: min(max(y, low), high), x: x)
    }

    /// Whether a frame (window coordinates) is inside the visible part of the element's scroll
    /// view, or of its window when it isn't in one.
    private static func inView(_ frame: CGRect, of element: StoryElement) -> Bool {
        let point = CGPoint(x: frame.midX, y: frame.midY)
        guard let scrollView = scrollView(holding: element.registeredView) else {
            return element.window?.contentView?.frame.contains(point) ?? false
        }
        let insets = scrollView.contentInsets
        var visible = scrollView.convert(scrollView.bounds, to: nil)
        visible.origin.y += insets.bottom
        visible.size.height -= insets.top + insets.bottom
        return visible.contains(point)
    }

    /// Moves the clip framed as a live scroll, as a gesture is, so the scroll view's owner takes
    /// the new place as the reader's own rather than putting its old one back.
    /// `x`: a sideways move too; nil keeps the clip's own at the move (a pinch's pan can change
    /// it in the pass before).
    private func liveScroll(_ scrollView: NSScrollView, to y: CGFloat, x: CGFloat? = nil) async throws {
        let clip = scrollView.contentView
        let center = NotificationCenter.default
        center.post(name: NSScrollView.willStartLiveScrollNotification, object: scrollView)
        // A pass before the move, as a scroller's drag goes: SwiftUI can put the offset back where
        // the interaction began when it begins in the same turn as the move.
        await pass()
        clip.scroll(to: CGPoint(x: x ?? clip.bounds.origin.x, y: y))
        scrollView.reflectScrolledClipView(clip)
        center.post(name: NSScrollView.didLiveScrollNotification, object: scrollView)
        await pass()
        center.post(name: NSScrollView.didEndLiveScrollNotification, object: scrollView)
        await pass()
    }

    // MARK: Keys

    /// One key, sent to the first place that takes it, in a real keypress's order (the input
    /// spike, 2026-10-21). The app's local event monitors see it first, as AppKit runs them
    /// before anything else (the editor's own keys, ⌘F ⌘S ⌘Z, are one). A key equivalent (⌘ or
    /// ⌃) they pass on then goes to the window's view tree, which SwiftUI's `.keyboardShortcut`
    /// needs, then to the menu item it matches, and last to the focused view as typed. Any
    /// other key goes through the app as typed.
    package func key(_ chord: KeyChord) async throws {
        try await key(chord, in: try keyWindow())
    }

    /// The same, to another of the app's windows (Welcome).
    package func key(_ chord: KeyChord, in window: NSWindow) async throws {
        StoryHost.touch("key \(chord)")
        guard let down = chord.event(.keyDown, in: window), let up = chord.event(.keyUp, in: window) else {
            throw StoryFailure.other("can't build the key \(chord)")
        }
        // The end of the event after each key, as between a person's keystrokes: what one key
        // set off (a selection, a binding's update) lands before the next.
        guard chord.isEquivalent else {
            NSApp.sendEvent(down)
            NSApp.sendEvent(up)
            return await pass()
        }
        if KeyGate.passesMonitors(down) {
            if !window.performKeyEquivalent(with: down), !menu(down, in: window) {
                // The monitors have seen it: straight to the window, not through the app again.
                window.sendEvent(down)
            }
        }
        NSApp.sendEvent(up)
        await pass()
    }

    /// Text typed into whatever has focus, a key per character. A line break is Return and a
    /// tab is Tab, as on a keyboard.
    package func type(_ text: String) async throws {
        for c in text {
            switch c {
            case "\n", "\r\n", "\r": try await key(.returnKey)
            case "\t": try await key(.tab)
            case " ": try await key(KeyChord(.space))
            default: try await key(KeyChord(.character(c)))
            }
        }
    }

    /// Modifiers pressed and released on their own (⌘ held for a hover's alternate state, say),
    /// as flags-changed events: the safe form of a modifier key (see `KeyChord`).
    package func flags(_ modifiers: NSEvent.ModifierFlags) throws {
        let window = try keyWindow()
        for flags in [modifiers, []] {
            if let event = NSEvent.keyEvent(
                with: .flagsChanged, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "",
                isARepeat: false, keyCode: Self.modifierCode(modifiers))
            {
                NSApp.sendEvent(event)
            }
        }
    }

    // MARK: Real input

    /// No synthetic event fires SwiftUI's `.onHover`, so hovering needs the real pointer.
    package func hover(_ element: StoryElement) async throws {
        guard let real else { throw StoryFailure.needsRealInput("hover \(element.id)") }
        let (window, point) = try await aim(element)
        try await real.move(to: point, in: window)
    }

    /// A click with the real pointer: for what only a real click shows.
    package func realClick(_ element: StoryElement, count: Int = 1) async throws {
        guard let real else { throw StoryFailure.needsRealInput("a real click on \(element.id)") }
        let (window, point) = try await aim(element)
        try await real.click(at: point, in: window, count: count)
    }

    /// A real key press, through the window server: a menu command's shortcut as the user
    /// presses it (focused-value commands answer only real focus). Needs `--real-keys`.
    package func realKey(_ chord: KeyChord) async throws {
        guard let real else { throw StoryFailure.needsRealInput("the real key \(chord)") }
        try await real.key(chord, in: try keyWindow())
    }

    /// Ends real input for the storyline: the cursor goes back, and so does the front.
    package func finish() { real?.finish() }

    // MARK: Building events

    private func keyWindow() throws -> NSWindow {
        guard let window = storyWindow() else { throw StoryFailure.other("the storyline has no window") }
        return window
    }

    /// A view of SwiftUI's own (its hosting views): SwiftUI takes a first click in a window
    /// that isn't key, and handles it only when the window delivers it.
    private static func isSwiftUI(_ view: NSView) -> Bool {
        Bundle(for: Swift.type(of: view)) == swiftUI
    }

    private static let swiftUI = Bundle(for: NSHostingView<EmptyView>.self)

    /// The element's window and centre, scrolled into view first when its list has it out of
    /// sight (as a person scrolls to what they click), and checked to be inside the window.
    private func aim(_ element: StoryElement) async throws -> (NSWindow, CGPoint) {
        StoryHost.touch(element.id.raw)
        // Aimed once it holds still: a list just changed (a row moved under another) puts its
        // views in place on a later pass, and a frame read before then is where the row was, not
        // where it's drawn and hit.
        let element = await settled(element)
        guard let window = element.window, var frame = element.frame else {
            throw StoryFailure.elementNotFound(element.id.raw, nearby: StoryRegistry.nearest(to: element.id.raw))
        }
        if !Self.inView(frame, of: element), let scrollView = Self.scrollView(holding: element.registeredView) {
            try await bringIntoView(element, in: scrollView)
            frame = element.frame ?? frame
        }
        let point = CGPoint(x: frame.midX, y: frame.midY)
        guard let content = window.contentView, content.frame.contains(point), Self.inView(frame, of: element), !frame.isEmpty else {
            throw StoryFailure.other("\(element.id) is outside its window (\(Self.describe(frame)) in \(Self.describe(window.contentView?.frame ?? .zero)))")
        }
        return (window, point)
    }

    /// The element once its window is laid out and its frame is the same over two passes (at
    /// most ten), looked up again each time: laying out can put it in a view of its own.
    private func settled(_ element: StoryElement) async -> StoryElement {
        var element = element, was: CGRect?
        for _ in 0..<10 {
            element.window?.contentView?.layoutSubtreeIfNeeded()
            element = element.window.flatMap { StoryElement(element.id, in: $0) } ?? StoryElement(element.id) ?? element
            guard let now = element.frame, now != was else { return element }
            was = now
            await pass()
        }
        return element
    }

    private func mouseEvent(
        _ type: NSEvent.EventType, at point: CGPoint, in window: NSWindow, clickCount: Int = 1, modifiers: NSEvent.ModifierFlags = []
    ) -> NSEvent? {
        NSEvent.mouseEvent(
            with: type, location: point, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: clickCount,
            pressure: type == .leftMouseUp || type == .rightMouseUp ? 0 : 1)
    }

    /// A trackpad's event at a window point, built in the process and handed to the app as one
    /// from the trackpad is (the monitors, then the window): a pinch's `magnify` step, or a
    /// two-finger scroll's (`scrollDY` > 0 moves down the content), with its phase (1 began,
    /// 2 changed, 4 ended) or its momentum's (1 begin, 2 continue, 3 end). Nothing is posted.
    package func trackpad(magnify: CGFloat? = nil, scrollDY: CGFloat = 0, phase: Int64 = 0, momentum: Int64 = 0,
                          at point: CGPoint, in window: NSWindow) throws {
        let event: CGEvent?
        if let magnify {
            event = CGEvent(source: nil)
            event?.type = CGEventType(rawValue: 29)!  // a gesture
            event?.setIntegerValueField(CGEventField(rawValue: 110)!, value: 8)  // its kind: zoom
            event?.setDoubleValueField(CGEventField(rawValue: 113)!, value: Double(magnify))
            event?.setIntegerValueField(CGEventField(rawValue: 132)!, value: phase)
        } else {
            event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: Int32((-scrollDY).rounded()), wheel2: 0, wheel3: 0)
            event?.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            event?.setIntegerValueField(CGEventField(rawValue: 99)!, value: phase)
            event?.setIntegerValueField(CGEventField(rawValue: 123)!, value: momentum)
        }
        guard let event else { throw StoryFailure.other("can't build a trackpad event") }
        // Its window (field 51), and the point in it from the window's top-left: the window's
        // location setter isn't public, but the test host may look it up (Kore never does).
        event.setIntegerValueField(CGEventField(rawValue: 51)!, value: Int64(window.windowNumber))
        guard let setter = Self.setWindowLocation else { throw StoryFailure.other("no CGEventSetWindowLocation to aim a trackpad event") }
        setter(event, CGPoint(x: point.x, y: window.frame.height - point.y))
        guard let ns = NSEvent(cgEvent: event), ns.window === window, hypot(ns.locationInWindow.x - point.x, ns.locationInWindow.y - point.y) < 1 else {
            throw StoryFailure.other("a trackpad event built in the process didn't land on its window's point")
        }
        NSApp.sendEvent(ns)
    }

    private static let setWindowLocation: (@convention(c) (CGEvent, CGPoint) -> Void)? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGEventSetWindowLocation") else { return nil }
        return unsafeBitCast(symbol, to: (@convention(c) (CGEvent, CGPoint) -> Void).self)
    }()

    private func mouse(_ type: NSEvent.EventType, at point: CGPoint, in window: NSWindow) {
        if let event = mouseEvent(type, at: point, in: window) { NSApp.sendEvent(event) }
    }

    /// The menu item a key equivalent matches. Items with a target are performed by the menu; an
    /// item that goes up the responder chain (Undo, Copy, Paste, Select All) goes to the first
    /// responder up the storyline window's chain that takes it, since AppKit would send it up the
    /// key window's.
    private func menu(_ event: NSEvent, in window: NSWindow) -> Bool {
        guard let main = NSApp.mainMenu else { return false }
        if let item = Self.item(in: main, matching: event), item.target == nil, let action = item.action,
            let target = Self.target(for: action, in: window)
        {
            // The item's own enabled state was last worked out for another window's responder:
            // the storyline window's own responder says whether it takes the action now.
            let valid = (target as? NSMenuItemValidation)?.validateMenuItem(item)
                ?? (target as? NSUserInterfaceValidations)?.validateUserInterfaceItem(item) ?? true
            if valid, NSApp.sendAction(action, to: target, from: item) { return true }
        }
        return main.performKeyEquivalent(with: event)
    }

    /// What takes a nil-targeted action for the window: the first responder or one up its chain
    /// (the window among them), then the window's delegate, the app and its delegate.
    /// `NSApp.target(forAction:to:from:)` hands back a target it's given whether or not it takes
    /// the action, and sending one an action it doesn't take raises (with the caret in a text
    /// field, Undo is the window's, not the field editor's).
    private static func target(for action: Selector, in window: NSWindow) -> AnyObject? {
        var responder = window.firstResponder
        while let current = responder {
            if current.responds(to: action) { return current }
            responder = current.nextResponder
        }
        let rest: [AnyObject?] = [window.delegate, NSApp, NSApp.delegate]
        return rest.lazy.compactMap { $0 }.first { $0.responds(to: action) }
    }

    private static func item(in menu: NSMenu, matching event: NSEvent) -> NSMenuItem? {
        let typed = (event.charactersIgnoringModifiers ?? "").lowercased()
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        for item in menu.items {
            if let sub = item.submenu, let found = Self.item(in: sub, matching: event) { return found }
            // An item sent up the responder chain is checked against the storyline window's
            // responder (`menu`), not by its last enabled state.
            guard item.isEnabled || item.target == nil, !item.keyEquivalent.isEmpty else { continue }
            var mask = item.keyEquivalentModifierMask.intersection([.command, .shift, .option, .control])
            // An uppercase equivalent implies ⇧.
            if item.keyEquivalent != item.keyEquivalent.lowercased() { mask.insert(.shift) }
            if item.keyEquivalent.lowercased() == typed, mask == flags { return item }
        }
        return nil
    }

    private static func scrollView(holding view: NSView?) -> NSScrollView? {
        var view = view
        while let v = view {
            if let scroll = v as? NSScrollView { return scroll }
            view = v.superview
        }
        return nil
    }

    private static func modifierCode(_ flags: NSEvent.ModifierFlags) -> UInt16 {
        if flags.contains(.command) { return 55 }
        if flags.contains(.shift) { return 56 }
        if flags.contains(.option) { return 58 }
        if flags.contains(.control) { return 59 }
        return 63
    }

    private static func describe(_ r: CGRect) -> String { "\(Int(r.minX)),\(Int(r.minY)) \(Int(r.width))×\(Int(r.height))" }

    /// The end of an event, as between a person's events: one turn of the app's event loop, so
    /// what the last event set off runs before the next, and AppKit closes the event as it does
    /// after each one it dispatches (an undo group per event: two presses are two undo steps).
    /// The driver hands its events to AppKit directly, so a marker event goes through the loop
    /// instead (or, should a loop of someone else's hold it, the end comes after a second). A
    /// host that isn't in the event loop (a test runner) gets a main-queue turn.
    private func pass() async {
        guard NSApp.isRunning else {
            return await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.async { done.resume() }
            }
        }
        Self.marks += 1
        let mark = Self.marks
        guard let marker = NSEvent.otherEvent(
            with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: 0, context: nil, subtype: Self.markerSubtype, data1: mark, data2: 0)
        else { return }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            let monitor = Box()
            let end = {
                guard let value = monitor.value else { return }
                NSEvent.removeMonitor(value)
                monitor.value = nil
                done.resume()
            }
            monitor.value = NSEvent.addLocalMonitorForEvents(matching: .applicationDefined) { event in
                guard event.subtype.rawValue == Self.markerSubtype, event.data1 == mark else { return event }
                end()
                return nil
            }
            NSApp.postEvent(marker, atStart: false)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { end() }
        }
    }

    private static var marks = 0
    /// The driver's own application-defined events.
    private static let markerSubtype: Int16 = 0x4B53

    private final class Box { var value: Any? }
}

/// Finished with its storyline, pass or fail: the cursor and the front app go back.
extension InputDriver: StoryFinishing {}

extension StoryContext {
    /// This storyline's input driver, made on first use (real input only with `--real-input`,
    /// or `--real-input-dry`).
    package var input: InputDriver {
        stash(InputDriver.self) {
            InputDriver(
                window: { [unowned self] in window },
                real: flags.realInput ? RealInput(keys: flags.realKeys, dry: flags.realInputDry) : nil)
        }
    }
}

/// Runs a key down through the app's local event monitors alone. They're called inside
/// `NSApp.sendEvent`, in no fixed order, before AppKit routes the key on, and there's no API for
/// running them apart. So the key goes through the app with the routing after them stopped:
/// AppKit offers a key equivalent to the main menu (set aside meanwhile for one that only takes
/// note) or hands the key to its window (whose `sendEvent`, swapped in by the storyline driver
/// only, holds it at the door). A key that gets that far wasn't taken by any monitor, and the
/// driver then offers it to the window's views first, as AppKit does for the key window.
@MainActor
enum KeyGate {
    // Read from AppKit's callbacks, which run on the main thread inside `passesMonitors`.
    nonisolated(unsafe) private static var held: NSEvent?
    nonisolated(unsafe) private static var passed = false

    static func passesMonitors(_ event: NSEvent) -> Bool {
        install()
        held = event
        passed = false
        let menu = NSApp.mainMenu
        NSApp.mainMenu = Door(title: "")
        NSApp.sendEvent(event)
        NSApp.mainMenu = menu
        held = nil
        return passed
    }

    /// Whether `event` is the held key, which stops wherever it got to.
    nonisolated fileprivate static func stops(_ event: NSEvent) -> Bool {
        guard let held, event.type == .keyDown, event.timestamp == held.timestamp, event.keyCode == held.keyCode else { return false }
        passed = true
        return true
    }

    /// The main menu while a key is held: it takes the key, and only notes that it came.
    private final class Door: NSMenu {
        override func performKeyEquivalent(with event: NSEvent) -> Bool { KeyGate.stops(event) }
    }

    private static var installed = false

    private static func install() {
        guard !installed else { return }
        installed = true
        guard let original = class_getInstanceMethod(NSWindow.self, #selector(NSWindow.sendEvent(_:))),
            let gated = class_getInstanceMethod(NSWindow.self, #selector(NSWindow.storyGatedSendEvent(_:)))
        else { return }
        method_exchangeImplementations(original, gated)
    }
}

extension NSWindow {
    /// `sendEvent` once `KeyGate` swaps it in: the held key stops here; everything else goes to
    /// the original (now under this selector).
    @objc fileprivate func storyGatedSendEvent(_ event: NSEvent) {
        if KeyGate.stops(event) { return }
        storyGatedSendEvent(event)
    }
}
