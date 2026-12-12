import SwiftUI

struct FieldWell: ViewModifier {
    let focused: Bool
    var fills = true

    func body(content: Content) -> some View {
        content
            .textFieldStyle(.plain)
            .font(TextStyle.label)
            .foregroundStyle(Theme.text)
            .lineLimit(1)
            .padding(.horizontal, Space.sm)
            .frame(maxWidth: fills ? .infinity : nil, minHeight: Size.smallButton, maxHeight: Size.smallButton, alignment: .leading)
            .background(Theme.background, in: RoundedRectangle(cornerRadius: Radius.chip))
            .overlay(
                RoundedRectangle(cornerRadius: Radius.chip).strokeBorder(focused ? Theme.accentLine : Theme.border, lineWidth: Stroke.hairline))
    }
}

extension View {
    func fieldWell(focused: Bool, fills: Bool = true) -> some View { modifier(FieldWell(focused: focused, fills: fills)) }
}
