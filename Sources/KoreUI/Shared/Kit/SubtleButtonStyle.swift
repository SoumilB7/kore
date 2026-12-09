import SwiftUI

struct SubtleButtonStyle: ButtonStyle {
    var prominent = false
    var small = false
    var danger = false

    @ViewBuilder func makeBody(configuration: Configuration) -> some View {
        if small {
            SmallButton(configuration: configuration, accent: prominent, danger: danger)
        } else {
            configuration.label
                .font(TextStyle.bodyMedium)
                .padding(Inset.control)
                .foregroundStyle(prominent ? Theme.background : Theme.text)
                .background(
                    prominent ? Theme.text : (configuration.isPressed ? Theme.surfaceHover : Theme.surface),
                    in: RoundedRectangle(cornerRadius: Radius.control))
                .overlay(RoundedRectangle(cornerRadius: Radius.control).strokeBorder(prominent ? .clear : Theme.border))
                .opacity(configuration.isPressed && prominent ? 0.85 : 1)
        }
    }
}

private struct SmallButton: View {
    let configuration: ButtonStyleConfiguration
    let accent: Bool
    let danger: Bool
    @StateObject private var hovered = Local(false)
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        let lit = isEnabled && (hovered.value || configuration.isPressed)
        let fill = danger ? (lit ? Theme.dangerFillHover : Theme.dangerFill)
            : accent ? (lit ? Theme.accentFillHover : Theme.commandFill) : (lit ? Theme.surfaceRaised : Theme.surfaceHover)
        let line = danger && isEnabled ? Theme.dangerLine
            : accent && isEnabled ? Theme.accentLine : (lit ? Theme.borderFocused : Theme.border)
        configuration.label
            .font(TextStyle.caption)
            .lineLimit(1)
            .fixedSize()
            .foregroundStyle(isEnabled ? (danger ? Theme.danger : accent ? Theme.accent : Theme.text) : Theme.tertiary)
            .padding(.horizontal, Space.md)
            .frame(height: Size.smallButton)
            .background(isEnabled ? fill : .clear, in: RoundedRectangle(cornerRadius: Radius.chip))
            .overlay(RoundedRectangle(cornerRadius: Radius.chip).strokeBorder(line, lineWidth: Stroke.hairline))
            .hitTarget(Self.reach)
            .onHover { hovered.value = $0 }
    }

    static let reach = HitTarget.reach(height: Size.smallButton)
}

extension View {
    func smallButton(prominent: Bool = false, danger: Bool = false) -> some View {
        buttonStyle(SubtleButtonStyle(prominent: prominent, small: true, danger: danger)).hitTargetRoom(SmallButton.reach)
    }
}
