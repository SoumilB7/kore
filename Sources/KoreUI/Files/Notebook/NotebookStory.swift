import AppKit
import KoreCore
import src

/// A notebook tab as a storyline reads it, and the fake engine it runs on. Only the storyline
/// host uses it.
package struct StoryNotebook: Sendable, Equatable {
    package struct Cell: Sendable, Equatable {
        package let id: String
        /// "code", "markdown", "raw".
        package let kind: String
        package let source: String
        package let count: Int?
        /// "", "queued", "starting", "running", "input", "ok", "error", "aborted".
        package let run: String
        /// Each output's text ("" for a picture).
        package let outputs: [String]
        package let sourceHidden: Bool
        package let outputsHidden: Bool
    }

    package let cells: [Cell]
    package let cursor: String?
    package let selection: [String]
    package let editing: String?
    /// "", "starting", "idle", "busy", "restarting", "disconnected", "dead".
    package let kernel: String
    /// What the picker says: "python3", "Starting python3…", "Select a kernel".
    package let kernelName: String
    package let notice: String?
    package let dirty: Bool
    package let pickerOpen: Bool
    package let findCount: String
    package let outlineOpen: Bool
    package let variablesOpen: Bool
    package let lineNumbers: Bool
    /// The edited cell's caret (UTF-16 offset).
    package let caret: Int
}

extension Workspace {
    /// The active tab's notebook, while its Preview shows.
    package var storyNotebook: StoryNotebook? {
        guard let file = activeFile, let state = file.rendering.memory.current as? NotebookState, let e = state.editor else { return nil }
        return StoryNotebook(
            cells: e.cells.map { cell in
                StoryNotebook.Cell(
                    id: cell.id, kind: cell.kind.rawValue, source: cell.source, count: cell.executionCount,
                    run: Self.storyRun(e.runner.runs[cell.id]), outputs: NotebookFind.outputTexts(cell),
                    sourceHidden: cell.sourceHidden, outputsHidden: cell.outputsHidden)
            },
            cursor: e.cursor, selection: e.selectedIDs, editing: e.editing, kernel: Self.storyKernel(e.runner.kernelState),
            kernelName: e.kernelLabel.name, notice: e.runner.notice, dirty: file.isDirty, pickerOpen: e.pickerOpen,
            findCount: e.find.count, outlineOpen: e.outlineOpen, variablesOpen: e.variablesOpen, lineNumbers: e.lineNumbers,
            caret: e.caret)
    }

    private static func storyRun(_ run: NotebookRunner.CellRun?) -> String {
        switch run {
        case nil: ""
        case .queued?: "queued"
        case .waitingForKernel?: "starting"
        case .running?: "running"
        case .input?: "input"
        case .finished(let status, _)?: status.rawValue
        }
    }

    private static func storyKernel(_ state: KernelState?) -> String {
        switch state {
        case nil: ""
        case .starting?: "starting"
        case .idle?: "idle"
        case .busy?: "busy"
        case .restarting?: "restarting"
        case .disconnected?: "disconnected"
        case .dead?: "dead"
        }
    }

    /// The kernels notebooks start in this run of the host: a fake engine (nil: Jupyter's).
    @MainActor package static func storyUseNotebookEngine(_ engine: FakeNotebookEngine?) {
        NotebookKernels.engine = { engine ?? JupyterEngine.shared }
    }

    private var storyNotebookEditor: NotebookEditor? {
        (activeFile?.rendering.memory.current as? NotebookState)?.editor
    }

    /// The cell's editor, brought into view (as a click in its source does).
    package func storyNotebookEdit(_ id: String) { storyNotebookEditor?.enterEdit(id) }

    /// Why connecting to a server failed, as the picker says it.
    package var storyNotebookConnectError: String? { storyNotebookEditor?.connectError }

    /// Connects the active notebook to an existing server, as the form's Connect does.
    package func storyNotebookConnect(_ address: String, token: String) {
        guard let editor = storyNotebookEditor else { return }
        Task { await editor.connect(address, token: token, remember: false) }
    }

    /// Brings the cell into view.
    package func storyNotebookShow(_ id: String) { storyNotebookEditor?.show(id) }

    /// What HTML outputs' scripts post to `webkit.messageHandlers.poc` (the file audit's
    /// proofs), from views made after this; nil stops it.
    @MainActor package static func storyNotebookHTMLLog(_ log: (@MainActor (String) -> Void)?) { NotebookHTML.pocLog = log }

    /// Runs the cell (its run button).
    package func storyNotebookRun(_ id: String) { storyNotebookEditor?.run([id]) }

    /// Closes the active tab as its × does (its questions ask first).
    package func storyCloseActiveTab() { close(activeTab) }

    /// The real engine's server is up (storylines on real Jupyter).
    @MainActor package static var storyJupyterServerRunning: Bool { JupyterEngine.shared.isServerRunning }

    /// The real engine stops its server this soon after the last notebook closes.
    @MainActor package static func storyJupyterGrace(_ grace: Duration) { JupyterEngine.shared.grace = grace }

    /// Where Kore's own Jupyter keeps its runtime files (kernels' connection files name it).
    package static var storyJupyterRuntime: String { KoreFolders.caches.appendingPathComponent("jupyter/runtime").path }

    /// The engine notebooks use now.
    @MainActor package static var storyNotebookEngine: (any NotebookEngine)? { NotebookKernels.engine() }

    /// The active notebook's editor runs a key as command mode does (the column has the keys).
    package func storyNotebookColumnHasKeys() -> Bool {
        guard let responder = window?.firstResponder else { return false }
        return responder is NotebookKeyView
    }

    /// The active notebook's edited cell has the keyboard.
    package func storyNotebookEditorHasKeys() -> Bool {
        window?.firstResponder is NotebookTextView
    }
}
