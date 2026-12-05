#if canImport(Darwin)  // Kore's notebooks run on the Mac; kore-host (Linux) has none
import Foundation
import Observation

/// One open notebook: the document, its kernel, the run queue and each cell's run state, with
/// kernel outputs applied as Jupyter's own front ends apply them (streams joined and carriage
/// returns honoured, `clear_output(wait:)`, display ids updated in place). The notebook tab draws
/// this and calls its actions; nothing here draws.
@MainActor @Observable
package final class NotebookRunner {
    /// A code cell's place in a run: the gutter's `[*]`, clock, spinner, ✓/✗ and time.
    package enum CellRun: Hashable, Sendable {
        case queued
        /// Waiting for the kernel to start ("Starting kernel").
        case waitingForKernel
        case running(since: Date)
        case input(prompt: String, password: Bool, since: Date)
        case finished(ExecutionStatus, seconds: Double)
    }

    package private(set) var notebook: Notebook
    /// Edits, runs and new outputs since the last save or load: the tab's dot.
    package private(set) var isDirty = false
    /// Run states by cell id; a cell that never ran this session has none.
    package private(set) var runs: [String: CellRun] = [:]
    package private(set) var kernel: (any KernelSession)?
    /// The picker's state; nil before a kernel is chosen or started.
    package private(set) var kernelState: KernelState?
    /// The last engine failure, for the notice bar ("The kernel died, so its variables are gone.").
    package private(set) var notice: String?

    private var queue: [String] = []
    private var current: (cell: String, task: Task<Void, Never>)?
    /// Display ids → the cells showing them (`update_display_data` reaches every one).
    private var displays: [String: Set<String>] = [:]
    /// Cells whose outputs clear at their next output (`clear_output(wait: true)`).
    private var clearPending: Set<String> = []
    private let clock: @Sendable () -> Date

    package init(notebook: Notebook, clock: @escaping @Sendable () -> Date = Date.init) {
        self.notebook = notebook
        self.clock = clock
    }

    package var cells: [NotebookCell] { notebook.cells }

    // MARK: Kernel

    /// Uses this kernel (the picker's choice, or a restart's new one); a running cell is dropped.
    package func attach(_ session: any KernelSession) {
        stopAll(as: .aborted)
        kernel = session
        kernelState = session.state
        notice = nil
        session.onStateChange = { [weak self] state in self?.kernelChanged(state) }
        if notebook.kernel?.name != session.spec.name { notebook.kernel = session.spec; isDirty = true }
    }

    /// While a kernel starts: queued runs wait with "Starting kernel".
    package func kernelStarting() {
        kernelState = .starting
        for id in queue { runs[id] = .waitingForKernel }
    }

    /// The engine couldn't start a kernel.
    package func kernelFailed(_ reason: String) {
        kernelState = .dead(reason)
        notice = reason
        stopAll(as: .aborted)
    }

    private func kernelChanged(_ state: KernelState) {
        kernelState = state
        switch state {
        case .dead(let why), .disconnected(let why):
            notice = why ?? "The kernel died, so its variables are gone."
            stopAll(as: .error)
        case .idle where current == nil: runNext()
        default: break
        }
    }

    // MARK: Running

    /// Queues code cells to run in order (Run All, Run Above, ⇧↩ …). Markdown cells are skipped.
    package func run(_ ids: [String]) {
        for id in ids where notebook.index(of: id).map({ notebook.cells[$0].kind == .code }) == true && !queue.contains(id) && current?.cell != id {
            queue.append(id)
            runs[id] = kernel == nil || kernelState == .starting ? .waitingForKernel : .queued
        }
        runNext()
    }
    package func runAll() { run(notebook.cells.map(\.id)) }
    package func runAbove(_ id: String) { run(Array(notebook.cells.prefix { $0.id != id }.map(\.id))) }
    package func runFrom(_ id: String) { run(Array(notebook.cells.drop { $0.id != id }.map(\.id))) }

    package var isRunning: Bool { current != nil || !queue.isEmpty }

    /// Interrupt: the running cell ends with KeyboardInterrupt, queued cells drop back to unrun.
    package func interrupt() {
        for id in queue { runs[id] = nil }
        queue = []
        guard let kernel, current != nil else { return }
        Task { try? await kernel.interrupt() }
    }

    /// Restart: queued and running cells stop; outputs stay.
    package func restart() async throws {
        stopAll(as: .aborted)
        displays = [:]
        guard let kernel else { return }
        kernelState = .restarting
        try await kernel.restart()
        kernelState = kernel.state
        notice = nil
    }

    /// The answer to the cell waiting on `input()`; it stays in the output as plain text.
    package func sendInput(_ value: String) {
        guard let current, case .input(let prompt, let password, _)? = runs[current.cell] else { return }
        append(.stream(name: "stdout", text: prompt + (password ? "········" : value) + "\n"), to: current.cell)
        runs[current.cell] = .running(since: clock())
        kernel?.reply(input: value)
    }

    private func runNext() {
        guard current == nil, let kernel, kernelState?.isLive == true, !queue.isEmpty else { return }
        let id = queue.removeFirst()
        guard let index = notebook.index(of: id) else { runNext(); return }
        let code = notebook.cells[index].source
        let started = clock()
        runs[id] = .running(since: started)
        update(id) { $0.outputs = []; $0.executionCount = nil }
        clearPending.remove(id)
        let events = kernel.execute(code)
        let task = Task { [weak self] in
            var status = ExecutionStatus.aborted
            for await event in events {
                guard let self else { return }
                if case .finished(let s, _) = event { status = s }
                self.apply(event, to: id)
            }
            guard let self, self.current?.cell == id else { return }
            self.runs[id] = .finished(status, seconds: self.clock().timeIntervalSince(started))
            self.current = nil
            // A failed cell stops the rest, as Jupyter's stop_on_error does.
            if status != .ok { for q in self.queue { self.runs[q] = nil }; self.queue = [] }
            self.runNext()
        }
        current = (id, task)
    }

    private func stopAll(as status: ExecutionStatus) {
        for id in queue { runs[id] = nil }
        queue = []
        if let (id, task) = current {
            task.cancel()
            if case .running(let since)? = runs[id] { runs[id] = .finished(status, seconds: clock().timeIntervalSince(since)) }
            else if case .input(_, _, let since)? = runs[id] { runs[id] = .finished(status, seconds: clock().timeIntervalSince(since)) }
            current = nil
        }
    }

    /// One kernel event for the running cell.
    package func apply(_ event: KernelEvent, to id: String) {
        switch event {
        case .started(let count): if let count { update(id) { $0.executionCount = count } }
        case .output(let output): append(output, to: id)
        case .updateDisplay(let displayID, let data, let meta):
            for cell in displays[displayID] ?? [] {
                update(cell) { c in
                    c.outputs = c.outputs.map { out in
                        if case .display(_, _, displayID?) = out { return .display(data, metadata: meta, displayID: displayID) }
                        return out
                    }
                }
            }
        case .clearOutput(let wait):
            if wait { clearPending.insert(id) } else { update(id) { $0.outputs = [] } }
        case .inputRequest(let prompt, let password): runs[id] = .input(prompt: prompt, password: password, since: clock())
        case .finished(_, let count): if let count { update(id) { $0.executionCount = count } }
        }
    }

    private func append(_ output: NotebookOutput, to id: String) {
        if clearPending.remove(id) != nil { update(id) { $0.outputs = [] } }
        if case .display(_, _, let displayID?) = output { displays[displayID, default: []].insert(id) }
        update(id) { cell in
            var outs = cell.outputs
            if case .stream(let name, let text) = output, case .stream(let lastName, let lastText)? = outs.last, lastName == name {
                outs[outs.count - 1] = .stream(name: name, text: Self.applyControl(lastText + text))
            } else if case .stream(let name, let text) = output {
                outs.append(.stream(name: name, text: Self.applyControl(text)))
            } else {
                outs.append(output)
            }
            cell.outputs = outs
        }
    }

    /// A terminal's carriage return and backspace, as Jupyter front ends apply them to streams:
    /// `\r` rewrites the current line (tqdm's plain bar), `\b` erases a character.
    package static func applyControl(_ text: String) -> String {
        guard text.contains("\r") || text.contains("\u{8}") else { return text }
        var lines: [String] = []
        var line: [Character] = []
        var col = 0
        var chars = Array(text)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c == "\r\n" || c == "\n" {
                lines.append(String(line)); line = []; col = 0
            } else if c == "\r" {
                col = 0
            } else if c == "\u{8}" {
                col = max(0, col - 1)
            } else {
                if col < line.count { line[col] = c } else { line.append(c) }
                col += 1
            }
            i += 1
        }
        chars = []
        lines.append(String(line))
        return lines.joined(separator: "\n")
    }

    // MARK: Editing

    /// Changes one cell (source, kind, fold, metadata …). Marks the notebook unsaved.
    package func update(_ id: String, _ change: (inout NotebookCell) -> Void) {
        guard let i = notebook.index(of: id) else { return }
        var cell = notebook.cells[i]
        change(&cell)
        guard cell != notebook.cells[i] else { return }
        notebook.cells[i] = cell
        isDirty = true
    }

    /// Inserts a new cell at `index`; returns its id.
    @discardableResult
    package func insert(_ kind: NotebookCell.Kind, at index: Int, source: String = "") -> String {
        let cell = NotebookCell.new(kind, source: source)
        notebook.cells.insert(cell, at: max(0, min(index, notebook.cells.count)))
        isDirty = true
        return cell.id
    }

    /// Deletes cells; returns them with their places, for undo (DD then Z).
    @discardableResult
    package func delete(_ ids: Set<String>) -> [(index: Int, cell: NotebookCell)] {
        let removed = notebook.cells.enumerated().filter { ids.contains($0.element.id) }.map { (index: $0.offset, cell: $0.element) }
        guard !removed.isEmpty else { return [] }
        notebook.cells.removeAll { ids.contains($0.id) }
        queue.removeAll { ids.contains($0) }
        for id in ids { runs[id] = nil }
        isDirty = true
        return removed
    }

    /// Puts deleted cells back where they were.
    package func restore(_ removed: [(index: Int, cell: NotebookCell)]) {
        for item in removed.sorted(by: { $0.index < $1.index }) {
            notebook.cells.insert(item.cell, at: min(item.index, notebook.cells.count))
        }
        if !removed.isEmpty { isDirty = true }
    }

    /// Moves a cell by `offset` places (⌥↑ / ⌥↓).
    package func move(_ id: String, by offset: Int) {
        guard let i = notebook.index(of: id) else { return }
        let j = max(0, min(notebook.cells.count - 1, i + offset))
        guard i != j else { return }
        notebook.cells.insert(notebook.cells.remove(at: i), at: j)
        isDirty = true
    }

    /// Clear Output / Clear All Outputs.
    package func clearOutputs(_ ids: [String]? = nil) {
        for cell in notebook.cells where ids?.contains(cell.id) ?? true {
            update(cell.id) { $0.outputs = []; $0.executionCount = nil }
            if current?.cell != cell.id { runs[cell.id] = nil }
        }
    }

    // MARK: Saving

    /// The .ipynb's bytes now.
    package func data() -> Data { notebook.data() }

    /// Writes the notebook atomically (temp file, then rename) and clears the dot.
    package func save(to url: URL) throws {
        try data().write(to: url, options: .atomic)
        isDirty = false
    }

    /// The file changed on disk and the notebook had no unsaved edits: take the new version.
    package func reload(_ notebook: Notebook) {
        replace(notebook, dirty: false)
    }

    /// Another notebook in place of this one (Source → Preview after the .ipynb text was edited):
    /// runs stop, and the dot shows `dirty`.
    package func replace(_ notebook: Notebook, dirty: Bool) {
        stopAll(as: .aborted)
        displays = [:]
        clearPending = []
        runs = runs.filter { notebook.index(of: $0.key) != nil }
        self.notebook = notebook
        isDirty = dirty
    }

    /// The tab saved the file itself (FileDocument's write): clears the dot without writing again.
    package func markSaved() { isDirty = false }
}
#endif
