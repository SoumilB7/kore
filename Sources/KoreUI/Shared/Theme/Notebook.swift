import AppKit
import SwiftUI

// Jupyter notebooks, editable (z-docs/design/notebook.html, owner-approved 2026-12-03): VS Code's
// notebook editor in Kore's look. Values from that page's CSS, 1 pt = 1 px.

extension Size {
    enum Notebook {
        /// The run button's column left of each cell (36 → 44 for the button, design §1).
        static let gutter: CGFloat = 44
        /// The gutter's content: from the cell's left, and its width.
        static let gutterLeading: CGFloat = 6
        static let gutterWidth: CGFloat = 34
        static let runButton: CGFloat = 24
        static let spinner: CGFloat = 13
        static let spinnerLine: CGFloat = 1.6
        /// Above and below a cell's content; the selection edge sits inside it.
        static let cellPadding: CGFloat = 6
        static let edge: CGFloat = 2
        /// The editor well: top and bottom, and right; left is the line numbers' or `wellLeading`.
        static let wellVertical: CGFloat = 8
        static let wellTrailing: CGFloat = 10
        static let wellLeading: CGFloat = 12
        static let lineNumbers: CGFloat = 30
        static let lineNumberGap: CGFloat = 12
        /// One source line (12 pt mono on 18).
        static let line: CGFloat = 18
        /// The well's language label, from its bottom-right corner.
        static let languageInset = CGSize(width: 8, height: 5)
        /// The cell status bar under the editor.
        static let statusBar: CGFloat = 20
        static let statusGap: CGFloat = 6
        /// The hover toolbars (cell and output): buttons, padding, and how far the cell's sits
        /// above the cell's top.
        static let toolButton = CGSize(width: 24, height: 22)
        static let toolPadding: CGFloat = 2
        static let toolLift: CGFloat = 8
        static let toolTrailing: CGFloat = 8
        static let toolRule = CGSize(width: 1, height: 12)
        static let outputToolInset = CGSize(width: 6, height: 4)
        /// Between two cells: the hover band, and its "+ Code" / "+ Markdown" buttons.
        static let insertBand: CGFloat = 14
        static let insertButton: CGFloat = 22
        static let insertPadding: CGFloat = 9
        /// Outputs: their text's inset, and gaps.
        static let outputInset = EdgeInsets(top: 4, leading: 12, bottom: 4, trailing: 12)
        static let outputTop: CGFloat = 2
        /// A long text output shows its first lines, then the cut line.
        static let shownLines = 30
        /// "Scroll inside": the output keeps this height with its own scroller.
        static let scrollInside: CGFloat = 180
        /// The tallest an HTML output may say it is (its page posts its height).
        static let htmlMax: CGFloat = 20000
        /// The DataFrame table.
        static let tableCell = EdgeInsets(top: 4, leading: 12, bottom: 4, trailing: 12)
        static let tableRows = 60
        /// input()'s field.
        static let inputField: CGFloat = 26
        static let inputMax: CGFloat = 420
        /// A folded input or output's row.
        static let collapsed: CGFloat = 26
        /// The notebook bar under the path row.
        static let bar: CGFloat = 34
        static let barButton: CGFloat = 24
        static let barButtonPadding: CGFloat = 7
        static let barRule = CGSize(width: 1, height: 14)
        static let kernelPadding: CGFloat = 8
        static let kernelDot: CGFloat = 8
        static let kernelDotLine: CGFloat = 1.3
        /// The column: top and bottom (sides are the transcript's padding, no width cap).
        static let columnTop: CGFloat = 16
        static let columnBottom: CGFloat = 40
        /// Panes: their header, the Outline's width and rows, the Variables pane's height.
        static let paneHeader: CGFloat = 30
        static let outline: CGFloat = 240
        static let outlineRow: CGFloat = 26
        static let outlineIndent: CGFloat = 14
        static let variables: CGFloat = 200
        static let variableValue: CGFloat = 360
        /// The notice bar (kernel died).
        static let notice: CGFloat = 30
        static let noticePoint: CGFloat = 6
        /// The kernel picker popup.
        static let pickerWidth: CGFloat = 340
        static let pickerRow: CGFloat = 30
        /// Below this the bar drops its labels and the panes float (design §5a).
        static let narrow: CGFloat = 640
        /// The find bar's field.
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
        /// An error output's band and text.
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
        /// Terminal colours in tracebacks, mapped to Kore's (design §2e).
        static let ansiRed = danger
        static let ansiGreen = success
        static let ansiYellow = warning
        static let ansiCyan = Blue.b200
        static let ansiBlue = Blue.b300
        static let ansiMagenta = Blue.b200
        static let ansiDim = tertiary
        static let math = text
        /// A figure's own background stays (a white matplotlib plot stays white).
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
        /// A formula's size as a block (KaTeX's display math, 1.21 × the text), and in a line of text.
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
