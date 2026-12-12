import AppKit
import SwiftUI

@MainActor
package enum WindowSight {
    package static var offscreenShows = false

    static func shows(_ window: NSWindow) -> Bool { offscreenShows || window.occlusionState.contains(.visible) }
}

struct HiddenTabKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var hiddenTab: Bool {
        get { self[HiddenTabKey.self] }
        set { self[HiddenTabKey.self] = newValue }
    }
}

final class Frozen<Value>: ObservableObject {
    private var kept: Value?
    private var keptEpoch = 0

    func callAsFunction(_ hidden: Bool, epoch: Int = 0, _ live: () -> Value) -> Value {
        guard hidden else {
            kept = nil
            return live()
        }
        if let kept, keptEpoch == epoch { return kept }
        keptEpoch = epoch
        let value = live()
        kept = value
        return value
    }
}

extension View {
    // The layer host doesn't inherit the SwiftUI environment; style the content fully first.
    func pulse(low: Double, period: TimeInterval, easing: CAMediaTimingFunctionName = .linear) -> some View {
        Pulse(content: self, low: low, period: period, easing: easing)
    }
}

private struct Pulse<Content: View>: View {
    let content: Content
    let low: Double
    let period: TimeInterval
    let easing: CAMediaTimingFunctionName
    @Environment(\.hiddenTab) private var hidden
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if hidden || reduceMotion {
            content
        } else {
            OwnLayer(content: content, animation: fade)
        }
    }

    private var fade: LayerAnimation {
        LayerAnimation(keyPath: "opacity", from: 1, to: low, duration: period,
                       autoreverses: true, easing: easing)
    }
}
