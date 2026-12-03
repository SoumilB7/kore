import AppKit
import KoreCore
import Observation
import src

/// What a file tab needs from an editable notebook to save it (`FileDocument.attachNotebook`).
@MainActor protocol NotebookSaving: AnyObject {
    var notebookData: Data { get }
    var notebookDirty: Bool { get }
    func notebookSaved()
    /// The Source text, edited, as the notebook now; false when it doesn't read as one.
    func notebookReplaced(by data: Data, dirty: Bool) -> Bool
    /// Its tab closed: the kernel ends.
    func notebookClosed()
}

/// Where the notebook tab gets its kernels: Jupyter (`JupyterEngine`) in the app, a fake in
/// storylines and tests. Nil: no engine yet, so cells can't run.
@MainActor enum NotebookKernels {
    static var engine: @MainActor () -> (any NotebookEngine)? = { JupyterEngine.shared }
}

/// One notebook tab's editing state over its `NotebookRunner` (design §1–§6): which cells are
/// selected, the one being edited, folds, the cut outputs, Find, the panes and the kernel
/// picker. The runner holds the document and runs; this holds what the tab shows of it.
@MainActor @Observable
final class NotebookEditor: NotebookSaving {
    enum Mode: Equatable { case command, edit }

    /// How a long text output shows (design §2f).
    enum OutputSpan: Equatable { case cut, scroll, whole }

    let runner: NotebookRunner
    let url: URL
    private(set) var language: Language
    @ObservationIgnored weak var document: FileDocument?
    /// False for a notebook on a box: shown, not edited or run here.
    var editable = true

    /// The selected cell (the blue edge), and the others a ⇧ selection adds (fainter).
    private(set) var cursor: String?
    private(set) var selection: Set<String> = []
    @ObservationIgnored private var anchor: String?
    /// The cell whose editor has the keyboard; nil in command mode.
    private(set) var editing: String?
    var mode: Mode { editing == nil ? .command : .edit }
    /// Line numbers in code cells (L, "Show Line Numbers").
    private(set) var lineNumbers = true
    private(set) var spans: [String: OutputSpan] = [:]
    /// The cell to bring into view, and a count that changes each time it's asked.
    private(set) var reveal: (id: String, token: Int)?
    /// Deleted cells, newest last (Z puts them back).
    @ObservationIgnored private var deleted: [[(index: Int, cell: NotebookCell)]] = []
    /// The first D of DD, and when.
    @ObservationIgnored private var pendingD: Date?
    /// Cells copied or cut (C, X, then V): Kore's own, not the system clipboard.
    @ObservationIgnored private(set) var copied: [NotebookCell] = []
    /// The edited cell's caret, as its editor reports it (Split Cell).
    @ObservationIgnored var caret: Int = 0
    /// Where the next editor puts its caret: -1 the end (↑ from the cell below).
    @ObservationIgnored var startCaret: Int?

    /// The cell whose More popup is open.
    var moreOpen: String?
    /// Bumped when the notebook's column should take the keyboard (command mode).
    private(set) var focusToken = 0
    /// Outputs read once (`NotebookRichCache`).
    @ObservationIgnored let richCache = NotebookRichCache()

    // Panes
    var outlineOpen = false
    var variablesOpen = false {
        didSet { if variablesOpen, !oldValue { refreshVariables() } }
    }
    private(set) var variables: [KernelVariable] = []

    // Find
    let find = NotebookFind()

    // Kernel
    var pickerOpen = false
    private(set) var specs: [KernelSpecInfo] = []
    private(set) var running: [RunningKernelInfo] = []
    private(set) var availability: JupyterAvailability?
    private(set) var startingSpec: KernelSpecInfo?
    @ObservationIgnored private var engine: (any NotebookEngine)?
    /// The engine the attached kernel came from (closing it goes there).
    @ObservationIgnored private var kernelEngine: (any NotebookEngine)?

    /// The picker's pages (design §3a): Jupyter's kernels; "Select another kernel…" (Python
    /// environments, known servers); an existing server's address.
    enum PickerPage: Equatable { case kernels, another, server }
    var pickerPage = PickerPage.kernels
    /// Python environments with ipykernel near the notebook ("Select another kernel…").
    private(set) var otherSpecs: [KernelSpecInfo] = []
    private(set) var knownServers: [URL] = []
    private(set) var connecting = false
    /// Why the last connection to a server failed, in one line.
    private(set) var connectError: String?
    /// The existing server the kernels run on ("localhost:8888"); nil for Kore's own.
    var serverLabel: String? { engine?.server.map(Self.address) }

    static func address(_ url: URL) -> String {
        [url.host, url.port.map(String.init)].compactMap { $0 }.joined(separator: ":")
    }
    @ObservationIgnored private var observing = false
    @ObservationIgnored private var clock: @MainActor () -> Date

    init(notebook: Notebook, url: URL, trust: FolderTrust = .shared, clock: @escaping @MainActor () -> Date = Date.init) {
        runner = NotebookRunner(notebook: notebook)
        self.url = url
        self.trust = trust
        self.clock = clock
        language = Self.language(of: notebook)
        cursor = notebook.cells.first?.id
        if let cursor { selection = [cursor] }
        find.editor = self
    }

    static func language(of notebook: Notebook) -> Language {
        let info = notebook.metadata["language_info"]
        let ext = info?["file_extension"]?.string?.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let name = info?["name"]?.string ?? notebook.kernel?.language ?? "python"
        var language = Language.of(URL(fileURLWithPath: "cell.\(ext ?? "")"))
        if language == .plain { language = Language.all.first { $0.id == name.lowercased() } ?? Language.all.first { $0.id == "python" } ?? .plain }
        return language
    }

    var cells: [NotebookCell] { runner.cells }

    func cell(_ id: String) -> NotebookCell? { runner.notebook.index(of: id).map { runner.cells[$0] } }
    func index(_ id: String) -> Int? { runner.notebook.index(of: id) }

    // MARK: - Saving (FileDocument)

    var notebookData: Data { runner.data() }
    var notebookDirty: Bool { runner.isDirty }
    func notebookSaved() { runner.markSaved() }
    func notebookClosed() { shutdown() }

    func notebookReplaced(by data: Data, dirty: Bool) -> Bool {
        guard let notebook = try? Notebook(data: data) else { return false }
        runner.replace(notebook, dirty: dirty)
        language = Self.language(of: notebook)
        keepSelectionValid()
        return true
    }

    /// The disk's version, unedited (another app saved it).
    func reload(_ notebook: Notebook) {
        runner.reload(notebook)
        language = Self.language(of: notebook)
        keepSelectionValid()
    }

    /// Something changed: the tab's dot follows.
    func changed() { document?.notebookEdited() }

    private func keepSelectionValid() {
        let ids = Set(cells.map(\.id))
        selection = selection.filter(ids.contains)
        if let cursor, !ids.contains(cursor) { self.cursor = cells.first?.id }
        if selection.isEmpty, let cursor { selection = [cursor] }
        if let editing, !ids.contains(editing) { self.editing = nil }
    }

    // MARK: - Selection and modes

    func select(_ id: String, extend: Bool = false) {
        guard index(id) != nil else { return }
        if extend, let from = anchor ?? cursor, let a = index(from), let b = index(id) {
            selection = Set(cells[min(a, b)...max(a, b)].map(\.id))
        } else {
            selection = [id]
            anchor = id
        }
        cursor = id
        if let editing, editing != id { leaveEdit() }
    }

    /// ↑ ↓ / J K, and ⇧↑ ⇧↓ to add to the selection.
    func moveSelection(_ by: Int, extend: Bool = false) {
        guard let cursor, let i = index(cursor) else {
            if let first = cells.first?.id { select(first) }
            return
        }
        let j = max(0, min(cells.count - 1, i + by))
        if extend, anchor == nil { anchor = cursor }
        select(cells[j].id, extend: extend)
        show(cells[j].id)
    }

    /// The selected cells, in the notebook's order.
    var selectedIDs: [String] {
        let picked = selection.isEmpty ? Set(cursor.map { [$0] } ?? []) : selection
        return cells.map(\.id).filter(picked.contains)
    }

    /// ↩ or a double click: the cell's editor takes the keyboard (a Markdown cell opens its source).
    func enterEdit(_ id: String? = nil) {
        guard editable else { return }
        guard let id = id ?? cursor, index(id) != nil else { return }
        select(id)
        editing = id
        show(id)
    }

    /// ↑ on an editor's first line, ↓ on its last: the neighbour's editor. False at the ends.
    func editNeighbour(_ id: String, by: Int, atEnd: Bool) -> Bool {
        guard let i = index(id), cells.indices.contains(i + by) else { return false }
        startCaret = atEnd ? -1 : 0
        enterEdit(cells[i + by].id)
        return true
    }

    /// A traceback's "Cell In[n], line k" (`kore-notebook-cell://n/k`): the cell that ran as [n]
    /// opens with the caret at the start of line k.
    func jump(to url: URL) {
        guard url.scheme == "kore-notebook-cell", let count = url.host.flatMap(Int.init),
            let line = Int(url.lastPathComponent),
            let cell = cells.last(where: { $0.kind == .code && $0.executionCount == count })
        else { return }
        var offset = 0
        for (n, text) in cell.source.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            if n == line - 1 { break }
            offset += text.utf16.count + 1
        }
        startCaret = min(offset, cell.source.utf16.count)
        enterEdit(cell.id)
    }

    /// Esc: back to command mode, the cell stays selected (a Markdown cell renders again).
    func leaveEdit() {
        guard editing != nil else { return }
        editing = nil
        focusCommand()
    }

    /// Command mode's keys go to the column (`NotebookKeys`).
    func focusCommand() {
        focusToken &+= 1
    }

    func show(_ id: String) {
        reveal = (id, (reveal?.token ?? 0) + 1)
    }

    // MARK: - Editing cells

    func setSource(_ id: String, _ source: String) {
        guard cell(id)?.source != source else { return }
        runner.update(id) { $0.source = source }
        find.stale()
        changed()
    }

    @discardableResult
    func insert(_ kind: NotebookCell.Kind, at index: Int, edit: Bool = true) -> String {
        guard editable else { return "" }
        let id = runner.insert(kind, at: index)
        select(id)
        if edit { editing = id }
        show(id)
        changed()
        return id
    }

    /// A / B: a code cell above or below the selected one.
    func insertAbove(_ kind: NotebookCell.Kind = .code) {
        insert(kind, at: cursor.flatMap(index) ?? 0, edit: false)
    }

    func insertBelow(_ kind: NotebookCell.Kind = .code, edit: Bool = false) {
        insert(kind, at: (cursor.flatMap(index) ?? (cells.count - 1)) + 1, edit: edit)
    }

    /// DD, Delete Cell: the selected cells go; the one after takes the selection. Z undoes.
    func deleteSelected(_ ids: [String]? = nil) {
        guard editable else { return }
        let ids = ids ?? selectedIDs
        guard !ids.isEmpty else { return }
        let next = ids.last.flatMap(index).map { $0 + 1 }
        let after = next.flatMap { $0 < cells.count ? cells[$0].id : nil }
        let before = ids.first.flatMap(index).flatMap { $0 > 0 ? cells[$0 - 1].id : nil }
        let removed = runner.delete(Set(ids))
        guard !removed.isEmpty else { return }
        deleted.append(removed)
        if deleted.count > 50 { deleted.removeFirst() }
        if let editing, ids.contains(editing) { self.editing = nil }
        // An empty notebook keeps one cell, as VS Code does.
        if cells.isEmpty { _ = runner.insert(.code, at: 0) }
        let target = after ?? before ?? cells.first?.id
        if let target { select(target) }
        find.stale()
        changed()
    }

    /// Z: the last deleted cells come back where they were.
    func undoDelete() {
        guard let last = deleted.popLast() else { return }
        runner.restore(last)
        if let first = last.first?.cell.id { select(first) }
        selection = Set(last.map(\.cell.id))
        find.stale()
        changed()
    }

    /// D, then D again within a second.
    func pressD() {
        let now = clock()
        if let first = pendingD, now.timeIntervalSince(first) < 1 {
            pendingD = nil
            deleteSelected()
        } else {
            pendingD = now
        }
    }

    func cancelD() { pendingD = nil }

    /// M / Y, Change to Markdown / Code.
    func setKind(_ kind: NotebookCell.Kind, _ ids: [String]? = nil) {
        guard editable else { return }
        for id in ids ?? selectedIDs { runner.update(id) { $0.kind = kind } }
        changed()
    }

    func toggleLineNumbers() { lineNumbers.toggle() }

    /// O, or a click beside the outputs: fold or unfold them (saved in the cell's metadata).
    func toggleOutputs(_ ids: [String]? = nil) {
        for id in ids ?? selectedIDs { runner.update(id) { $0.outputsHidden.toggle() } }
        changed()
    }

    /// A click on the cell's left edge, Collapse Input.
    func toggleInput(_ ids: [String]? = nil) {
        for id in ids ?? selectedIDs { runner.update(id) { $0.sourceHidden.toggle() } }
        changed()
    }

    /// ⌥↑ / ⌥↓, Move Up / Move Down: the selected cells move together.
    func move(_ by: Int) {
        guard editable else { return }
        let ids = selectedIDs
        guard !ids.isEmpty else { return }
        let ordered = by < 0 ? ids : ids.reversed()
        for id in ordered { runner.move(id, by: by) }
        if let cursor { show(cursor) }
        changed()
    }

    /// Split Cell: the edited cell splits at its caret.
    func split(_ id: String) {
        guard editable else { return }
        guard let cell = cell(id), let at = index(id) else { return }
        let source = cell.source as NSString
        let cut = max(0, min(caret, source.length))
        let head = source.substring(to: cut).trimmingCharacters(in: .newlines)
        let tail = source.substring(from: cut).trimmingCharacters(in: .newlines)
        let wasEditing = editing != nil
        runner.update(id) { $0.source = head }
        let new = runner.insert(cell.kind, at: at + 1, source: tail)
        select(new)
        if wasEditing { editing = new }
        changed()
    }

    func copyCells(cut: Bool = false) {
        copied = selectedIDs.compactMap(cell)
        if cut { deleteSelected() }
    }

    /// Paste Below: copies of the copied cells, new ids.
    func pasteBelow() {
        guard editable else { return }
        guard !copied.isEmpty else { return }
        var at = (cursor.flatMap(index) ?? (cells.count - 1)) + 1
        var last: String?
        for cell in copied {
            let id = runner.insert(cell.kind, at: at, source: cell.source)
            if cell.kind == .code { runner.update(id) { $0.outputs = cell.outputs; $0.executionCount = cell.executionCount } }
            last = id
            at += 1
        }
        if let last { select(last) }
        changed()
    }

    func clearOutput(_ ids: [String]? = nil) {
        runner.clearOutputs(ids ?? selectedIDs)
        for id in ids ?? selectedIDs { spans = spans.filter { !$0.key.hasPrefix(id + "#") } }
        forgetScripts(ids ?? selectedIDs)
        changed()
    }

    func clearAllOutputs() {
        runner.clearOutputs()
        spans = [:]
        scriptsRun = []
        changed()
    }

    func span(_ cell: String, _ output: Int) -> OutputSpan { spans["\(cell)#\(output)"] ?? .cut }
    func setSpan(_ cell: String, _ output: Int, _ span: OutputSpan) { spans["\(cell)#\(output)"] = span }

    /// HTML outputs (cell#index) whose scripts the owner ran: until the notebook closes.
    private(set) var scriptsRun: Set<String> = []

    /// An HTML output's scripts run only after "Run scripts" on it, and only in a trusted folder
    /// (trust decides whether the notebook runs at all; each output's scripts still wait).
    func scriptsAllowed(_ key: String) -> Bool { !restricted && scriptsRun.contains(key) }

    /// "Run scripts": in a restricted folder, the notebook's line first.
    func runScripts(_ key: String) {
        if refusedRestricted(then: { [weak self] in self?.scriptsRun.insert(key) }) { return }
        scriptsRun.insert(key)
    }

    private func forgetScripts(_ ids: [String]) {
        guard !scriptsRun.isEmpty else { return }
        scriptsRun = scriptsRun.filter { key in !ids.contains { key.hasPrefix($0 + "#") } }
    }

    // MARK: - A restricted folder

    /// The notebook's folder is restricted (`FolderTrust`; the owner, 2026-12-03, as VS Code):
    /// it can be read and edited, but nothing runs, and no kernel or Jupyter server starts.
    var restricted: Bool { trust.isRestricted(containing: url) }
    /// Kore's folder trust record (a test's own).
    @ObservationIgnored let trust: FolderTrust
    /// Run, Run All or the kernel picker was asked for in a restricted folder: the notebook's
    /// one line, "This folder is restricted · Trust to run", is up.
    private(set) var restrictedAsked = false
    /// What was asked for, done once the folder is trusted.
    @ObservationIgnored private var afterTrust: (() -> Void)?
    /// The window's trust card (`Workspace.askTrust`), set by the renderer.
    @ObservationIgnored var askTrust: () async -> Void = {}

    /// In a restricted folder: the line instead of `action`, which waits for Trust. False when
    /// the folder is trusted (the caller goes on).
    func refusedRestricted(then action: @escaping () -> Void) -> Bool {
        guard restricted else { return false }
        restrictedAsked = true
        afterTrust = action
        return true
    }

    /// The line's "Trust to run": the trust card; trusted, what was asked for goes on.
    func trustToRun() {
        Task {
            await askTrust()
            guard !restricted else { return }
            restrictedAsked = false
            let action = afterTrust
            afterTrust = nil
            action?()
        }
    }

    // MARK: - Running

    /// Runs code cells, starting the kernel first when there's none (design §4a).
    func run(_ ids: [String]) {
        guard editable else { return }
        guard !ids.isEmpty else { return }
        if refusedRestricted(then: { [weak self] in self?.run(ids) }) { return }
        runner.run(ids)
        // New outputs: their scripts wait for the owner again.
        forgetScripts(ids)
        observeRuns()
        changed()
        if runner.kernel == nil || runner.kernelState.map({ !$0.isLive && $0 != .starting && $0 != .restarting }) == true {
            Task { await startKernel() }
        }
    }

    /// ⇧↩: run, then the next cell (a new one past the last).
    func runAndAdvance() {
        let ids = selectedIDs
        leaveEditForRun()
        run(ids)
        guard let last = ids.last, let i = index(last) else { return }
        if i + 1 < cells.count { select(cells[i + 1].id); show(cells[i + 1].id) } else { insert(.code, at: i + 1, edit: true) }
    }

    /// ⌘↩ / ⌃↩: run, stay.
    func runInPlace() {
        let ids = selectedIDs
        leaveEditForRun()
        run(ids)
    }

    /// ⌥↩: run, then a new code cell below.
    func runAndInsert() {
        let ids = selectedIDs
        leaveEditForRun()
        run(ids)
        guard let last = ids.last, let i = index(last) else { return }
        insert(.code, at: i + 1, edit: true)
    }

    /// Running a Markdown cell renders it; a code cell's editor gives up the keyboard as in VS Code.
    private func leaveEditForRun() {
        if editing != nil { editing = nil }
    }

    func runAll() { run(cells.map(\.id)) }
    func runAbove(_ id: String) { run(Array(cells.prefix { $0.id != id }.map(\.id))) }
    func runFrom(_ id: String) { run(Array(cells.drop { $0.id != id }.map(\.id))) }

    func interrupt() { runner.interrupt() }

    func restart() {
        Task {
            if runner.kernel == nil { return }
            try? await runner.restart()
            if variablesOpen { refreshVariables() }
        }
    }

    func sendInput(_ text: String) { runner.sendInput(text) }

    /// After runs end the Variables pane refreshes (design §4g).
    private func observeRuns() {
        guard !observing else { return }
        observing = true
        withObservationTracking { _ = runner.isRunning; _ = runner.runs } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.observing = false
                self.changed()
                if !self.runner.isRunning {
                    if self.variablesOpen { self.refreshVariables() }
                } else {
                    self.observeRuns()
                }
            }
        }
    }

    func refreshVariables() {
        guard let kernel = runner.kernel else {
            variables = []
            return
        }
        Task {
            let rows = (try? await kernel.variables()) ?? []
            if rows != variables { variables = rows }
        }
    }

    // MARK: - The kernel

    /// The kernel the notebook names, or the first Jupyter has.
    var preferredSpec: KernelSpecInfo? {
        if let named = runner.notebook.kernel, let spec = specs.first(where: { $0.name == named.name }) { return spec }
        return specs.first ?? runner.notebook.kernel
    }

    /// What the picker says (design §1c, §4a).
    var kernelLabel: (name: String, detail: String?) {
        if let starting = startingSpec { return ("Starting \(starting.name)…", nil) }
        if case .missing = availability, runner.kernel == nil { return ("Select a kernel", nil) }
        let spec = runner.kernel?.spec ?? preferredSpec
        guard let spec else { return ("Select a kernel", nil) }
        switch runner.kernelState {
        case .disconnected?, .dead?: return (spec.name, "disconnected")
        default: return (spec.name, serverLabel.map { "on " + $0 } ?? Self.version(spec))
        }
    }

    /// "Python 3.12" from a spec's display name ("Python 3 (ipykernel)" → "Python 3").
    static func version(_ spec: KernelSpecInfo) -> String {
        let name = spec.displayName.replacingOccurrences(of: " (ipykernel)", with: "")
        return name == spec.name ? spec.language.capitalized : name
    }

    /// Reads the engine's specs, running kernels and whether Jupyter is there (the picker opens).
    func loadKernels() async {
        // A restricted folder's notebook starts no Jupyter server.
        guard !restricted, let engine = engine ?? NotebookKernels.engine() else { return }
        self.engine = engine
        let available = await engine.availability()
        availability = available
        guard case .ready = available else { return }
        specs = (try? await engine.kernelSpecs()) ?? []
        running = (try? await engine.runningKernels()) ?? []
    }

    /// Starts the notebook's kernel (or `spec`): queued cells wait with "Starting kernel".
    func startKernel(_ spec: KernelSpecInfo? = nil) async {
        guard startingSpec == nil, !restricted else { return }
        if engine == nil || specs.isEmpty { await loadKernels() }
        guard let engine else {
            runner.kernelFailed("Kore's notebook engine isn't ready.")
            return
        }
        guard case .ready = availability else {
            pickerOpen = true
            runner.kernelFailed("Jupyter isn't installed.")
            return
        }
        guard let spec = spec ?? preferredSpec else {
            runner.kernelFailed("Jupyter has no kernels.")
            return
        }
        let url = url
        await attach(spec, from: engine) { try await engine.open(notebook: url, spec: spec.name) }
    }

    /// A kernel already running on the server ("Running" rows): joined, not started again.
    func join(_ kernel: RunningKernelInfo) {
        pickerOpen = false
        guard let engine, startingSpec == nil else { return }
        let spec = specs.first { $0.name == kernel.specName } ?? KernelSpecInfo(name: kernel.specName, displayName: kernel.specName, language: "")
        let url = url
        Task { await attach(spec, from: engine) { try await engine.open(notebook: url, running: kernel.id) } }
    }

    /// Opens a kernel and uses it: cells queued while it started run on it, in order.
    private func attach(_ spec: KernelSpecInfo, from engine: any NotebookEngine, _ open: () async throws -> any KernelSession) async {
        startingSpec = spec
        runner.kernelStarting()
        let old = runner.kernel, oldEngine = kernelEngine
        do {
            let session = try await open()
            startingSpec = nil
            // Attaching drops a queue: what waited runs after.
            let waiting = cells.map(\.id).filter { id in
                switch runner.runs[id] {
                case .waitingForKernel?, .queued?: true
                default: false
                }
            }
            runner.attach(session)
            kernelEngine = engine
            if let old, old !== session { await (oldEngine ?? engine).close(old) }
            runner.run(waiting)
            running = (try? await engine.runningKernels()) ?? running
            changed()
        } catch {
            startingSpec = nil
            runner.kernelFailed("\(error)")
        }
    }

    /// The picker's second page: Python environments near the notebook and servers Kore knows.
    func showAnother() {
        pickerPage = .another
        guard let engine = engine ?? NotebookKernels.engine() else { return }
        knownServers = (NotebookKernels.engine() ?? engine).knownServers()
        let folder = url.deletingLastPathComponent()
        // A restricted folder's own Pythons aren't run to see if they're kernels (`FolderTrust`).
        let trusted = !restricted
        Task {
            let found = await (NotebookKernels.engine() ?? engine).otherKernels(near: folder, trusted: trusted)
            otherSpecs = found
        }
    }

    /// An existing Jupyter server's address (and token): its kernels from now on.
    func connect(_ address: String, token: String?, remember: Bool) async {
        guard let base = NotebookKernels.engine() else { return }
        connecting = true
        connectError = nil
        defer { connecting = false }
        do {
            let remote = try await base.connect(server: address.trimmingCharacters(in: .whitespaces), token: token?.isEmpty == true ? nil : token, remember: remember)
            engine = remote
            specs = []
            await loadKernels()
            knownServers = base.knownServers()
            pickerPage = .kernels
        } catch {
            connectError = "\(error)"
        }
    }

    /// Back to Kore's own Jupyter from a server.
    func useKoreServer() {
        engine = NotebookKernels.engine()
        specs = []
        pickerPage = .kernels
        Task { await loadKernels() }
    }

    func forget(_ server: URL) {
        NotebookKernels.engine()?.forget(server: server)
        knownServers = NotebookKernels.engine()?.knownServers() ?? []
    }

    /// The picker's choice.
    func choose(_ spec: KernelSpecInfo) {
        pickerOpen = false
        pickerPage = .kernels
        if runner.kernel?.spec.name == spec.name, runner.kernelState?.isLive == true { return }
        Task { await startKernel(spec) }
    }

    /// "Install Jupyter": Kore's card names the command and runs it only after Install
    /// (design §3b); then the picker lists the new kernel.
    func install(_ command: String) async {
        guard let engine = engine ?? NotebookKernels.engine() else { return }
        let python = { if case .missing(let python, _, _)? = availability { return python } else { return "" } }()
        let yes = await KoreAsk.shared.ask(AskQuestion(
            title: "Install Jupyter?", detail: "Kore runs this\(python.isEmpty ? "" : " for \(python)"), then starts the kernel.",
            choices: [AskChoice("Cancel", .cancel), AskChoice("Install", .accent)], preferred: 1, command: command, key: "install-jupyter"))
        guard yes.choice == 1 else { return }
        do {
            try await engine.install()
            specs = []
            await loadKernels()
            pickerOpen = true
        } catch {
            runner.kernelFailed("\(error)")
        }
    }

    /// The notice's Restart after the kernel died: the same kernel again, or a new one.
    func restartAfterDeath() async {
        if runner.kernel != nil {
            do {
                try await runner.restart()
                return
            } catch {}
        }
        await startKernel(runner.kernel?.spec)
    }

    /// The tab closed: its kernel ends.
    func shutdown() {
        guard let kernel = runner.kernel, let engine = kernelEngine ?? engine else { return }
        Task { await engine.close(kernel) }
    }

    // MARK: - Outline

    struct Heading: Equatable, Identifiable {
        let id: String
        let cell: String
        let level: Int
        let title: String
    }

    /// The Markdown headings, in order (the Outline pane).
    var headings: [Heading] {
        var found: [Heading] = []
        for cell in cells where cell.kind == .markdown {
            var fenced = false
            for (n, line) in cell.source.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                if line.hasPrefix("```") { fenced.toggle() }
                guard !fenced, line.hasPrefix("#") else { continue }
                let level = line.prefix { $0 == "#" }.count
                guard level <= 6, line.dropFirst(level).first == " " else { continue }
                found.append(Heading(id: "\(cell.id)#\(n)", cell: cell.id, level: level, title: String(line.dropFirst(level + 1)).trimmingCharacters(in: .whitespaces)))
            }
        }
        return found
    }
}
