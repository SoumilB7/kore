import AppKit
import KoreCore
import SwiftUI
import src

/// Each output read once: what it shows, and its picture once decoded. Kept by cell and place,
/// checked against the output itself (equal outputs share their strings, so the check is quick).
@MainActor final class NotebookRichCache {
    private struct Entry {
        let output: NotebookOutput
        let rich: NotebookRich
        var image: NSImage?
    }

    private var entries: [String: Entry] = [:]

    func rich(_ output: NotebookOutput, _ key: String) -> NotebookRich {
        if let entry = entries[key], entry.output == output { return entry.rich }
        let rich: NotebookRich
        switch output {
        case .display(let data, _, _), .result(_, let data, _): rich = NotebookRich.pick(data)
        default: rich = .nothing
        }
        entries[key] = Entry(output: output, rich: rich)
        if entries.count > 4000 { entries.removeAll() }
        return rich
    }

    func image(_ key: String) -> NSImage? { entries[key]?.image }
    func keep(_ image: NSImage, _ key: String) { entries[key]?.image = image }
    func forget(cell: String) { entries = entries.filter { !$0.key.hasPrefix(cell + "#") } }
}

/// A code cell's outputs (design §2): under its editor, on its left edge, with no frame; a
/// toolbar on hover; folded to one line when the cell's outputs are hidden; input()'s field
/// while the kernel waits.
struct NotebookOutputs: View {
    let cell: NotebookCell
    let editor: NotebookEditor
    let open: (URL) -> Void

    var body: some View {
        let outputs = cell.outputs
        VStack(alignment: .leading, spacing: 0) {
            if cell.outputsHidden, !outputs.isEmpty {
                NotebookFolded(title: "Outputs are collapsed", detail: Self.describe(outputs), outlined: true) {
                    editor.toggleOutputs([cell.id])
                }
                .storyID(StoryID.Notebook.outputsFolded(cell.id), press: { editor.toggleOutputs([cell.id]) })
            } else {
                ForEach(Array(outputs.enumerated()), id: \.offset) { index, output in
                    NotebookOutputItem(cell: cell.id, index: index, output: output, editor: editor, open: open)
                }
            }
            if case .input(let prompt, let password, _)? = editor.runner.runs[cell.id] {
                NotebookInput(cell: cell.id, prompt: prompt, password: password, editor: editor)
            }
        }
        .padding(.top, outputs.isEmpty ? 0 : Size.Notebook.outputTop)
    }

    /// "1 image", "3 outputs".
    static func describe(_ outputs: [NotebookOutput]) -> String {
        let images = outputs.filter {
            if case .display(let d, _, _) = $0 { return d.items.keys.contains { $0.hasPrefix("image/") } }
            if case .result(_, let d, _) = $0 { return d.items.keys.contains { $0.hasPrefix("image/") } }
            return false
        }.count
        if images == outputs.count { return images == 1 ? "1 image" : "\(images) images" }
        return outputs.count == 1 ? "1 output" : "\(outputs.count) outputs"
    }
}

/// A folded input or output: a chevron, a line, and what it holds (design §2j).
struct NotebookFolded: View {
    let title: String
    var mono = false
    let detail: String
    var outlined = false
    let unfold: () -> Void

    var body: some View {
        Button(action: unfold) {
            HStack(spacing: Space.md) {
                Image(systemName: "chevron.right").font(TextStyle.Notebook.status).foregroundStyle(Theme.tertiary)
                Text(title).font(mono ? TextStyle.Notebook.source : TextStyle.label).foregroundStyle(mono ? Theme.secondary : Theme.tertiary).lineLimit(1)
                Text("· " + detail).font(TextStyle.label).foregroundStyle(Theme.tertiary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Space.lg)
            .frame(height: Size.Notebook.collapsed)
            .background(outlined ? Color.clear : Theme.Notebook.well, in: RoundedRectangle(cornerRadius: Radius.chip))
            .overlay {
                if outlined { RoundedRectangle(cornerRadius: Radius.chip).strokeBorder(Theme.border, lineWidth: Stroke.hairline) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// One output, and its toolbar while the pointer is on it.
private struct NotebookOutputItem: View {
    let cell: String
    let index: Int
    let output: NotebookOutput
    let editor: NotebookEditor
    let open: (URL) -> Void
    @StateObject private var hovered = Local(false)

    var body: some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .onHover { hovered.value = $0 }
            .overlay(alignment: .topTrailing) {
                if hovered.value, editor.runner.runs[cell].map(Self.isLive) != true {
                    NotebookToolbar(buttons: [
                        .init(symbol: "text.badge.xmark", tip: "Clear Output", id: StoryID.Notebook.outputTool(cell, index, "clear")) { editor.clearOutput([cell]) },
                        .init(symbol: "doc.on.doc", tip: "Copy Output", id: StoryID.Notebook.outputTool(cell, index, "copy")) { copy() },
                        .init(symbol: "arrow.up.forward.square", tip: "Open in a Tab", id: StoryID.Notebook.outputTool(cell, index, "tab")) { openInTab() },
                    ])
                    .padding(.top, Size.Notebook.outputToolInset.height)
                    .padding(.trailing, Size.Notebook.outputToolInset.width)
                }
            }
            .storyID(StoryID.Notebook.output(cell, index))
    }

    private static func isLive(_ run: NotebookRunner.CellRun) -> Bool {
        switch run {
        case .running, .input: true
        default: false
        }
    }

    private var key: String { "\(cell)#\(index)" }

    @ViewBuilder private var content: some View {
        switch output {
        case .stream(let name, let text):
            NotebookText(cell: cell, index: index, text: NotebookTerminal.settled(NotebookTerminal.trimmed(text)), tone: name == "stderr" ? .stderr : .plain, editor: editor, open: open)
        case .error(let name, let value, let traceback):
            NotebookTraceback(cell: cell, index: index, name: name, value: value, traceback: traceback, editor: editor)
        case .display(let data, _, _), .result(_, let data, _):
            if let widget = data.items["application/vnd.jupyter.widget-view+json"]?["model_id"]?.string, let kernel = editor.runner.kernel {
                NotebookWidget(view: kernel.widgets.view(widget), fallback: data.text("text/plain"))
            } else {
                rich(editor.richCache.rich(output, key), result: Self.isResult(output))
            }
        }
    }

    private static func isResult(_ output: NotebookOutput) -> Bool {
        if case .result = output { return true }
        return false
    }

    @ViewBuilder private func rich(_ rich: NotebookRich, result: Bool) -> some View {
        switch rich {
        case .image(let data):
            NotebookPicture(key: key, data: data, cache: editor.richCache) { openPicture(data) }
        case .svg(let svg):
            NotebookPicture(key: key, data: Data(svg.utf8), cache: editor.richCache) { openPicture(Data(svg.utf8), ext: "svg") }
        case .table(let table):
            NotebookTableView(table: table)
        case .html(_, let plain):
            NotebookText(cell: cell, index: index, text: plain, tone: result ? .result : .plain, editor: editor, open: open)
        case .markdown(let text):
            MarkdownView(text: text).padding(Size.Notebook.outputInset)
        case .latex(let tex):
            NotebookMath(tex: tex)
        case .text(let text):
            NotebookText(cell: cell, index: index, text: text, tone: result ? .result : .plain, editor: editor, open: open)
        case .nothing:
            EmptyView()
        }
    }

    // MARK: Copy, Open in a Tab

    /// A plot copies as an image, a table as text (design §2i).
    private func copy() {
        let board = StoryHost.pasteboard
        board.clearContents()
        switch output {
        case .display, .result:
            switch editor.richCache.rich(output, key) {
            case .image(let data):
                if let image = NSImage(data: data) { board.writeObjects([image]) }
            case .table(let table): board.setString(table.tsv, forType: .string)
            default: board.setString(text, forType: .string)
            }
        default:
            board.setString(text, forType: .string)
        }
    }

    private var text: String {
        let texts = NotebookFind.outputTexts(NotebookCell.with(outputs: [output]))
        return texts.first ?? ""
    }

    private func openInTab() {
        switch output {
        case .display, .result:
            switch editor.richCache.rich(output, key) {
            case .image(let data): return openPicture(data)
            case .svg(let svg): return openPicture(Data(svg.utf8), ext: "svg")
            case .table(let table):
                if let url = NotebookScratch.write(Data(table.csv.utf8), name: "Output \(index + 1)", ext: "csv") { open(url) }
                return
            default: break
            }
        default: break
        }
        if let url = NotebookScratch.write(Data(text.utf8), name: "Output \(index + 1)", ext: "txt") { open(url) }
    }

    private func openPicture(_ data: Data, ext: String = "png") {
        if let url = NotebookScratch.write(data, name: "Output \(index + 1)", ext: ext) { open(url) }
    }
}

extension NotebookCell {
    /// A code cell holding just these outputs (to read their text).
    static func with(outputs: [NotebookOutput]) -> NotebookCell {
        var cell = NotebookCell.new(.code)
        cell.outputs = outputs
        return cell
    }
}

/// Where an output opened in a tab is written: a private folder of Kore's, emptied at launch.
enum NotebookScratch {
    static let folder: URL = {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Kore Notebook Outputs", isDirectory: true)
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    static func write(_ data: Data, name: String, ext: String) -> URL? {
        let stamp = UUID().uuidString.prefix(6)
        let url = folder.appendingPathComponent("\(name) \(stamp).\(ext)")
        do { try data.write(to: url, options: .atomic) } catch { return nil }
        return url
    }
}

// MARK: - Text

/// Monospaced output text: stdout, a result, stderr in its band. A long one shows its first
/// lines and one quiet line: "Scroll inside" (a fixed height, its own scroller) or "Open in a
/// tab" (design §2f). Find's matches are marked in it.
struct NotebookText: View {
    enum Tone { case plain, result, stderr }

    let cell: String
    let index: Int
    let text: String
    let tone: Tone
    let editor: NotebookEditor
    let open: (URL) -> Void

    var body: some View {
        let span = editor.span(cell, index)
        let head = span == .whole ? nil : NotebookTerminal.head(text, lines: Size.Notebook.shownLines)
        VStack(alignment: .leading, spacing: 0) {
            if let head, span == .cut {
                body(head.shown)
                    .mask(LinearGradient(stops: [.init(color: .black, location: 0.8), .init(color: .clear, location: 1)], startPoint: .top, endPoint: .bottom))
                cutLine(total: head.total)
            } else if head != nil, span == .scroll {
                ScrollView(.vertical) { body(text) }
                    .frame(maxHeight: Size.Notebook.scrollInside)
            } else {
                body(text)
            }
        }
    }

    private func body(_ shown: String) -> some View {
        text(shown)
            .font(TextStyle.Notebook.source)
            .lineSpacing(NotebookMetrics.lineSpacing)
            .foregroundStyle(tone == .stderr ? Theme.Notebook.errorText : tone == .result ? Theme.Notebook.result : Theme.Notebook.output)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .padding(Size.Notebook.outputInset)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(tone == .stderr ? Theme.Notebook.errorFill : Color.clear, in: RoundedRectangle(cornerRadius: Radius.chip))
    }

    /// A plain string unless Find marks something in it (the lighter text to lay out).
    private func text(_ shown: String) -> Text {
        editor.find.ranges(cell, .output(index)).all.isEmpty ? Text(verbatim: shown) : Text(attributed(shown))
    }

    private func attributed(_ shown: String) -> AttributedString {
        var value = AttributedString(shown)
        let (all, current) = editor.find.ranges(cell, .output(index))
        for range in all where range.upperBound <= (shown as NSString).length {
            if let r = Range(range, in: value) { value[r].backgroundColor = range == current ? Theme.Notebook.findCurrent : Theme.Notebook.findMatch }
        }
        return value
    }

    private func cutLine(total: Int) -> some View {
        HStack(spacing: Space.lg) {
            Text("\(total.formatted()) lines, the first \(Size.Notebook.shownLines) shown ·").foregroundStyle(Theme.Notebook.cut)
            Button("Scroll inside") { editor.setSpan(cell, index, .scroll) }
                .buttonStyle(.plain).foregroundStyle(Theme.Notebook.link)
                .storyID(StoryID.Notebook.outputTool(cell, index, "scroll"), press: { editor.setSpan(cell, index, .scroll) })
            Text("·").foregroundStyle(Theme.Notebook.cut)
            Button("Open in a tab") { openTab() }
                .buttonStyle(.plain).foregroundStyle(Theme.Notebook.link)
                .storyID(StoryID.Notebook.outputTool(cell, index, "opentab"), press: { openTab() })
        }
        .font(TextStyle.Notebook.cut)
        .padding(.horizontal, Size.Notebook.outputInset.leading)
        .padding(.top, Size.Notebook.outputInset.top)
    }

    private func openTab() {
        if let url = NotebookScratch.write(Data(text.utf8), name: "Output \(index + 1)", ext: "txt") { open(url) }
    }
}

/// The line spacing that puts 12 pt mono on Kore's 18 pt line.
@MainActor enum NotebookMetrics {
    /// Measured once per zoom.
    private static var spacing: (zoom: CGFloat, value: CGFloat)?

    static var lineSpacing: CGFloat {
        let zoom = Zoom.shared.scale
        if let spacing, spacing.zoom == zoom { return spacing.value }
        let font = NSFont.monospacedSystemFont(ofSize: 12 * zoom, weight: .regular)
        let value = max(0, Size.Notebook.line * zoom - NSLayoutManager().defaultLineHeight(for: font))
        spacing = (zoom, value)
        return value
    }
}

// MARK: - Errors

/// A traceback with its terminal colours mapped to Kore's (design §2e), in the error band.
private struct NotebookTraceback: View {
    let cell: String
    let index: Int
    let name: String
    let value: String
    let traceback: [String]
    let editor: NotebookEditor

    var body: some View {
        Text(attributed)
            .font(TextStyle.Notebook.source)
            .lineSpacing(NotebookMetrics.lineSpacing)
            .foregroundStyle(Theme.Notebook.errorText)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .padding(Size.Notebook.outputInset)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.Notebook.errorFill, in: RoundedRectangle(cornerRadius: Radius.chip))
    }

    private var attributed: AttributedString {
        let source = traceback.isEmpty ? "\u{1B}[31m\(name)\u{1B}[39m: \(value)" : traceback.joined(separator: "\n")
        var out = AttributedString()
        for run in NotebookANSI.runs(source) {
            var piece = AttributedString(run.text)
            if let color = Self.color(run.tone) { piece.foregroundColor = color }
            if run.bold { piece.inlinePresentationIntent = .stronglyEmphasized }
            out += piece
        }
        let (all, current) = editor.find.ranges(cell, .output(index))
        let plain = String(out.characters) as NSString
        for range in all where range.upperBound <= plain.length {
            if let r = Range(range, in: out) { out[r].backgroundColor = range == current ? Theme.Notebook.findCurrent : Theme.Notebook.findMatch }
        }
        return out
    }

    private static func color(_ tone: NotebookANSI.Tone) -> Color? {
        switch tone {
        case .plain: nil
        case .red: Theme.Notebook.ansiRed
        case .green: Theme.Notebook.ansiGreen
        case .yellow: Theme.Notebook.ansiYellow
        case .blue: Theme.Notebook.ansiBlue
        case .magenta: Theme.Notebook.ansiMagenta
        case .cyan: Theme.Notebook.ansiCyan
        case .dim: Theme.Notebook.ansiDim
        }
    }
}

// MARK: - Pictures

/// A PNG, JPEG or SVG as the kernel drew it (a white figure stays white), fitted to the column,
/// never scaled up; decoded off the main thread the first time it shows. A click opens it in
/// Kore's picture viewer.
private struct NotebookPicture: View {
    /// A PNG's size from its header (no decoding); nil for other kinds.
    static func size(_ data: Data) -> CGSize? {
        guard data.count >= 24, data.starts(with: [0x89, 0x50, 0x4E, 0x47]) else { return nil }
        func int(_ at: Int) -> CGFloat {
            CGFloat(data[data.startIndex + at..<data.startIndex + at + 4].reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
        }
        let size = CGSize(width: int(16), height: int(20))
        return size.width > 0 && size.height > 0 ? size : nil
    }

    let key: String
    let data: Data
    let cache: NotebookRichCache
    let open: () -> Void
    @StateObject private var image = Local<NSImage?>(nil)

    var body: some View {
        Group {
            if let image = image.value ?? cache.image(key), image.size.width > 0 {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: image.size.width, alignment: .leading)
                    .onTapGesture(perform: open)
                    .padding(.horizontal, Size.Notebook.outputInset.leading)
                    .padding(.vertical, Size.Notebook.outputInset.top)
            } else if let size = NotebookPicture.size(data) {
                // Its room kept while it decodes, so what's below doesn't move.
                Color.clear
                    .aspectRatio(size.width / max(size.height, 1), contentMode: .fit)
                    .frame(maxWidth: size.width, alignment: .leading)
                    .padding(.horizontal, Size.Notebook.outputInset.leading)
                    .padding(.vertical, Size.Notebook.outputInset.top)
            } else {
                Color.clear.frame(height: Stroke.hairline)
            }
        }
        .task(id: key) {
            guard image.value == nil else { return }
            if let kept = cache.image(key) { image.value = kept; return }
            let data = data
            let decoded = await Task.detached(priority: .userInitiated) { () -> NSImage? in
                guard let image = NSImage(data: data) else { return nil }
                // Decode now, not on the first draw.
                _ = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
                return image
            }.value
            if let decoded {
                cache.keep(decoded, key)
                image.value = decoded
            }
        }
    }
}

// MARK: - Tables

/// A DataFrame as pandas sends it (design §2b): header rows, the index in bold on the left,
/// numbers right-aligned, a faint stripe, the "5 rows × 3 columns" note under it.
struct NotebookTableView: View {
    let table: NotebookTable

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView(.horizontal) {
                Grid(alignment: .trailing, horizontalSpacing: 0, verticalSpacing: 0) {
                    let indexed = table.rows.first?.first?.header ?? false
                    ForEach(Array(table.head.enumerated()), id: \.offset) { r, row in
                        GridRow {
                            ForEach(Array(row.enumerated()), id: \.offset) { c, cell in
                                cellView(cell, head: true, leading: c == 0 && indexed, stripe: false,
                                         rule: r == table.head.count - 1 ? Theme.Notebook.tableHeadRule : Theme.Notebook.tableRule)
                            }
                        }
                    }
                    ForEach(Array(table.rows.prefix(Size.Notebook.tableRows).enumerated()), id: \.offset) { r, row in
                        GridRow {
                            ForEach(Array(row.enumerated()), id: \.offset) { c, cell in
                                cellView(cell, head: false, leading: c == 0 && cell.header, stripe: r % 2 == 1, rule: Theme.Notebook.tableRule)
                            }
                        }
                    }
                }
                .padding(.horizontal, Size.Notebook.outputInset.leading)
                .padding(.vertical, Size.Notebook.outputInset.top)
            }
            .scrollBounceBehavior(.basedOnSize)
            if let note = table.note ?? (table.rows.count > Size.Notebook.tableRows ? "\(table.rows.count) rows, the first \(Size.Notebook.tableRows) shown" : nil) {
                Text(note).font(TextStyle.Notebook.tableNote).foregroundStyle(Theme.tertiary)
                    .padding(.horizontal, Size.Notebook.outputInset.leading)
                    .padding(.bottom, Size.Notebook.outputInset.bottom)
            }
        }
        .textSelection(.enabled)
    }

    /// A cell filling its column, so a row's stripe and rule run unbroken across it.
    private func cellView(_ cell: NotebookTable.Cell, head: Bool, leading: Bool, stripe: Bool, rule: Color) -> some View {
        Text(cell.text)
            .font(head || cell.header ? TextStyle.Notebook.tableHead : TextStyle.Notebook.table)
            .foregroundStyle(head || cell.header ? Theme.text : Theme.secondary)
            .lineLimit(1)
            .padding(Size.Notebook.tableCell)
            .frame(maxWidth: .infinity, alignment: leading ? .leading : .trailing)
            .background(stripe ? Theme.Notebook.tableStripe : Color.clear)
            .overlay(alignment: .bottom) { Rectangle().fill(rule).frame(height: Stroke.hairline) }
    }
}

// MARK: - LaTeX

/// A formula as styled text (design §2d).
private struct NotebookMath: View {
    let tex: String

    var body: some View {
        NotebookLaTeX.runs(tex).reduce(Text("")) { text, run in
            let font = run.shift == .none ? (run.italic ? TextStyle.Notebook.math : TextStyle.Notebook.mathUpright) : TextStyle.Notebook.mathSmall
            let offset: CGFloat = run.shift == .up ? 6 : run.shift == .down ? -4 : 0
            return text + Text(run.text).font(font).baselineOffset(offset * Zoom.shared.scale)
        }
        .foregroundStyle(Theme.Notebook.math)
        .textSelection(.enabled)
        .padding(.horizontal, Size.Notebook.outputInset.leading)
        .padding(.vertical, Space.sm)
    }
}

// MARK: - Widgets (tqdm.auto)

/// An ipywidget Kore draws: tqdm's bar (an HBox of HTML, a progress bar and HTML), a label;
/// any other as one line.
private struct NotebookWidget: View {
    let view: WidgetView
    let fallback: String?

    var body: some View {
        widget(view)
            .font(TextStyle.Notebook.source)
            .foregroundStyle(Theme.Notebook.output)
            .padding(Size.Notebook.outputInset)
    }

    private func widget(_ view: WidgetView) -> AnyView {
        switch view {
        case .progress(let value, let min, let max, let style, let description):
            let fraction = max > min ? Swift.min(1, Swift.max(0, (value - min) / (max - min))) : 0
            return AnyView(HStack(spacing: Space.sm) {
                if !description.isEmpty { Text(NotebookTable.decode(description)) }
                ProgressView(value: fraction)
                    .progressViewStyle(.linear)
                    .tint(style == "danger" ? Theme.danger : style == "success" ? Theme.success : Theme.accent)
                    .frame(maxWidth: Size.Notebook.inputMax)
            })
        case .html(let html): return AnyView(Text(NotebookTable.stripTags(html)))
        case .text(let text): return AnyView(Text(text))
        case .box(let horizontal, let children):
            if horizontal {
                return AnyView(HStack(spacing: Space.sm) { ForEach(Array(children.enumerated()), id: \.offset) { widget($1) } })
            }
            return AnyView(VStack(alignment: .leading, spacing: Space.xs) { ForEach(Array(children.enumerated()), id: \.offset) { widget($1) } })
        case .unsupported(let name):
            if let fallback, !fallback.isEmpty { return AnyView(Text(NotebookTerminal.trimmed(fallback))) }
            return AnyView(Text("Widget not supported: \(name)").foregroundStyle(Theme.tertiary))
        }
    }
}

// MARK: - input()

/// input() or getpass() waiting (design §2h): the prompt, a field, Return sends, Esc
/// interrupts. getpass shows dots.
private struct NotebookInput: View {
    let cell: String
    let prompt: String
    let password: Bool
    let editor: NotebookEditor
    @StateObject private var text = Local("")
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !prompt.isEmpty {
                Text(prompt).font(TextStyle.Notebook.source).foregroundStyle(Theme.Notebook.output)
                    .padding(.horizontal, Size.Notebook.outputInset.leading)
                    .padding(.top, Size.Notebook.outputInset.top)
            }
            HStack(spacing: Space.md) {
                Group {
                    if password {
                        SecureField("", text: binding)
                    } else {
                        TextField("", text: binding)
                    }
                }
                .textFieldStyle(.plain)
                .font(TextStyle.Notebook.source)
                .focused($focused)
                .onSubmit(send)
                .onExitCommand { editor.interrupt() }
                .padding(.horizontal, Space.md)
                .frame(height: Size.Notebook.inputField)
                .frame(maxWidth: Size.Notebook.inputMax)
                .background(Theme.Notebook.well, in: RoundedRectangle(cornerRadius: Radius.chip))
                .overlay(RoundedRectangle(cornerRadius: Radius.chip).strokeBorder(Theme.Notebook.wellFocused, lineWidth: Stroke.hairline))
                .storyID(StoryID.Notebook.input(cell))
                Text("Return sends · Esc interrupts").font(TextStyle.Notebook.status).foregroundStyle(Theme.tertiary)
            }
            .padding(.horizontal, Size.Notebook.outputInset.leading)
            .padding(.vertical, Size.Notebook.outputInset.top)
        }
        .onAppear { focused = true }
    }

    private var binding: Binding<String> {
        Binding(get: { text.value }, set: { text.value = $0 })
    }

    private func send() {
        editor.sendInput(text.value)
        text.value = ""
    }
}
