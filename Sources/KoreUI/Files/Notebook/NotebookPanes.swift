import AppKit
import SwiftUI
import src

/// The Outline (design §4g): the Markdown headings down the right, the one being read lit; a
/// click scrolls there.
struct NotebookOutline: View {
    let editor: NotebookEditor
    /// The reader's place: which cell is at the top.
    @ObservedObject var place: NotebookPlace
    let close: @MainActor () -> Void

    /// The heading the reader is under: the last one at or above the cell at the top.
    private var reading: String? {
        let headed = Set(editor.headings.map(\.cell))
        guard let top = place.top, let at = editor.index(top) else { return editor.headings.first?.cell }
        let cells = editor.cells
        for i in stride(from: at, through: 0, by: -1) where headed.contains(cells[i].id) { return cells[i].id }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            NotebookPaneHeader(title: "Outline", key: "outline", close: close)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    let headings = editor.headings
                    if headings.isEmpty {
                        Text("No headings yet.").font(TextStyle.label).foregroundStyle(Theme.tertiary).padding(Space.md)
                    }
                    ForEach(headings) { heading in
                        NotebookOutlineRow(heading: heading, lit: heading.cell == reading) {
                            editor.select(heading.cell)
                            editor.show(heading.cell)
                            editor.focusCommand()
                        }
                    }
                }
                .padding(.horizontal, Space.sm)
            }
        }
        .frame(width: Size.Notebook.outline)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Theme.background)
        .onAppear { place.tracking = true }
        .onDisappear { place.tracking = false }
        .storyID(StoryID.Notebook.outline)
    }
}

private struct NotebookOutlineRow: View {
    let heading: NotebookEditor.Heading
    let lit: Bool
    let action: @MainActor () -> Void
    @StateObject private var hovered = Local(false)

    var body: some View {
        Button(action: action) {
            HStack(spacing: Space.sm) {
                Text("H\(heading.level)").font(TextStyle.Notebook.outlineMark).foregroundStyle(Theme.tertiary)
                    .frame(width: Space.xxxl, alignment: .leading)
                Text(heading.title).font(TextStyle.Notebook.outline).foregroundStyle(lit || hovered.value ? Theme.text : Theme.secondary).lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.leading, Space.md + CGFloat(max(0, heading.level - 1)) * Size.Notebook.outlineIndent)
            .padding(.trailing, Space.md)
            .frame(height: Size.Notebook.outlineRow)
            .background(lit || hovered.value ? Theme.Notebook.outlineOn : Color.clear, in: RoundedRectangle(cornerRadius: Radius.chip))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered.value = $0 }
        .storyID(StoryID.Notebook.outlineRow(heading.id), press: action)
    }
}

/// VS Code's Jupyter Variables panel along the bottom (design §4g): name, type, size and value,
/// read from the kernel after each run. A DataFrame row offers "Open in the grid" on hover.
struct NotebookVariables: View {
    let editor: NotebookEditor
    let open: (URL) -> Void
    let close: @MainActor () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            NotebookPaneHeader(title: "Variables", key: "variables", close: close)
            ScrollView {
                Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                    GridRow {
                        ForEach(["Name", "Type", "Size", "Value", ""], id: \.self) { title in
                            NotebookVariableCell(text: title, font: TextStyle.Notebook.pane, color: Theme.tertiary, lit: false, wide: title == "Value")
                        }
                    }
                    ForEach(editor.variables) { variable in
                        NotebookVariableRow(variable: variable, editor: editor, open: open)
                    }
                }
                if editor.variables.isEmpty {
                    Text(editor.runner.kernel == nil ? "Run a cell to see its variables." : "No variables yet.")
                        .font(TextStyle.label).foregroundStyle(Theme.tertiary).padding(Space.md)
                }
            }
        }
        .frame(height: Size.Notebook.variables)
        .frame(maxWidth: .infinity)
        .background(Theme.background)
        .storyID(StoryID.Notebook.variables)
    }
}

private struct NotebookVariableRow: View {
    let variable: KernelVariable
    let editor: NotebookEditor
    let open: (URL) -> Void
    @StateObject private var hovered = Local(false)

    var body: some View {
        let lit = hovered.value
        GridRow {
            NotebookVariableCell(text: variable.name, font: TextStyle.Notebook.paneMono, color: Theme.text, lit: lit)
            NotebookVariableCell(text: variable.type, font: TextStyle.Notebook.pane, color: Theme.secondary, lit: lit)
            NotebookVariableCell(text: variable.size ?? "", font: TextStyle.Notebook.pane, color: Theme.secondary, lit: lit)
            NotebookVariableCell(text: variable.value, font: TextStyle.Notebook.paneMono, color: Theme.secondary, lit: lit, wide: true)
            Group {
                if variable.isDataFrame, lit {
                    Button("Open in the grid") { grid() }
                        .buttonStyle(.plain)
                        .font(TextStyle.Notebook.pane)
                        .foregroundStyle(Theme.Notebook.link)

                } else {
                    Text(" ").font(TextStyle.Notebook.pane)
                }
            }
            .lineLimit(1)
            .padding(Size.Notebook.tableCell)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .background(lit ? Theme.surfaceHover : Color.clear)
            .overlay(alignment: .bottom) { Rule() }
        }
        .onHover { hovered.value = $0 }
        .storyAction(StoryID.Notebook.variableGrid(variable.name)) { if variable.isDataFrame { grid() } }
        .storyID(StoryID.Notebook.variable(variable.name))
    }

    /// The DataFrame in Kore's CSV grid (Kore's Data Viewer).
    private func grid() {
        guard let kernel = editor.runner.kernel else { return }
        let name = variable.name
        Task {
            do {
                let text = try await kernel.csv(of: name)
                if let url = NotebookScratch.write(Data(text.utf8), name: name, ext: "csv") { open(url) }
            } catch {
                await KoreAsk.tell("Kore can't open \(name) in the grid.", detail: "\(error)", key: "notebook-grid")
            }
        }
    }
}

/// One cell of the Variables table: its column's width, so the row's rule and hover run across.
private struct NotebookVariableCell: View {
    let text: String
    let font: Font
    let color: Color
    let lit: Bool
    var wide = false

    var body: some View {
        Text(text)
            .font(font)
            .foregroundStyle(color)
            .lineLimit(1)
            .truncationMode(.tail)
            .padding(Size.Notebook.tableCell)
            .frame(maxWidth: wide ? Size.Notebook.variableValue : .infinity, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(lit ? Theme.surfaceHover : Color.clear)
            .overlay(alignment: .bottom) { Rule() }
    }
}

struct NotebookPaneHeader: View {
    let title: String
    let key: String
    let close: @MainActor () -> Void

    var body: some View {
        HStack(spacing: Space.md) {
            Text(title).font(TextStyle.Notebook.paneHeader).foregroundStyle(Theme.Notebook.paneHeader)
            Spacer(minLength: 0)
            IconButton(symbol: "xmark", kind: .small, help: "Close", action: close)
                .storyID(StoryID.Notebook.paneClose(key), press: close)
        }
        .padding(.horizontal, Space.xl)
        .frame(height: Size.Notebook.paneHeader)
    }
}

// MARK: - Find

/// ⌘F (design §4f): the editor's find bar at the notebook's top right, with case, word and regex
/// toggles, where to look, "2 of 7", previous and next.
struct NotebookFindBar: View {
    let find: NotebookFind
    let done: @MainActor () -> Void
    @FocusState private var focused: Bool
    @StateObject private var scopesOpen = Local(false)

    var body: some View {
        HStack(spacing: Space.sm) {
            HStack(spacing: Space.xxs) {
                TextField("Find", text: Binding(get: { find.query }, set: { find.query = $0 }))
                    .textFieldStyle(.plain)
                    .font(TextStyle.label)
                    .focused($focused)
                    .onSubmit { NSEvent.modifierFlags.contains(.shift) ? find.previous() : find.next() }
                    .onExitCommand(perform: close)
                    .storyID(StoryID.Notebook.Find.field)
                toggle("Aa", "case", "Match Case", find.caseSensitive) { find.caseSensitive.toggle() }
                toggle("ab", "word", "Match Whole Word", find.wholeWord) { find.wholeWord.toggle() }
                toggle(".*", "regex", "Use Regular Expression", find.regex) { find.regex.toggle() }
            }
            .padding(.leading, Space.md)
            .padding(.trailing, Space.sm)
            .frame(width: Size.Notebook.findField, height: Size.Notebook.barButton)
            .background(Theme.background, in: RoundedRectangle(cornerRadius: Radius.chip))
            .overlay(RoundedRectangle(cornerRadius: Radius.chip).strokeBorder(find.invalid ? Theme.danger : Theme.accent, lineWidth: Stroke.hairline))
            IconButton(symbol: "line.3.horizontal.decrease", kind: .small, isOn: scopesOpen.value, help: "Where to Look") { scopesOpen.value.toggle() }
                .storyID(StoryID.Notebook.Find.toggle("scope"), press: { scopesOpen.value.toggle() })
            Text(find.count).font(TextStyle.Notebook.status).foregroundStyle(Theme.secondary)
                .frame(minWidth: Space.xxxl * 3, alignment: .leading)
            IconButton(symbol: "arrow.up", kind: .small, help: "Previous Match (⇧↩)", action: find.previous)
                .storyID(StoryID.Notebook.Find.previous, press: find.previous)
            IconButton(symbol: "arrow.down", kind: .small, help: "Next Match (↩)", action: find.next)
                .storyID(StoryID.Notebook.Find.next, press: find.next)
            IconButton(symbol: "xmark", kind: .small, help: "Close (Esc)", action: close)
                .storyID(StoryID.Notebook.Find.close, press: close)
        }
        .padding(Space.xs)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Radius.control))
        .overlay(RoundedRectangle(cornerRadius: Radius.control).strokeBorder(Theme.border, lineWidth: Stroke.hairline))
        .shadow(color: Elevation.floating.color, radius: Elevation.floating.radius, y: Elevation.floating.y)  // lint:allow the one shadow (Elevation.floating)
        .overlay(alignment: .topTrailing) {
            if scopesOpen.value {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(NotebookFind.Scope.allCases, id: \.self) { scope in
                        NotebookMenuRow(title: scope.title, detail: find.scopes.contains(scope) ? "✓" : nil) {
                            if find.scopes.contains(scope) { find.scopes.remove(scope) } else { find.scopes.insert(scope) }
                        }
                        .storyID(StoryID.Notebook.Find.scope(scope.rawValue), press: {
                            if find.scopes.contains(scope) { find.scopes.remove(scope) } else { find.scopes.insert(scope) }
                        })
                    }
                }
                .padding(Space.sm)
                .frame(width: Size.Notebook.findField)
                .panel(.panel)
                .cornerMarks(Theme.cornerOption)
                .offset(y: Size.Notebook.bar + Space.xs)
            }
        }
        .onAppear { focused = true }
        .storyID(StoryID.Notebook.Find.bar)
    }

    private func close() {
        find.close()
        done()
    }

    private func toggle(_ glyph: String, _ key: String, _ tip: String, _ on: Bool, _ action: @escaping @MainActor () -> Void) -> some View {
        Button(action: action) {
            Text(glyph)
                .font(TextStyle.Notebook.language)
                .foregroundStyle(on ? Theme.text : Theme.tertiary)
                .padding(.horizontal, Space.xs)
                .padding(.vertical, Stroke.hairline)
                .background(on ? Theme.surfaceHover : Color.clear, in: RoundedRectangle(cornerRadius: Radius.glyph))
        }
        .buttonStyle(.plain)
        .tip(tip)
        .storyID(StoryID.Notebook.Find.toggle(key), press: action)
    }
}
