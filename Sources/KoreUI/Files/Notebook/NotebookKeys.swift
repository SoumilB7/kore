import AppKit
import SwiftUI

/// Command mode's keys (design §6): a view behind the cells that holds the keyboard while no
/// cell is being edited, so single letters act on cells and never type. Edit mode's keys are the
/// cell editor's (`NotebookTextView`). Keys reach it only while its tab's window has it.
struct NotebookKeys: NSViewRepresentable {
    let editor: NotebookEditor

    func makeNSView(context: Context) -> NotebookKeyView {
        let view = NotebookKeyView()
        view.editor = editor
        view.setStoryID(StoryID.Notebook.column)
        return view
    }

    func updateNSView(_ view: NotebookKeyView, context: Context) {
        view.editor = editor
        // Read so a new token reaches here.
        let token = editor.focusToken
        if token != view.token {
            view.token = token
            DispatchQueue.main.async { view.take() }
        }
    }
}

final class NotebookKeyView: NSView {
    weak var editor: NotebookEditor?
    var token = 0

    override var acceptsFirstResponder: Bool { true }

    @MainActor func take() {
        guard let window, editor?.editing == nil else { return }
        if window.firstResponder !== self { window.makeFirstResponder(self) }
    }

    override func keyDown(with event: NSEvent) {
        let handled = MainActor.assumeIsolated { editor.map { NotebookKeyView.handle(event, $0) } ?? false }
        if !handled { super.keyDown(with: event) }
    }

    /// One key in command mode; false lets it go on (⌘W, ⌘T…).
    @MainActor static func handle(_ event: NSEvent, _ editor: NotebookEditor) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let key = (event.charactersIgnoringModifiers ?? "").lowercased()
        if key != "d" { editor.cancelD() }
        switch (event.keyCode, mods) {
        case (36, .shift), (76, .shift): editor.runAndAdvance()
        case (36, .command), (36, .control), (76, .command), (76, .control): editor.runInPlace()
        case (36, .option), (76, .option): editor.runAndInsert()
        case (36, []), (76, []): editor.enterEdit()
        case (53, []):
            if editor.find.isOpen { editor.find.close() } else if editor.moreOpen != nil { editor.moreOpen = nil } else if editor.pickerOpen { editor.pickerOpen = false } else { return false }
        case (126, .option): editor.move(-1)
        case (125, .option): editor.move(1)
        case (126, []): editor.moveSelection(-1)
        case (125, []): editor.moveSelection(1)
        case (126, .shift): editor.moveSelection(-1, extend: true)
        case (125, .shift): editor.moveSelection(1, extend: true)
        case (_, .command) where key == "f": editor.find.open()
        case (_, .command) where key == "s": _ = editor.document?.save()
        case (_, []):
            switch key {
            case "a": editor.insertAbove()
            case "b": editor.insertBelow()
            case "d": editor.pressD()
            case "z": editor.undoDelete()
            case "m": editor.setKind(.markdown)
            case "y": editor.setKind(.code)
            case "l": editor.toggleLineNumbers()
            case "o": editor.toggleOutputs()
            case "j": editor.moveSelection(1)
            case "k": editor.moveSelection(-1)
            case "c": editor.copyCells()
            case "x": editor.copyCells(cut: true)
            case "v": editor.pasteBelow()
            default: return false
            }
        case (_, .shift):
            switch key {
            case "j": editor.moveSelection(1, extend: true)
            case "k": editor.moveSelection(-1, extend: true)
            default: return false
            }
        default:
            return false
        }
        return true
    }
}
