import AppKit
import KoreCore
import SwiftUI

enum MarkdownRenderer: FileRenderer {
    static let id = "markdown"
    static let hasRaw = true

    static func matches(_ file: FileInfo) -> Bool {
        ["md", "markdown", "mdown", "mkd"].contains(file.ext)
    }

    static func makeView(_ file: FileInfo, context: RendererContext) -> AnyView {
        AnyView(MarkdownFileView(file: file, context: context))
    }
}

@MainActor final class MarkdownState: PlacedRenderer {
    var segments: (token: Int, value: [MarkdownSegment])? {
        didSet {
            runs.show(segments?.value ?? [])
            selection.clear()
        }
    }
    let place = RowPlace()
    let runs = MarkdownRuns()
    lazy var selection = TranscriptSelection(store: runs)
    private(set) var diagrams: [Int: DiagramPage] = [:]

    func diagram(_ run: Int) -> DiagramPage {
        if let page = diagrams[run] { return page }
        let page = DiagramPage(block: true)
        diagrams[run] = page
        return page
    }
}

@MainActor final class MarkdownRuns: SelectionSource {
    private(set) var ids: [UUID] = []
    private var segments: [MarkdownSegment] = []
    private var position: [UUID: Int] = [:]

    func show(_ segments: [MarkdownSegment]) {
        self.segments = segments
        ids = segments.map { _ in UUID() }
        position = Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($1, $0) })
    }

    func index(of entry: UUID) -> Int? { position[entry] }

    var selectionBounds: (first: UUID, last: UUID)? {
        guard let first = ids.first, let last = ids.last else { return nil }
        return (first, last)
    }

    func selectionMarkdown(from start: TextPoint, to end: TextPoint) -> String {
        guard let s = position[start.entry], let e = position[end.entry], s <= e else { return "" }
        return (s...e).compactMap { i -> String? in
            switch segments[i].kind {
            case .text(let text):
                let clip = Clip(lo: i == s ? start : nil, hi: i == e ? end : nil)
                let part = SelectionCopy.markdownText(text[...], clip)
                return part.isEmpty ? nil : part
            case .image(let source, let alt): return "![\(alt)](\(source))"
            case .diagram(let source): return "```mermaid\n\(source)\n```"
            }
        }.joined(separator: "\n\n")
    }

    func selectionHTML(from start: TextPoint, to end: TextPoint) -> String? {
        guard start.entry == end.entry, let i = position[start.entry], case .text(let text) = segments[i].kind else { return nil }
        return SelectionCopy.tableHTML(text[...], Clip(lo: start, hi: end))
    }
}

private struct MarkdownFileView: View {
    let file: FileInfo
    let context: RendererContext
    private let state: MarkdownState
    @StateObject private var loaded: Local<Loaded<[MarkdownSegment]>>

    init(file: FileInfo, context: RendererContext) {
        self.file = file
        self.context = context
        let state = context.memory.state { MarkdownState() }
        self.state = state
        let kept = state.segments.flatMap { $0.token == context.reloadToken ? $0.value : nil }
        _loaded = StateObject(wrappedValue: Local(kept.map { .ready($0) } ?? .loading))
    }

    var body: some View {
        Group {
            switch loaded.value {
            case .loading: RendererLoading()
            case .tooLarge: RendererState.tooLarge(file, context: context)
            case .failed(let reason): RendererState.cantRender(file, reason: reason, context: context, hasRaw: true)
            case .ready(let segments):
                PlacedRows(place: state.place) {
                    LazyVStack(alignment: .leading, spacing: Markdown.blockGap) {
                        ForEach(segments) { segment in
                            Group {
                                switch segment.kind {
                                case .text(let text): MarkdownView(text: text)
                                case .image(let source, let alt): MarkdownImage(source: source, alt: alt, base: base, folder: context.folder, read: context.readNear)
                                case .diagram(let source): MermaidBlock(source: source, page: state.diagram(segment.id))
                                }
                            }
                            .selectionRow(state.runs.ids[segment.id])
                            .placedRow(segment.id, in: state.place)
                        }
                    }
                    .padding(.horizontal, ChatColumn.window.padding)
                    .padding(.top, Layout.Renderer.columnTop)
                    .padding(.bottom, Layout.Renderer.columnBottom)
                    .frame(maxWidth: ChatColumn.window.maxWidth, alignment: .leading)
                    .background(alignment: .topLeading) {
                        SelectionResponder(selection: state.selection, hidden: false, openLink: follow, onReady: focus)
                            .frame(width: Stroke.hairline, height: Stroke.hairline)
                    }
                    .coordinateSpace(.named(TranscriptSelection.space))
                    .environment(\.transcriptSelection, state.selection)
                    .frame(maxWidth: .infinity)
                }
                .environment(\.openURL, OpenURLAction(handler: open))
            }
        }
        .task(id: context.reloadToken) {
            if state.segments?.token != context.reloadToken { await load() }
        }
    }

    private var base: URL { file.url.deletingLastPathComponent() }

    private func load() async {
        guard file.size <= Limit.renderBytes else {
            loaded.value = .tooLarge
            return
        }
        do {
            let text = try await readText(file.url)
            let segments = await Task.detached { MarkdownSegment.split(text) }.value
            state.segments = (context.reloadToken, segments)
            loaded.value = .ready(segments)
            RenderTiming.ready(MarkdownRenderer.id)
        } catch {
            loaded.value = .failed(error.localizedDescription)
        }
    }

    private func focus(_ view: SelectionResponderView) {
        let takeFocus = context.takeFocus
        afterThisFrame { [weak view] in
            guard let view, !view.hiddenTab, view.selection?.responder === view,
                let window = view.window, takeFocus()
            else { return }
            window.makeFirstResponder(view)
        }
    }

    private func follow(_ url: URL) { context.follow(url, base) }

    private func open(_ url: URL) -> OpenURLAction.Result {
        follow(url)
        return .handled
    }
}

struct MarkdownSegment: Identifiable, Sendable {
    enum Kind: Sendable {
        case text(String)
        case image(source: String, alt: String)
        case diagram(String)
    }

    let id: Int
    let kind: Kind

    static let runLines = 40

    static func split(_ text: String) -> [MarkdownSegment] {
        var segments: [MarkdownSegment] = []
        var run: [Substring] = []
        var fence: Substring?
        var breakAfterBlank = false
        var diagram: (fence: Substring, lines: [Substring])?
        func flush() {
            if run.contains(where: { !$0.allSatisfy(\.isWhitespace) }) {
                segments.append(MarkdownSegment(id: segments.count, kind: .text(run.joined(separator: "\n"))))
            }
            run = []
        }
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.drop { $0 == " " }
            if let open = diagram {
                if trimmed.hasPrefix(open.fence), trimmed.dropFirst(3).allSatisfy(\.isWhitespace) {
                    segments.append(MarkdownSegment(id: segments.count, kind: .diagram(open.lines.joined(separator: "\n"))))
                    diagram = nil
                } else {
                    diagram?.lines.append(line)
                }
                continue
            }
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~"),
                trimmed.dropFirst(3).trimmingCharacters(in: .whitespaces).lowercased() == "mermaid"
            {
                flush()
                diagram = (trimmed.prefix(3), [])
                continue
            }
            if let open = fence {
                if trimmed.hasPrefix(open) { fence = nil }
                run.append(line)
                continue
            }
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                fence = trimmed.prefix(3)
                run.append(line)
                continue
            }
            if line.allSatisfy(\.isWhitespace) {
                if run.count >= runLines { breakAfterBlank = true }
                run.append(line)
                continue
            }
            if breakAfterBlank {
                breakAfterBlank = false
                if startsTopLevelBlock(line) { flush() }
            }
            if let image = standaloneImage(line) {
                flush()
                segments.append(MarkdownSegment(id: segments.count, kind: .image(source: image.source, alt: image.alt)))
                continue
            }
            run.append(line)
        }
        if let open = diagram {
            segments.append(MarkdownSegment(id: segments.count, kind: .diagram(open.lines.joined(separator: "\n"))))
        }
        flush()
        return segments
    }

    private static func startsTopLevelBlock(_ line: Substring) -> Bool {
        guard let first = line.first, first != " ", first != "\t", first != "|", first != ">" else { return false }
        if line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("+ ") { return false }
        let digits = line.prefix { $0.isNumber }
        if !digits.isEmpty, line.dropFirst(digits.count).hasPrefix(". ") || line.dropFirst(digits.count).hasPrefix(") ") {
            return false
        }
        return true
    }

    static func standaloneImage(_ line: Substring) -> (source: String, alt: String)? {
        let s = line.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("!["), s.hasSuffix(")"), let close = s.range(of: "](") {
            let alt = String(s[s.index(s.startIndex, offsetBy: 2)..<close.lowerBound])
            var source = String(s[close.upperBound..<s.index(before: s.endIndex)])
            if let space = source.firstIndex(of: " ") { source = String(source[..<space]) }
            source = source.trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
            return source.isEmpty || alt.contains("]") ? nil : (source, alt)
        }
        if s.lowercased().hasPrefix("<img"), s.hasSuffix(">"), let source = attribute("src", in: s) {
            return (source, attribute("alt", in: s) ?? "")
        }
        return nil
    }

    private static func attribute(_ name: String, in tag: String) -> String? {
        for quote in ["\"", "'"] {
            if let start = tag.range(of: "\(name)=\(quote)", options: .caseInsensitive),
                let end = tag[start.upperBound...].firstIndex(of: Character(quote))
            {
                return String(tag[start.upperBound..<end])
            }
        }
        return nil
    }
}

private struct MarkdownImage: View {
    let source: String
    let alt: String
    let base: URL
    let folder: URL

    static func inside(_ url: URL, _ roots: [URL]) -> Bool {
        let path = realPath(url.path)
        return roots.contains { path.hasPrefix(realPath($0.path) + "/") }
    }
    var read: (@MainActor (URL) async -> Data?)? = nil
    @StateObject private var image = Local<NSImage?>(nil)
    @StateObject private var tried = Local(false)

    var body: some View {
        Group {
            if let image = image.value, image.size.width > 0 {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: image.size.width, alignment: .leading)
                    .tip(alt)
            } else if tried.value, !alt.isEmpty {
                Text(alt).font(TextStyle.label).foregroundStyle(Theme.tertiary)
            } else {
                Color.clear.frame(height: Stroke.hairline)
            }
        }
        .task(id: source) {
            defer { tried.value = true }
            guard let url = localURL else { return }
            let side = ImageDecode.screenSide
            if let read {
                guard let data = await read(url) else { return }
                image.value = await ImageDecode.decoded(data, side: side)
            } else {
                guard Self.inside(url, [folder, base]) else { return }
                image.value = await FileBytes.off { LoadedImage(ImageDecode.image(url, side: side)) }.image
            }
        }
    }

    private var localURL: URL? {
        if let url = URL(string: source), let scheme = url.scheme {
            return scheme == "file" ? url : nil
        }
        let path = source.removingPercentEncoding ?? source
        return path.hasPrefix("/") ? URL(fileURLWithPath: path) : base.appendingPathComponent(path)
    }
}

private struct MermaidBlock: View {
    let source: String
    let page: DiagramPage
    @StateObject private var height: Local<CGFloat>

    init(source: String, page: DiagramPage) {
        self.source = source
        self.page = page
        _height = StateObject(wrappedValue: Local(page.height ?? Size.Diagram.blockHeight))
    }

    var body: some View {
        DiagramWeb(page: page)
            .frame(height: height.value)
            .task(id: source) {
                let height = height
                page.heightChanged = { height.value = $0 }
                page.draw(source)
            }
    }
}
