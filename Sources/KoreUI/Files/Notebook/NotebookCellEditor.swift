import AppKit
import KoreCore
import SwiftUI

/// The edited cell's source (design §1a, edit mode): a text view in the editor's colours that
/// grows with its lines, with VS Code's notebook keys. Only the cell in edit mode has one; every
/// other cell shows its source as text (`NotebookSource`), so a long notebook stays light.
struct NotebookCellEditor: NSViewRepresentable {
    let id: String
    let text: String
    let language: Language
    let editor: NotebookEditor
    let zoom: CGFloat
    /// Line numbers in the well's left margin.
    var numbers = false

    func makeNSView(context: Context) -> NotebookTextView {
        let view = NotebookTextView.make()
        view.cell = id
        view.notebook = editor
        view.language = language
        view.zoom = zoom
        view.numbers = numbers
        view.setUp()
        view.setText(text)
        if let caret = editor.startCaret {
            editor.startCaret = nil
            let at = caret < 0 ? (text as NSString).length : min(caret, (text as NSString).length)
            view.setSelectedRange(NSRange(location: at, length: 0))
        }
        view.setStoryID(StoryID.Notebook.editor(id))
        DispatchQueue.main.async { view.takeKeyboard() }
        return view
    }

    func updateNSView(_ view: NotebookTextView, context: Context) {
        view.cell = id
        view.notebook = editor
        if view.language != language || view.zoom != zoom || view.numbers != numbers {
            view.language = language
            view.zoom = zoom
            view.numbers = numbers
            view.setUp()
            view.recolor()
        }
        // An outside change (undo of a delete, Source edits): the text follows.
        if view.string != text, !view.hasMarkedText() { view.setText(text) }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView view: NotebookTextView, context: Context) -> CGSize? {
        let width = proposal.width ?? view.bounds.width
        guard width > 0, width.isFinite else { return nil }
        return CGSize(width: width, height: view.height(for: width))
    }
}

/// The text view of the edited cell.
final class NotebookTextView: NSTextView {
    var cell = ""
    weak var notebook: NotebookEditor?
    var language: Language = .plain
    var zoom: CGFloat = 1
    var numbers = false
    private var margin: CGFloat = 0
    private var coloring = false

    /// The text starts after the numbers' margin, on the left only.
    override var textContainerOrigin: NSPoint { NSPoint(x: margin, y: 0) }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        textContainer?.containerSize = NSSize(width: max(1, newSize.width - margin), height: CGFloat.greatestFiniteMagnitude)
    }

    /// A text view on TextKit 1 (its line fragments number the lines).
    static func make() -> NotebookTextView {
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = false
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        return NotebookTextView(frame: .zero, textContainer: container)
    }

    @MainActor func setUp() {
        isRichText = false
        allowsUndo = true
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        isContinuousSpellCheckingEnabled = false
        isGrammarCheckingEnabled = false
        smartInsertDeleteEnabled = false
        drawsBackground = false
        isVerticallyResizable = false
        isHorizontallyResizable = false
        // The numbers' column: as wide as the static text's (`NotebookSourceText`).
        margin = numbers ? Size.Notebook.lineNumbers + Size.Notebook.lineNumberGap : 0
        textContainerInset = .zero
        textContainer?.lineFragmentPadding = 0
        insertionPointColor = NSColor(Theme.Editor.caret)
        selectedTextAttributes = [.backgroundColor: NSColor(Theme.Editor.selection)]
        let font = NSFont.monospacedSystemFont(ofSize: 12 * zoom, weight: .regular)
        self.font = font
        typingAttributes = Self.attributes(font: font, zoom: zoom)
        delegate = self
    }

    static func attributes(font: NSFont, zoom: CGFloat) -> [NSAttributedString.Key: Any] {
        let style = NSMutableParagraphStyle()
        let line = Size.Notebook.line * zoom
        style.minimumLineHeight = line
        style.maximumLineHeight = line
        return [.font: font, .paragraphStyle: style, .foregroundColor: NSColor(Theme.Syntax.plain),
                .baselineOffset: (line - (font.ascender - font.descender)) / 2]
    }

    @MainActor func setText(_ text: String) {
        let selection = selectedRanges
        string = text
        recolor()
        let length = (text as NSString).length
        selectedRanges = selection.map { NSValue(range: NSRange(location: min($0.rangeValue.location, length), length: 0)) }
    }

    /// The editor's colours over the whole cell (cells are short; long ones stay plain).
    @MainActor func recolor() {
        guard let storage = textStorage, !coloring else { return }
        coloring = true
        defer { coloring = false }
        let font = self.font ?? .monospacedSystemFont(ofSize: 12 * zoom, weight: .regular)
        let base = Self.attributes(font: font, zoom: zoom)
        let whole = NSRange(location: 0, length: storage.length)
        storage.beginEditing()
        storage.setAttributes(base, range: whole)
        if SyntaxText.fits(storage.string) {
            // The editor's colours, run by run (SwiftUI colours, so each is made an AppKit one).
            let colored = SyntaxText.attributed(storage.string, language)
            var at = 0
            for run in colored.runs {
                let length = String(colored[run.range].characters).utf16.count
                if let color = run.foregroundColor, at + length <= storage.length {
                    storage.addAttribute(.foregroundColor, value: NSColor(color), range: NSRange(location: at, length: length))
                }
                at += length
            }
        }
        storage.endEditing()
    }

    func height(for width: CGFloat) -> CGFloat {
        let line = Size.Notebook.line * zoom
        guard let container = textContainer, let layout = layoutManager else { return line }
        container.containerSize = NSSize(width: max(1, width - margin), height: CGFloat.greatestFiniteMagnitude)
        layout.ensureLayout(for: container)
        // The used rect holds the empty line after a last newline too.
        return max(line, ceil(layout.usedRect(for: container).height))
    }

    /// Each line's number, right-aligned in the margin, on its first fragment.
    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        guard numbers, let layout = layoutManager, let container = textContainer else { return }
        MainActor.assumeIsolated {
            let font = NSFont.monospacedSystemFont(ofSize: 12 * zoom, weight: .regular)
            let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor(Theme.Notebook.lineNumber)]
            let text = string as NSString
            let width = Size.Notebook.lineNumbers
            var line = 1
            var index = 0
            let line18 = Size.Notebook.line * zoom
            func draw(_ n: Int, top: CGFloat) {
                let label = "\(n)" as NSString
                let size = label.size(withAttributes: attributes)
                label.draw(at: NSPoint(x: width - size.width, y: top + (line18 - size.height) / 2), withAttributes: attributes)
            }
            while index < text.length {
                let paragraph = text.paragraphRange(for: NSRange(location: index, length: 0))
                let glyph = layout.glyphIndexForCharacter(at: paragraph.location)
                let fragment = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
                if fragment.maxY >= rect.minY, fragment.minY <= rect.maxY { draw(line, top: fragment.minY) }
                line += 1
                index = paragraph.upperBound
            }
            // The empty line after a last newline, or an empty cell.
            if text.length == 0 || text.hasSuffix("\n") {
                let extra = layout.extraLineFragmentRect
                draw(line, top: text.length == 0 ? 0 : extra.minY)
            }
            _ = container
        }
    }

    @MainActor func takeKeyboard() {
        guard let window, notebook?.editing == cell else { return }
        if window.firstResponder !== self { window.makeFirstResponder(self) }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        MainActor.assumeIsolated { takeKeyboard() }
    }

    override func becomeFirstResponder() -> Bool {
        let took = super.becomeFirstResponder()
        if took {
            MainActor.assumeIsolated {
                if let notebook, notebook.editing != cell { notebook.enterEdit(cell) }
            }
        }
        return took
    }

    // MARK: Keys (design §6, both modes)

    override func keyDown(with event: NSEvent) {
        let handled = MainActor.assumeIsolated { handle(event) }
        if !handled { super.keyDown(with: event) }
    }

    @MainActor private func handle(_ event: NSEvent) -> Bool {
        guard let notebook else { return false }
        let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let key = event.charactersIgnoringModifiers ?? ""
        switch (event.keyCode, mods) {
        case (36, .shift), (76, .shift):
            notebook.runAndAdvance()
        case (36, .command), (36, .control), (76, .command), (76, .control):
            notebook.runInPlace()
        case (36, .option), (76, .option):
            notebook.runAndInsert()
        case (53, []):
            notebook.leaveEdit()
            window?.makeFirstResponder(nil)
        case (126, .option):
            notebook.move(-1)
        case (125, .option):
            notebook.move(1)
        case (126, []) where caretLine == 0 && !hasSelection:
            // Past the first line: the cell above, as VS Code does.
            return notebook.editNeighbour(cell, by: -1, atEnd: true)
        case (125, []) where caretLine == lineCount - 1 && !hasSelection:
            return notebook.editNeighbour(cell, by: 1, atEnd: false)
        case (_, .command) where key == "s":
            _ = notebook.document?.save()
        case (_, .command) where key == "f":
            notebook.find.open()
        default:
            return false
        }
        return true
    }

    private var hasSelection: Bool { selectedRange().length > 0 }

    private var caretLine: Int {
        let text = string as NSString
        let at = min(selectedRange().location, text.length)
        var line = 0
        text.enumerateSubstrings(in: NSRange(location: 0, length: at), options: [.byLines, .substringNotRequired]) { _, _, _, _ in line += 1 }
        if at > 0, text.character(at: at - 1) == 10 { return line }
        return max(0, line - 1)
    }

    private var lineCount: Int {
        string.reduce(1) { $1 == "\n" ? $0 + 1 : $0 }
    }

    /// Return keeps the line's indent, and adds one after a line ending in ":" (Python).
    override func insertNewline(_ sender: Any?) {
        let text = string as NSString
        let at = selectedRange().location
        let start = text.lineRange(for: NSRange(location: min(at, text.length), length: 0)).location
        let line = text.substring(with: NSRange(location: start, length: at - start))
        var indent = String(line.prefix { $0 == " " || $0 == "\t" })
        if line.trimmingCharacters(in: .whitespaces).hasSuffix(":") { indent += "    " }
        insertText("\n" + indent, replacementRange: selectedRange())
    }

    override func insertTab(_ sender: Any?) {
        insertText("    ", replacementRange: selectedRange())
    }
}

extension NotebookTextView: NSTextViewDelegate {
    func textDidChange(_ notification: Notification) {
        MainActor.assumeIsolated {
            recolor()
            invalidateIntrinsicContentSize()
            notebook?.setSource(cell, string)
        }
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        MainActor.assumeIsolated { notebook?.caret = selectedRange().location }
    }
}
