import SwiftUI

extension Theme {
    static let contextTrack = timelineLine
    static let contextRingTrack = border

    static func contextArc(_ fraction: Double, threshold: Double? = nil) -> Color {
        if let threshold { return fraction >= threshold - 0.1 ? warning : secondary }
        return fraction >= 0.9 ? danger : fraction >= 0.75 ? warning : secondary
    }

    static let contextNotch = accent
}

extension Size {
    static let contextRing: CGFloat = 16
    static let contextRingStroke: CGFloat = 2
    static let contextRingTrack: CGFloat = 1
    static let contextCardLead: CGFloat = -6
    static let contextCardGap: CGFloat = 8
    static let contextCardMinWidth: CGFloat = 200
    static let contextTrack = (rest: CGFloat(2), intent: CGFloat(4))
    static let contextTrackRow: CGFloat = 12
    static let contextNotch = (rest: CGSize(width: 1.5, height: 8), intent: CGSize(width: 4, height: 12))
    static let contextKnobRing: CGFloat = 1.5
    static let contextSnap = (dot: CGFloat(2), drop: CGFloat(5))
    static let contextTrackEnd = CGSize(width: 1.5, height: 6)
    @MainActor static var contextCardLine: CGFloat { Zoom.pt(18) }
    static let contextTick: CGFloat = 1.5
    static let contextTickCut: CGFloat = 1
}

extension Glyph {
    @MainActor static var contextCompress: Font { .kore(7, .semibold) }
    @MainActor static var contextReadout: Font { .kore(8, .semibold) }
}

extension Motion {
    static let contextArc = Animation.easeOut(duration: 0.12)
    static let cardDelay: Double = 0.3
    static let cardGrace: Double = 0.25
}

extension Theme {
    static func usageFill(_ fraction: Double) -> Color {
        fraction >= 1 ? danger : fraction >= 0.8 ? warning : accent
    }
}

extension Size {
    @MainActor static var usagePopupMax: CGFloat { Zoom.pt(420) }
    @MainActor static var usageTitleMax: CGFloat { Zoom.pt(120) }
    static let usageBarMin: CGFloat = 48

    enum Account {
        @MainActor static var pill: CGFloat { Zoom.pt(16) }
        static let pillRadius: CGFloat = 4
    }
    static let usageMinRoom: CGFloat = 72
    @MainActor static var usageResetRow: CGFloat { Zoom.pt(26) }
    static let usageResetsMax: CGFloat = 117
    static let usageHatch = (band: CGFloat(2), period: CGFloat(3))
    static let usageHatchMin: CGFloat = 6
    static let usageModalWidth: CGFloat = 560
    static let usageModalBar: CGFloat = 6
    static let usageModalColumn: CGFloat = 40
    static let usageShareBar: CGFloat = 40
    static let usageShareBarWide: CGFloat = 64
    static let usageModalWide: CGFloat = 400
    static let usageModalFolders: CGFloat = 360
    static let usageAgentsGlyph = CGSize(width: 11, height: 8)
}

extension Theme {
    static func usageCue(_ step: Int) -> Color { step >= 100 ? danger : warning }
    static func usageCueBar(_ fraction: Double) -> Color {
        fraction >= 1 ? danger : fraction >= 0.8 ? warning : secondary
    }
    static let usageCueTrack = contextTrack
}

extension Size {
    static let usageCueBars = CGSize(width: 14, height: 8)
    static let usageCueBar: CGFloat = 2
    static let usageCueBarGap: CGFloat = 2
}

extension Glyph {
    @MainActor static var usageCueClose: Font { .kore(9, .bold) }
}
