import AppKit
import Observation
import SwiftUI

@MainActor @Observable
final class FindModel {
    var isOpen = false
    var showReplace = false
    var query = "" {
        didSet { if query != oldValue { search() } }
    }
    var replacement = ""
    var caseSensitive = false {
        didSet { search() }
    }
    var wholeWord = false {
        didSet { search() }
    }
    var regex = false {
        didSet { search() }
    }
    private(set) var matches: [NSRange] = []
    private(set) var current: Int?
    private(set) var invalid = false
    private(set) var focusRequest = 0

    @ObservationIgnored weak var controller: CodeEditorController?
    @ObservationIgnored private var expression: NSRegularExpression?
    @ObservationIgnored private var highlighted: [NSRange] = []
    @ObservationIgnored private var researchQueued = false
    static let cap = 10_000
    static let highlightCap = 2_000

    var countLabel: String {
        if query.isEmpty { return "" }
        if matches.isEmpty { return "No results" }
        let total = matches.count >= Self.cap ? "\(Self.cap)+" : "\(matches.count)"
        return "\((current ?? 0) + 1) of \(total)"
    }

    func open(replace: Bool) {
        if let text = controller?.textView, text.selectedRange().length > 0 {
            let selected = (text.string as NSString).substring(with: text.selectedRange())
            if !selected.contains("\n") { query = selected }
        }
        if replace { showReplace = true }
        isOpen = true
        focusRequest += 1
        search()
    }

    func close() {
        isOpen = false
        clearHighlights()
        matches = []
        current = nil
        controller?.focus()
    }

    func useSelection() {
        guard let text = controller?.textView, text.selectedRange().length > 0 else { return }
        query = (text.string as NSString).substring(with: text.selectedRange())
    }

    func search() {
        guard isOpen, let controller else { return }
        clearHighlights()
        matches = []
        current = nil
        invalid = false
        expression = nil
        guard !query.isEmpty else { return }
        var pattern = regex ? query : NSRegularExpression.escapedPattern(for: query)
        if wholeWord { pattern = "\\b(?:" + pattern + ")\\b" }
        guard let expression = try? NSRegularExpression(pattern: pattern, options: caseSensitive ? [] : [.caseInsensitive]) else {
            invalid = true
            return
        }
        self.expression = expression
        let string = controller.document.storage.string
        var found: [NSRange] = []
        expression.enumerateMatches(in: string, range: NSRange(location: 0, length: (string as NSString).length)) { result, _, stop in
            guard let range = result?.range, range.length > 0 else { return }
            found.append(range)
            if found.count >= Self.cap { stop.pointee = true }
        }
        matches = found
        let caret = controller.textView.selectedRange().location
        current = found.isEmpty ? nil : (found.firstIndex { $0.location >= caret } ?? 0)
        highlight()
    }

    func textChanged() {
        guard isOpen, !researchQueued else { return }
        researchQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            researchQueued = false
            let keep = current
            search()
            if let keep, !matches.isEmpty { current = min(keep, matches.count - 1) }
            highlight()
        }
    }

    func next() { step(1) }
    func previous() { step(-1) }

    private func step(_ delta: Int) {
        if !isOpen { open(replace: false) }
        guard !matches.isEmpty else { return }
        current = ((current ?? -delta) + delta + matches.count) % matches.count
        highlight()
        reveal()
    }

    private func reveal() {
        guard let current, let text = controller?.textView else { return }
        text.setSelectedRange(matches[current])
        text.scrollRangeToVisible(matches[current])
    }

    func replaceOne() {
        guard let current, let expression, let text = controller?.textView else { return }
        let range = matches[current]
        let found = (text.string as NSString).substring(with: range)
        let with = regex
            ? expression.stringByReplacingMatches(in: found, range: NSRange(location: 0, length: (found as NSString).length), withTemplate: replacement)
            : replacement
        guard text.shouldChangeText(in: range, replacementString: with) else { return }
        text.textStorage?.replaceCharacters(in: range, with: with)
        text.didChangeText()
        search()
        if !matches.isEmpty {
            self.current = matches.firstIndex { $0.location >= range.location + (with as NSString).length } ?? 0
            highlight()
            reveal()
        }
    }

    func replaceAll() {
        guard let expression, !matches.isEmpty, let controller else { return }
        let text = controller.textView
        let template = regex ? replacement : NSRegularExpression.escapedTemplate(for: replacement)
        controller.undo.beginUndoGrouping()
        for range in matches.reversed() {
            let found = (text.string as NSString).substring(with: range)
            let with = expression.stringByReplacingMatches(
                in: found, range: NSRange(location: 0, length: (found as NSString).length), withTemplate: template)
            guard text.shouldChangeText(in: range, replacementString: with) else { continue }
            text.textStorage?.replaceCharacters(in: range, with: with)
            text.didChangeText()
        }
        controller.undo.endUndoGrouping()
        search()
    }

    private func highlight() {
        clearHighlights()
        guard let layout = controller?.textView.layoutManager else { return }
        let shown = matches.prefix(Self.highlightCap)
        for (index, range) in shown.enumerated() {
            let color = index == current ? Theme.Editor.findCurrent : Theme.Editor.findMatch
            layout.addTemporaryAttribute(.backgroundColor, value: NSColor(color), forCharacterRange: range)
        }
        if let current, current >= Self.highlightCap {
            layout.addTemporaryAttribute(.backgroundColor, value: NSColor(Theme.Editor.findCurrent), forCharacterRange: matches[current])
        }
        highlighted = Array(shown)
        if let current { highlighted.append(matches[current]) }
    }

    private func clearHighlights() {
        guard let controller, let layout = controller.textView.layoutManager else { return }
        let length = controller.document.storage.length
        for range in highlighted {
            layout.removeTemporaryAttribute(.backgroundColor, forCharacterRange: NSIntersectionRange(range, NSRange(location: 0, length: length)))
        }
        highlighted = []
    }
}

@MainActor protocol FindBarModel: AnyObject, Observable {
    var query: String { get set }
    var caseSensitive: Bool { get set }
    var wholeWord: Bool { get set }
    var regex: Bool { get set }
    var countLabel: String { get }
    var hasMatches: Bool { get }
    var invalidMessage: String? { get }
    var focusRequest: Int { get }
    var canReplace: Bool { get }
    var showReplace: Bool { get set }
    var replacement: String { get set }
    var canReplaceOne: Bool { get }
    func fieldFocus(_ on: Bool)
    func barMoved(_ frame: CGRect)
    func next()
    func previous()
    func close()
    func replaceOne()
    func replaceAll()
}

extension FindModel: FindBarModel {
    var hasMatches: Bool { !matches.isEmpty }
    var invalidMessage: String? { invalid ? FindError().message : nil }
    var canReplace: Bool { true }
    var canReplaceOne: Bool { current != nil }
    func fieldFocus(_ on: Bool) {}
    func barMoved(_ frame: CGRect) {}
}

extension TranscriptFind: FindBarModel {
    var hasMatches: Bool { !hits.isEmpty }
    var invalidMessage: String? { invalid?.message }
    var canReplace: Bool { false }
    var showReplace: Bool {
        get { false }
        set {}
    }
    var replacement: String {
        get { "" }
        set {}
    }
    var canReplaceOne: Bool { false }
    func fieldFocus(_ on: Bool) { fieldFocused = on }
    func barMoved(_ frame: CGRect) { Self.barFrame = frame }
    func replaceOne() {}
    func replaceAll() {}
}

extension StoryID.Editor.Find {
    package static let matchCase = StoryID(.editor, "find.case")
    package static let wholeWord = StoryID(.editor, "find.word")
    package static let regex = StoryID(.editor, "find.regex")
    package static let count = StoryID(.editor, "find.count")
    package static let invalid = StoryID(.editor, "find.invalid")
}

struct FindBar<Model: FindBarModel>: View {
    let find: Model
    @FocusState private var field: Field?

    private enum Field { case query, replacement }

    var body: some View {
        @Bindable var find = find
        HStack(alignment: .top, spacing: Space.xs) {
            if find.canReplace {
                IconButton(symbol: find.showReplace ? "chevron.down" : "chevron.right", kind: .small, font: Chrome.glyphTreeChevron,
                           help: "Replace") { find.showReplace.toggle() }
                    .storyID(StoryID.Editor.Find.toggleReplace)
            }
            VStack(spacing: Space.xs) {
                HStack(spacing: Space.xs) {
                    HStack(spacing: Space.xxs) {
                        TextField("Find", text: $find.query)
                            .textFieldStyle(.plain)
                            .storyID(StoryID.Editor.Find.field)
                            .font(Chrome.body)
                            .foregroundStyle(Theme.text)
                            .focused($field, equals: .query)
                            .onSubmit { find.next() }
                            .onKeyPress(.return, phases: .down) { press in
                                guard press.modifiers.contains(.shift) else { return .ignored }
                                find.previous()
                                return .handled
                            }
                        Toggle(label: "Aa", isOn: find.caseSensitive, help: "Match Case (⌥⌘C)") { find.caseSensitive.toggle() }
                            .storyID(StoryID.Editor.Find.matchCase)
                        Toggle(label: "ab", isOn: find.wholeWord, underline: true, help: "Match Whole Word (⌥⌘W)") { find.wholeWord.toggle() }
                            .storyID(StoryID.Editor.Find.wholeWord)
                        Toggle(label: ".*", isOn: find.regex, help: "Use Regular Expression (⌥⌘R)") { find.regex.toggle() }
                            .storyID(StoryID.Editor.Find.regex)
                    }
                    .modifier(FindField(failed: find.invalidMessage != nil, focused: field == .query))
                    Text(find.countLabel)
                        .font(Chrome.labelDigits)
                        .foregroundStyle(!find.query.isEmpty && !find.hasMatches ? Theme.danger : Theme.secondary)
                        .lineLimit(1)
                        .fixedSize()
                        .storyID(StoryID.Editor.Find.count)
                    IconButton(symbol: "arrow.up", kind: .small, font: Chrome.label, help: "Previous Match (⇧Enter)") { find.previous() }
                        .storyID(StoryID.Editor.Find.previous)
                        .disabled(!find.hasMatches)
                    IconButton(symbol: "arrow.down", kind: .small, font: Chrome.label, help: "Next Match (Enter)") { find.next() }
                        .storyID(StoryID.Editor.Find.next)
                        .disabled(!find.hasMatches)
                    IconButton(symbol: "xmark", kind: .small, font: Chrome.label, help: "Close (Escape)") { find.close() }
                        .storyID(StoryID.Editor.Find.close)
                }
                if let message = find.invalidMessage {
                    Text(message)
                        .font(Chrome.caption)
                        .foregroundStyle(Theme.text)
                        .padding(.horizontal, Space.sm)
                        .padding(.vertical, Space.xxs)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Theme.background, in: RoundedRectangle(cornerRadius: Radius.chip))
                        .overlay(RoundedRectangle(cornerRadius: Radius.chip).strokeBorder(Theme.danger, lineWidth: Stroke.hairline))
                        .storyID(StoryID.Editor.Find.invalid)
                }
                if find.showReplace {
                    HStack(spacing: Space.xs) {
                        TextField("Replace", text: $find.replacement)
                            .textFieldStyle(.plain)
                            .storyID(StoryID.Editor.Find.replaceField)
                            .font(Chrome.body)
                            .foregroundStyle(Theme.text)
                            .focused($field, equals: .replacement)
                            .onSubmit { find.replaceOne() }
                            .modifier(FindField(failed: false, focused: field == .replacement))
                        IconButton(symbol: "arrow.turn.down.right", kind: .small, font: Chrome.label, help: "Replace (⇧⌘1)") {
                            find.replaceOne()
                        }
                        .storyID(StoryID.Editor.Find.replace)
                        .keyboardShortcut("1", modifiers: [.command, .shift])
                        .disabled(!find.canReplaceOne)
                        IconButton(symbol: "text.badge.checkmark", kind: .small, font: Chrome.label, help: "Replace All (⌥⌘↩)") {
                            find.replaceAll()
                        }
                        .storyID(StoryID.Editor.Find.replaceAll)
                        .keyboardShortcut(.return, modifiers: [.command, .option])
                        .disabled(!find.hasMatches)
                        Spacer(minLength: 0)
                    }
                }
            }
        }
        .padding(Inset.floatingBar)
        .frame(maxWidth: Size.Editor.find)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Radius.panel))
        .overlay(RoundedRectangle(cornerRadius: Radius.panel).strokeBorder(Theme.border, lineWidth: Stroke.hairline))
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { find.barMoved($0) }
        .onExitCommand { find.close() }
        .onAppear { field = .query }
        .onChange(of: find.focusRequest) {
            field = .query
            DispatchQueue.main.async { (NSApp.keyWindow?.firstResponder as? NSTextView)?.selectAll(nil) }
        }
        .onChange(of: field) { _, now in find.fieldFocus(now == .query) }
    }
}

private struct FindField: ViewModifier {
    let failed: Bool
    let focused: Bool

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, Space.sm)
            .frame(height: Size.iconButtonSmall)
            .background(Theme.background, in: RoundedRectangle(cornerRadius: Radius.chip))
            .overlay(
                RoundedRectangle(cornerRadius: Radius.chip)
                    .strokeBorder(failed ? Theme.danger : (focused ? Theme.borderFocused : Theme.border), lineWidth: Stroke.hairline)
            )
    }
}

private struct Toggle: View {
    let label: String
    let isOn: Bool
    var underline = false
    let help: String
    let action: () -> Void
    @StateObject private var hovered = Local(false)

    var body: some View {
        Button(action: action) {
            Text(label)
                .font(Chrome.captionStrong)
                .underline(underline)
                .foregroundStyle(isOn || hovered.value ? Theme.text : Theme.secondary)
                .frame(width: Size.Editor.findToggle, height: Size.Editor.findToggle)
                .background(isOn ? Theme.surfaceHover : .clear, in: RoundedRectangle(cornerRadius: Radius.glyph))
                .overlay(RoundedRectangle(cornerRadius: Radius.glyph).strokeBorder(isOn ? Theme.accent : .clear, lineWidth: Stroke.hairline))
                .hitTarget(Size.Editor.findToggleReach)
        }
        .buttonStyle(.plain)
        .hitTargetRoom(Size.Editor.findToggleReach)
        .onHover { hovered.value = $0 }
        .tip(help)
    }
}

struct FindTicks: View {
    let find: FindModel
    let lines: LineIndex

    var body: some View {
        let count = CGFloat(max(lines.count, 1))
        let places = find.matches.map { CGFloat(lines.line(at: $0.location)) / count }
        SizedPath { size in
            guard size.height > 0 else { return Path() }
            let tick = Size.Editor.findTick
            let track = size.height - tick.height
            var drawn = Set<Int>()
            var path = Path()
            for place in places {
                let y = place * track
                guard drawn.insert(Int(y)).inserted else { continue }
                path.addRect(CGRect(x: 0, y: y, width: tick.width, height: tick.height))
            }
            return path
        }
        .fill(Theme.accent)
        .frame(width: Size.Editor.findTick.width)
        .padding(.trailing, Size.Editor.findTickInset)
        .allowsHitTesting(false)
        .storyID(StoryID.Editor.Find.ticks)
    }
}
