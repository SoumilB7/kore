import Foundation
import Observation
import src

/// ⌘F in a notebook (design §4f): the editor's find bar over the cells, with case, word and
/// regex toggles and where to look (code, Markdown source, rendered Markdown, outputs).
@MainActor @Observable
final class NotebookFind {
    enum Scope: String, CaseIterable, Hashable {
        case code, markdownSource, markdownRendered, outputs

        var title: String {
            switch self {
            case .code: "Code"
            case .markdownSource: "Markdown Source"
            case .markdownRendered: "Rendered Markdown"
            case .outputs: "Outputs"
            }
        }
    }

    /// Where a match is: a cell's source, or one of its outputs' text.
    enum Place: Hashable {
        case source
        case output(Int)
    }

    struct Match: Hashable {
        let cell: String
        let place: Place
        /// UTF-16 range in that text.
        let range: NSRange
    }

    var isOpen = false
    var query = "" { didSet { if query != oldValue { search() } } }
    var caseSensitive = false { didSet { search() } }
    var wholeWord = false { didSet { search() } }
    var regex = false { didSet { search() } }
    var scopes: Set<Scope> = [.code, .markdownSource, .outputs] { didSet { search() } }
    private(set) var matches: [Match] = []
    private(set) var current: Int?
    /// The regex didn't compile: the field shows it.
    private(set) var invalid = false
    @ObservationIgnored weak var editor: NotebookEditor?
    @ObservationIgnored private var dirty = false

    /// "2 of 7", "No results".
    var count: String {
        guard !query.isEmpty else { return "" }
        guard !matches.isEmpty else { return "No results" }
        return "\((current ?? 0) + 1) of \(matches.count)"
    }

    func open() {
        isOpen = true
        search()
    }

    func close() {
        isOpen = false
        matches = []
        current = nil
    }

    /// A cell changed: search again when the bar is open.
    func stale() {
        guard isOpen, !query.isEmpty, !dirty else { return }
        dirty = true
        Task { @MainActor in
            self.dirty = false
            self.search(keepCurrent: true)
        }
    }

    func next() { step(1) }
    func previous() { step(-1) }

    private func step(_ by: Int) {
        guard !matches.isEmpty else { return }
        current = ((current ?? (by > 0 ? -1 : 0)) + by + matches.count) % matches.count
        if let current { editor?.show(matches[current].cell) }
    }

    /// The matches in one cell's text, and which is current: what the views highlight.
    func ranges(_ cell: String, _ place: Place) -> (all: [NSRange], current: NSRange?) {
        guard isOpen, !matches.isEmpty else { return ([], nil) }
        let mine = matches.filter { $0.cell == cell && $0.place == place }
        let lit = current.map { matches[$0] }.flatMap { $0.cell == cell && $0.place == place ? $0.range : nil }
        return (mine.map(\.range), lit)
    }

    func search(keepCurrent: Bool = false) {
        guard isOpen, let editor, !query.isEmpty else {
            matches = []
            current = nil
            invalid = false
            return
        }
        guard let pattern = expression() else {
            invalid = true
            matches = []
            current = nil
            return
        }
        invalid = false
        let was = current.map { matches[$0] }
        var found: [Match] = []
        for cell in editor.cells {
            switch cell.kind {
            case .code:
                if scopes.contains(.code) { found += hits(pattern, cell.source, cell.id, .source) }
                if scopes.contains(.outputs) {
                    for (index, text) in Self.outputTexts(cell).enumerated() where !text.isEmpty {
                        found += hits(pattern, text, cell.id, .output(index))
                    }
                }
            case .markdown, .raw:
                if scopes.contains(.markdownSource) || (scopes.contains(.markdownRendered) && cell.kind == .markdown && editor.editing != cell.id) {
                    found += hits(pattern, cell.source, cell.id, .source)
                }
            }
        }
        matches = found
        if found.isEmpty {
            current = nil
        } else if keepCurrent, let was, let same = found.firstIndex(where: { $0.cell == was.cell && $0.place == was.place && $0.range.location >= was.range.location }) {
            current = same
        } else {
            // The first at or after the selected cell.
            let order = editor.cells.map(\.id)
            let start = editor.cursor.flatMap { order.firstIndex(of: $0) } ?? 0
            current = found.firstIndex { (order.firstIndex(of: $0.cell) ?? 0) >= start } ?? 0
            if let current { editor.show(found[current].cell) }
        }
    }

    private func expression() -> NSRegularExpression? {
        var pattern = regex ? query : NSRegularExpression.escapedPattern(for: query)
        if wholeWord { pattern = "\\b" + pattern + "\\b" }
        return try? NSRegularExpression(pattern: pattern, options: caseSensitive ? [] : [.caseInsensitive])
    }

    private func hits(_ pattern: NSRegularExpression, _ text: String, _ cell: String, _ place: Place) -> [Match] {
        pattern.matches(in: text, range: NSRange(location: 0, length: (text as NSString).length))
            .filter { $0.range.length > 0 }
            .prefix(1000)
            .map { Match(cell: cell, place: place, range: $0.range) }
    }

    /// Each output's text as the view shows it (streams, results, errors), "" for pictures.
    static func outputTexts(_ cell: NotebookCell) -> [String] {
        cell.outputs.map { output in
            switch output {
            case .stream(_, let text): NotebookTerminal.trimmed(text)
            case .error(let name, let value, let traceback):
                traceback.isEmpty ? "\(name): \(value)" : NotebookANSI.stripped(traceback.joined(separator: "\n"))
            case .display(let data, _, _), .result(_, let data, _):
                data.text("text/plain").map(NotebookTerminal.trimmed) ?? ""
            }
        }
    }
}
