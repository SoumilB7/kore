import src
import SwiftUI

extension Theme {
    static let success = Color(hex: 0x74C991)
    static let warning = Color(hex: 0xE1C08D)

    static let diffAdd = success
    static let diffRemove = danger
    static let diffAddFill = diffAdd.opacity(0.14)
    static let diffRemoveFill = diffRemove.opacity(0.14)
    static let diffGutter = tertiary
    static let diffHunkFill = surfaceHover

    static let timelineLine = text.opacity(0.16)
    static let dot = secondary
    static let toolLabel = secondary
    static let agentMark = accent
    static let agentHalo = accent.opacity(0.14)
    static let agentArc = accent
    static func agentRail(_ hue: Color) -> Color { hue.opacity(0.35) }
    static let thinkingSummary = secondary.opacity(0.8)
}

extension TextStyle {
    static var toolName: Font { .kore(13, .bold) }
    static var codeSmall: Font { .koreMono(11) }
    static var codeSmallDigits: Font { .koreMono(11).monospacedDigit() }
}

extension Glyph {
    static var chevron: Font { .kore(9, .semibold) }
    static var rowIcon: Font { .kore(12) }
    static var sigil: Font { .kore(9, .semibold) }
    static var small: Font { .kore(11) }
    static var stop: Font { .kore(10) }
}

extension Layout {
    enum Timeline {
        static let indent: CGFloat = 30
        static let itemPadding: CGFloat = 8
        static let dot: CGFloat = 7
        static let dotX: CGFloat = 9
        static let dotY: CGFloat = 7
        static let lineX: CGFloat = 12
        static let lineStart: CGFloat = 10
        static let lineEndTail: CGFloat = 18
        static let stickyFade: CGFloat = 12
    }

    enum Transcript {
        static let top: CGFloat = 20
        static let bottom: CGFloat = 40
    }
}

extension Space {
    static let toolNameGap: CGFloat = 4
    static let bodyMargin: CGFloat = 8
}

extension Inset {
    static let userBox = EdgeInsets(top: 4, leading: 6, bottom: 4, trailing: 6)
    static let toolRow = EdgeInsets(top: 4, leading: 4, bottom: 4, trailing: 4)
    static let toolLabel = EdgeInsets(top: 4, leading: 4, bottom: 4, trailing: 8)
}

extension Stroke {
    static let fine: CGFloat = 0.5
    static let rail: CGFloat = 1.5
}

extension Size {
    static let clip: CGFloat = 60
    static let clipLines = 12
    static let clipBytes = 1536
    static let clipFade: CGFloat = 10
    static let disclosure: CGFloat = 14
    static let diffRow: CGFloat = 16
    static let diffHunk: CGFloat = 20
    static let diffSign: CGFloat = 12
    static let diffNumberPad: CGFloat = 6
    static let diffInlineMax: CGFloat = 320
    static let diffLineLimit = 2000
    static let changesList: CGFloat = 240
    static let changesListMinWindow: CGFloat = 560
    static let avatarPoint: CGFloat = 8
    static let avatarCutout: CGFloat = 1.5
    static let mapTree: CGFloat = 280
    static let treeIndent: CGFloat = 18
    static let crumb: CGFloat = 32
}

extension Motion {
    static let blinkPeriod: TimeInterval = 0.5
    static let blinkLow: Double = 0.35
    static let ringLap: Double = 1.1
}

extension PanelStyle {
    static let userBox = PanelStyle(fill: Theme.surface, radius: Radius.chip, line: Theme.border)
    static let toolBody = PanelStyle(fill: Theme.surface, radius: Radius.chip, line: Theme.border, width: Stroke.fine)
}

@MainActor
enum Mono {
    static var advance: CGFloat { 6.622 * Zoom.shared.scale }
}

extension Size {
    static let avatarOverlap: CGFloat = 3
    static let agentTrack: CGFloat = 17
    static let agentTrackStep: CGFloat = 14
    static let statusPoint: CGFloat = 6
    static let statusPointInset: CGFloat = 3
}

extension Theme {
    static func spinnerGlyph(_ tint: Color?) -> Color { tint ?? accent }
    static let liveCount = secondary
}

extension TextStyle {
    static var spinnerGlyph: Font { .koreMono(16) }
    static var spinnerVerb: Font { bodyMedium }
}

extension Size {
    static let spinnerGlyphBox: CGFloat = 24
    static let spinnerRow: CGFloat = 24
}

extension Space {
    static let spinnerTop: CGFloat = 4
}

extension Motion {
    static let spinnerFrame: TimeInterval = 0.12
    static let decodeFrame: TimeInterval = 0.04
    static let rowFadeIn = Animation.easeInOut(duration: 0.3)
    static let livePulsePeriod: TimeInterval = 0.8
    static let livePulseLow: Double = 0.55
}

extension Layout.Timeline {
    static let collapsedLines = 8
    static let collapseFrom = 11
    static let stickyLines = 3
    static let openedLines = 20
    static let toolOpenedLines = 24
    static let charsPerLine = 100
}

extension Size {
    static let collapseFade: CGFloat = 24
    static let stickyAnchor: CGFloat = 0
}

extension Space {
    static let messageToggle: CGFloat = 6
}

extension Inset {
    static let messageToggle = EdgeInsets(top: 2, leading: 6, bottom: 2, trailing: 6)
}

extension Size {
    static let messageToggleReach = HitTarget.reach(height: 19)
}

extension Theme {
    static let agentWire = timelineLine
    static let agentWireLive = agentRail(accent)
    static let agentFailureRule = danger.opacity(0.55)
}

extension Layout {
    enum AgentMap {
        static let row: CGFloat = 34
        static let step: CGFloat = 36
        static let bend: CGFloat = 12
        static let rootRadius: CGFloat = 14
        static let detailRadius: CGFloat = 16
        static let detailNameMin: CGFloat = 160
        static let nodeRadius: CGFloat = 12
        static let gap: CGFloat = 4
        static let labelGap: CGFloat = 10
        static let leading: CGFloat = 30
        static let paneMin: CGFloat = 280
        static let paneShare: CGFloat = 0.45
        static let labelRoom: CGFloat = 200
        static let paneDragMin: CGFloat = 200
        static let detailMin: CGFloat = 360
        static let groupRow: CGFloat = 34
        static let groupTop: CGFloat = 8
    }
}

extension Size {
    enum MessageActions {
        static let row: CGFloat = 22
        static let top: CGFloat = 6
        static let button: CGFloat = 22
        static let gap: CGFloat = 2
    }
}

extension Motion {
    static let copied: Double = 1.2
    static let rollBackArmed: TimeInterval = 4
}

extension Theme {
    static func modeFlash(_ rung: Rung?) -> Color { rung.map { $0.color.opacity(0.14) } ?? surfaceHover }
    static func modeCorners(_ rung: Rung?) -> Color { rung?.color ?? secondary }
}

extension Motion {
    static let modeFlash = Animation.easeOut(duration: 1.2)
}

extension Size {
    static let modeMarkIcon: CGFloat = 14
    static let modeItemIcon: CGFloat = 12
}

extension Theme {
    static let queuedOpacity: Double = 0.6
}

extension Glyph {
    static var commandCue: Font { .system(size: 9.5 * Zoom.shared.scale, weight: .semibold, design: .monospaced) }
}

extension Size {
    static let commandPoint: CGFloat = 7
    static let commandHalo: CGFloat = 13
}

extension Layout {
    enum Commands {
        static let width: CGFloat = 640
        static let liveRow: CGFloat = 32
        static let finishedRow: CGFloat = 26
        static let tailLines = 12
    }
}
