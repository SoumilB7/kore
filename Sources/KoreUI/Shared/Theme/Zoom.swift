import AppKit
import Observation
import SwiftUI

@MainActor @Observable
final class Zoom {
    static let shared = Zoom()
    private static let key = "zoom"
    static let range: ClosedRange<CGFloat> = 0.7...1.8
    static let step: CGFloat = 0.1
    static let willChange = Notification.Name("ZoomWillChange")

    private(set) var scale: CGFloat
    @ObservationIgnored private let persist: (CGFloat) -> Void
    @ObservationIgnored private(set) var commits = 0

    init(saved: CGFloat = CGFloat(UserDefaults.standard.double(forKey: Zoom.key)),
         persist: @escaping (CGFloat) -> Void = { UserDefaults.standard.set($0, forKey: Zoom.key) }) {
        scale = saved == 0 ? 1 : Self.bounded(saved) ?? 1
        self.persist = persist
    }

    func zoomIn() { set(scale + Self.step) }
    func zoomOut() { set(scale - Self.step) }
    func reset() { set(1) }

    static func bounded(_ value: CGFloat) -> CGFloat? {
        guard value.isFinite else { return nil }
        return min(max(value, range.lowerBound), range.upperBound)
    }

    @discardableResult
    func commitPinch(_ value: CGFloat) -> Bool {
        guard let value = Self.bounded(value), abs(value - scale) > 0.0001 else { return false }
        NotificationCenter.default.post(name: Self.willChange, object: self)
        scale = value
        commits += 1
        persist(value)
        return true
    }

    nonisolated static func pt(_ length: CGFloat, scale: CGFloat) -> CGFloat { length * scale }
    nonisolated static func pt(_ size: CGSize, scale: CGFloat) -> CGSize { CGSize(width: size.width * scale, height: size.height * scale) }
    static func pt(_ length: CGFloat) -> CGFloat { pt(length, scale: shared.scale) }
    static func pt(_ size: CGSize) -> CGSize { pt(size, scale: shared.scale) }

    nonisolated static func titleRow(bar: CGFloat, scale: CGFloat) -> CGFloat { bar + max(0, tabBase * (scale - 1)) }
    nonisolated static let tabBase: CGFloat = 30
    nonisolated static let terminalBase: CGFloat = 12

    private func set(_ value: CGFloat) {
        guard value.isFinite else { return }
        commitPinch((value * 10).rounded() / 10)
    }
}

extension Font {
    @MainActor static func kore(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size * Zoom.shared.scale, weight: weight)
    }

    @MainActor static func koreMono(_ size: CGFloat = 12) -> Font {
        koreMono(size, zoom: Zoom.shared.scale)
    }

    // Font.custom(size:) rounds to whole points; use the exact NSFont size so selection layout matches.
    static func koreMono(_ size: CGFloat, zoom: CGFloat) -> Font {
        .custom("Menlo", fixedSize: size * zoom)
    }
}

@MainActor
package enum StoryZoom {
    package static var scale: CGFloat { Zoom.shared.scale }
    package static func reset() { if Zoom.shared.scale != 1 { Zoom.shared.reset() } }
}
