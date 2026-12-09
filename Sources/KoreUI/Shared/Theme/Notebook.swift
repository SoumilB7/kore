import AppKit
import SwiftUI

extension Size {
    enum Notebook {
        static let gutter: CGFloat = 44
        static let gutterLeading: CGFloat = 6
        static let gutterWidth: CGFloat = 34
        static let runButton: CGFloat = 24
        static let spinner: CGFloat = 13
        static let spinnerLine: CGFloat = 1.6
        static let cellPadding: CGFloat = 6
        static let edge: CGFloat = 2
        static let wellVertical: CGFloat = 8
        static let wellTrailing: CGFloat = 10
        static let wellLeading: CGFloat = 12
        static let lineNumbers: CGFloat = 30
        static let lineNumberGap: CGFloat = 12
        static let line: CGFloat = 18
        static let languageInset = CGSize(width: 8, height: 5)
        static let statusBar: CGFloat = 20
        static let statusGap: CGFloat = 6
        static let toolButton = CGSize(width: 24, height: 22)
        static let toolPadding: CGFloat = 2
        static let toolLift: CGFloat = 8
        static let toolTrailing: CGFloat = 8
        static let toolRule = CGSize(width: 1, height: 12)
        static let outputToolInset = CGSize(width: 6, height: 4)
        static let insertBand: CGFloat = 14
        static let insertButton: CGFloat = 22
        static let insertPadding: CGFloat = 9
        static let outputInset = EdgeInsets(top: 4, leading: 12, bottom: 4, trailing: 12)
        static let outputTop: CGFloat = 2
        static let shownLines = 30
        static let scrollInside: CGFloat = 180
        static let htmlMax: CGFloat = 20000
        static let tableCell = EdgeInsets(top: 4, leading: 12, bottom: 4, trailing: 12)
        static let tableRows = 60
        static let inputField: CGFloat = 26
        static let inputMax: CGFloat = 420
        static let collapsed: CGFloat = 26
        static let bar: CGFloat = 34
        static let barButton: CGFloat = 24
        static let barButtonPadding: CGFloat = 7
        static let barRule = CGSize(width: 1, height: 14)
        static let kernelPadding: CGFloat = 8
        static let kernelDot: CGFloat = 8
        static let kernelDotLine: CGFloat = 1.3
        static let columnTop: CGFloat = 16
        static let columnBottom: CGFloat = 40
        static let paneHeader: CGFloat = 30
        static let outline: CGFloat = 240
        static let outlineRow: CGFloat = 26
        static let outlineIndent: CGFloat = 14
        static let variables: CGFloat = 200
        static let variableValue: CGFloat = 360
        static let notice: CGFloat = 30
        static let noticePoint: CGFloat = 6
        static let pickerWidth: CGFloat = 340
        static let pickerRow: CGFloat = 30
        static let narrow: CGFloat = 640
        static let findField: CGFloat = 220
        static let findInset = CGSize(width: 24, height: 8)
    }
}

extension Theme {
    enum Notebook {
        static let edgeSelected = accent
        static let edgeMulti = accent.opacity(0.55)
        static let edgeHover = Color(hex: 0xBED7EB).opacity(0.13)
        static let well = surface
        static let wellFocused = accent
        static let lineNumber = tertiary
        static let count = tertiary
        static let spinnerTrack = Color(hex: 0x2A3238)
        static let ok = success
        static let failed = danger
        static let queued = secondary
        static let output = secondary
        static let result = text
        static let errorFill = danger.opacity(0.08)
        static let errorText = Color(hex: 0xD8A6A2)
        static let stderrFill = warning.opacity(0.06)
        static let tool = surfaceRaised
        static let toolHover = surfaceRaisedHover
        static let insertLine = border
        static let insertEdge = Color(hex: 0xBED7EB).opacity(0.13)
        static let tableRule = border
        static let tableHeadRule = Color(hex: 0xBED7EB).opacity(0.13)
        static let tableStripe = text.opacity(0.025)
        static let cut = tertiary
        static let link = accent
        static let kernelIdle = secondary
        static let kernelBusy = accent
        static let kernelDead = danger
        static let paneHeader = text
        static let outlineOn = surfaceHover
        static let noticePoint = danger
        static let ansiRed = danger
        static let ansiGreen = success
        static let ansiYellow = warning
        static let ansiCyan = Blue.b200
        static let ansiBlue = Blue.b300
        static let ansiMagenta = Blue.b200
        static let ansiDim = tertiary
        static let math = text
        static let findMatch = Editor.findMatch
        static let findCurrent = Editor.findCurrent
    }
}

extension TextStyle {
    enum Notebook {
        @MainActor static var source: Font { TextStyle.code }
        @MainActor static var sourceFont: NSFont { .monospacedSystemFont(ofSize: 12 * Zoom.shared.scale, weight: .regular) }
        @MainActor static var count: Font { .koreMono(11, zoom: Zoom.shared.scale) }
        @MainActor static var status: Font { .kore(11).monospacedDigit() }
        @MainActor static var language: Font { .kore(10.5) }
        @MainActor static var bar: Font { .kore(12) }
        @MainActor static var insert: Font { .kore(11.5) }
        @MainActor static var cut: Font { .kore(11.5) }
        @MainActor static var table: Font { .kore(12).monospacedDigit() }
        @MainActor static var tableHead: Font { .kore(12, .semibold) }
        @MainActor static var tableNote: Font { .kore(11) }
        @MainActor static var mathSize: CGFloat { 16 * Zoom.shared.scale }
        @MainActor static var mathInlineSize: CGFloat { 14.5 * Zoom.shared.scale }
        @MainActor static var paneHeader: Font { .kore(12, .semibold) }
        @MainActor static var pane: Font { .kore(12) }
        @MainActor static var paneMono: Font { .koreMono(12, zoom: Zoom.shared.scale) }
        @MainActor static var outline: Font { .kore(12.5) }
        @MainActor static var outlineMark: Font { .kore(11) }
        @MainActor static var markdownH1: Font { .kore(22, .semibold) }
        @MainActor static var markdownH2: Font { .kore(17, .semibold) }
    }
}
