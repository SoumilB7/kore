import src
import SwiftUI

// Keep body text grey: macOS stores an all-grey text layer at 2 bytes/pixel, a two-colour one at 8.
enum Theme {
    static let background = Color(hex: 0x111113)
    static let surface = Color(hex: 0x171D21)
    static let surfaceHover = Color(hex: 0x1D252A)
    static let border = Color(hex: 0xBED7EB).opacity(0.09)
    static let text = Color(hex: 0xEDEDED)
    static let secondary = Color(hex: 0x89959F)
    static let tertiary = Color(hex: 0x77828B)
    static let danger = Color(hex: 0xF0736B)
    static let accent = Blue.b300

    static let borderFocused = text.opacity(0.22)
    static let tabHover = surface.opacity(0.5)
    static let tabSelected = surface.opacity(0.75)
    static let tabSelectedEdge = text.opacity(0.14)
    static let reminderTint = danger.opacity(0.10)
    static let reminderOutline = danger.opacity(0.45)
    static let reminderLeft = danger.opacity(0.85)
    static let reminderBanner = surface.opacity(0.82)
    static let toolHover = surfaceHover.opacity(0.6)
    static let planFill = Rung.plan.color.opacity(0.06)
    static let planLine = Rung.plan.color.opacity(0.3)
    static let cornerOption = accent
    static let accentLine = accent.opacity(0.6)
    static let commandFill = accent.opacity(0.14)
    static let accentFillHover = accent.opacity(0.24)
    static let dangerFill = danger.opacity(0.14)
    static let dangerFillHover = danger.opacity(0.24)
    static let dangerLine = danger.opacity(0.6)
    static let commandHalo = accent.opacity(0.15)
    static let surfaceRaised = Color(hex: 0x263036)
    static let surfaceRaisedHover = Color(hex: 0x2C383F)
    static let surfaceRaisedPressed = Color(hex: 0x323F47)
    static let sendOff = surfaceRaised
    static let sendOffGlyph = secondary
    static let toolDone = text.opacity(0.7)
    static let dimmed: Double = 0.7
    static let missingLogo: Double = 0.55
    static let onAccentRule = background.opacity(0.3)
    static let off: Double = 0.4
    static let unread: Double = 0.5

    enum Blue {
        static let b200 = Color(hex: 0xA3C3DC)
        static let b300 = Color(hex: 0x6AB1E7)
        static let b400 = Color(hex: 0x3C97DD)
        static let b500 = Color(hex: 0x257DC1)
        static let b600 = Color(hex: 0x1B6298)
        static let royal = Color(hex: 0x4F6BED)
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(
            red: Double(hex >> 16 & 0xFF) / 255, green: Double(hex >> 8 & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255)
    }
}

enum WorkingSpinner {
    static let claude = Color(hex: 0xF59A55)

    static func tint(_ provider: Provider, arsenal: ArsenalTier? = nil) -> Color {
        if let arsenal { return Theme.Arsenal.color(arsenal) }
        return provider.id == "claude" ? claude : .white
    }
}


extension Theme {
    enum Account {
        static let privateFill = accent.opacity(0.12)
    }
}
