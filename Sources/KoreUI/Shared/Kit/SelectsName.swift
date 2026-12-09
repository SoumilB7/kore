import AppKit
import SwiftUI

enum NameSelection {
    static func range(_ name: String, stem: Bool) -> NSRange {
        let whole = NSRange(location: 0, length: (name as NSString).length)
        guard stem else { return whole }
        let dot = (name as NSString).range(of: ".", options: .backwards)
        guard dot.location != NSNotFound, dot.location > 0, dot.location < whole.length - 1 else { return whole }
        return NSRange(location: 0, length: dot.location)
    }

    @MainActor static func select(_ original: String, stem: Bool, in window: NSWindow?, turns: Int = 8) {
        let editor = (window ?? NSApp.keyWindow)?.firstResponder as? NSTextView
        guard let editor, editor.isFieldEditor, editor.string == original else {
            let typed = editor?.isFieldEditor == true && !(editor?.string.isEmpty ?? true)
            if !typed, turns > 0 { DispatchQueue.main.async { select(original, stem: stem, in: window, turns: turns - 1) } }
            return
        }
        if clickedInto(editor) { return }
        editor.setSelectedRange(range(original, stem: stem))
    }

    @MainActor static func clickedInto(_ editor: NSTextView) -> Bool {
        guard let event = NSApp.currentEvent, [.leftMouseDown, .leftMouseDragged, .leftMouseUp].contains(event.type),
              event.window === editor.window else { return false }
        return editor.convert(editor.bounds, to: nil).contains(event.locationInWindow)
    }
}

extension View {
    func selectsName(_ original: String, focused: Bool, stem: Bool = false) -> some View {
        modifier(SelectsName(original: original, focused: focused, stem: stem))
    }
}

private struct SelectsName: ViewModifier {
    let original: String
    let focused: Bool
    let stem: Bool
    @StateObject private var window = Held(WeakWindow())
    @StateObject private var opened = Held(false)

    func body(content: Content) -> some View {
        content
            .background(WindowReader { window.value.window = $0 })
            .onChange(of: focused, initial: true) { _, now in
                guard now, !opened.value else { return }
                opened.value = true
                guard !original.isEmpty else { return }
                NameSelection.select(original, stem: stem, in: window.value.window)
            }
    }

    final class WeakWindow {
        weak var window: NSWindow?
    }
}
