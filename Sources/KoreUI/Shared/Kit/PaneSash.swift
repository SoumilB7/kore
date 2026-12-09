import AppKit
import SwiftUI

struct PaneSash: View {
    enum Edge { case leading, trailing }

    @Binding var width: CGFloat
    let range: ClosedRange<CGFloat>
    var edge = Edge.leading
    let dragging: (Bool) -> Void
    let reset: () -> Void
    @GestureState private var pressed = false
    @StateObject private var hot = Local(false)
    @StateObject private var held = Local(false)
    @StateObject private var start = Held<CGFloat?>(nil)
    @StateObject private var cut = Held(false)
    @StateObject private var hover = Held<Task<Void, Never>?>(nil)
    @StateObject private var watch = SashDragWatch()

    var body: some View {
        let hit = Layout.Explorer.sashHit
        Color.clear
            .frame(width: hit)
            .frame(maxHeight: .infinity)
            .overlay { Rectangle().fill(hot.value || held.value ? Theme.accentLine : Theme.border).frame(width: Stroke.hairline) }
            .contentShape(Rectangle())
            .pointerStyle(.columnResize)
            .overlay { if held.value { SashDragCursor(style: .columnResize) } }
            .allowsWindowActivationEvents(true)
            .onHover { inside in
                hover.value?.cancel()
                SashPointer.over = inside
                if inside {
                    hover.value = Task {
                        try? await Task.sleep(for: .seconds(Motion.sashHover))
                        if !Task.isCancelled { hot.value = true }
                    }
                } else {
                    hot.value = false
                }
            }
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .updating($pressed) { _, pressed, _ in pressed = true }
                    .onChanged { drag in
                        if start.value == nil { begin(at: drag.translation.width) }
                        width = Self.width(base: start.value ?? width, moved: drag.translation.width, edge: edge, range: range)
                    }
                    .onEnded { _ in end() }
            )
            // SwiftUI can drop a drag without calling onEnded; reset pressed state here.
            .onChange(of: pressed) { _, now in
                guard !now else { return }
                end()
                cut.value = false
            }
            .onDisappear {
                end()
                if SashPointer.over { SashPointer.over = false }
            }
            .onTapGesture(count: 2, perform: reset)
            .onAppear { if DevBench.isOn { Self.benched = drive } }
            .padding(.horizontal, -(hit - Stroke.hairline) / 2)
            .zIndex(2)
    }

    static func width(base: CGFloat, moved: CGFloat, edge: Edge, range: ClosedRange<CGFloat>) -> CGFloat {
        min(max(edge == .leading ? base + moved : base - moved, range.lowerBound), range.upperBound)
    }

    @MainActor static var benched: ((CGFloat?) -> Void)?

    private func drive(_ moved: CGFloat?) {
        guard let moved else { return end() }
        if start.value == nil { begin(at: 0) }
        width = Self.width(base: start.value ?? width, moved: moved, edge: edge, range: range)
    }

    private func begin(at moved: CGFloat) {
        start.value = cut.value ? (edge == .leading ? width - moved : width + moved) : width
        cut.value = false
        held.value = true
        dragging(true)
        watch.start {
            cut.value = true
            end()
        }
    }

    private func end() {
        guard start.value != nil else { return }
        start.value = nil
        held.value = false
        watch.stop()
        dragging(false)
    }
}

extension View {
    func heldBesideSash(_ width: CGFloat?, pane: PaneSash.Edge = .leading) -> some View {
        frame(width: width, alignment: .leading)
            .frame(minWidth: 0, maxWidth: .infinity, alignment: width == nil || pane == .trailing ? .leading : .trailing)
    }
}

struct SashDragCursor: View {
    let style: PointerStyle

    var body: some View {
        Color.clear.frame(width: 16384, height: 16384).contentShape(Rectangle()).pointerStyle(style)
    }
}

@MainActor
enum SashPointer {
    static var over = false
}

@MainActor
final class SashDragWatch: ObservableObject {
    private var monitor: Any?
    private var observers: [NSObjectProtocol] = []

    func start(_ over: @escaping @MainActor () -> Void) {
        stop()
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown]) { event in
            MainActor.assumeIsolated { over() }
            return event
        }
        let center = NotificationCenter.default
        for name in [NSWindow.didResignKeyNotification, NSApplication.didResignActiveNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in MainActor.assumeIsolated { over() } })
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
    }
}
