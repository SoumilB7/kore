import SwiftUI

extension View {
    func selectableOnHover() -> some View {
        modifier(HoverSelection())
    }
}

private struct HoverSelection: ViewModifier {
    @StateObject private var on = Local(false)

    func body(content: Content) -> some View {
        if on.value {
            content.textSelection(.enabled)
        } else {
            content.onHover { if $0 { on.value = true } }
        }
    }
}
