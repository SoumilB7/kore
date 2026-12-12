import SwiftUI

enum Radius {
    static let chip: CGFloat = 7
    static let control: CGFloat = 8
    static let panel: CGFloat = 12
    static let card: CGFloat = 14
    static let glyph: CGFloat = 3
}

enum Space {
    static let xxs: CGFloat = 2
    static let xs: CGFloat = 4
    static let sm: CGFloat = 6
    static let md: CGFloat = 8
    static let lg: CGFloat = 10
    static let xl: CGFloat = 12
    static let xxl: CGFloat = 14
    static let xxxl: CGFloat = 16
}

enum Inset {
    static let card = EdgeInsets(top: 14, leading: 14, bottom: 14, trailing: 14)
    static let bubble = EdgeInsets(top: 10, leading: 14, bottom: 10, trailing: 14)
    static let block = EdgeInsets(top: 12, leading: 12, bottom: 12, trailing: 12)
    static let well = EdgeInsets(top: 10, leading: 10, bottom: 10, trailing: 10)
    static let row = EdgeInsets(top: 6, leading: 10, bottom: 6, trailing: 10)
    static let control = EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12)
    static let field = EdgeInsets(top: 12, leading: 14, bottom: 10, trailing: 14)
    static let composerBar = EdgeInsets(top: 7, leading: 12, bottom: 9, trailing: 12)
    static let floatingBar = EdgeInsets(top: 6, leading: 8, bottom: 6, trailing: 8)
    static let search = EdgeInsets(top: 8, leading: 10, bottom: 8, trailing: 10)
}

enum Layout {
    static let transcriptPadding: CGFloat = 20
    static let entryGap: CGFloat = 14
    static let composerLines: CGFloat = 10

    enum Welcome {
        static let width: CGFloat = 480
        static let contentWidth: CGFloat = 380
        static let minHeight: CGFloat = 360
        static let recentsShown = 5
        static let recentPitch: CGFloat = 32
        static func recentsHeight(_ count: Int) -> CGFloat {
            let rows = min(count, recentsShown)
            return CGFloat(rows) * recentPitch - Space.xs
        }
        static let paddingV: CGFloat = 48
        static let paddingH: CGFloat = 40
        static let sectionGap: CGFloat = 28
        static let markHeight: CGFloat = 56
    }

    enum Viewer {
        static let canvasTop: CGFloat = 44
        static let canvasBottom: CGFloat = 68
        static let canvasSide: CGFloat = 24
        static let toolbarBottom: CGFloat = 16
        static let closeInset: CGFloat = 10
    }

    enum Window {
        static let defaultWidth: CGFloat = 880
        static let defaultHeight: CGFloat = 760
        static let minWidth: CGFloat = 360
        static let minHeight: CGFloat = 300
        static let historyMaxWidth: CGFloat = 380
        static let historyMargin: CGFloat = 16
    }
}

enum Size {
    @MainActor static var titleRow: CGFloat { Zoom.titleRow(bar: 40, scale: Zoom.shared.scale) }
    @MainActor static var titleRowMin: CGFloat { Zoom.pt(28) }
    static let trafficLights: CGFloat = 82
    static let trafficLightsFullScreen: CGFloat = 10
    @MainActor static var tab: CGFloat { Zoom.pt(Zoom.tabBase) }
    @MainActor static var tabMinWidth: CGFloat { Zoom.pt(48) }
    @MainActor static var tabMaxWidth: CGFloat { Zoom.pt(220) }
    @MainActor static var tabTitleMin: CGFloat { Zoom.pt(44) }
    @MainActor static var tabNamed: CGFloat { Zoom.pt(106) }
    @MainActor static var tabLetters: CGFloat { Zoom.pt(80) }
    @MainActor static var tabTitleFade: CGFloat { Zoom.pt(10) }
    @MainActor static var tabTitleClear: CGFloat { Zoom.pt(14) }
    @MainActor static var tabNameMax: CGFloat { Zoom.pt(160) }
    @MainActor static var tabOverflow: CGFloat { Zoom.pt(36) }
    static let tabFade: CGFloat = 20
    @MainActor static var tabAsking: CGFloat { Zoom.pt(200) }
    static let tabGap: CGFloat = 4
    static let tabDragStart: CGFloat = 4
    static let hitTarget: CGFloat = 24
    @MainActor static var iconButton: CGFloat { Zoom.pt(28) }
    @MainActor static var iconButtonSmall: CGFloat { Zoom.pt(26) }
    @MainActor static var smallButton: CGFloat { Zoom.pt(20) }
    @MainActor static var closeGlyph: CGFloat { Zoom.pt(18) }
    @MainActor static var slashGlyph: CGFloat { Zoom.pt(16) }
    static let slashStroke: CGFloat = 1.2
    @MainActor static var sigilBox: CGFloat { Zoom.pt(12) }
    static let slashLine: CGFloat = 1.4
    @MainActor static var thumb: CGFloat { Zoom.pt(44) }
    @MainActor static var chip: CGFloat { Zoom.pt(30) }
    @MainActor static var chipNameMax: CGFloat { Zoom.pt(180) }
    @MainActor static var logoTab: CGFloat { Zoom.pt(14) }
    @MainActor static var logoRow: CGFloat { Zoom.pt(13) }
    static let logoPicker: CGFloat = 16
    @MainActor static var spinner: CGFloat { Zoom.pt(14) }
    static let backgroundPromptPoint: CGFloat = 6
    static let backgroundPromptRing: CGFloat = 1.5
    @MainActor static var importLine: CGFloat { Zoom.pt(22) }
    @MainActor static var importRow: CGFloat { Zoom.pt(26) }
    static let importRowsShown = 7
    @MainActor static var importSpinner: CGFloat { Zoom.pt(10) }
    static let dot: CGFloat = 6

    enum Reminder {
        static let dot: CGFloat = 8
        static let target: CGFloat = 24
        static let gap: CGFloat = 8
        static let edge: CGFloat = 4
        static let labelInset: CGFloat = 3
        static let dueDot: CGFloat = 6
        static let dueRing: CGFloat = 1.5
        static let dueOffset: CGFloat = 4
        static let popupGap: CGFloat = 8
        @MainActor static func outside(_ column: ChatColumn) -> Bool { column.composerSide >= iconButton + gap + edge }
    }
    static let swatch: CGFloat = 12
    static let swatchButton = CGSize(width: 24, height: 28)
    static let swatchRing: CGFloat = 1.5
    static let swatchRingInset: CGFloat = 3
    @MainActor static var zoomLabel: CGSize { Zoom.pt(CGSize(width: 44, height: 28)) }
    @MainActor static var divider: CGSize { Zoom.pt(CGSize(width: 1, height: 18)) }
    static let dropZone: CGFloat = 56
    static let dropDash: [CGFloat] = [4, 3]
    @MainActor static var menuMax: CGFloat { Zoom.pt(260) }
    @MainActor static var hiddenTabsMax: CGFloat { Zoom.pt(244) }
    @MainActor static var slashMenuMax: CGFloat { Zoom.pt(158) }
    @MainActor static var sendsQuote: CGFloat { Zoom.pt(240) }
    @MainActor static var resetRing: CGFloat { Zoom.pt(20) }
    @MainActor static var resetRingDot: CGFloat { Zoom.pt(2.4) }
    static let resetRingDots = 12
    static let cornerMark: CGFloat = 20
    static let cornerMarkShare: CGFloat = 0.3
    static let cornerMarkMinStraight: CGFloat = 2
    @MainActor static var planScrollMax: CGFloat { Zoom.pt(320) }
    static let chipBadge = CGSize(width: 5, height: -5)
    static let chipBadgeReach = EdgeInsets(top: 4, leading: 6, bottom: 5, trailing: 3)
    static let commandChipReach = HitTarget.reach(height: 16)
}

enum Stroke {
    static let hairline: CGFloat = 1
    static let emphasis: CGFloat = 1.5
    static let quote: CGFloat = 2
    static let backgroundDash: [CGFloat] = [2.5, 2]
    static let cornerMark: CGFloat = 1.5
}

enum Elevation {
    static let floating = (color: Color.black.opacity(0.35), radius: CGFloat(18), y: CGFloat(8))
}

struct ChatColumn: Equatable {
    let maxWidth: CGFloat
    let padding: CGFloat
    let composerMaxWidth: CGFloat
    let composerPadding: CGFloat
    let composerSide: CGFloat

    static func fitting(_ width: CGFloat) -> ChatColumn {
        let padding = min(max(24 + (width - 800) * 0.04, 24), 48).rounded()
        let composer = min(760, max(width - 2 * padding, 0))
        return ChatColumn(
            maxWidth: .infinity, padding: max(padding + 12, Size.railWidth + Size.railInset),
            composerMaxWidth: composer + 2 * padding, composerPadding: padding, composerSide: min((width - composer) / 2, sideCap))
    }

    static let sideCap: CGFloat = 64

    static let window = fitting(Layout.Window.defaultWidth)
}

private struct ChatColumnKey: EnvironmentKey {
    static let defaultValue = ChatColumn.window
}

extension EnvironmentValues {
    var chatColumn: ChatColumn {
        get { self[ChatColumnKey.self] }
        set { self[ChatColumnKey.self] = newValue }
    }
}

extension Size {
    enum Tip {
        @MainActor static var maxWidth: CGFloat { Zoom.pt(280) }
        @MainActor static var pointerGap: CGFloat { Zoom.pt(20) }
        static let lines = 4
    }

    enum Ask {
        @MainActor static var width: CGFloat { Zoom.pt(340) }
        static let scrim: Double = 0.45
        static let margin: CGFloat = 16
        @MainActor static var listWidth: CGFloat { Zoom.pt(400) }
        @MainActor static var row: CGFloat { Zoom.pt(28) }
        static let rowsShown = 6
    }

    enum Picker {
        @MainActor static var row: CGFloat { Zoom.pt(28) }
        @MainActor static var chip: CGFloat { Zoom.pt(24) }
        @MainActor static var method: CGFloat { Zoom.pt(36) }
        @MainActor static var indent: CGFloat { Zoom.pt(16) }
        static let track: CGFloat = 2
        static let stop: CGFloat = 5
        @MainActor static var thumb: CGFloat { Zoom.pt(14) }
        static let thumbRing: CGFloat = 2
        @MainActor static var labelsMin: CGFloat { Zoom.pt(260) }
    }
}
