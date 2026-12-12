import AppKit
import SwiftUI

@MainActor
enum PointerGate {
    private static var keyedAt: CGPoint?

    static func keyed() { keyedAt = NSEvent.mouseLocation }

    static var moved: Bool { NSEvent.mouseLocation != keyedAt }
}

extension View {
    func highlightRow(_ id: StoryID?, lit: Bool, selects: Bool = true, take: @escaping @MainActor () -> Void) -> some View {
        modifier(HighlightRow(id: id, lit: lit, selects: selects, take: take))
    }
}

private struct HighlightRow: ViewModifier {
    let id: StoryID?
    let lit: Bool
    let selects: Bool
    let take: @MainActor () -> Void

    func body(content: Content) -> some View {
        content
            .onHover { inside in if inside, PointerGate.moved, OptionsMenu.shared.items.isEmpty { take() } }
            .accessibilityAddTraits(lit && selects ? .isSelected : [])
            .background(StoryAnchor(id: id?.part(.hover).raw, press: take))
            .background(StoryAnchor(id: lit ? id?.part(.lit).raw : nil, press: nil))
    }
}
