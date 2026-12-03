import Darwin
import Foundation
import Testing

@testable import src

/// The notebook engine (z-docs/design/notebook.html): nbformat round trips byte for byte against
/// files Jupyter's own nbformat wrote, the kernel protocol on frames recorded from a real python3
/// kernel (Tests/Fixtures/notebooks/kernel-frames.jsonl), the runner on the fake kernel, the
/// server's lifetime on a virtual clock, and the crash sweep on real throwaway process groups.
@Suite("Notebook engine")
@MainActor
struct NotebookEngineTests {
    static let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/notebooks")

    func fixture(_ name: String) throws -> Data { try Data(contentsOf: Self.fixtures.appendingPathComponent(name)) }

    // MARK: nbformat

    @Test(arguments: ["worked.ipynb", "v44.ipynb", "worked-edited.ipynb"])
    func aNotebookJupyterWroteComesBackByteForByte(name: String) throws {
        let data = try fixture(name)
        let nb = try Notebook(data: data)
        #expect(nb.data() == data)
    }

    @Test func editsAreWrittenAsJupyterWritesThem() throws {
        var nb = try Notebook(data: fixture("worked.ipynb"))
        nb.cells[1].source = "x = 2\nprint(x)"
        nb.cells[1].outputs = [.stream(name: "stdout", text: "2\n")]
        nb.cells[1].executionCount = 7
        nb.cells[6].source = "y = 'done'"
        nb.cells[6].executionCount = 8
        nb.cells[6].outputs = [.result(count: 8, MimeBundle(["text/plain": .string("'done'\nsecond line")]), metadata: [:])]
        let expected = try fixture("worked-edited.ipynb")
        #expect(String(decoding: nb.data(), as: UTF8.self) == String(decoding: expected, as: UTF8.self))
    }

    @Test func theModelReadsWhatTheFileSays() throws {
        let nb = try Notebook(data: fixture("worked.ipynb"))
        #expect(nb.kernel?.name == "python3")
        #expect(nb.cells.map(\.kind) == [.markdown, .code, .code, .code, .code, .code, .code, .raw, .markdown, .code])
        #expect(nb.cells[0].source.contains("数据, emoji 🎉"))
        #expect(nb.cells[2].outputs == [.result(count: 2, MimeBundle(["text/plain": .array([.string("3.0000000000000004e-05")])]), metadata: [:])])
        #expect(nb.cells[3].sourceHidden && !nb.cells[3].outputsHidden)
        guard case .display(let png, _, nil) = nb.cells[3].outputs.first else { Issue.record("no display"); return }
        #expect(png.richest == "image/png")
        guard case .error(let name, _, let tb) = nb.cells[4].outputs.first else { Issue.record("no error"); return }
        #expect(name == "ZeroDivisionError" && tb.first?.hasPrefix("\u{1B}[31m") == true)
        #expect(nb.cells[6].executionCount == nil && nb.cells[6].source.isEmpty)
        #expect(nb.cells[7].source == "raw text\r\nwith CRLF\r\n")
    }

    @Test func foldsAndKindChangesSaveWhereJupyterLooks() throws {
        var nb = try Notebook(data: fixture("worked.ipynb"))
        nb.cells[1].outputsHidden = true
        nb.cells[3].sourceHidden = false
        nb.cells[2].kind = .markdown
        let back = try Notebook(data: nb.data())
        #expect(back.cells[1].outputsHidden && back.cells[1].metadata["jupyter"]?["outputs_hidden"]?.bool == true)
        #expect(back.cells[3].metadata["jupyter"] == nil && back.cells[3].metadata["tags"] != nil)
        #expect(back.cells[2].kind == .markdown && back.cells[2].outputs.isEmpty && back.cells[2].executionCount == nil)
    }

    @Test func oldNotebooksKeepHavingNoCellIDs() throws {
        var nb = try Notebook(data: fixture("v44.ipynb"))
        #expect(Set(nb.cells.map(\.id)).count == 2)
        nb.cells.append(.new(.code, source: "1"))
        #expect(!String(decoding: nb.data(), as: UTF8.self).contains("\"id\""))
        let fresh = Notebook.new(kernel: KernelSpecInfo(name: "python3", displayName: "Python 3", language: "python"))
        #expect(String(decoding: fresh.data(), as: UTF8.self).contains("\"id\": \"\(fresh.cells[0].id)\""))
    }

    @Test func notNotebooksSayWhy() {
        #expect(throws: Notebook.ReadError.self) { try Notebook(data: Data("{\"nbformat\": 3, \"cells\": []}".utf8)) }
        #expect(throws: Notebook.ReadError.self) { try Notebook(data: Data("[1, 2".utf8)) }
        #expect(throws: Notebook.ReadError.self) { try Notebook(data: Data("{}".utf8)) }
    }

    @Test func jsonIsWrittenAsPythonsEncoderWritesIt() throws {
        let json = try NotebookJSON.parse(Data(#"{"b": [1e-05, -0.0, 12345678901234567890], "a": "\u001b[31m\t\"q\" \\ é 🎉 🎉", "é": {}, "Z": []}"#.utf8))
        #expect(json.pythonJSON() == """
            {
             "Z": [],
             "a": "\\u001b[31m\\t\\"q\\" \\\\ é 🎉 🎉",
             "b": [
              1e-05,
              -0.0,
              12345678901234567890
             ],
             "é": {}
            }
            """)
        #expect(NotebookJSON.splitLines("a\nb\r\nc\rd") == ["a\n", "b\r\n", "c\r", "d"])
        #expect(NotebookJSON.splitLines("") == [])
    }

    // MARK: The kernel protocol, on recorded frames

    struct Recorded {
        var request = ""
        var frames: [KernelProtocol.Frame] = []
    }

    func recorded() throws -> [String: Recorded] {
        var out: [String: Recorded] = [:]
        for line in String(decoding: try fixture("kernel-frames.jsonl"), as: UTF8.self).split(separator: "\n") {
            let o = try #require(try NotebookJSON.parse(Data(line.utf8)).object)
            let label = try #require(o["label"]?.string)
            if let r = o["request"]?.string { out[label, default: Recorded()].request = r }
            if let raw = o["frame"]?.string { out[label, default: Recorded()].frames.append(try #require(KernelProtocol.Frame(Data(raw.utf8)))) }
        }
        return out
    }

    func events(_ r: Recorded) -> [KernelEvent] { r.frames.flatMap { KernelProtocol.events($0, for: r.request) } }

    /// The recorded frames through a runner's one cell, as JupyterKernel delivers them.
    func applied(_ r: Recorded) -> [NotebookOutput] {
        let runner = NotebookRunner(notebook: Notebook(cells: [.new(.code, source: "x")]))
        let id = runner.cells[0].id
        for e in events(r) { runner.apply(e, to: id) }
        return runner.cells[0].outputs
    }

    @Test func aCellsOutputsCountAndEndComeFromItsFrames() throws {
        let r = try #require(try recorded()["basic"])
        let e = events(r)
        #expect(e.first == .started(executionCount: 1))
        #expect(e.contains(.output(.stream(name: "stdout", text: "hello\n"))))
        #expect(e.contains { if case .output(.result(1, let d, _)) = $0 { d.text("text/plain") == "42" } else { false } })
        #expect(r.frames.compactMap { KernelProtocol.reply($0, for: r.request) }.first?.0 == .ok)
        #expect(r.frames.last.map { KernelProtocol.isIdle($0, after: r.request) } == true)
        #expect(r.frames.compactMap(KernelProtocol.state) == [.busy, .idle])
    }

    @Test func aDisplayHandleIsUpdatedInPlace() throws {
        let outs = applied(try #require(try recorded()["display"]))
        #expect(outs.count == 1)
        guard case .display(let d, _, let id?) = outs.first else { Issue.record("no display"); return }
        #expect(d.text("text/html") == "<b>step 2</b>" && !id.isEmpty)
    }

    @Test func anErrorKeepsItsColours() throws {
        let r = try #require(try recorded()["error"])
        guard case .error(let name, let value, let tb) = applied(r).first else { Issue.record("no error"); return }
        #expect(name == "ZeroDivisionError" && value == "division by zero")
        #expect(tb.contains { $0.contains("\u{1B}[") })
        #expect(r.frames.compactMap { KernelProtocol.reply($0, for: r.request) }.first?.0 == .error)
    }

    @Test func tqdmAutoDrawsAsAProgressBar() throws {
        let r = try #require(try recorded()["tqdm"])
        let store = WidgetStore()
        for f in r.frames { if let c = KernelProtocol.widgetChange(f) { KernelProtocol.apply(c, to: store) } }
        guard case .display(let d, _, _) = applied(r).first, let model = d.items["application/vnd.jupyter.widget-view+json"]?["model_id"]?.string else {
            Issue.record("no widget view"); return
        }
        guard case .box(true, let parts) = store.view(model), parts.count == 3 else { Issue.record("not an HBox: \(store.view(model))"); return }
        guard case .html(let label) = parts[0], case .progress(let value, _, let max, _, _) = parts[1], case .html(let counts) = parts[2] else {
            Issue.record("parts: \(parts)"); return
        }
        #expect(label.contains("Backtest") && value == 20 && max == 20 && counts.contains("20/20"))
        #expect(store.view("nope") == .unsupported(name: "widget"))
    }

    @Test func tqdmPlainRewritesItsLine() throws {
        guard case .stream("stderr", let text) = applied(try #require(try recorded()["tqdm-plain"])).first else { Issue.record("no stream"); return }
        #expect(!text.contains("\r") && text.contains("5/5") && text.components(separatedBy: "\n").filter { !$0.isEmpty }.count == 1)
    }

    @Test func inputAndClearOutputArriveAsJupyterSendsThem() throws {
        let all = try recorded()
        #expect(events(try #require(all["input"])).contains(.inputRequest(prompt: "Weeks to forecast: ", password: false)))
        #expect(applied(try #require(all["clear"])) == [.stream(name: "stdout", text: "two\n")])
    }

    @Test func anInterruptEndsTheCellWithKeyboardInterrupt() throws {
        let r = try #require(try recorded()["interrupt"])
        guard case .error(let name, _, _) = applied(r).first else { Issue.record("no error"); return }
        #expect(name == "KeyboardInterrupt")
    }

    @Test func requestsAreFramesTheServerTakes() throws {
        let (id, data) = KernelProtocol.execute("print(1)", session: "s")
        let f = try #require(try NotebookJSON.parse(data).object)
        #expect(f["channel"]?.string == "shell" && f["header"]?["msg_id"]?.string == id && f["header"]?["version"]?.string == "5.3")
        #expect(f["content"]?["allow_stdin"]?.bool == true && f["content"]?["stop_on_error"]?.bool == true)
        let (_, reply) = KernelProtocol.request("input_reply", content: ["value": .string("13")], channel: "stdin", session: "s", parentID: "p")
        #expect(try NotebookJSON.parse(reply)["parent_header"]?["msg_id"]?.string == "p")
    }

    @Test func variablesAndTablesComeBackFromUserExpressions() throws {
        let rows = #"'[["weekly", "DataFrame", "(52, 1)", "revenue date \\u00e9"], ["lr", "float", null, "0.003"]]'"#
        let frame = try #require(KernelProtocol.Frame(Data(NotebookJSON.object([
            "channel": .string("shell"), "header": .object(["msg_type": .string("execute_reply"), "msg_id": .string("r")]),
            "parent_header": .object(["msg_id": .string("q")]),
            "content": .object(["status": .string("ok"), "user_expressions": .object(["rows": .object([
                "status": .string("ok"), "data": .object(["text/plain": .string(rows)]),
            ])])]),
        ]).pythonJSON().utf8)))
        #expect(KernelProtocol.variables(frame) == [
            KernelVariable(name: "weekly", type: "DataFrame", size: "(52, 1)", value: "revenue date é", isDataFrame: true),
            KernelVariable(name: "lr", type: "float", size: nil, value: "0.003"),
        ])
        #expect(KernelProtocol.csvExpression("we\"ird") == #"__kore_csv("we\"ird")"#)
    }

    @Test func carriageReturnsAndBackspacesActAsInATerminal() {
        #expect(NotebookRunner.applyControl("10%\r50%\r100%\n") == "100%\n")
        #expect(NotebookRunner.applyControl("abc\u{8}\u{8}X\n") == "aXc\n")
        #expect(NotebookRunner.applyControl("long line\rshort\n") == "shortline\n")
        #expect(NotebookRunner.applyControl("plain\n") == "plain\n")
    }

    // MARK: The runner, on the fake kernel

    func settle(_ runner: NotebookRunner, until done: () -> Bool = { false }) async {
        for _ in 0..<2000 {
            if done() || !runner.isRunning { return }
            try? await Task.sleep(for: .milliseconds(1))
        }
    }

    func runner(_ sources: [String], kernel: FakeKernel) -> NotebookRunner {
        let r = NotebookRunner(notebook: Notebook(cells: sources.map { $0.hasPrefix("#") ? .new(.markdown, source: $0) : .new(.code, source: $0) }))
        r.attach(kernel)
        return r
    }

    @Test func runAllRunsCodeCellsInOrderAndCountsThem() async {
        let k = FakeKernel(fallback: { [.output(.stream(name: "stdout", text: "ran \($0)\n"))] })
        let r = runner(["a", "# note", "b"], kernel: k)
        r.runAll()
        await settle(r)
        #expect(k.executed == ["a", "b"])
        #expect(r.cells.map(\.executionCount) == [1, nil, 2])
        #expect(r.cells[2].outputs == [.stream(name: "stdout", text: "ran b\n")])
        guard case .finished(.ok, _)? = r.runs[r.cells[0].id] else { Issue.record("\(r.runs)"); return }
        #expect(r.runs[r.cells[1].id] == nil && r.isDirty)
    }

    @Test func aFailedCellStopsTheRest() async {
        let k = FakeKernel(script: ["b": [.output(.error(name: "KeyError", value: "x", traceback: [])), .finished(.error, executionCount: nil)]])
        let r = runner(["a", "b", "c"], kernel: k)
        r.runAll()
        await settle(r)
        #expect(k.executed == ["a", "b"] && r.runs[r.cells[2].id] == nil)
        guard case .finished(.error, _)? = r.runs[r.cells[1].id] else { Issue.record("\(r.runs)"); return }
    }

    @Test func interruptEndsTheRunningCellAndDropsTheQueue() async {
        let k = FakeKernel(pace: .milliseconds(30), fallback: { _ in (0..<20).map { .output(.stream(name: "stdout", text: "\($0)\n")) } })
        let r = runner(["slow", "next"], kernel: k)
        r.runAll()
        await settle(r) { r.cells[0].outputs.count > 0 }
        r.interrupt()
        await settle(r)
        #expect(k.executed == ["slow"] && r.runs[r.cells[1].id] == nil)
        #expect(r.cells[0].outputs.last == .error(name: "KeyboardInterrupt", value: "", traceback: ["\u{1B}[31mKeyboardInterrupt\u{1B}[39m: "]))
    }

    @Test func inputWaitsForTheAnswerAndKeepsIt() async {
        let k = FakeKernel(script: ["ask": [.inputRequest(prompt: "Weeks: ", password: false), .output(.stream(name: "stdout", text: "got 13\n"))]])
        let r = runner(["ask"], kernel: k)
        r.runAll()
        await settle(r) { if case .input? = r.runs[r.cells[0].id] { true } else { false } }
        guard case .input("Weeks: ", false, _)? = r.runs[r.cells[0].id] else { Issue.record("\(r.runs)"); return }
        r.sendInput("13")
        await settle(r)
        #expect(k.inputsReceived == ["13"] && r.cells[0].outputs == [.stream(name: "stdout", text: "Weeks: 13\ngot 13\n")])
    }

    @Test func aDeadKernelEndsTheCellAndSaysSo() async {
        let k = FakeKernel(pace: .milliseconds(50), fallback: { _ in [.output(.stream(name: "stdout", text: "x\n")), .output(.stream(name: "stdout", text: "y\n"))] })
        let r = runner(["big", "after"], kernel: k)
        r.runAll()
        await settle(r) { !r.cells[0].outputs.isEmpty }
        k.die()
        await settle(r)
        #expect(r.notice == "The kernel died, so its variables are gone." && r.kernelState == .dead("The kernel died, so its variables are gone."))
        guard case .finished(.error, _)? = r.runs[r.cells[0].id] else { Issue.record("\(r.runs)"); return }
        #expect(r.runs[r.cells[1].id] == nil)
    }

    @Test func editingDeletingAndSavingMarkTheNotebook() throws {
        let original = try fixture("worked.ipynb")
        let r = NotebookRunner(notebook: try Notebook(data: original))
        #expect(!r.isDirty && r.data() == original)
        let id = r.insert(.code, at: 1, source: "new")
        let removed = r.delete([id, r.cells[0].id])
        #expect(r.cells.count == 9 && r.isDirty)
        r.restore(removed)
        #expect(r.cells[1].id == id && r.cells.count == 11)
        r.markSaved()
        #expect(!r.isDirty)
        r.move(id, by: 2)
        #expect(r.cells[3].id == id && r.isDirty)
        r.replace(try Notebook(data: fixture("worked.ipynb")), dirty: true)
        #expect(r.isDirty && r.cells.count == 10)
    }

    // MARK: Lifetimes, on a virtual clock

    final class VirtualClock: @unchecked Sendable {
        private let lock = NSLock()
        private var sleepers: [CheckedContinuation<Void, Error>] = []
        var waiting: Int { lock.withLock { sleepers.count } }
        func sleep(_: Duration) async throws {
            try await withCheckedThrowingContinuation { c in lock.withLock { sleepers.append(c) } }
        }
        func advance() {
            let s = lock.withLock { defer { sleepers = [] }; return sleepers }
            s.forEach { $0.resume() }
        }
    }

    func turns() async { for _ in 0..<20 { await Task.yield() } }

    @Test func theServerStopsOnlyAfterTheLastNotebookAndItsGrace() async {
        let clock = VirtualClock()
        var stops = 0
        let life = ServerLifetime(grace: .seconds(60), sleep: { try await clock.sleep($0) }) { stops += 1 }
        life.opened(); life.opened()
        life.closed()
        await turns()
        #expect(!life.stopping && clock.waiting == 0)
        life.closed()
        await turns()
        #expect(life.stopping && clock.waiting == 1 && stops == 0)
        // Reopened within the grace: no stop.
        life.opened()
        clock.advance()
        await turns()
        #expect(stops == 0 && !life.stopping)
        life.closed()
        await turns()
        clock.advance()
        await turns()
        #expect(stops == 1 && !life.stopping && life.open == 0)
    }

    // MARK: The crash sweep, on real process groups

    /// A process-group leader (`perl` in a group of its own) with a `sleep` child in its group.
    func group() throws -> (leader: pid_t, child: pid_t) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        p.arguments = ["-e", "setpgrp(0,0); my $c = fork(); if ($c == 0) { exec 'sleep', '30' } print \"$c\\n\"; $| = 1; sleep 30"]
        let out = Pipe()
        p.standardOutput = out
        try p.run()
        let line = String(decoding: out.fileHandleForReading.availableData, as: UTF8.self)
        let child = try #require(pid_t(line.trimmingCharacters(in: .whitespacesAndNewlines)))
        return (p.processIdentifier, child)
    }

    func alive(_ pid: pid_t) -> Bool { JupyterServer.startTime(pid) != nil }

    func record(_ home: URL, kernels: [(pid_t, Double)]) throws {
        let list = kernels.map { "{\"pid\": \($0.0), \"started\": \($0.1)}" }.joined(separator: ", ")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try Data("{\"pid\": 0, \"started\": 0, \"kernels\": [\(list)]}".utf8).write(to: home.appendingPathComponent("server.json"))
    }

    @Test func theSweepEndsAKilledServersKernelChildrenAndNothingElse() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("kore-nb-sweep-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        // A kernel killed with its server: its child lives on in the kernel's group.
        let orphaned = try group()
        let kernelStart = try #require(JupyterServer.startTime(orphaned.leader))
        kill(orphaned.leader, SIGKILL)
        for _ in 0..<100 where alive(orphaned.leader) { usleep(10_000) }
        // A process whose pid the record names, but which started later (pid reused).
        let stranger = try group()
        defer { killpg(stranger.leader, SIGKILL) }
        try record(home, kernels: [(orphaned.leader, kernelStart), (stranger.leader, 1)])
        #expect(alive(orphaned.child))
        JupyterServer.sweep(home: home)
        for _ in 0..<100 where alive(orphaned.child) { usleep(10_000) }
        #expect(!alive(orphaned.child))
        #expect(alive(stranger.leader) && alive(stranger.child))
        #expect(!FileManager.default.fileExists(atPath: home.appendingPathComponent("server.json").path))
    }

    @Test func noRecordMeansTheLaunchSweepDoesNothing() {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("kore-nb-none-\(UUID().uuidString)")
        JupyterEngine.sweepAfterCrash(home: home)
        #expect(!FileManager.default.fileExists(atPath: home.path))
    }

    // MARK: Missing Jupyter

    @Test func theInstallCardNamesACommandThatWorksForThatPython() {
        #expect(JupyterLocator.installCommand(python: "/usr/bin/python3", externallyManaged: false) == "/usr/bin/python3 -m pip install --user jupyter_server ipykernel")
        #expect(JupyterLocator.installCommand(python: "/opt/homebrew/bin/python3", externallyManaged: true).hasPrefix("/opt/homebrew/bin/python3 -m venv ~/.venvs/kore && "))
        #expect(JupyterLocator.specName("/a/proj/.venv/bin/python") == JupyterLocator.specName("/a/proj/.venv/bin/python"))
        #expect(JupyterLocator.envLabel("/a/proj/.venv/bin/python") == "proj" && JupyterLocator.envLabel("/h/miniconda3/envs/ml/bin/python") == "ml")
    }

    // MARK: One live probe (KORE_LIVE_JUPYTER=1): the real python3 kernel, no model

    @Test(.enabled(if: ProcessInfo.processInfo.environment["KORE_LIVE_JUPYTER"] == "1"))
    func liveProbeAgainstTheRealPythonKernel() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("kore-nb-live-\(UUID().uuidString)")
        let folder = home.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        // The folder trusted (L15: a restricted one's kernel starts in Kore's scratch, below).
        let trust = FolderTrust.shared
        FolderTrust.shared = FolderTrust(file: home.appendingPathComponent("trust.json"), undecided: .trusted)
        defer { FolderTrust.shared = trust }
        let engine = JupyterEngine(home: home.appendingPathComponent("jupyter"), grace: .milliseconds(10))
        guard case .ready = await engine.availability() else { Issue.record("Jupyter isn't installed here"); return }
        #expect(try await engine.kernelSpecs().contains { $0.name == "python3" })
        let kernel = try await engine.open(notebook: folder.appendingPathComponent("probe.ipynb"), spec: "python3")
        let runner = NotebookRunner(notebook: Notebook(cells: [.new(.code, source: "import os; print(os.getcwd().endswith('work')); 6 * 7"),
                                                              .new(.code, source: "from tqdm.auto import tqdm\nfor _ in tqdm(range(3)): pass")]))
        runner.attach(kernel)
        runner.runAll()
        await settle(runner)
        #expect(runner.cells[0].outputs.first == .stream(name: "stdout", text: "True\n"))
        guard case .display(let d, _, _) = runner.cells[1].outputs.first,
              let model = d.items["application/vnd.jupyter.widget-view+json"]?["model_id"]?.string,
              case .box(true, let parts) = kernel.widgets.view(model) else { Issue.record("no tqdm bar: \(runner.cells[1].outputs)"); return }
        #expect(parts.count == 3)
        #expect(try await kernel.variables().contains { $0.name == "tqdm" } == false)
        let server = try #require(await engine.runningKernels().first)
        #expect(server.notebookPath == folder.path + "/probe.ipynb")
        // L5: no token in the server's arguments or left in its config; its root is links only.
        let jupyter = home.appendingPathComponent("jupyter")
        let record = try JSONSerialization.jsonObject(with: Data(contentsOf: jupyter.appendingPathComponent("server.json"))) as? [String: Any]
        let args = JupyterServer.arguments(try #require((record?["pid"] as? NSNumber)?.int32Value))
        #expect(args.contains { $0.contains("jupyter_server") } && !args.contains { $0.localizedCaseInsensitiveContains("token") }, "\(args)")
        #expect(!String(decoding: try Data(contentsOf: jupyter.appendingPathComponent("config/jupyter_server_config.json")), as: UTF8.self).contains("IdentityProvider"))
        let links = try FileManager.default.contentsOfDirectory(atPath: jupyter.appendingPathComponent("root").path)
        #expect(links.count == 1 && (try? FileManager.default.destinationOfSymbolicLink(atPath: jupyter.appendingPathComponent("root/\(links[0])").path)) == folder.path)
        // L15: a restricted folder's kernel starts in Kore's scratch folder, not the folder.
        let restricted = home.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: restricted, withIntermediateDirectories: true)
        try Data("raise SystemExit('shadowed')\n".utf8).write(to: restricted.appendingPathComponent("json.py"))
        FolderTrust.shared = FolderTrust(file: home.appendingPathComponent("trust2.json"), undecided: .restricted)
        let shut = try await engine.open(notebook: restricted.appendingPathComponent("r.ipynb"), spec: "python3")
        let r2 = NotebookRunner(notebook: Notebook(cells: [.new(.code, source: "import os, json; print(os.getcwd().endswith('jupyter/scratch'), json.dumps(1))")]))
        r2.attach(shut)
        r2.runAll()
        await settle(r2)
        #expect(r2.cells[0].outputs.first == .stream(name: "stdout", text: "True 1\n"), "\(r2.cells[0].outputs)")
        #expect(try await engine.runningKernels().contains { $0.notebookPath == restricted.path + "/r.ipynb" })
        await engine.close(shut)
        await engine.close(kernel)
        try await Task.sleep(for: .milliseconds(300))
        for _ in 0..<100 where engine.isServerRunning { try await Task.sleep(for: .milliseconds(100)) }
        #expect(!engine.isServerRunning)
    }
}
