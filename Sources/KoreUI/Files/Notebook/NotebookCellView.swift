import AppKit
import KoreCore
import SwiftUI
import src

/// One cell (design §1): the gutter (run button and `[n]`), the selection edge, the source in
/// its well (or a Markdown cell rendered), VS Code's status bar under it, the outputs, and the
/// hover toolbar at the top right.
struct NotebookCellView: View, Equatable {
    let cell: NotebookCell
    let index: Int
    let editor: NotebookEditor
    let language: Language
    let narrow: Bool
    let open: (URL) -> Void
    @StateObject private var hovered = Local(false)

    nonisolated static func == (a: NotebookCellView, b: NotebookCellView) -> Bool {
        a.cell == b.cell && a.index == b.index && a.narrow == b.narrow && a.language == b.language
    }

    var body: some View {
        let id = cell.id
        let selected = editor.cursor == id
        let multi = !selected && editor.selection.count > 1 && editor.selection.contains(id)
        let editing = editor.editing == id
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 0) {
                NotebookGutter(cell: cell, editor: editor, lit: selected || hovered.value)
                input(editing: editing)
            }
            if cell.kind == .code, let status = NotebookStatus.of(cell, run: editor.runner.runs[id]) {
                HStack(spacing: 0) {
                    Color.clear.frame(width: Size.Notebook.gutter, height: Stroke.hairline)
                    NotebookStatusBar(status: status)
                }
                .storyID(StoryID.Notebook.status(id))
            }
            if cell.kind == .code, !cell.outputs.isEmpty || editor.runner.runs[id].map(Self.waitsForInput) == true {
                HStack(alignment: .top, spacing: 0) {
                    // A click beside the outputs folds them (design §2j).
                    Color.clear
                        .frame(width: Size.Notebook.gutter)
                        .frame(maxHeight: .infinity)
                        .contentShape(Rectangle())
                        .onTapGesture { editor.toggleOutputs([id]) }
                    NotebookOutputs(cell: cell, editor: editor, open: open)
                }
            }
        }
        .padding(.vertical, Size.Notebook.cellPadding)
        .contentShape(Rectangle())
        .onTapGesture { pick() }
        .background(alignment: .leading) {
            // The edge: blue when selected (fainter for a ⇧ selection), a hairline on hover. A
            // click on it folds the input.
            Rectangle()
                .fill(selected ? Theme.Notebook.edgeSelected : multi ? Theme.Notebook.edgeMulti : hovered.value ? Theme.Notebook.edgeHover : Color.clear)
                .frame(width: Size.Notebook.edge)
                .padding(.vertical, Size.Notebook.cellPadding)
                .frame(width: Size.Notebook.gutterLeading, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture { editor.toggleInput([id]) }
                .storyID(StoryID.Notebook.edge(id), press: { editor.toggleInput([id]) })
        }
        .overlay(alignment: .topTrailing) {
            if hovered.value || editor.moreOpen == id {
                NotebookCellTools(cell: cell, index: index, editor: editor, narrow: narrow)
                    .offset(y: -Size.Notebook.toolLift)
                    .padding(.trailing, Size.Notebook.toolTrailing)
            }
        }
        .zIndex(hovered.value || editor.moreOpen == id ? 1 : 0)
        .onHover { hovered.value = $0 }
        .storyID(StoryID.Notebook.cell(id), press: { pick() })
    }

    private static func waitsForInput(_ run: NotebookRunner.CellRun) -> Bool {
        if case .input = run { return true }
        return false
    }

    /// A click on the cell: it's selected (⇧ adds the cells between), command mode.
    private func pick() {
        let extend = NSEvent.modifierFlags.contains(.shift)
        editor.select(cell.id, extend: extend)
        if editor.editing != nil, editor.editing != cell.id || extend { editor.leaveEdit() }
        editor.focusCommand()
    }

    @ViewBuilder private func input(editing: Bool) -> some View {
        if cell.sourceHidden, !editing {
            let lines = cell.source.split(separator: "\n", omittingEmptySubsequences: false).count
            NotebookFolded(title: cell.source.split(separator: "\n").first.map(String.init) ?? "", mono: true, detail: lines == 1 ? "1 line" : "\(lines) lines") {
                editor.toggleInput([cell.id])
            }
            .storyID(StoryID.Notebook.folded(cell.id), press: { editor.toggleInput([cell.id]) })
        } else if cell.kind == .markdown, !editing {
            NotebookMarkdownCell(cell: cell, editor: editor)
        } else {
            NotebookWell(cell: cell, editor: editor, language: cell.kind == .code ? language : cell.kind == .markdown ? Self.markdown : .plain, editing: editing)
        }
    }

    static let markdown = Language.all.first { $0.id == "markdown" } ?? .plain
}

// MARK: - Gutter

/// The run button and the count (design §1, §4b): ▶ (faint until the cell is lit), a spinner
/// that turns to a stop square under the pointer while it runs, a clock while queued; a ✓ that
/// renders a Markdown cell being edited.
private struct NotebookGutter: View {
    let cell: NotebookCell
    let editor: NotebookEditor
    let lit: Bool
    @StateObject private var hovered = Local(false)

    var body: some View {
        let run = editor.runner.runs[cell.id]
        VStack(spacing: Space.xxs) {
            if cell.kind == .code {
                button(run)
                Text(count(run))
                    .font(TextStyle.Notebook.count)
                    .foregroundStyle(Theme.Notebook.count)
                    .storyID(StoryID.Notebook.count(cell.id))
            } else if cell.kind == .markdown, editor.editing == cell.id {
                Button { editor.leaveEdit(); editor.focusCommand() } label: { glyph("checkmark") }
                    .buttonStyle(.plain)
                    .tip("Stop Editing Cell")
                    .storyID(StoryID.Notebook.run(cell.id), press: { editor.leaveEdit(); editor.focusCommand() })
            }
        }
        .frame(width: Size.Notebook.gutterWidth)
        .padding(.leading, Size.Notebook.gutterLeading)
        .frame(width: Size.Notebook.gutter, alignment: .leading)
    }

    @ViewBuilder private func button(_ run: NotebookRunner.CellRun?) -> some View {
        switch run {
        case .running?, .input?:
            Button { editor.interrupt() } label: {
                if hovered.value { glyph("stop.fill") } else { NotebookSpinner().frame(width: Size.Notebook.runButton, height: Size.Notebook.runButton) }
            }
            .buttonStyle(.plain)
            .onHover { hovered.value = $0 }
            .tip("Interrupt")
            .storyID(StoryID.Notebook.run(cell.id), press: { editor.interrupt() })
        case .queued?, .waitingForKernel?:
            glyph("clock")
                .tip(run == .waitingForKernel ? "Starting kernel" : "Queued")
                .storyID(StoryID.Notebook.run(cell.id))
        default:
            Button { editor.select(cell.id); editor.run([cell.id]) } label: { glyph("play.fill").opacity(lit || hovered.value ? 1 : 0) }
                .buttonStyle(.plain)
                .onHover { hovered.value = $0 }
                .tip("Run Cell (⇧↩)")
                .storyID(StoryID.Notebook.run(cell.id), press: { editor.select(cell.id); editor.run([cell.id]) })
        }
    }

    private func glyph(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(TextStyle.Notebook.bar)
            .foregroundStyle(hovered.value ? Theme.text : Theme.secondary)
            .frame(width: Size.Notebook.runButton, height: Size.Notebook.runButton)
            .background(hovered.value ? Theme.surfaceHover : Color.clear, in: RoundedRectangle(cornerRadius: Radius.chip))
            .contentShape(Rectangle())
    }

    private func count(_ run: NotebookRunner.CellRun?) -> String {
        switch run {
        case .queued?, .waitingForKernel?, .running?, .input?: "[*]"
        default: cell.executionCount.map { "[\($0)]" } ?? "[ ]"
        }
    }
}

/// The running cell's spinner: a ring with an accent arc, turning.
struct NotebookSpinner: View {
    var body: some View {
        TimelineView(.animation) { context in
            let angle = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 0.9) / 0.9 * 360
            ZStack {
                Circle().stroke(Theme.Notebook.spinnerTrack, lineWidth: Size.Notebook.spinnerLine)
                Circle().trim(from: 0, to: 0.25).stroke(Theme.accent, style: StrokeStyle(lineWidth: Size.Notebook.spinnerLine, lineCap: .round))
                    .rotationEffect(.degrees(angle))
            }
            .frame(width: Size.Notebook.spinner, height: Size.Notebook.spinner)
        }
    }
}

// MARK: - Status bar

/// VS Code's cell status bar: ✓ or ✗ and the time, "Queued", "Starting kernel", "Waiting for
/// input", or the seconds counting up while it runs.
enum NotebookStatus: Equatable {
    case done(ok: Bool, seconds: Double)
    case queued
    case starting
    case running(since: Date)
    case input

    static func of(_ cell: NotebookCell, run: NotebookRunner.CellRun?) -> NotebookStatus? {
        switch run {
        case .queued?: return .queued
        case .waitingForKernel?: return .starting
        case .running(let since)?: return .running(since: since)
        case .input?: return .input
        case .finished(let status, let seconds)?: return .done(ok: status == .ok, seconds: seconds)
        case nil:
            // A saved run's timing, as JupyterLab records it.
            guard cell.executionCount != nil, let execution = cell.metadata["execution"],
                let start = execution["iopub.execute_input"]?.string.flatMap(Self.date),
                let end = execution["shell.execute_reply"]?.string.flatMap(Self.date)
            else { return nil }
            return .done(ok: !cell.outputs.contains { if case .error = $0 { true } else { false } }, seconds: end.timeIntervalSince(start))
        }
    }

    private static func date(_ s: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.date(from: s) ?? ISO8601DateFormatter().date(from: s)
    }

    static func seconds(_ s: Double) -> String {
        s < 60 ? String(format: "%.1fs", s) : "\(Int(s) / 60)m \(Int(s) % 60)s"
    }
}

private struct NotebookStatusBar: View {
    let status: NotebookStatus

    var body: some View {
        HStack(spacing: Size.Notebook.statusGap) {
            switch status {
            case .done(let ok, let seconds):
                Image(systemName: ok ? "checkmark" : "xmark").foregroundStyle(ok ? Theme.Notebook.ok : Theme.Notebook.failed)
                Text(NotebookStatus.seconds(seconds))
            case .queued:
                Text("Queued").foregroundStyle(Theme.Notebook.queued)
            case .starting:
                Text("Starting kernel").foregroundStyle(Theme.Notebook.queued)
            case .input:
                Text("Waiting for input").foregroundStyle(Theme.Notebook.queued)
            case .running(let since):
                TimelineView(.periodic(from: since, by: 0.1)) { context in
                    Text(NotebookStatus.seconds(max(0, context.date.timeIntervalSince(since)))).foregroundStyle(Theme.Notebook.queued)
                }
            }
        }
        .font(TextStyle.Notebook.status)
        .foregroundStyle(Theme.tertiary)
        .padding(.horizontal, Space.xxs)
        .frame(height: Size.Notebook.statusBar)
    }
}

// MARK: - The source

/// A cell's source in its well: the editor while edited, else its text in the editor's colours
/// with line numbers and Find's marks. A click there edits it (design §1a).
private struct NotebookWell: View {
    let cell: NotebookCell
    let editor: NotebookEditor
    let language: Language
    let editing: Bool

    var body: some View {
        let numbers = editor.lineNumbers && cell.kind == .code
        Group {
            if editing {
                NotebookCellEditor(id: cell.id, text: cell.source, language: language, editor: editor, zoom: Zoom.shared.scale, numbers: numbers)
                    .padding(.leading, numbers ? 0 : Size.Notebook.wellLeading)
            } else {
                NotebookSourceText(cell: cell, editor: editor, language: language, numbers: numbers)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        editor.startCaret = nil
                        editor.enterEdit(cell.id)
                    }
                    .storyID(StoryID.Notebook.source(cell.id), press: { editor.enterEdit(cell.id) })
            }
        }
        .padding(.vertical, Size.Notebook.wellVertical)
        .padding(.trailing, Size.Notebook.wellTrailing)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.Notebook.well, in: RoundedRectangle(cornerRadius: Radius.chip))
        .overlay {
            if editing { RoundedRectangle(cornerRadius: Radius.chip).strokeBorder(Theme.Notebook.wellFocused, lineWidth: Stroke.hairline) }
        }
        .overlay(alignment: .bottomTrailing) {
            Text(language == .plain ? "Raw" : language.name)
                .font(TextStyle.Notebook.language)
                .foregroundStyle(Theme.tertiary)
                .padding(.trailing, Size.Notebook.languageInset.width)
                .padding(.bottom, Size.Notebook.languageInset.height)
                .allowsHitTesting(false)
        }
    }
}

/// The source as text: one row per line with its number (so a wrapped line keeps its one
/// number), or one text without numbers.
private struct NotebookSourceText: View {
    let cell: NotebookCell
    let editor: NotebookEditor
    let language: Language
    let numbers: Bool

    var body: some View {
        // Two texts, unwrapped and clipped at the well's edge as the design's `pre` is: the
        // numbers' column and the code. A cell costs the same however many lines it has.
        HStack(alignment: .top, spacing: 0) {
            if numbers {
                Text(Self.numbers(cell.source))
                    .font(TextStyle.Notebook.source)
                    .lineSpacing(NotebookMetrics.lineSpacing)
                    .foregroundStyle(Theme.Notebook.lineNumber)
                    .multilineTextAlignment(.trailing)
                    .frame(width: Size.Notebook.lineNumbers, alignment: .trailing)
                    .padding(.trailing, Size.Notebook.lineNumberGap)
            }
            Text(attributed)
                .font(TextStyle.Notebook.source)
                .lineSpacing(NotebookMetrics.lineSpacing)
                .fixedSize()
                .frame(maxWidth: .infinity, minHeight: Size.Notebook.line * Zoom.shared.scale, alignment: .topLeading)
                .clipped()
        }
        .padding(.leading, numbers ? 0 : Size.Notebook.wellLeading)
    }

    /// "1\n2\n3" for a three-line source.
    static func numbers(_ source: String) -> String {
        let count = source.reduce(1) { $1 == "\n" ? $0 + 1 : $0 }
        return (1...count).map(String.init).joined(separator: "\n")
    }

    private var attributed: AttributedString {
        var value = SyntaxText.attributed(cell.source, language)
        let (all, current) = editor.find.ranges(cell.id, .source)
        let length = (cell.source as NSString).length
        for range in all where range.upperBound <= length {
            if let r = Range(range, in: value) { value[r].backgroundColor = range == current ? Theme.Notebook.findCurrent : Theme.Notebook.findMatch }
        }
        return value
    }

}

// MARK: - Markdown cells

/// A Markdown cell rendered (design §1b): no run button, no count; a double click or ↩ opens
/// its source.
private struct NotebookMarkdownCell: View {
    let cell: NotebookCell
    let editor: NotebookEditor

    var body: some View {
        Group {
            if cell.source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text("Empty Markdown cell, double-click or press Return to edit.")
                    .font(TextStyle.label).foregroundStyle(Theme.tertiary)
            } else {
                MarkdownView(text: cell.source, key: "nb:\(cell.id)", math: true)
            }
        }
        .padding(.leading, Space.xl)
        .padding(.trailing, Space.lg)
        .padding(.vertical, Space.xxs)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { editor.enterEdit(cell.id) }
        .onTapGesture {
            editor.select(cell.id, extend: NSEvent.modifierFlags.contains(.shift))
            editor.focusCommand()
        }
        .storyID(StoryID.Notebook.markdown(cell.id), press: { editor.enterEdit(cell.id) })
    }
}

// MARK: - Toolbars

/// A hover toolbar's buttons (the cell's and an output's): raised, small, one tip each.
struct NotebookToolbar: View {
    struct Item: Identifiable {
        let symbol: String
        let tip: String
        let id: StoryID
        var rule = false
        let action: @MainActor () -> Void
        init(symbol: String, tip: String, id: StoryID, rule: Bool = false, action: @escaping @MainActor () -> Void) {
            self.symbol = symbol
            self.tip = tip
            self.id = id
            self.rule = rule
            self.action = action
        }
    }

    let buttons: [Item]

    var body: some View {
        HStack(spacing: 0) {
            ForEach(buttons) { item in
                if item.rule {
                    Rectangle().fill(Theme.border).frame(width: Size.Notebook.toolRule.width, height: Size.Notebook.toolRule.height)
                        .padding(.horizontal, Space.xs)
                }
                NotebookToolButton(item: item)
            }
        }
        .padding(Size.Notebook.toolPadding)
        .background(Theme.Notebook.tool, in: RoundedRectangle(cornerRadius: Radius.control))
        .overlay(RoundedRectangle(cornerRadius: Radius.control).strokeBorder(Theme.border, lineWidth: Stroke.hairline))
    }
}

private struct NotebookToolButton: View {
    let item: NotebookToolbar.Item
    @StateObject private var hovered = Local(false)

    var body: some View {
        Button(action: item.action) {
            Image(systemName: item.symbol)
                .font(TextStyle.Notebook.status)
                .foregroundStyle(hovered.value ? Theme.text : Theme.secondary)
                .frame(width: Size.Notebook.toolButton.width, height: Size.Notebook.toolButton.height)
                .background(hovered.value ? Theme.Notebook.toolHover : Color.clear, in: RoundedRectangle(cornerRadius: Radius.chip))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered.value = $0 }
        .tip(item.tip)
        .storyID(item.id, press: item.action)
    }
}

/// The cell's hover toolbar (design §1a), and its More popup. A narrow window keeps Run Below,
/// Delete and More; the rest go into More (design §5a).
private struct NotebookCellTools: View {
    let cell: NotebookCell
    let index: Int
    let editor: NotebookEditor
    let narrow: Bool

    var body: some View {
        let id = cell.id
        let all: [(String, NotebookToolbar.Item)] = [
            ("runabove", .init(symbol: "text.line.first.and.arrowtriangle.forward", tip: "Run Above", id: StoryID.Notebook.tool(id, "runabove")) { editor.runAbove(id) }),
            ("runbelow", .init(symbol: "text.line.last.and.arrowtriangle.forward", tip: "Run Cell and Below", id: StoryID.Notebook.tool(id, "runbelow")) { editor.runFrom(id) }),
            ("split", .init(symbol: "rectangle.split.1x2", tip: "Split Cell", id: StoryID.Notebook.tool(id, "split"), rule: true) { editor.select(id); editor.split(id) }),
            ("up", .init(symbol: "arrow.up", tip: "Move Up", id: StoryID.Notebook.tool(id, "up")) { editor.select(id); editor.move(-1) }),
            ("down", .init(symbol: "arrow.down", tip: "Move Down", id: StoryID.Notebook.tool(id, "down")) { editor.select(id); editor.move(1) }),
            ("delete", .init(symbol: "trash", tip: "Delete Cell", id: StoryID.Notebook.tool(id, "delete"), rule: true) { editor.deleteSelected([id]) }),
            ("more", .init(symbol: "ellipsis", tip: "More", id: StoryID.Notebook.tool(id, "more")) { editor.moreOpen = editor.moreOpen == id ? nil : id }),
        ]
        let keep: Set<String> = narrow ? ["runbelow", "delete", "more"]
            : cell.kind == .code ? Set(all.map(\.0)) : ["split", "up", "down", "delete", "more"]
        let shown = all.filter { keep.contains($0.0) }.map(\.1)
        NotebookToolbar(buttons: shown)
            .overlay(alignment: .topTrailing) {
                if editor.moreOpen == id {
                    NotebookMoreMenu(cell: cell, editor: editor, narrow: narrow)
                        .offset(y: Size.Notebook.toolButton.height + Space.md)
                }
            }
    }
}

/// More: the rest of VS Code's cell menu, as a Kore popup.
private struct NotebookMoreMenu: View {
    let cell: NotebookCell
    let editor: NotebookEditor
    let narrow: Bool

    var body: some View {
        let id = cell.id
        VStack(alignment: .leading, spacing: 0) {
            if narrow {
                if cell.kind == .code { row("Run Above") { editor.runAbove(id) } }
                row("Split Cell") { editor.select(id); editor.split(id) }
                row("Move Up") { editor.select(id); editor.move(-1) }
                row("Move Down") { editor.select(id); editor.move(1) }
                Rule().padding(.vertical, Space.xs)
            }
            row(cell.kind == .code ? "Change to Markdown" : "Change to Code") { editor.setKind(cell.kind == .code ? .markdown : .code, [id]) }
            row(cell.sourceHidden ? "Expand Input" : "Collapse Input") { editor.toggleInput([id]) }
            if cell.kind == .code {
                row(cell.outputsHidden ? "Expand Output" : "Collapse Output") { editor.toggleOutputs([id]) }
                row("Clear Output") { editor.clearOutput([id]) }
            }
            Rule().padding(.vertical, Space.xs)
            row("Copy") { editor.select(id); editor.copyCells() }
            row("Cut") { editor.select(id); editor.copyCells(cut: true) }
            row("Paste Below") { editor.select(id); editor.pasteBelow() }
            Rule().padding(.vertical, Space.xs)
            row(editor.lineNumbers ? "Hide Line Numbers" : "Show Line Numbers") { editor.toggleLineNumbers() }
        }
        .padding(Space.sm)
        .frame(width: Size.Notebook.pickerWidth * 0.66)
        .panel(.panel)
        .cornerMarks(Theme.cornerOption)
        .shadow(color: Elevation.floating.color, radius: Elevation.floating.radius, y: Elevation.floating.y)  // lint:allow the one shadow (Elevation.floating)
        .fixedSize()
    }

    private func row(_ title: String, _ action: @escaping () -> Void) -> some View {
        NotebookMenuRow(title: title) {
            editor.moreOpen = nil
            action()
        }
        .storyID(StoryID.Notebook.more(title.lowercased()), press: {
            editor.moreOpen = nil
            action()
        })
    }
}

/// A row of a notebook popup: lit under the pointer.
struct NotebookMenuRow: View {
    let title: String
    var detail: String? = nil
    var checked = false
    let action: () -> Void
    @StateObject private var hovered = Local(false)

    var body: some View {
        Button(action: action) {
            HStack(spacing: Space.md) {
                Text(title).font(TextStyle.body).foregroundStyle(Theme.text)
                if let detail { Text(detail).font(TextStyle.caption).foregroundStyle(Theme.tertiary) }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Space.md)
            .frame(minHeight: Size.Notebook.pickerRow)
            .background(hovered.value ? Theme.surfaceHover : Color.clear, in: RoundedRectangle(cornerRadius: Radius.chip))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered.value = $0 }
    }
}

// MARK: - Between cells

/// The band between two cells (design §1a): on hover, a hairline and "+ Code" / "+ Markdown".
struct NotebookInsertBand: View {
    let index: Int
    let editor: NotebookEditor
    @StateObject private var hovered = Local(false)

    var body: some View {
        ZStack {
            if hovered.value {
                Rectangle().fill(Theme.Notebook.insertLine).frame(height: Stroke.hairline)
                HStack(spacing: Space.sm) {
                    button("Code", .code)
                    button("Markdown", .markdown)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: Size.Notebook.insertBand)
        .padding(.leading, Size.Notebook.gutter)
        .contentShape(Rectangle())
        .onHover { hovered.value = $0 }
    }

    private func button(_ title: String, _ kind: NotebookCell.Kind) -> some View {
        NotebookInsertButton(title: title) { editor.insert(kind, at: index) }
            .storyID(StoryID.Notebook.insert(index, kind == .code ? "code" : "markdown"), press: { editor.insert(kind, at: index) })
    }
}

private struct NotebookInsertButton: View {
    let title: String
    let action: () -> Void
    @StateObject private var hovered = Local(false)

    var body: some View {
        Button(action: action) {
            HStack(spacing: Space.xs) {
                Image(systemName: "plus")
                Text(title)
            }
            .font(TextStyle.Notebook.insert)
            .foregroundStyle(hovered.value ? Theme.text : Theme.secondary)
            .padding(.horizontal, Size.Notebook.insertPadding)
            .frame(height: Size.Notebook.insertButton)
            .background(hovered.value ? Theme.surfaceHover : Theme.background, in: RoundedRectangle(cornerRadius: Radius.chip))
            .overlay(RoundedRectangle(cornerRadius: Radius.chip).strokeBorder(Theme.Notebook.insertEdge, lineWidth: Stroke.hairline))
        }
        .buttonStyle(.plain)
        .onHover { hovered.value = $0 }
    }
}
