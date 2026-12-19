import AppKit
import SwiftUI

@MainActor
final class StripScroller: ObservableObject {
    var moved: ((TabStrip.Scroll) -> Void)?
    private weak var view: NSScrollView?
    private var observers: [NSObjectProtocol] = []

    var scroll: TabStrip.Scroll {
        guard let clip = view?.contentView else { return TabStrip.Scroll() }
        return TabStrip.Scroll(offset: clip.bounds.minX, visible: clip.bounds.width)
    }

    var content: CGFloat { view?.documentView?.frame.width ?? 0 }

    func scroll(to x: CGFloat) {
        guard let view else { return }
        let clip = view.contentView
        clip.scroll(to: NSPoint(x: x, y: clip.bounds.minY))
        view.reflectScrolledClipView(clip)
    }

    var kept: (chip: UUID, x: CGFloat, from: CGFloat)?

    func keep(_ chip: UUID, of strip: TabStrip) {
        guard let k = strip.chips.firstIndex(where: { $0.id == chip }) else { return }
        kept = (chip, strip.chipMinX(k) - scroll.offset, scroll.offset)
    }

    func keepsPlace(in strip: TabStrip) -> Bool {
        guard let kept else { return false }
        self.kept = nil
        let go: @MainActor @Sendable () -> Void = { [weak self] in
            guard let self, let x = strip.offset(keeping: kept.chip, at: kept.x, from: kept.from), abs(x - self.scroll.offset) >= 0.5 else { return }
            self.scroll(to: x)
        }
        if content >= strip.content - 0.5 { go() } else { DispatchQueue.main.async(execute: go) }
        return true
    }

    fileprivate func detach() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        view = nil
    }

    fileprivate func attach(_ view: NSScrollView) {
        guard view !== self.view else { return }
        detach()
        self.view = view
        let clip = view.contentView
        clip.postsBoundsChangedNotifications = true
        clip.postsFrameChangedNotifications = true
        observers = [NSView.boundsDidChangeNotification, NSView.frameDidChangeNotification].map { name in
            NotificationCenter.default.addObserver(forName: name, object: clip, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.moved?(self.scroll)
                }
            }
        }
        moved?(scroll)
    }

    struct Finder: NSViewRepresentable {
        let scroller: StripScroller

        func makeNSView(context: Context) -> NSView { Probe(scroller) }
        func updateNSView(_ nsView: NSView, context: Context) {}

        static func dismantleNSView(_ nsView: NSView, coordinator: ()) {
            (nsView as? Probe)?.scroller.detach()
        }

        private final class Probe: NSView {
            let scroller: StripScroller
            init(_ scroller: StripScroller) {
                self.scroller = scroller
                super.init(frame: .zero)
            }

            required init?(coder: NSCoder) { nil }

            override func viewDidMoveToWindow() {
                super.viewDidMoveToWindow()
                if let scroll = enclosingScrollView { scroller.attach(scroll) }
            }

            override func hitTest(_ point: NSPoint) -> NSView? { nil }
        }
    }
}

extension TabStrip {
    func offset(keeping chip: UUID, at x: CGFloat, from offset: CGFloat) -> CGFloat? {
        guard let k = chips.firstIndex(where: { $0.id == chip }) else { return nil }
        if offset < 0.5 { return 0 }
        return min(max(chipMinX(k) - x, 0), max(0, content - visible))
    }
}
