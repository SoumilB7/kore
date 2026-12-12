import AppKit
import Testing

@testable import KoreUI

@MainActor @Suite("composer caret from a click beside the text")
struct ComposerCaretTests {
    private static var kept: [NSWindow] = []

    private func editor(_ text: String) -> (ComposerEditor, ComposerTextView) {
        let scroll = ComposerScrollView(font: .systemFont(ofSize: 13))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.borderless], backing: .buffered, defer: true)
        scroll.frame = NSRect(x: 0, y: 140, width: 300, height: 60)
        window.contentView?.addSubview(scroll)
        Self.kept.append(window)
        scroll.textView.string = text
        scroll.textView.setSelectedRange(NSRange(location: 0, length: 0))
        let editor = ComposerEditor()
        editor.view = scroll.textView
        return (editor, scroll.textView)
    }

    private func point(_ view: NSTextView, x: CGFloat, y: CGFloat) -> NSPoint {
        view.convert(NSPoint(x: x, y: y), to: nil)
    }

    @Test func belowTheLastLineGoesToItsEnd() {
        let (editor, view) = editor("A\nSD\nAS\na")
        editor.placeCaret(at: point(view, x: 200, y: 180))
        #expect(view.selectedRange() == NSRange(location: (view.string as NSString).length, length: 0))
    }

    @Test func leftOfALineGoesToItsStart() {
        let (editor, view) = editor("first\nsecond")
        let line = view.layoutManager!.defaultLineHeight(for: view.font!)
        editor.placeCaret(at: point(view, x: -20, y: line * 1.5))
        #expect(view.selectedRange() == NSRange(location: 6, length: 0))
    }

    @Test func aClickOffTheTextViewInTheBoxIsTheTextViews() {
        let scroll = ComposerScrollView(font: .systemFont(ofSize: 13))
        scroll.frame = NSRect(x: 0, y: 0, width: 300, height: 200)
        let window = NSWindow(contentRect: scroll.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.contentView = scroll
        Self.kept.append(window)
        scroll.textView.string = "one line"
        scroll.textView.setFrameSize(NSSize(width: 300, height: 20))
        #expect(scroll.hitTest(NSPoint(x: 100, y: 100)) === scroll.textView)
    }

    @Test func aClickInTheBoxLeavesTheCaretToTheTextView() {
        let (editor, view) = editor("one\ntwo")
        view.setSelectedRange(NSRange(location: 2, length: 0))
        editor.placeCaret(at: point(view, x: 200, y: 45))
        #expect(view.selectedRange() == NSRange(location: 2, length: 0))
    }
}
