import AppKit
import SwiftUI

struct OpenedMessageText: NSViewRepresentable {
    let text: String
    var color = Theme.text
    let key: String
    let box: Held<CGRect>
    var style = SelectionStyle.body
    var lines = Layout.Timeline.openedLines
    var keeps: (@MainActor () -> Bool)?
    let close: () -> Void

    @MainActor static var opening: String?

    func makeNSView(context: Context) -> OpenedMessageView {
        let view = OpenedMessageView()
        view.key = key
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: OpenedMessageView, context: Context) {
        view.box = box
        view.close = close
        view.keeps = keeps
        view.style = style
        view.lines = lines
        view.show(text, color: NSColor(color))
        if view.window != nil { OpenedTexts.shown(view) }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: OpenedMessageView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 1 else { return nil }
        return CGSize(width: width, height: nsView.fittingHeight(width: width))
    }

    static func dismantleNSView(_ view: OpenedMessageView, coordinator: ()) { view.closeDown() }
}

final class OpenedMessageView: NSScrollView {
    let textView = OpenedTextView(usingTextLayoutManager: false)
    var box = Held(CGRect.zero)
    var close: () -> Void = {}
    var keeps: (@MainActor () -> Bool)?
    var style = SelectionStyle.body
    var lines = Layout.Timeline.openedLines
    var key = ""
    private weak var before: NSResponder?
    private var monitor: Any?
    private var zoom: CGFloat = 0
    private var closing = false

    init() {
        super.init(frame: .zero)
        let text = textView
        text.close = { [weak self] in self?.closeSoon() }
        text.keysLeft = { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.keeps?() != true else { return }
                    self.closeSoon()
                }
            }
        }
        text.isEditable = false
        text.isSelectable = true
        text.isRichText = false
        text.importsGraphics = false
        text.usesFontPanel = false
        text.drawsBackground = false
        text.textContainerInset = .zero
        text.textContainer?.lineFragmentPadding = 0
        text.textContainer?.widthTracksTextView = true
        text.layoutManager?.allowsNonContiguousLayout = true
        text.isHorizontallyResizable = false
        text.isVerticallyResizable = true
        text.minSize = .zero
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        text.autoresizingMask = [.width]
        text.selectedTextAttributes = [.backgroundColor: NSColor(Theme.Selection.active)]
        text.unregisterDraggedTypes()
        documentView = text
        hasVerticalScroller = true
        hasHorizontalScroller = false
        autohidesScrollers = true
        scrollerStyle = .overlay
        verticalScrollElasticity = .none
        automaticallyAdjustsContentInsets = false
        contentInsets = NSEdgeInsets()
        contentView.automaticallyAdjustsContentInsets = false
        drawsBackground = false
        contentView.drawsBackground = false
        // Off: SwiftUI's lazy stack takes this clip's bounds changes for its own scroll and blanks the transcript.
        contentView.postsBoundsChangedNotifications = false
        borderType = .noBorder
    }

    required init?(coder: NSCoder) { nil }

    func show(_ string: String, color: NSColor) {
        let scale = Zoom.shared.scale
        guard string != textView.string || scale != zoom || textView.textColor != color || shownStyle != style else { return }
        zoom = scale
        shownStyle = style
        textView.textStorage?.setAttributedString(style.attributed(AttributedString(string), zoom: scale))
        textView.textColor = color
        invalidateIntrinsicContentSize()
    }

    private var shownStyle: SelectionStyle?

    var lineHeight: CGFloat { style == .body ? MessageText.lineHeight : style.lineHeight(zoom: Zoom.shared.scale) }

    func fittingHeight(width: CGFloat) -> CGFloat {
        let line = lineHeight
        let cap = (line * CGFloat(lines)).rounded(.up)
        guard let layout = textView.layoutManager, let container = textView.textContainer else { return cap }
        if abs(container.size.width - width) > 0.5 { container.size = NSSize(width: width, height: .greatestFiniteMagnitude) }
        layout.ensureLayout(forBoundingRect: NSRect(x: 0, y: 0, width: width, height: cap + line), in: container)
        return min(cap, layout.usedRect(for: container).height.rounded(.up))
    }

    override func scrollWheel(with event: NSEvent) {
        guard let document = documentView, abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX) else { return super.scrollWheel(with: event) }
        let clip = contentView
        let step = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * lineHeight
        let (low, high) = (document.frame.minY, max(document.frame.minY, document.frame.maxY - clip.bounds.height))
        let y = min(max(clip.bounds.minY - step, low), high)
        guard abs(y - clip.bounds.minY) > 0.1 else { return super.scrollWheel(with: event) }
        clip.scroll(to: CGPoint(x: clip.bounds.minX, y: y))
        reflectScrolledClipView(clip)
        flashScrollers()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else {
            OpenedTexts.gone(self)
            return
        }
        OpenedTexts.shown(self)
        if OpenedMessageText.opening == key {
            OpenedMessageText.opening = nil
            before = window.firstResponder
            window.makeFirstResponder(textView)
        }
        guard monitor == nil else { return }
        monitor = WindowEvents.monitor([.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self, let window = self.window, event.window === window, let content = window.contentView else { return event }
            let point = CGPoint(x: event.locationInWindow.x, y: content.bounds.height - event.locationInWindow.y)
            if !self.box.value.contains(point), !TranscriptFind.barFrame.contains(point) { self.closeSoon() }
            return event
        }
    }

    func closeSoon() {
        guard !closing else { return }
        closing = true
        DispatchQueue.main.async { [close] in close() }
    }

    func closeDown() {
        closing = true
        OpenedTexts.gone(self)
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        guard let window, window.firstResponder === textView else { return }
        let before = before
        DispatchQueue.main.async { [weak window] in
            guard let window else { return }
            if let before, (before as? NSView)?.window === window { window.makeFirstResponder(before) } else { window.makeFirstResponder(nil) }
        }
    }
}

final class OpenedTextView: NSTextView {
    var close: () -> Void = {}
    var keysLeft: () -> Void = {}

    override func cancelOperation(_ sender: Any?) { close() }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        keysLeft()
        return true
    }

    override func copy(_ sender: Any?) {
        let range = selectedRange()
        guard range.length > 0 else { return }
        let board = TranscriptSelection.pasteboard
        board.clearContents()
        board.setString((string as NSString).substring(with: range), forType: .string)
    }

    override func menu(for event: NSEvent) -> NSMenu? { nil }
}
