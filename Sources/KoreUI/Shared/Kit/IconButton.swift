import SwiftUI

struct IconButton: View {
    enum Kind {
        case regular
        case small
        case mini

        @MainActor var size: CGFloat {
            switch self {
            case .regular: Size.iconButton
            case .small: Size.iconButtonSmall
            case .mini: Size.MessageActions.button
            }
        }
    }

    let symbol: String
    var kind = Kind.regular
    var font: Font = Chrome.body
    var isOn = false
    var highlightsOnHover = true
    var hoverTint: Color?
    let help: String
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled
    @StateObject private var hovered = Local(false)

    var body: some View {
        let reach = HitTarget.reach(width: kind.size, height: kind.size)
        Button(action: action) {
            Image(systemName: symbol)
                .font(font)
                .foregroundStyle(isOn ? Theme.text : !isEnabled ? Theme.tertiary
                    : hovered.value ? hoverTint ?? Theme.secondary : Theme.secondary)
                .frame(width: kind.size, height: kind.size)
                .hoverFill(isOn || (highlightsOnHover && hovered.value && isEnabled), isOn ? Theme.surfaceHover : Theme.toolHover)
                .hitTarget(reach)
        }
        .buttonStyle(.plain)
        .hitTargetRoom(reach)
        .onHover { hovered.value = $0 }
        .tip(help)
        .accessibilityLabel(Text(help))
    }
}
