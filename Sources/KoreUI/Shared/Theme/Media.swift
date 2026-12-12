import AppKit
import SwiftUI

extension Theme {
    enum Hex {
        static let offset = tertiary
        static let byte = text
        static let zero = tertiary
        static let ascii = secondary
        static let header = tertiary
        static let selection = Editor.selection
        static let hover = text.opacity(0.10)
    }
}

extension Size {
    enum Hex {
        static let bytesPerRow = 16
        static let group = 8
        static let offsetDigits = 8
        static let leading: CGFloat = 16
        static let columnGap = 3
    }

    enum PDF {
        static let thumbnails: CGFloat = 120
        static let thumbnail = CGSize(width: 84, height: 108)
        static let pageGap: CGFloat = 12
        static let currentOutline: CGFloat = 1.5
        static let thumbnailGap: CGFloat = 12
        static let pageField: CGFloat = 36
    }

    enum Media {
        static let audioGlyphGap: CGFloat = 12
        static let audioControlsWidth: CGFloat = 420
        static let audioControls: CGFloat = 40
    }
}

extension Layout {
    enum Media {
        static let toolbarBottom: CGFloat = 16
    }
}

extension Chrome {
    static var glyphMedia: Font { .kore(28) }
}

extension TextStyle {
    @MainActor static var hexFont: NSFont { editorFont }
}
