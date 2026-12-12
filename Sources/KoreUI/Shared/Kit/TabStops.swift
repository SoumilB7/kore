import AppKit
import Observation
import SwiftUI

@MainActor @Observable
final class TabStops {
    struct Stop: Equatable, Sendable {
        let id: String
        let after: String?
    }

    @ObservationIgnored private(set) var order: [Stop] = []
    private(set) var current: String?
    private(set) var presses = 0

    func update(_ stops: [Stop]) {
        order = stops
        guard let current, !stops.contains(where: { $0.id == current }) else { return }
        self.current = stops.first { $0.after == current }?.id
    }

    func move(_ step: Int) {
        guard !order.isEmpty else { return current = nil }
        let index = current.flatMap { id in order.firstIndex { $0.id == id } }
        let next = index.map { (($0 + step) % order.count + order.count) % order.count } ?? (step > 0 ? 0 : order.count - 1)
        current = order[next].id
    }

    func clear() { current = nil }

    func press() -> Bool {
        guard current != nil else { return false }
        presses += 1
        return true
    }

    func handle(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
        switch event.keyCode {
        case 48:
            move(event.modifierFlags.contains(.shift) ? -1 : 1)
            return true
        case 36, 76, 49: return press()
        default: return false
        }
    }
}

private struct TabStopKey: PreferenceKey {
    static let defaultValue: [TabStops.Stop] = []
    static func reduce(value: inout [TabStops.Stop], nextValue: () -> [TabStops.Stop]) { value += nextValue() }
}

extension View {
    func tabStops(_ stops: TabStops) -> some View {
        environment(stops).onPreferenceChange(TabStopKey.self) { value in
            MainActor.assumeIsolated { stops.update(value) }
        }
    }

    func tabStop(
        _ id: StoryID, after: StoryID? = nil, skipped: Bool = false, radius: CGFloat = Radius.chip,
        action: @escaping @MainActor () -> Void
    ) -> some View {
        modifier(TabStop(id: id, after: after, skipped: skipped, radius: radius, action: action))
    }
}

private struct TabStop: ViewModifier {
    let id: StoryID
    let after: StoryID?
    let skipped: Bool
    let radius: CGFloat
    let action: @MainActor () -> Void
    @Environment(TabStops.self) private var stops: TabStops?
    @Environment(\.isEnabled) private var isEnabled

    func body(content: Content) -> some View {
        let isEnabled = isEnabled && !skipped
        let ringed = isEnabled && stops?.current == id.raw
        content
            .overlay {
                if ringed {
                    RoundedRectangle(cornerRadius: radius + Space.xxs)
                        .strokeBorder(Theme.accentLine, lineWidth: Stroke.hairline)
                        .padding(-Space.xxs)
                }
            }
            .preference(key: TabStopKey.self, value: isEnabled ? [TabStops.Stop(id: id.raw, after: after?.raw)] : [])
            .onChange(of: stops?.presses) { if ringed { action() } }
            .background(StoryAnchor(id: ringed ? id.part(.focus).raw : nil, press: nil))
    }
}
