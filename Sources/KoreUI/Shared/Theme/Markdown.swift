import SwiftUI

extension Theme {
    static let codeBlock = surface
    static let inlineCode = text.opacity(0.1)
    static let link = accent
    static let linkHover = Blue.b200
    static let tableRule = timelineLine
    static let quoteFill = surface
    static let rule = border
}

extension TextStyle {
    static var h1: Font { .kore(26, .bold) }
    static var h2: Font { .kore(20, .bold) }
    static var h3: Font { .kore(15, .bold) }
    static var h4: Font { .kore(13, .bold) }
    static var h5: Font { .kore(11, .bold) }
    static var h6: Font { .kore(11, .bold) }

    static func heading(_ level: Int) -> Font {
        switch level {
        case 1: h1
        case 2: h2
        case 3: h3
        case 4: h4
        case 5: h5
        default: h6
        }
    }
}

enum Markdown {
    static let headingGap: CGFloat = 16
    static let paragraphGap: CGFloat = 2
    static let listGap: CGFloat = 12
    static let listIndent: CGFloat = 26
    static let markerGap: CGFloat = 6
    static let blockGap: CGFloat = 8
    static let quoteIndent: CGFloat = 16
    static let ruleGap: CGFloat = 6
}

extension Inset {
    static let codeBlock = EdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 8)
    static let tableCell = EdgeInsets(top: 2, leading: 2, bottom: 2, trailing: 2)
    static let quote = EdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 8)
}

extension Size {
    static let checkbox: CGFloat = 13
}

extension Radius {
    static let checkbox: CGFloat = 2
}
