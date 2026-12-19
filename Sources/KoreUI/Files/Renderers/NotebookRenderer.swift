import AppKit
import KoreCore
import SwiftUI
import src

enum NotebookRenderer: FileRenderer {
    static let id = "notebook"
    static let hasRaw = true

    static func matches(_ file: FileInfo) -> Bool { file.ext == "ipynb" }

    static func makeView(_ file: FileInfo, context: RendererContext) -> AnyView {
        AnyView(NotebookView(file: file, context: context))
    }
}

@MainActor final class NotebookState {
    var editor: NotebookEditor?
    var token = -1
    var discards = 0
    let place = NotebookPlace()

    func kept(token: Int, discards: Int) -> NotebookEditor? {
        guard let editor else { return nil }
        if self.token == token { return editor }
        return editor.notebookDirty && self.discards == discards ? editor : nil
    }
}

@MainActor final class NotebookPlace: ObservableObject {
    fileprivate var left: String?
    private var shown: [String: Int] = [:]
    var tracking = false {
        didSet { if tracking { top = first } }
    }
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
        let discards = context.document?.notebookDiscards ?? 0
        if let editor = state.kept(token: context.reloadToken, discards: discards) {
            state.token = context.reloadToken
            editor.askTrust = context.askTrust
            loaded.value = .ready(editor)
            attach(editor)
            return
        }
        guard file.size <= Limit.jsonBytes else {
            keepUnread(state)
            loaded.value = .tooLarge
            return
        }
        let url = file.url
        do {
            let read = await FileBytes.off { FileBytes.whole(url, cap: Limit.jsonBytes) }
            let data: Data
            switch read {
            case .success(let bytes): data = bytes
            case .failure(.tooLarge):
                keepUnread(state)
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
            state.discards = discards
            editor.askTrust = context.askTrust
            attach(editor, read: bytes)
            loaded.value = .ready(editor)
            RenderTiming.ready(NotebookRenderer.id)
        } catch let failure as Notebook.ReadError {
            keepUnread(state)
            loaded.value = .failed("This isn't a Jupyter notebook Kore can read: \(failure.description).")
        } catch {
            keepUnread(state)
            context.failed("This notebook couldn't be read: \(error.localizedDescription) Showing the source.", nil)
        }
    }

    private func keepUnread(_ state: NotebookState) {
        guard let editor = state.editor, editor.notebookDirty else { return }
        context.document?.notebookEdited()
    }

    private func attach(_ editor: NotebookEditor, read bytes: Data? = nil) {
        guard let document = context.document, document.box == nil else { return }
        editor.document = document
        if let bytes { document.attachNotebook(editor, read: bytes) } else if document.notebook !== editor {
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
        // SwiftUI's default openURL hands any URL to the system; links must go through SafeOpen.
        .environment(\.openURL, OpenURLAction { [context] url in
            context.follow(url, context.document?.url.deletingLastPathComponent() ?? context.folder)
            return .handled
        })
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
