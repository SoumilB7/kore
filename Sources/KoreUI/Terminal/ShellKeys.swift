import AppKit
import SwiftTerm

@MainActor
protocol KoreShellView: TerminalView {
    var editorReady: Bool { get }
}

@MainActor
enum ShellKeys {
    private static var monitor: Any?

    static func prepare(_ view: some KoreShellView) {
        view.optionAsMetaKey = false
        view.optionAsMetaKeyForFunctionalKeys = true
        view.setCursorStyle(.steadyBlock)
        guard monitor == nil else { return }
        monitor = WindowEvents.monitor(.keyDown) { event in
            handle(event) ? nil : event
        }
    }

    static func handle(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command,
            let view = (event.window ?? NSApp.keyWindow)?.firstResponder as? any KoreShellView
        else { return false }
        return press(event, in: view)
    }

    static func press(_ event: NSEvent, in view: some KoreShellView) -> Bool {
        switch Int(event.keyCode) {
        case 123: view.send([0x01])
        case 124: view.send([0x05])
        case 51: view.send([0x15])
        default:
            guard event.charactersIgnoringModifiers?.lowercased() == "k" else { return false }
            clear(view)
        }
        return true
    }

    static func clear(_ view: some KoreShellView) {
        view.feed(text: "\u{1B}[H\u{1B}[2J\u{1B}[3J")
        if view.editorReady { view.send([0x0C]) }
    }

    static func optionClick(_ event: NSEvent, in view: some KoreShellView) -> Bool {
        guard event.clickCount == 1, event.modifierFlags.intersection([.command, .option, .control, .shift]) == .option
        else { return false }
        guard view.editorReady else { return true }
        let caret = view.caretFrame
        let point = view.convert(event.locationInWindow, from: nil)
        guard caret.width > 0, caret.height > 0, point.y >= caret.minY, point.y < caret.maxY else { return true }
        let cells = Int(((point.x - caret.minX) / caret.width).rounded(.down))
        for _ in 0..<abs(cells) {
            if cells < 0 { view.sendKeyLeft() } else { view.sendKeyRight() }
        }
        return true
    }
}
