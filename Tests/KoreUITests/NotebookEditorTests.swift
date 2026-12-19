import Foundation
import Testing

@testable import KoreCore
@testable import KoreUI
@testable import src

@MainActor
@Suite("Notebook editor: cells, runs and saving", .serialized)
struct NotebookEditorTests {
    static func notebook(_ sources: [(NotebookCell.Kind, String)]) -> Notebook {
        var nb = Notebook(cells: sources.map { NotebookCell.new($0.0, source: $0.1) })
        nb.kernel = KernelSpecInfo(name: "python3", displayName: "Python 3 (ipykernel)", language: "python")
        return nb
    }

    static let folder = URL(fileURLWithPath: "/tmp/kore-nb-tests")

    static func trust(_ trusted: Bool) -> FolderTrust {
        let record = FolderTrust(file: FileManager.default.temporaryDirectory.appendingPathComponent("kore-nb-trust-\(UUID().uuidString).json"))
        if trusted { record.set(folder, .trusted) }
        return record
    }

    static func editor(_ sources: [(NotebookCell.Kind, String)], trusted: Bool = true, now: @escaping @MainActor () -> Date = Date.init) -> NotebookEditor {
        NotebookEditor(notebook: notebook(sources), url: folder.appendingPathComponent("forecast.ipynb"), trust: trust(trusted), clock: now)
    }

    static func noAutoSave() -> FileAutoSave {
        let setting = FileAutoSave(defaults: nil)
        setting.isEnabled = false
        return setting
    }

    static func settle(_ done: () -> Bool) async {
        for _ in 0..<2000 where !done() { await Task.yield() }
    }

    func withEngine(_ engine: FakeNotebookEngine, _ body: () async throws -> Void) async rethrows {
        let was = NotebookKernels.engine
        NotebookKernels.engine = { engine }
        defer { NotebookKernels.engine = was }
        try await body()
    }

    @Test func clicksAndArrowsSelectAndShiftAddsTheCellsBetween() {
        let e = Self.editor([(.markdown, "# Title"), (.code, "a = 1"), (.code, "b = 2"), (.code, "c = 3")])
        let ids = e.cells.map(\.id)
        #expect(e.cursor == ids[0] && e.mode == .command)
        e.select(ids[1])
        e.select(ids[3], extend: true)
        #expect(e.selection == Set(ids[1...3]) && e.cursor == ids[3])
        #expect(e.selectedIDs == Array(ids[1...3]))
        e.select(ids[2])
        e.moveSelection(-1)
        #expect(e.cursor == ids[1] && e.selection == [ids[1]])
        e.moveSelection(1, extend: true)
        #expect(e.selection == [ids[1], ids[2]])
        e.moveSelection(-5)
        #expect(e.cursor == ids[0])
        e.enterEdit()
        #expect(e.editing == ids[0] && e.mode == .edit)
        e.leaveEdit()
        #expect(e.editing == nil && e.cursor == ids[0])
    }

    @Test func ddDeletesAndZBringsItBackButTwoSlowDsDont() {
        var now = Date(timeIntervalSince1970: 1000)
        let e = Self.editor([(.code, "a"), (.code, "b"), (.code, "c")]) { now }
        let ids = e.cells.map(\.id)
        e.select(ids[1])
        e.pressD()
        now += 2
        e.pressD()
        #expect(e.cells.count == 3, "D, a pause, D: nothing")
        e.pressD()
        now += 0.3
        e.pressD()
        #expect(e.cells.map(\.id) == [ids[0], ids[2]])
        #expect(e.cursor == ids[2], "the next cell takes the selection")
        e.undoDelete()
        #expect(e.cells.map(\.id) == ids)
        #expect(e.cursor == ids[1])
        e.deleteSelected(e.cells.map(\.id))
        #expect(e.cells.count == 1 && e.cells[0].source.isEmpty)
    }

    @Test func aboveBelowKindsAndMoves() {
        let e = Self.editor([(.code, "a"), (.code, "b")])
        let ids = e.cells.map(\.id)
        e.select(ids[1])
        e.insertAbove()
        #expect(e.cells.count == 3 && e.cells[1].source.isEmpty && e.cursor == e.cells[1].id)
        e.insertBelow()
        #expect(e.cells.count == 4 && e.cursor == e.cells[2].id)
        e.select(ids[0])
        e.setKind(.markdown)
        #expect(e.cells[0].kind == .markdown)
        e.setKind(.code)
        #expect(e.cells[0].kind == .code)
        e.move(1)
        #expect(e.cells[1].id == ids[0])
        e.move(-1)
        #expect(e.cells[0].id == ids[0])
        e.select(ids[0])
        e.select(e.cells[1].id, extend: true)
        let pair = e.selectedIDs
        e.move(2)
        #expect(Array(e.cells.map(\.id).suffix(2)) == pair)
    }

    @Test func splitAtTheCaretAndCopyPasteMakeNewCells() {
        let e = Self.editor([(.code, "a = 1\nb = 2")])
        let id = e.cells[0].id
        e.enterEdit(id)
        e.caret = 6
        e.split(id)
        #expect(e.cells.map(\.source) == ["a = 1", "b = 2"])
        #expect(e.editing == e.cells[1].id, "the second half keeps the editor")
        e.leaveEdit()
        e.select(e.cells[0].id)
        e.copyCells()
        e.pasteBelow()
        #expect(e.cells.map(\.source) == ["a = 1", "a = 1", "b = 2"])
        #expect(Set(e.cells.map(\.id)).count == 3, "pasted cells get new ids")
        e.copyCells(cut: true)
        #expect(e.cells.count == 2)
    }

    @Test func foldsAreSavedInTheCellsMetadata() {
        let e = Self.editor([(.code, "x")])
        e.toggleInput()
        e.toggleOutputs()
        #expect(e.cells[0].sourceHidden && e.cells[0].outputsHidden)
        let saved = String(decoding: e.notebookData, as: UTF8.self)
        #expect(saved.contains("\"source_hidden\": true") && saved.contains("\"outputs_hidden\": true"))
        e.toggleInput()
        #expect(!e.cells[0].sourceHidden)
    }

    @Test func runStartsTheKernelThenShowsOutputsCountsAndTime() async {
        let engine = FakeNotebookEngine { kernel in
            kernel.script["print('hi')"] = [.output(.stream(name: "stdout", text: "hi\n"))]
        }
        await withEngine(engine) {
            let e = Self.editor([(.code, "print('hi')"), (.code, "x = 2")])
            let ids = e.cells.map(\.id)
            #expect(e.kernelLabel.name == "python3")
            e.select(ids[0])
            e.runAndAdvance()
            #expect(e.cursor == ids[1], "⇧↩ selects the next cell")
            await Self.settle { if case .finished? = e.runner.runs[ids[0]] { true } else { false } }
            guard case .finished(.ok, _)? = e.runner.runs[ids[0]] else { Issue.record("not finished: \(String(describing: e.runner.runs[ids[0]]))"); return }
            #expect(e.cells[0].executionCount == 1)
            #expect(e.cells[0].outputs == [.stream(name: "stdout", text: "hi\n")])
            #expect(e.runner.kernelState == .idle)
            #expect(e.notebookDirty)
            e.runAndAdvance()
            #expect(e.cells.count == 3 && e.editing == e.cells[2].id)
        }
    }

    @Test func interruptEndsTheRunningCellAndDropsTheQueue() async {
        let engine = FakeNotebookEngine { kernel in
            kernel.script["input()"] = [.inputRequest(prompt: "Weeks: ", password: false)]
        }
        await withEngine(engine) {
            let e = Self.editor([(.code, "input()"), (.code, "a"), (.code, "b")])
            let ids = e.cells.map(\.id)
            e.runAll()
            await Self.settle { if case .input? = e.runner.runs[ids[0]] { true } else { false } }
            #expect(e.runner.runs[ids[1]] == .queued)
            e.interrupt()
            await Self.settle { if case .finished? = e.runner.runs[ids[0]] { true } else { false } }
            guard case .finished(.error, _)? = e.runner.runs[ids[0]] else { Issue.record("\(String(describing: e.runner.runs[ids[0]]))"); return }
            #expect(e.runner.runs[ids[1]] == nil && e.runner.runs[ids[2]] == nil, "queued cells drop back to unrun")
            #expect(e.cells[0].outputs.contains { if case .error(let name, _, _) = $0 { name == "KeyboardInterrupt" } else { false } })
        }
    }

    @Test func inputSendsTheAnswerAndItStaysAsText() async {
        let engine = FakeNotebookEngine { kernel in
            kernel.script["h = input('Weeks: ')"] = [.inputRequest(prompt: "Weeks: ", password: false), .output(.stream(name: "stdout", text: "ok\n"))]
        }
        await withEngine(engine) {
            let e = Self.editor([(.code, "h = input('Weeks: ')")])
            let id = e.cells[0].id
            e.run([id])
            await Self.settle { if case .input? = e.runner.runs[id] { true } else { false } }
            e.sendInput("13")
            await Self.settle { if case .finished? = e.runner.runs[id] { true } else { false } }
            #expect(engine.open.first?.inputsReceived == ["13"])
            #expect(NotebookFind.outputTexts(e.cells[0]).joined().contains("Weeks: 13"))
        }
    }

    @Test func aDeadKernelSaysSoAndRestartBringsItBack() async {
        let engine = FakeNotebookEngine()
        await withEngine(engine) {
            let e = Self.editor([(.code, "a")])
            e.run([e.cells[0].id])
            await Self.settle { e.runner.kernelState == .idle && !e.runner.isRunning }
            engine.open.first?.die()
            #expect(e.runner.notice == "The kernel died, so its variables are gone.")
            #expect(e.kernelLabel.detail == "disconnected")
            await e.restartAfterDeath()
            #expect(e.runner.notice == nil && e.runner.kernelState == .idle)
        }
    }

    @Test func withoutJupyterThePickerOffersTheInstall() async {
        let engine = FakeNotebookEngine(available: .missing(python: "~/.venvs/kore/bin/python", pythonVersion: "3.12", installCommand: "pip install jupyter_server==2.17 ipykernel==7.1"))
        await withEngine(engine) {
            let e = Self.editor([(.code, "a")])
            await e.loadKernels()
            #expect(e.kernelLabel.name == "Select a kernel")
            e.run([e.cells[0].id])
            await Self.settle { e.pickerOpen }
            #expect(e.pickerOpen, "a run without Jupyter opens the picker")
            #expect(e.runner.notice == "Jupyter isn't installed.")
        }
    }

    @Test func thePickerStartsTheChosenKernel() async {
        let engine = FakeNotebookEngine(specs: [
            KernelSpecInfo(name: "python3", displayName: "Python 3 (ipykernel)", language: "python", interpreter: "/Users/me/.venvs/kore/bin/python"),
            KernelSpecInfo(name: "sglang-mlx", displayName: "Python 3.11", language: "python"),
        ])
        await withEngine(engine) {
            let e = Self.editor([(.code, "a")])
            await e.loadKernels()
            #expect(e.specs.map(\.name) == ["python3", "sglang-mlx"])
            e.choose(e.specs[1])
            await Self.settle { e.runner.kernel != nil }
            #expect(e.runner.kernel?.spec.name == "sglang-mlx")
            #expect(e.runner.notebook.kernel?.name == "sglang-mlx", "the notebook names its new kernel")
        }
    }

    @Test func aRunningKernelIsJoinedNotStartedAndClosingLeavesItRunning() async throws {
        let engine = FakeNotebookEngine()
        try await withEngine(engine) {
            let other = try await engine.open(notebook: URL(fileURLWithPath: "/tmp/other.ipynb"), spec: "python3")
            let e = Self.editor([(.code, "a")])
            await e.loadKernels()
            #expect(e.running.map(\.id) == [other.id])
            e.join(e.running[0])
            await Self.settle { e.runner.kernel != nil }
            #expect(e.runner.kernel === other, "the same kernel, not a new one")
            #expect(engine.open.count == 1)
            e.shutdown()
            await Self.settle { false }
            #expect(engine.shutDown.isEmpty, "a joined kernel keeps running")
        }
    }

    @Test func anExistingServersKernelsAndAWrongToken() async {
        let engine = FakeNotebookEngine()
        let remote = FakeNotebookEngine(specs: [KernelSpecInfo(name: "gpu-py", displayName: "Python 3.11", language: "python")])
        remote.server = URL(string: "http://box:8888")
        engine.servers["box:8888"] = ("t0k", remote)
        await withEngine(engine) {
            let e = Self.editor([(.code, "a")])
            await e.connect("box:8888", token: "nope", remember: false)
            #expect(e.connectError == "The Jupyter server refused the token.")
            await e.connect("box:8888", token: "t0k", remember: false)
            #expect(e.connectError == nil && e.serverLabel == "box:8888")
            #expect(e.specs.map(\.name) == ["gpu-py"])
            e.choose(e.specs[0])
            await Self.settle { e.runner.kernel != nil }
            #expect(e.kernelLabel.detail == "on box:8888")
            #expect(remote.open.count == 1 && engine.open.isEmpty, "the kernel runs on the server")
        }
    }

    @Test func theOutlineListsHeadingsButNotFencedOnes() {
        let e = Self.editor([(.markdown, "# Sales forecast\nintro\n## Load"), (.code, "# not a heading"), (.markdown, "```\n# fenced\n```\n### Rolling mean")])
        #expect(e.headings.map { "\($0.level) \($0.title)" } == ["1 Sales forecast", "2 Load", "3 Rolling mean"])
    }

    @Test func findCountsAcrossCodeMarkdownAndOutputs() {
        let e = Self.editor([(.markdown, "weekly totals"), (.code, "weekly = sales.weekly()"), (.code, "print(1)")])
        e.runner.update(e.cells[2].id) { $0.outputs = [.stream(name: "stdout", text: "Weekly\n")] }
        let find = e.find
        find.open()
        find.query = "weekly"
        #expect(find.matches.count == 4)
        #expect(find.count == "1 of 4")
        find.next()
        #expect(find.count == "2 of 4")
        find.caseSensitive = true
        #expect(find.matches.count == 3)
        find.scopes = [.code]
        #expect(find.matches.count == 2)
        find.wholeWord = true
        find.query = "sales"
        #expect(find.matches.count == 1)
        find.regex = true
        find.query = "("
        #expect(find.invalid && find.count == "No results")
        find.close()
        #expect(find.matches.isEmpty)
    }

    @Test func editsDotTheTabAndSaveWritesTheNotebook() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("kore-nb-save-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("forecast.ipynb")
        let original = Self.notebook([(.code, "a = 1")]).data()
        try original.write(to: url)
        let document = FileDocument(url: url, autoSave: Self.noAutoSave())
        let e = NotebookEditor(notebook: try Notebook(data: original), url: url)
        e.document = document
        document.attachNotebook(e, read: original)
        #expect(!document.isDirty)
        e.setSource(e.cells[0].id, "a = 2")
        #expect(document.isDirty, "an edit dots the tab")
        #expect(document.save())
        #expect(!document.isDirty && !e.notebookDirty)
        let saved = try Notebook(data: Data(contentsOf: url))
        #expect(saved.cells[0].source == "a = 2")
        document.diskChanged()
        #expect(document.notice == nil && !document.isDirty)
    }

    static func savedNotebook(_ name: String, _ source: String) throws -> (URL, FileDocument, NotebookEditor) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("kore-nb-\(name)-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("n.ipynb")
        let original = Self.notebook([(.code, source)]).data()
        try original.write(to: url)
        let document = FileDocument(url: url, autoSave: Self.noAutoSave())
        let e = NotebookEditor(notebook: try Notebook(data: original), url: url)
        e.document = document
        document.attachNotebook(e, read: original)
        return (url, document, e)
    }

    @Test func reloadDropsTheUnsavedEditsAndReadsTheDisk() throws {
        let (url, document, e) = try Self.savedNotebook("reload", "a = 1")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let state = NotebookState()
        state.editor = e
        state.token = document.revision
        e.setSource(e.cells[0].id, "a = mine")
        #expect(state.kept(token: document.revision + 1, discards: document.notebookDiscards) === e, "a redraw keeps unsaved edits")
        let theirs = Self.notebook([(.code, "a = theirs")]).data()
        try theirs.write(to: url)
        document.diskChanged()
        #expect(document.notice == .changed)
        document.reloadInPlace()
        #expect(!document.isDirty && document.notice == nil)
        #expect(state.kept(token: document.revision, discards: document.notebookDiscards) == nil, "Reload reads the disk again")
        e.reload(try Notebook(data: theirs))
        document.attachNotebook(e, read: theirs)
        document.notebookEdited()
        #expect(e.cells[0].source == "a = theirs" && !document.isDirty && !e.notebookDirty)
        #expect(document.save())
        #expect(try Notebook(data: Data(contentsOf: url)).cells[0].source == "a = theirs")
    }

    @Test func aManualSaveNeverOverwritesAChangedNotebook() throws {
        let (url, document, e) = try Self.savedNotebook("manual", "a = 1")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let second = Date(timeIntervalSinceReferenceDate: floor(Date().timeIntervalSinceReferenceDate) - 60)
        try FileManager.default.setAttributes([.modificationDate: second], ofItemAtPath: url.path)
        document.attachNotebook(e, read: try Data(contentsOf: url))
        e.setSource(e.cells[0].id, "a = 2")
        let stamp = try #require(TextFile.Stamp.of(url))
        let theirs = Self.notebook([(.code, "a = 3")]).data()
        try theirs.write(to: url)
        try FileManager.default.setAttributes([.modificationDate: second], ofItemAtPath: url.path)
        #expect(TextFile.Stamp.of(url) == stamp, "same size and time: only the bytes differ")
        #expect(!document.save())
        #expect(document.notice == .changed && document.isDirty)
        #expect(try Data(contentsOf: url) == theirs)
        try Self.notebook([(.code, "a = 30")]).data().write(to: url)
        #expect(!document.save(), "a changed stamp is refused too")
        document.keepMine()
        #expect(document.save())
        #expect(try Notebook(data: Data(contentsOf: url)).cells[0].source == "a = 2")
    }

    @Test func sourceAndPreviewHandTheUnsavedStateOver() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("kore-nb-switch-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("n.ipynb")
        let original = Self.notebook([(.code, "a = 1")]).data()
        try original.write(to: url)
        let document = FileDocument(url: url, autoSave: Self.noAutoSave())
        let e = NotebookEditor(notebook: try Notebook(data: original), url: url)
        e.document = document
        document.attachNotebook(e, read: original)
        e.setSource(e.cells[0].id, "a = 5")
        document.showsRaw = true
        let end = ContinuousClock.now + .seconds(5)
        while !document.storage.string.contains("a = 5"), ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(5)) }
        #expect(document.storage.string.contains("a = 5"), "Source shows the unsaved notebook")
        #expect(document.isDirty)
        let edited = document.storage.string.replacingOccurrences(of: "a = 5", with: "a = 9")
        document.storage.replaceCharacters(in: NSRange(location: 0, length: document.storage.length), with: edited)
        document.edited()
        document.showsRaw = false
        #expect(!document.showsRaw && e.cells[0].source == "a = 9" && e.notebookDirty)
        document.showsRaw = true
        document.storage.replaceCharacters(in: NSRange(location: 0, length: document.storage.length), with: "{ not json")
        document.edited()
        document.showsRaw = false
        #expect(document.showsRaw && document.rendering.failure != nil)
    }

    @Test func htmlScriptsWaitForTheOwnerAndARerunAsksAgain() {
        #expect(NotebookHTML.scripted("<p>a</p><SCRIPT>x()</SCRIPT>"))
        #expect(NotebookHTML.scripted("<img src=x onerror=\"go()\">"))
        #expect(NotebookHTML.scripted("<svg><a\nonclick='go()'>a</a></svg>"))
        #expect(NotebookHTML.scripted("<a href=\"javascript:go()\">a</a>"))
        #expect(!NotebookHTML.scripted("<h3>Report</h3><p>MAPE <i>4.2%</i>, online = yes</p>"))
        let e = Self.editor([(.code, "display(HTML(chart))"), (.code, "display(HTML(other))")])
        let (a, b) = (e.cells[0].id, e.cells[1].id)
        #expect(!e.scriptsAllowed("\(a)#0"))
        e.runScripts("\(a)#0")
        e.runScripts("\(b)#0")
        #expect(e.scriptsAllowed("\(a)#0") && !e.scriptsAllowed("\(a)#1"))
        e.clearOutput([a])
        #expect(!e.scriptsAllowed("\(a)#0") && e.scriptsAllowed("\(b)#0"))
        e.clearAllOutputs()
        #expect(!e.scriptsAllowed("\(b)#0"))
    }

    @Test func aRestrictedFolderRunsNothingUntilTrusted() async {
        await withEngine(FakeNotebookEngine { _ in }) { await restrictedThenTrusted() }
    }

    private func restrictedThenTrusted() async {
        let e = Self.editor([(.code, "1 + 1"), (.code, "display(HTML(chart))")], trusted: false)
        let (a, b) = (e.cells[0].id, e.cells[1].id)
        #expect(e.restricted && !e.restrictedAsked)
        e.runScripts("\(b)#0")
        #expect(e.restrictedAsked && !e.scriptsAllowed("\(b)#0"))
        e.run([a])
        #expect(!e.runner.isRunning && e.runner.kernel == nil, "no kernel, no server")
        await e.loadKernels()
        #expect(e.availability == nil && e.specs.isEmpty, "the engine wasn't asked")
        e.askTrust = { e.trust.set(Self.folder, .trusted) }
        e.trustToRun()
        await Self.settle { !e.restrictedAsked }
        #expect(!e.restricted && e.runner.isRunning, "trusted: the run asked for goes on")
        #expect(!e.scriptsAllowed("\(b)#0"), "its scripts still wait for Run scripts")
        e.runScripts("\(b)#0")
        #expect(e.scriptsAllowed("\(b)#0"))
    }
}
