import SwiftUI

extension Theme {
    static let railTick = secondary
    static let railTickUnloaded = secondary.opacity(0.32)  // lint:allow the rail's one dim step
    static let railTickCurrent = text
}

extension Size {
    static let railTick: CGFloat = 10
    static let railTickCurrent: CGFloat = 14
    static let railTickHover: CGFloat = 22
    static let railTickHoverStep: CGFloat = 4
    static let railStroke: CGFloat = 2
    static let railMost = 20
    static let railSpacing: CGFloat = 8
    static let railReadLine: CGFloat = 40
    static let railWidth: CGFloat = 26
    static let railInset: CGFloat = 12
    static let railMargin: CGFloat = 16
    static let railCard: CGFloat = 300
    static let railCardGap: CGFloat = 10
    static let railFade = 4
}
