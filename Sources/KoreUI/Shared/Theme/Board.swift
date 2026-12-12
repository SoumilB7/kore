import KoreModel
import SwiftUI

extension Size {
    enum Board {
        static let chip: CGFloat = 30
        static let chipBelow: CGFloat = 64
        static let card: CGFloat = 96
        static let full = CGSize(width: 420, height: 300)
        static let tileMin = CGSize(width: 140, height: 30)
        static let sectionMinWidth: CGFloat = 180
        static let header: CGFloat = 28
        static let gap: CGFloat = 8
        static let sectionGap: CGFloat = 1
        static let sectionGrab: CGFloat = 5.5
        static let grab: CGFloat = 4
        static let grip = CGSize(width: 6, height: 28)
        @MainActor static var slotButton: CGFloat { Zoom.pt(22) }
        static let slotDash: [CGFloat] = [4, 3]
        @MainActor static var tileHeader: CGFloat { Zoom.pt(30) }
        static let snapPull: CGFloat = 8
        static let keyStep: CGFloat = 32
        static let dropEdge: CGFloat = 0.25
        static let dropBand: CGFloat = 12
        static let tabEdge: CGFloat = 12
        static let tick = CGSize(width: 1.5, height: 5)
        static let liveFull = 4
        static let swatch: CGFloat = 8
        @MainActor static var headerButton: CGFloat { Zoom.pt(22) }
        static let excerpt = 600
    }
}

extension Theme {
    enum Board {
        static let ground = Color(hex: 0x212326)
        static let section = background
        static let tile = surface
        static let focusRing = accent.opacity(0.45)
        static let dropFill = commandFill
        static let dropLine = accentLine
        static let gutterHot = accent
        static let grip = secondary
        static let gripHot = accent
        static let slotLine = Color(hex: 0xBED7EB).opacity(0.22)
        static let slotLineHover = Color(hex: 0xBED7EB).opacity(0.38)
        static let roomLine = accentLine
        static let dragged: Double = 0.4
        static let structureDim: Double = 0.35

        static func swatch(_ swatch: Swatch) -> Color {
            switch swatch {
            case .b200: Blue.b200
            case .b300: Blue.b300
            case .b400: Blue.b400
            case .b600: Blue.b600
            case .neutral: secondary
            }
        }
    }
}
