import SwiftUI
import KoreModel

extension Theme {
    enum TabGroups {
        static func color(_ color: TabGroupColor) -> Color {
            switch color {
            case .grey: Color(hex: 0x9AA4AD)
            case .blue: Color(hex: 0x6FA8DC)
            case .teal: Color(hex: 0x5FB5AE)
            case .green: Color(hex: 0x7DBE8B)
            case .sand: Color(hex: 0xCDB173)
            case .orange: Color(hex: 0xDE9467)
            case .rose: Color(hex: 0xDC7F92)
            case .violet: Color(hex: 0xA390D8)
            }
        }
        static func wash(_ color: TabGroupColor, hovered: Bool) -> Color { Self.color(color).opacity(hovered ? 0.24 : 0.15) }
        static func line(_ color: TabGroupColor) -> Color { Self.color(color).opacity(0.85) }
        static func count(_ color: TabGroupColor) -> Color { Self.color(color).opacity(0.75) }
        static func target(_ color: TabGroupColor) -> Color { Self.color(color) }
        static func targetFill(_ color: TabGroupColor) -> Color { Self.color(color).opacity(0.1) }
        static let working = Theme.text.opacity(0.85)
        static let waiting = Theme.warning
    }
}

extension Size {
    enum TabGroup {
        @MainActor static var chipHeight: CGFloat { Zoom.pt(22) }
        @MainActor static var chipPadding: CGFloat { Zoom.pt(9) }
        @MainActor static var dotChip: CGFloat { Zoom.pt(22) }
        @MainActor static var dot: CGFloat { Zoom.pt(8) }
        @MainActor static var point: CGFloat { Zoom.pt(6) }
        static let line: CGFloat = 2
        static let lineInset: CGFloat = 4
        @MainActor static var swatch: CGFloat { Zoom.pt(16) }
        static let swatchRing: CGFloat = 3
        @MainActor static var popupWidth: CGFloat { Zoom.pt(250) }
        @MainActor static var field: CGFloat { Zoom.pt(28) }
        static let dwell: Duration = .milliseconds(300)
    }
}
