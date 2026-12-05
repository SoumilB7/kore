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

/// Where the reader is in the notebook: the rows laid out now (as they appear and go, no
/// measuring while scrolling), the cell at the top for the Outline, and where it was left.
@MainActor final class NotebookPlace: ObservableObject {
    fileprivate var left: String?
    private var shown: [String: Int] = [:]
    /// The Outline is open: only then is `top` kept current.
    var tracking = false {
        didSet { if tracking { top = first } }
    }
    /// The first cell laid out (the one at the top, or just above it), for the Outline.
    @Published private(set) var top: String?

    fileprivate var first: String? { shown.min { $0.value < $1.value }?.key }

    fileprivate func appeared(_ id: String, at index: Int) {
        shown[id] = index
        if tracking, first != top { top = first }
    }

    fileprivate func gone(_ id: String) {
        shown[id] = nil
        if tracking, first != top { top = first }
    }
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
            editor.askTrust = context.askTrust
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
            let read = await FileBytes.off { FileBytes.whole(url, cap: Limit.jsonBytes) }
            let data: Data
            switch read {
            case .success(let bytes): data = bytes
            // It grew past the limit since it was looked at.
            case .failure(.tooLarge):
                loaded.value = .tooLarge
                return
            case .failure: throw CocoaError(.fileReadUnknown)
            }
            let (notebook, bytes) = try await Task.detached(priority: .userInitiated) { () throws -> (Notebook, Data) in
                (try Notebook(data: data), data)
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
            editor.askTrust = context.askTrust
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
            // A kept notebook back in its tab: the disk's hash, read off the main actor.
            let url = document.url
            Task { @MainActor in
                let hash = await FileBytes.off { FileBytes.sha256(url) }
                document.attachNotebook(editor, hash: hash)
                document.notebookEdited()
            }
            return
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
            if editor.restrictedAsked, editor.restricted {
                NotebookRestrictedLine(editor: editor)
            } else if let notice = editor.runner.notice {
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
        // Links in Markdown cells and `text/markdown` outputs: `SafeOpen`'s, from the notebook's
        // folder (SwiftUI's own opener would hand any of them to the system).
        .environment(\.openURL, OpenURLAction { [context] url in
            context.follow(url, context.document?.url.deletingLastPathComponent() ?? context.folder)
            return .handled
        })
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
                    NotebookFirstBand(editor: editor)
                    ForEach(Array(cells.enumerated()), id: \.element.id) { index, cell in
                        NotebookRow(cell: cell, index: index, editor: editor, language: language, narrow: narrow, open: context.openURL)
                            .id(cell.id)
                            .onAppear { place.appeared(cell.id, at: index) }
                            .onDisappear { place.gone(cell.id) }
                    }
                }
                // The transcript's sides for this width (no message rail here), no width cap.
                .padding(.horizontal, ChatColumn.fitting(width.value).composerPadding + Space.xl)
                .padding(.top, Size.Notebook.columnTop)
                .padding(.bottom, Size.Notebook.columnBottom)
            }
            .onChange(of: editor.reveal?.token) {
                guard let id = editor.reveal?.id else { return }
                proxy.scrollTo(id)
            }
            .onAppear {
                if let left = place.left {
                    DispatchQueue.main.async { proxy.scrollTo(left, anchor: .top) }
                }
            }
            .onDisappear { place.left = place.first }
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
