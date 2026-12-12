import AppKit
import Observation
import SwiftUI

@MainActor @Observable
package final class NetPopupHost {
    package static let shared = NetPopupHost()

    enum Edge { case leading, trailing, center }

    @ObservationIgnored private var host: NSView?
    @ObservationIgnored private weak var owner: NSWindow?
    @ObservationIgnored private weak var anchor: NSView?
    @ObservationIgnored private weak var below: NSView?
    @ObservationIgnored package private(set) var placements = 0
    @ObservationIgnored private var monitor: Any?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var point = CGPoint.zero
    @ObservationIgnored private var edge = Edge.trailing
    @ObservationIgnored private var onClose: (() -> Void)?
    private(set) var showing: String?

    func show(_ id: String, _ view: some View, in window: NSWindow, under anchor: NSView?, below: NSView? = nil, edge: Edge = .trailing, modal: Bool = false, onClose: (() -> Void)? = nil) {
        close()
        OptionsMenu.shared.close()
        guard let content = window.contentView else { return }
        owner = window
        self.anchor = anchor
        self.below = below
        self.edge = edge
        self.onClose = onClose
        showing = id
        if let hung = hangPoint(in: content) {
            point = hung
        } else {
            let top = content.isFlipped ? Size.titleRow + Space.xs : content.bounds.maxY - Size.titleRow - Space.xs
            point = edge == .center ? CGPoint(x: content.bounds.midX, y: top) : CGPoint(x: content.bounds.maxX - Space.xl, y: top)
            if edge == .leading { self.edge = .trailing }
        }
        NetPopupRoom.shared.measure(below: point, in: content)
        let hosting = NSHostingView(rootView: view.environment(\.colorScheme, .dark).environment(\.insideNetPopup, true).onGeometryChange(for: CGSize.self) { $0.size } action: { [weak self] size in
            self?.place(size)
        })
        host = hosting
        content.addSubview(hosting)
        hosting.layoutSubtreeIfNeeded()
        place(hosting.fittingSize)
        monitor = WindowEvents.monitor([.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
            guard let self, let host = self.host else { return event }
            if event.type == .keyDown {
                if event.keyCode == 53, !modal, !OptionsMenu.shared.isOpen, !self.editing(in: host) { self.close(); return nil }
                return event
            }
            guard !modal, !OptionsMenu.shared.holds(event) else { return event }
            if event.window === self.owner, let anchor = self.anchor, anchor.bounds.contains(anchor.convert(event.locationInWindow, from: nil)) { return event }
            if event.window !== self.owner || !host.bounds.contains(host.convert(event.locationInWindow, from: nil)) { self.close() }
            return event
        }
        for name in [NSWindow.willCloseNotification, NSWindow.willMiniaturizeNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.close() }
            })
        }
        observers.append(NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.replace() }
        })
    }

    private func replace() {
        guard let host, anchor?.window === owner, let content = owner?.contentView, let hung = hangPoint(in: content) else { return close() }
        guard hung != point else { return }
        point = hung
        NetPopupRoom.shared.measure(below: point, in: content)
        place(host.frame.size)
    }

    private func hangPoint(in content: NSView) -> CGPoint? {
        guard let anchor, anchor.window === content.window else { return nil }
        let bounds = content.convert(anchor.convert(anchor.bounds, to: nil), from: nil)
        let under = below.flatMap { $0.window === content.window ? content.convert($0.convert($0.bounds, to: nil), from: nil) : nil } ?? bounds
        let x = edge == .leading ? bounds.minX : edge == .center ? bounds.midX : bounds.maxX
        let y = content.isFlipped ? under.maxY + Space.xs : under.minY - Space.xs
        return CGPoint(x: x.rounded(), y: y.rounded())
    }

    private func place(_ size: CGSize) {
        guard let host, let content = owner?.contentView else { return }
        let size = CGSize(width: max(size.width, 1).rounded(.up), height: max(size.height, 1).rounded(.up))
        let x = switch edge {
        case .leading: point.x
        case .trailing: point.x - size.width
        case .center: point.x - size.width / 2
        }
        let origin = CGPoint(x: x, y: point.y)
        let frame = OptionsMenu.fitting(point: origin, size: size, bounds: content.bounds, flipped: content.isFlipped)
        if host.frame != frame {
            host.frame = frame
            placements += 1
        }
    }

    package func close() {
        guard host != nil || monitor != nil else { return }
        host?.removeFromSuperview()
        host = nil
        owner = nil
        anchor = nil
        below = nil
        showing = nil
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        let onClose = onClose
        self.onClose = nil
        onClose?()
    }

    func isShowing(_ id: String) -> Bool { showing == id }

    private func editing(in host: NSView) -> Bool {
        guard let responder = owner?.firstResponder as? NSText else { return false }
        return responder.isDescendant(of: host)
    }

    var window: NSWindow? { owner }
    package var frame: CGRect? { host?.frame }
}

@MainActor @Observable
final class NetPopupRoom {
    static let shared = NetPopupRoom()
    private(set) var height: CGFloat = .infinity

    func measure(below point: CGPoint, in content: NSView) {
        let room = content.isFlipped ? content.bounds.maxY - point.y : point.y - content.bounds.minY
        let next = max(Size.Net.row * 4, room - Space.sm)
        if next != height { height = next }
    }
}

@MainActor
enum NetAnchors {
    private static let icons = NSMapTable<NSWindow, NSView>.weakToWeakObjects()

    static func icon(_ view: NSView) {
        guard let window = view.window else { return }
        icons.setObject(view, forKey: window)
    }

    static func icon(in window: NSWindow) -> NSView? { icons.object(forKey: window) }
}
