import AppKit

final class CanvasScrollView: NSScrollView {
    let canvas: CanvasView

    init(canvas: CanvasView) {
        self.canvas = canvas
        super.init(frame: .zero)
        documentView = canvas
        hasVerticalScroller = true
        hasHorizontalScroller = true
        autohidesScrollers = true
        scrollerStyle = .overlay
        drawsBackground = false
        contentView.drawsBackground = false
        // Since macOS 14 views draw outside their bounds; unclipped ones get a scroll-area-sized overdraw layer.
        clipsToBounds = true
        canvas.clipsToBounds = true
        canvas.scroller = self
    }

    required init?(coder: NSCoder) { fatalError() }

    var documentSize = NSSize.zero {
        didSet { fit() }
    }

    var restore: NSPoint?

    override func tile() {
        super.tile()
        fit()
        canvas.documentResized(canvas.frame.size)
        if let point = restore, contentView.bounds.height > 0 {
            restore = nil
            scroll(to: point)
        }
    }

    private func fit() {
        let size = NSSize(
            width: max(documentSize.width, contentView.bounds.width),
            height: max(documentSize.height, contentView.bounds.height))
        if canvas.frame.size != size {
            canvas.frame.size = size
            canvas.documentResized(size)
        }
    }

    var visible: NSRect { contentView.bounds }

    func scroll(to point: NSPoint) {
        let maxX = max(0, canvas.frame.width - contentView.bounds.width)
        let maxY = max(0, canvas.frame.height - contentView.bounds.height)
        contentView.scroll(to: NSPoint(x: min(max(point.x, 0), maxX), y: min(max(point.y, 0), maxY)))
        reflectScrolledClipView(contentView)
    }

    func reveal(_ rect: NSRect, inset: NSSize) {
        var origin = visible.origin
        let size = visible.size
        if rect.minX - inset.width < origin.x { origin.x = rect.minX - inset.width }
        if rect.maxX > origin.x + size.width { origin.x = rect.maxX - size.width }
        if rect.minY - inset.height < origin.y { origin.y = rect.minY - inset.height }
        if rect.maxY > origin.y + size.height { origin.y = rect.maxY - size.height }
        if origin != visible.origin { scroll(to: origin) }
    }
}

@MainActor final class CanvasPlace {
    var origin: NSPoint?
    var tree: (nodes: Int, expanded: Set<Int>, selected: Int?)?
}

class CanvasView: NSView {
    weak var scroller: CanvasScrollView?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func documentResized(_ size: NSSize) {}

    func point(_ event: NSEvent) -> NSPoint { convert(event.locationInWindow, from: nil) }

    var visible: NSRect { scroller?.visible ?? visibleRect }

    var pinches: Bool { true }
}
