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

    func makeNSView(context: Context) -> NotebookEditorScroll {
        let view = NotebookTextView.make()
        view.cell = id
        view.notebook = editor
        view.language = language
        view.zoom = zoom
        view.setUp()
        view.setText(text)
        if let caret = editor.startCaret {
            editor.startCaret = nil
            let at = caret < 0 ? (text as NSString).length : min(caret, (text as NSString).length)
            view.setSelectedRange(NSRange(location: at, length: 0))
            view.scrollRangeToVisible(NSRange(location: at, length: 0))
        }
        view.setStoryID(StoryID.Notebook.editor(id))
        let scroll = NotebookEditorScroll()
        scroll.documentView = view
        DispatchQueue.main.async { view.takeKeyboard() }
        return scroll
    }

    func updateNSView(_ scroll: NotebookEditorScroll, context: Context) {
        guard let view = scroll.documentView as? NotebookTextView else { return }
        view.cell = id
        view.notebook = editor
        if view.language != language || view.zoom != zoom {
            view.language = language
            view.zoom = zoom
            view.setUp()
            view.recolor()
        }
        // An outside change (undo of a delete, Source edits): the text follows.
        if view.string != text, !view.hasMarkedText() { view.setText(text) }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView scroll: NotebookEditorScroll, context: Context) -> CGSize? {
        guard let view = scroll.documentView as? NotebookTextView else { return nil }
        let width = proposal.width ?? scroll.bounds.width
        guard width > 0, width.isFinite else { return nil }
        return CGSize(width: width, height: view.height())
    }
}

/// The edited cell's well: its lines don't wrap (as the other cells', design `pre`), a long one
/// scrolls sideways inside the well; a mostly vertical wheel turn goes on to the notebook.
final class NotebookEditorScroll: NSScrollView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        drawsBackground = false
        hasVerticalScroller = false
        hasHorizontalScroller = true
        autohidesScrollers = true
        scrollerStyle = .overlay
        verticalScrollElasticity = .none
        horizontalScrollElasticity = .none
        borderType = .noBorder
    }

    required init?(coder: NSCoder) { fatalError() }

    override func scrollWheel(with event: NSEvent) {
        if abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX) { nextResponder?.scrollWheel(with: event) } else { super.scrollWheel(with: event) }
    }
}

/// The text view of the edited cell.
final class NotebookTextView: NSTextView {
    var cell = ""
    weak var notebook: NotebookEditor?
    var language: Language = .plain
    var zoom: CGFloat = 1
    private var coloring = false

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
        // Grows sideways with its longest line inside its scroll view; never wraps.
        isVerticallyResizable = true
        isHorizontallyResizable = true
        maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        autoresizingMask = []
        textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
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

    /// Its lines' height (they don't wrap).
    func height() -> CGFloat {
        let line = Size.Notebook.line * zoom
        guard let container = textContainer, let layout = layoutManager else { return line }
        layout.ensureLayout(for: container)
        // The used rect holds the empty line after a last newline too.
        return max(line, ceil(layout.usedRect(for: container).height))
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
