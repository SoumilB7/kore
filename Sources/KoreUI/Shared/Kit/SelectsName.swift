import AppKit
import SwiftUI

// A rename field opens with its name selected (the owner, 2026-12-04: "the name should be
// selected so that I can directly click rename and type"), so typing replaces it at once. A
// file's name is selected without its extension, as Finder does; a folder, a dotfile and any
// other name are selected whole.

enum NameSelection {
    /// What typing replaces in `name`: all of it, or with `stem`, the part before its extension
    /// ("notes" of "notes.md", "archive.tar" of "archive.tar.gz"); a dotfile (".env") or a name
    /// with no extension, all of it.
    static func range(_ name: String, stem: Bool) -> NSRange {
        let whole = NSRange(location: 0, length: (name as NSString).length)
        guard stem else { return whole }
        let dot = (name as NSString).range(of: ".", options: .backwards)
        guard dot.location != NSNotFound, dot.location > 0, dot.location < whole.length - 1 else { return whole }
        return NSRange(location: 0, length: dot.location)
    }

    /// Selects `original` in the window's field editor once the field holds it (its text can
    /// land a turn or two after its focus). Never over typing: once the field holds anything
    /// else, it's left as it is (SwiftUI can tell of the focus after a first key has gone in).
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

    /// Focus that came with a click into the field itself: the click places the caret, as ever (a
    /// Rename… picked from a menu or a pencil is a click elsewhere).
    @MainActor static func clickedInto(_ editor: NSTextView) -> Bool {
        guard let event = NSApp.currentEvent, [.leftMouseDown, .leftMouseDragged, .leftMouseUp].contains(event.type),
              event.window === editor.window else { return false }
        return editor.convert(editor.bounds, to: nil).contains(event.locationInWindow)
    }
}

extension View {
    /// A rename field: as it first takes focus, `original` (the name as the rename began) is
    /// selected, with `stem` a file's name without its extension, so typing replaces it. Only
    /// while the field still holds it: what's been typed is never chosen over.
    func selectsName(_ original: String, focused: Bool, stem: Bool = false) -> some View {
        modifier(SelectsName(original: original, focused: focused, stem: stem))
    }
}

private struct SelectsName: ViewModifier {
    let original: String
    let focused: Bool
    let stem: Bool
    @StateObject private var window = Held(WeakWindow())
    /// Its first focus has come: only that one chooses the name; focus back later keeps the caret.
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
