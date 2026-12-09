import SwiftUI

extension Size {
    enum Net {
        @MainActor static var popupWidth: CGFloat { Zoom.pt(290) }
        @MainActor static var addMenuWidth: CGFloat { Zoom.pt(200) }
        @MainActor static var cardWidth: CGFloat { Zoom.pt(300) }
        @MainActor static var sheetWidth: CGFloat { Zoom.pt(340) }
        @MainActor static var listWidth: CGFloat { Zoom.pt(220) }
        @MainActor static var row: CGFloat { Zoom.pt(30) }
        @MainActor static var header: CGFloat { Zoom.pt(28) }
        @MainActor static var subHeader: CGFloat { Zoom.pt(22) }
        @MainActor static var line: CGFloat { Zoom.pt(28) }
        @MainActor static var headerButton: CGFloat { Zoom.pt(24) }
        @MainActor static var more: CGFloat { Zoom.pt(22) }
        @MainActor static var glyph: CGFloat { Zoom.pt(13) }
        @MainActor static var titleGlyph: CGFloat { Zoom.pt(15) }
        @MainActor static var smallGlyph: CGFloat { Zoom.pt(12) }
        @MainActor static var chevron: CGFloat { Zoom.pt(11) }
        @MainActor static var dot: CGFloat { Zoom.pt(6) }
        static let dotRing: CGFloat = 1.5
        static let hollow: CGFloat = 1.4
        @MainActor static var dotInset: CGFloat { Zoom.pt(6) }
        @MainActor static var factsColumn: CGFloat { Zoom.pt(96) }
        @MainActor static var button: CGFloat { Zoom.pt(24) }
        @MainActor static var smallButton: CGFloat { Zoom.pt(22) }
        @MainActor static var spinner: CGFloat { Zoom.pt(11) }
        static let spinnerLine: CGFloat = 1.5
        @MainActor static var check: CGFloat { Zoom.pt(26) }
        @MainActor static var mark: CGFloat { Zoom.pt(14) }
        static let copiedFor: Duration = .milliseconds(1500)
        static let doneFor: Duration = .seconds(1)
        static let timedOutFor: Duration = .seconds(5)
        @MainActor static var renameWidth: CGFloat { Zoom.pt(150) }
    }
}

extension Theme {
    enum Net {
        static let glyph = Theme.secondary
        static let dim = Theme.tertiary
        static let connected = Theme.success
        static let needsYou = Theme.accent
        static let rowLit = Theme.surfaceHover
        static let moreLit = Theme.surfaceRaised
        @MainActor static var mono: Font { .system(size: Zoom.pt(12), design: .monospaced) }
        @MainActor static var monoSmall: Font { .system(size: Zoom.pt(11), design: .monospaced) }
        static let monoText = Color(hex: 0xC9D1D8)
        static let onAccent = Color(hex: 0x0F1418)
        static let onAccentHint = Color(hex: 0x0F1418).opacity(0.6)
        static let warn = Theme.warning
        static let spinnerTrack = Color(hex: 0x2E373D)
        @MainActor static var name: Font { .kore(13) }
        @MainActor static var line: Font { .kore(12) }
        @MainActor static var detail: Font { .kore(11.5) }
        @MainActor static var title: Font { .kore(13, .medium) }
        @MainActor static var setting: Font { .kore(13) }
        @MainActor static var button: Font { .kore(12, .medium) }
        @MainActor static var hint: Font { .kore(10.5) }
    }
}

extension Layout {
    enum Devices {
        static let width: CGFloat = 290
        static let minWidth: CGFloat = 240
        static let maxWidth: CGFloat = 420
    }
}
