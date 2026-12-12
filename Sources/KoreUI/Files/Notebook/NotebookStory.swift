import AppKit
import KoreCore
import src

package struct StoryNotebook: Sendable, Equatable {
    package struct Cell: Sendable, Equatable {
        package let id: String
        package let kind: String
        package let source: String
        package let count: Int?
        package let run: String
        package let outputs: [String]
        package let sourceHidden: Bool
        package let outputsHidden: Bool
    }

    package let cells: [Cell]
    package let cursor: String?
    package let selection: [String]
    package let editing: String?
    package let kernel: String
    package let kernelName: String
    package let notice: String?
    package let dirty: Bool
    package let pickerOpen: Bool
    package let findCount: String
    package let outlineOpen: Bool
    package let variablesOpen: Bool
    package let lineNumbers: Bool
    package let caret: Int
}

extension Workspace {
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

    @MainActor package static func storyUseNotebookEngine(_ engine: FakeNotebookEngine?) {
        NotebookKernels.engine = { engine ?? JupyterEngine.shared }
    }

    private var storyNotebookEditor: NotebookEditor? {
        (activeFile?.rendering.memory.current as? NotebookState)?.editor
    }

    package func storyNotebookEdit(_ id: String) { storyNotebookEditor?.enterEdit(id) }

    package var storyNotebookConnectError: String? { storyNotebookEditor?.connectError }

    package func storyNotebookConnect(_ address: String, token: String) {
        guard let editor = storyNotebookEditor else { return }
        Task { await editor.connect(address, token: token, remember: false) }
    }

    package func storyNotebookShow(_ id: String) { storyNotebookEditor?.show(id) }

    @MainActor package static func storyNotebookHTMLLog(_ log: (@MainActor (String) -> Void)?) { NotebookHTML.pocLog = log }

    package func storyNotebookRun(_ id: String) { storyNotebookEditor?.run([id]) }

    package func storyCloseActiveTab() { close(activeTab) }

    @MainActor package static var storyJupyterServerRunning: Bool { JupyterEngine.shared.isServerRunning }

    @MainActor package static func storyJupyterGrace(_ grace: Duration) { JupyterEngine.shared.grace = grace }

    package static var storyJupyterRuntime: String { KoreFolders.caches.appendingPathComponent("jupyter/runtime").path }

    @MainActor package static var storyNotebookEngine: (any NotebookEngine)? { NotebookKernels.engine() }

    package func storyNotebookColumnHasKeys() -> Bool {
        guard let responder = window?.firstResponder else { return false }
        return responder is NotebookKeyView
    }

    package func storyNotebookEditorHasKeys() -> Bool {
        window?.firstResponder is NotebookTextView
    }
}
