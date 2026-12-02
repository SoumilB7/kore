import AppKit
import KoreCore
import SwiftUI
import src

/// Jupyter notebooks, editable and run on Jupyter's kernels (z-docs/design/notebook.html): the
/// notebook bar, the cells with their outputs, Find, the Variables and Outline panes. The tab
/// keeps its path row and Preview | Source switch; Preview is the notebook. Cells lay out
/// lazily and only the edited one has a text view, so the cost follows what's on screen.
enum NotebookRenderer: FileRenderer {
    static let id = "notebook"
    static let hasRaw = true

    static func matches(_ file: FileInfo) -> Bool { file.ext == "ipynb" }

    static func makeView(_ file: FileInfo, context: RendererContext) -> AnyView {
        AnyView(NotebookView(file: file, context: context))
    }
}

/// What the notebook tab keeps while it hides: its editor (document, kernel, selection) and the
/// reader's place.
@MainActor final class NotebookState {
    var editor: NotebookEditor?
    /// The disk version the editor read (`RendererContext.reloadToken`).
    var token = -1
    let place = NotebookPlace()
}

/// Where the reader is in the notebook: the cell at the top of the view (SwiftUI's scroll
/// position, no per-cell measuring), and where it was left.
@MainActor final class NotebookPlace: ObservableObject {
    fileprivate var left: String?
    /// The cell at the top of the view, for the Outline's lit heading.
    @Published var top: String?
}

private struct NotebookView: View {
    let file: FileInfo
    let context: RendererContext
    @StateObject private var loaded = Local<Loaded<NotebookEditor>>(.loading)
    private var state: NotebookState { context.memory.state { NotebookState() } }

    var body: some View {
        Group {
            switch loaded.value {
            case .loading: RendererLoading()
            case .tooLarge: RendererState.tooLarge(file, context: context)
            case .failed(let reason): RendererState.cantRender(file, reason: reason, context: context, hasRaw: true)
            case .ready(let editor): NotebookPage(editor: editor, place: state.place, context: context)
            }
        }
        .task(id: context.reloadToken) { await load() }
    }

    private func load() async {
        let state = state
        // Back to a tab that kept its notebook: as it was, unless the disk changed under it.
        if let editor = state.editor, state.token == context.reloadToken || editor.notebookDirty {
            state.token = context.reloadToken
            loaded.value = .ready(editor)
            attach(editor)
            return
        }
        guard file.size <= Limit.jsonBytes else {
            loaded.value = .tooLarge
            return
        }
        let url = file.url
        do {
            let (notebook, bytes) = try await Task.detached(priority: .userInitiated) { () throws -> (Notebook, Data) in
                let data = try Data(contentsOf: url)
                return (try Notebook(data: data), data)
            }.value
            let editor: NotebookEditor
            if let kept = state.editor {
                kept.reload(notebook)
                editor = kept
            } else {
                editor = NotebookEditor(notebook: notebook, url: context.document?.url ?? url)
                editor.editable = context.document?.box == nil
            }
            state.editor = editor
            state.token = context.reloadToken
            attach(editor, read: bytes)
            loaded.value = .ready(editor)
            RenderTiming.ready(NotebookRenderer.id)
        } catch let failure as Notebook.ReadError {
            loaded.value = .failed("This isn't a Jupyter notebook Kore can read: \(failure.description).")
        } catch {
            context.failed("This notebook couldn't be read: \(error.localizedDescription) Showing the source.", nil)
        }
    }

    private func attach(_ editor: NotebookEditor, read bytes: Data? = nil) {
        guard let document = context.document, document.box == nil else { return }
        editor.document = document
        if let bytes { document.attachNotebook(editor, read: bytes) } else if document.notebook !== editor {
            document.attachNotebook(editor, read: (try? Data(contentsOf: document.url)) ?? Data())
        }
        document.notebookEdited()
    }
}

/// The notebook tab's page (design §1): bar, notice, the cells, Outline at the right,
/// Variables along the bottom; in a narrow window the panes float over the cells.
private struct NotebookPage: View {
    let editor: NotebookEditor
    let place: NotebookPlace
    let context: RendererContext
    @StateObject private var width = Local<CGFloat>(1000)

    var body: some View {
        let narrow = width.value < Size.Notebook.narrow
        VStack(spacing: 0) {
            if editor.editable { NotebookBar(editor: editor, narrow: narrow) }
            if let notice = editor.runner.notice {
                NotebookNotice(message: notice, editor: editor)
            }
            HStack(spacing: 0) {
                column(narrow: narrow)
                if editor.outlineOpen, !narrow {
                    Rectangle().fill(Theme.border).frame(width: Stroke.hairline)
                    outline
                }
            }
            if editor.variablesOpen, !narrow {
                Rule()
                variables
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width.value = $0 }
        .overlay(alignment: .topTrailing) {
            if editor.pickerOpen {
                NotebookKernelPicker(editor: editor)
                    .padding(.top, Size.Notebook.bar)
                    .padding(.trailing, Space.md)
            }
        }
        .overlay(alignment: .trailing) {
            if narrow, editor.outlineOpen { floating(outline) }
        }
        .overlay(alignment: .bottom) {
            if narrow, editor.variablesOpen { floating(variables) }
        }
        .background { NotebookKeys(editor: editor) }
        // ⌘F and ⌘S reach this notebook before the app's menus (which act on the key window's
        // tab), in both modes.
        .rendererKeys { key, flags, _ in
            guard flags.intersection([.command, .shift, .option, .control]) == .command else { return false }
            switch key {
            case "f": editor.find.open()
            case "s": _ = editor.document?.save()
            default: return false
            }
            return true
        }
        .onAppear {
            if context.takeFocus() { editor.focusCommand() }
        }
    }

    private var outline: some View {
        NotebookOutline(editor: editor, place: place) { editor.outlineOpen = false }
    }

    private var variables: some View {
        NotebookVariables(editor: editor, open: context.openURL) { editor.variablesOpen = false }
    }

    private func floating(_ pane: some View) -> some View {
        pane
            .panel(.panel)
            .shadow(color: Elevation.floating.color, radius: Elevation.floating.radius, y: Elevation.floating.y)  // lint:allow the one shadow (Elevation.floating)
            .padding(Space.md)
    }

    private func column(narrow: Bool) -> some View {
        let cells = editor.cells
        let language = editor.language
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    NotebookInsertBand(index: 0, editor: editor)
                    ForEach(Array(cells.enumerated()), id: \.element.id) { index, cell in
                        VStack(alignment: .leading, spacing: 0) {
                            NotebookCellView(cell: cell, index: index, editor: editor, language: language, narrow: narrow, open: context.openURL)
                                .equatable()
                            NotebookInsertBand(index: index + 1, editor: editor)
                        }
                        .id(cell.id)
                    }
                }
                .scrollTargetLayout()
                // The transcript's sides for this width (no message rail here), no width cap.
                .padding(.horizontal, ChatColumn.fitting(width.value).composerPadding + Space.xl)
                .padding(.top, Size.Notebook.columnTop)
                .padding(.bottom, Size.Notebook.columnBottom)
            }
            .scrollPosition(id: Binding(get: { place.top }, set: { place.top = $0 }), anchor: .top)
            .onChange(of: editor.reveal?.token) {
                guard let id = editor.reveal?.id else { return }
                proxy.scrollTo(id)
            }
            .onAppear {
                if let left = place.left {
                    DispatchQueue.main.async { proxy.scrollTo(left, anchor: .top) }
                }
            }
            .onDisappear { place.left = place.top }
        }
        .overlay(alignment: .topTrailing) {
            if editor.find.isOpen {
                NotebookFindBar(find: editor.find) { editor.focusCommand() }
                    .padding(.top, Size.Notebook.findInset.height)
                    .padding(.trailing, Size.Notebook.findInset.width)
            }
        }
        .storyMark(StoryID.Editor.rows)
    }
}
