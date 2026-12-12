import AppKit
import SwiftUI

struct ComposerText: NSViewRepresentable {
    let chat: UUID
    let text: String
    let font: NSFont
    let placed: Placed?
    let editor: ComposerEditor
    let changed: (String) -> Void
    let command: (ComposerTextView, Selector) -> Bool
    var draft = WholeDraft()

    struct WholeDraft {
        var hasMore: () -> Bool = { false }
        var selected: (Bool) -> Void = { _ in }
        var clipboard: (ComposerTextView, ComposerTextView.Clipboard) -> Bool = { _, _ in false }
        var replaced: () -> Void = {}
    }

    struct Placed: Equatable {
        let chat: UUID
        let range: NSRange
        let text: String
        let serial: Int
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> ComposerScrollView {
        let scroll = ComposerScrollView(font: font)
        scroll.textView.delegate = context.coordinator
        context.coordinator.view = scroll.textView
        editor.view = scroll.textView
        return scroll
    }

    func updateNSView(_ scroll: ComposerScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.changed = changed
        coordinator.command = command
        coordinator.draft = draft
        editor.view = scroll.textView
        editor.undo = coordinator.undo
        let view = scroll.textView
        view.draft = draft
        coordinator.updating = true
        defer { coordinator.updating = false }
        if view.font != font { scroll.setFont(font) }
        let enabled = context.environment.isEnabled
        if view.isEditable != enabled {
            view.isEditable = enabled
            view.isSelectable = enabled
        }
        if coordinator.chat != chat {
            coordinator.chat = chat
            coordinator.undo.removeAllActions()
            view.endWholeDraft()
        }
        if text != view.shown, !view.hasMarkedText() {
            view.string = text
            view.shown = text
            coordinator.undo.removeAllActions()
            view.breakUndoCoalescing()
        }
        if let placed, placed.serial != coordinator.serial, placed.chat == chat, placed.text == text, view.shown == text {
            coordinator.serial = placed.serial
            let length = (text as NSString).length
            let location = min(max(placed.range.location, 0), length)
            let range = NSRange(location: location, length: min(max(placed.range.length, 0), length - location))
            view.setSelectedRange(range)
            DispatchQueue.main.async { [weak view] in
                guard let view else { return }
                view.scrollRangeToVisible(view.selectedRange())
            }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ComposerScrollView, context: Context) -> CGSize? {
        let width = proposal.width ?? nsView.bounds.width
        return CGSize(width: width, height: nsView.fittingHeight(width: width))
    }

    static func dismantleNSView(_ nsView: ComposerScrollView, coordinator: Coordinator) {
        nsView.textView.delegate = nil
    }

    @MainActor static func baseline(_ font: NSFont) -> CGFloat {
        ComposerScrollView.measure.defaultBaselineOffset(for: font)
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        weak var view: ComposerTextView? {
            didSet {
                view?.selectedWhole = { [weak self] whole in
                    guard let self else { return }
                    if self.updating {
                        DispatchQueue.main.async { [weak self] in self?.draft.selected(whole) }
                    } else {
                        self.draft.selected(whole)
                    }
                }
            }
        }
        var changed: (String) -> Void = { _ in }
        var command: (ComposerTextView, Selector) -> Bool = { _, _ in false }
        var draft = ComposerText.WholeDraft()
        var updating = false
        var chat: UUID?
        var serial = -1
        let undo = UndoManager()

        func textDidChange(_ notification: Notification) {
            guard let view else { return }
            let text = view.copiedText()
            view.shown = text
            changed(text)
        }

        func textView(_ textView: NSTextView, shouldChangeTextIn range: NSRange, replacementString: String?) -> Bool {
            guard let view = textView as? ComposerTextView, view.wholeDraft, !undo.isUndoing, !undo.isRedoing,
                range == NSRange(location: 0, length: (view.string as NSString).length)
            else { return true }
            draft.replaced()
            return true
        }

        func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard let textView = textView as? ComposerTextView else { return false }
            return command(textView, selector)
        }

        func undoManager(for view: NSTextView) -> UndoManager? { undo }
    }
}

package final class ComposerTextView: NSTextView {
    private(set) var key: NSEvent?
    var draft = ComposerText.WholeDraft()
    var selectedWhole: (Bool) -> Void = { _ in }
    package private(set) var wholeDraft = false {
        didSet { if wholeDraft != oldValue { selectedWhole(wholeDraft) } }
    }
    private var selectingAll = false

    enum Clipboard { case copy, cut, paste }
    var shown = ""

    func copiedText() -> String {
        guard let storage = textStorage else { return string }
        let text = storage.string as NSString
        let length = text.length
        guard length > 0 else { return "" }
        return withUnsafeTemporaryAllocation(of: unichar.self, capacity: length) { buffer in
            guard let base = buffer.baseAddress else { return storage.string }
            text.getCharacters(base, range: NSRange(location: 0, length: length))
            return String(decoding: buffer, as: UTF16.self)
        }
    }

    package override func keyDown(with event: NSEvent) {
        key = event
        defer { key = nil }
        if Self.isQueueKey(event) {
            doCommand(by: #selector(NSResponder.insertNewline(_:)))
            return
        }
        super.keyDown(with: event)
    }

    static func isQueueKey(_ event: NSEvent) -> Bool {
        (event.keyCode == 36 || event.keyCode == 76) && event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command
    }

    var caretOnFirstLine: Bool { caretOnEdgeLine(first: true) }
    var caretOnLastLine: Bool { caretOnEdgeLine(first: false) }

    private func caretOnEdgeLine(first: Bool) -> Bool {
        guard let storage = textStorage else { return true }
        let text = storage.string as NSString
        let location = min(selectedRange().location, text.length)
        let rest = first ? NSRange(location: 0, length: location) : NSRange(location: location, length: text.length - location)
        if text.rangeOfCharacter(from: .newlines, options: [], range: rest).location != NSNotFound { return false }
        guard first ? location > 0 : location < text.length, let layout = layoutManager else { return true }
        let caret = layout.glyphIndexForCharacter(at: min(location, text.length - 1))
        let edge = layout.glyphIndexForCharacter(at: first ? 0 : text.length - 1)
        return layout.lineFragmentRect(forGlyphAt: caret, effectiveRange: nil).minY
            == layout.lineFragmentRect(forGlyphAt: edge, effectiveRange: nil).minY
    }

    package override func selectAll(_ sender: Any?) {
        selectingAll = true
        super.selectAll(sender)
        selectingAll = false
        wholeDraft = draft.hasMore()
    }

    package override func setSelectedRanges(_ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting: Bool) {
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
        if !selectingAll { wholeDraft = false }
    }

    func endWholeDraft() { wholeDraft = false }

    package override func copy(_ sender: Any?) {
        if !draft.clipboard(self, .copy) { super.copy(sender) }
    }

    package override func cut(_ sender: Any?) {
        if !draft.clipboard(self, .cut) { super.cut(sender) }
    }

    package override func paste(_ sender: Any?) {
        if !draft.clipboard(self, .paste) { super.paste(sender) }
    }

    package override func validateMenuItem(_ item: NSMenuItem) -> Bool {
        extraValid(item.action) || super.validateMenuItem(item)
    }

    package override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        extraValid(item.action) || super.validateUserInterfaceItem(item)
    }

    private func extraValid(_ action: Selector?) -> Bool {
        switch action {
        case #selector(copy(_:)), #selector(cut(_:)): wholeDraft && isEditable
        case #selector(paste(_:)): isEditable && DraftClipboard.isOn(DraftClipboard.pasteboard)
        default: false
        }
    }
}

@MainActor
final class ComposerEditor: ObservableObject {
    weak var view: ComposerTextView?
    weak var undo: UndoManager?

    func placeCaret(at windowPoint: NSPoint) {
        guard let view, let layout = view.layoutManager, let container = view.textContainer else { return }
        if let box = view.enclosingScrollView, box.bounds.contains(box.convert(windowPoint, from: nil)) { return }
        let local = view.convert(windowPoint, from: nil)
        layout.ensureLayout(forBoundingRect: view.visibleRect, in: container)
        let used = layout.usedRect(for: container)
        let point = NSPoint(
            x: min(max(local.x, used.minX), used.maxX),
            y: min(max(local.y, used.minY + 1), max(used.maxY - 1, used.minY + 1)))
        var fraction: CGFloat = 0
        let index = layout.characterIndex(for: point, in: container, fractionOfDistanceBetweenInsertionPoints: &fraction)
        let length = (view.string as NSString).length
        view.window?.makeFirstResponder(view)
        view.setSelectedRange(NSRange(location: min(index + (fraction > 0.5 ? 1 : 0), length), length: 0))
    }
}

// Don't override scrollWheel: it turns off AppKit's responsive scrolling for this scroll view.
final class ComposerScrollView: NSScrollView {
    let textView: ComposerTextView
    private(set) var lineHeight: CGFloat

    static let measure = NSLayoutManager()

    init(font: NSFont) {
        let text = ComposerTextView(usingTextLayoutManager: false)
        textView = text
        lineHeight = Self.measure.defaultLineHeight(for: font)
        super.init(frame: .zero)
        text.isRichText = false
        text.importsGraphics = false
        text.allowsUndo = true
        text.isAutomaticQuoteSubstitutionEnabled = false
        text.writingToolsBehavior = .none
        text.inlinePredictionType = .no
        text.isAutomaticDashSubstitutionEnabled = false
        text.isAutomaticTextReplacementEnabled = false
        text.isAutomaticSpellingCorrectionEnabled = false
        text.isAutomaticLinkDetectionEnabled = false
        text.isAutomaticDataDetectionEnabled = false
        text.smartInsertDeleteEnabled = false
        text.usesFontPanel = false
        text.drawsBackground = false
        text.textColor = NSColor(Theme.text)
        text.insertionPointColor = NSColor(Theme.accent)
        text.font = font
        text.textContainerInset = .zero
        text.textContainer?.lineFragmentPadding = 0
        text.textContainer?.widthTracksTextView = true
        text.layoutManager?.allowsNonContiguousLayout = true
        text.isHorizontallyResizable = false
        text.isVerticallyResizable = true
        text.minSize = .zero
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        text.autoresizingMask = [.width]
        text.unregisterDraggedTypes()
        text.clipsToBounds = true
        clipsToBounds = true
        documentView = text
        hasVerticalScroller = true
        hasHorizontalScroller = false
        autohidesScrollers = true
        scrollerStyle = .overlay
        verticalScrollElasticity = .none
        drawsBackground = false
        contentView.drawsBackground = false
        borderType = .noBorder
    }

    required init?(coder: NSCoder) { nil }

    func setFont(_ font: NSFont) {
        textView.font = font
        lineHeight = Self.measure.defaultLineHeight(for: font)
    }

    func fittingHeight(width: CGFloat) -> CGFloat {
        let cap = (lineHeight * Layout.composerLines).rounded(.up)
        guard let layout = textView.layoutManager, let container = textView.textContainer else { return lineHeight }
        let measured = width.isFinite && width > 1 ? width : container.size.width
        guard measured.isFinite, measured > 1 else { return lineHeight }
        if abs(container.size.width - measured) > 0.5 {
            container.size = NSSize(width: measured, height: .greatestFiniteMagnitude)
        }
        layout.ensureLayout(forBoundingRect: NSRect(x: 0, y: 0, width: measured, height: cap + lineHeight), in: container)
        let used = layout.usedRect(for: container).height
        return min(max(used, lineHeight), cap).rounded(.up)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        return hit.isDescendant(of: contentView) && !hit.isDescendant(of: textView) ? textView : hit
    }

    override func setFrameSize(_ newSize: NSSize) {
        let old = frame.size
        super.setFrameSize(newSize)
        textView.minSize = NSSize(width: 0, height: contentSize.height)
        if abs(old.height - newSize.height) > 0.5, window?.firstResponder === textView {
            textView.scrollRangeToVisible(textView.selectedRange())
        }
        if abs(old.width - newSize.width) > 0.5, abs(fittingHeight(width: newSize.width) - newSize.height) > 0.5 {
            invalidateIntrinsicContentSize()
        }
    }
}
