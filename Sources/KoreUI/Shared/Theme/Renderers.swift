import AppKit
import KoreCore
import SwiftUI

extension Size {
    enum Segment {
        static let height: CGFloat = 22
        static let padding: CGFloat = 8
    }

    enum Grid {
        static let row: CGFloat = 24
        static let cellPadding: CGFloat = 8
        static let minColumn: CGFloat = 60
        static let maxColumn: CGFloat = 280
        static let measuredRows = 200
        static let edgeHit: CGFloat = 6
        static let sortGlyph: CGFloat = 8
        static let sortGap: CGFloat = 4
    }

    enum JSONTree {
        static let row: CGFloat = 22
        static let indent: CGFloat = 12
        static let leading: CGFloat = 8
        static let chevronBox: CGFloat = 16
        static let trailing: CGFloat = 10
        static let rowInset: CGFloat = 4
        static let openDepth = 2
    }

    static let notebookGutter: CGFloat = 36
}

extension Layout {
    enum Renderer {
        static let columnTop: CGFloat = 16
        static let columnBottom: CGFloat = 40
        static let cellGap: CGFloat = 12
        static let outputGap: CGFloat = 6
    }
}

enum Limit {
    static let csvRows = 100_000
    static let csvBytes = 50 * 1024 * 1024
    static let jsonBytes = 20 * 1024 * 1024
    static let renderBytes = FileCap.text
}

extension Motion {
    static let loadingDelay: Double = 0.15
}

extension Theme {
    enum Grid {
        static let rule = border
        static let headerRule = timelineLine
        static let header = surface
        static let rowNumber = tertiary
        static let selection = accent.opacity(0.12)
        static let selectionLine = accent
        static let hover = Row.hover(.window)
        static let sort = accent
    }

    enum JSONTree {
        static let match = Editor.findMatch
    }

    static let notebookError = danger
}

extension TextStyle {
    @MainActor static var gridFont: NSFont { .systemFont(ofSize: 12 * Zoom.shared.scale) }
    @MainActor static var gridFontDigits: NSFont { .monospacedDigitSystemFont(ofSize: 12 * Zoom.shared.scale, weight: .regular) }
    @MainActor static var gridHeaderFont: NSFont { .systemFont(ofSize: 12 * Zoom.shared.scale, weight: .semibold) }
}

extension Theme {
    enum Diagram {
        static let node = surfaceHover
        static let nodeLine = Blue.b500
        static let alternate = surfaceRaised
        static let cluster = surface
        static let clusterLine = Color(hex: 0x2A3338)
        static let edge = secondary
        static let text = Theme.text
        static let label = background
        static let note = surfaceRaised
        static let noteLine = secondary
        static let error = warning
        static let errorLine = warning.opacity(0.1)
    }
}

extension Size {
    enum Diagram {
        static let font: CGFloat = 14
        static let errorFont: CGFloat = 12
        static let codeFont: CGFloat = 12
        static let labelPadding: CGFloat = 4
        static let margin: CGFloat = 24
        static let blockMargin: CGFloat = 8
        static let blockHeight: CGFloat = 120
    }
}
