import SwiftUI

struct PanelStyle {
    var fill: Color?
    var radius: CGFloat
    var line: Color?
    var width: CGFloat = Stroke.hairline

    static let card = PanelStyle(fill: Theme.surface, radius: Radius.card, line: Theme.border)
    static let panel = PanelStyle(fill: Theme.surface, radius: Radius.panel, line: Theme.border)
    static let bubble = PanelStyle(fill: Theme.surface, radius: Radius.panel)
    static let outline = PanelStyle(radius: Radius.panel, line: Theme.border)
    static let well = PanelStyle(fill: Theme.background, radius: Radius.control)
    static let plan = PanelStyle(fill: Theme.planFill, radius: Radius.panel, line: Theme.planLine)
}

extension View {
    func panel(_ style: PanelStyle) -> some View {
        self
            .background(style.fill ?? .clear, in: RoundedRectangle(cornerRadius: style.radius))
            .overlay {
                if let line = style.line {
                    RoundedRectangle(cornerRadius: style.radius).strokeBorder(line, lineWidth: style.width)
                }
            }
    }
}
