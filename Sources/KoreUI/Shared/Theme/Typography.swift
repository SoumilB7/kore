import AppKit
import SwiftUI

@MainActor
enum TextStyle {
    static var body: Font { .kore(13) }
    static var bodyFont: NSFont { .systemFont(ofSize: 13 * Zoom.shared.scale) }
    static var bodyMedium: Font { .kore(13, .medium) }
    static var title: Font { .kore(13, .semibold) }
    static var label: Font { .kore(12) }
    static var labelMedium: Font { .kore(12, .medium) }
    static var labelStrong: Font { .kore(12, .semibold) }
    static var caption: Font { .kore(11) }
    static var eyebrow: Font { .kore(11, .semibold) }
    static var code: Font { code(zoom: Zoom.shared.scale) }
    nonisolated static func code(zoom: CGFloat) -> Font { .koreMono(12, zoom: zoom) }
    static let leading: CGFloat = 3
}

@MainActor
enum Glyph {
    static var attach: Font { .kore(14) }
    static var reminder: Font { .kore(10) }
    static var reminderLeft: Font { .kore(9.5, .semibold).monospacedDigit() }
    static var send: Font { .kore(12, .bold) }
    static var resetArrow: Font { .kore(9, .bold) }
    static var remove: Font { .kore(13) }
}

@MainActor
enum Chrome {
    static var display: Font { .kore(30, .semibold) }
    static var body: Font { .kore(13) }
    static var bodyMedium: Font { .kore(13, .medium) }
    static var label: Font { .kore(12) }
    static var labelDigits: Font { .kore(12).monospacedDigit() }
    static var markDigits: Font { .kore(10, .semibold).monospacedDigit() }
    static var caption: Font { .kore(11) }
    static var captionMedium: Font { .kore(11, .medium) }
    static var glyphClose: Font { .kore(9, .bold) }
}
