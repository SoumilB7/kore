import AppKit
import Foundation
import KoreUI
import src

// The editable notebook (z-docs/design/notebook.html) on the engine's fake kernel: run a cell,
// Run All, interrupt, restart and a dead kernel, input(), errors and rich outputs, edit and save,
// VS Code's keys, the kernel picker and Install Jupyter. Every control is found by its name.

/// A notebook in a file tab, its kernels from a fake engine scripted by each subclass.
class NotebookStoryline: FilesStoryline {
    override class var isFamily: Bool { self == NotebookStoryline.self }
    override class var tags: Set<Tag> { [.files] }
    static let path = "notebooks/forecast.ipynb"

    override class var files: [(path: String, text: String)] { [(path, notebookText(cells))] }

    /// The notebook's cells, each with a fixed id (so its controls have fixed names).
    class var cells: [(id: String, kind: String, source: String)] { NotebookFixture.cells }
    /// The engine: kernels and what each scripted cell sends.
    @MainActor class func engine() -> FakeNotebookEngine { NotebookFixture.engine() }

    /// Runs on Jupyter itself (the Mac's python3), only with `KORE_REAL_JUPYTER=1`.
    class var real: Bool { false }

    /// The story's folder is trusted, so its notebook runs (`FolderTrust`; a storyline's folder
    /// is otherwise restricted).
    class var trusted: Bool { true }

    override func steps() -> [any Step] {
        let engine = Self.real ? nil : Self.engine()
        let (real, trusted) = (Self.real, Self.trusted)
        return [Do(real ? "Jupyter itself (KORE_REAL_JUPYTER=1)" : "the fake notebook engine") { story in
            if trusted { FolderTrust.shared.set(story.folder, .trusted) }
            if real {
                guard ProcessInfo.processInfo.environment["KORE_REAL_JUPYTER"] == "1" else { throw StorySkip("runs only with KORE_REAL_JUPYTER=1") }
                Workspace.storyJupyterGrace(.seconds(2))
            }
            Workspace.storyUseNotebookEngine(engine)
        }]
            + super.steps()
            + FileTabState.open(Self.path)
            + [
                Expect("the notebook in its renderer", found: { $0.app.workspace?.storyActiveRenderer ?? "no renderer" }) {
                    $0.app.workspace?.storyActiveRenderer == "notebook" && $0.app.workspace?.storyNotebook != nil
                },
                WaitForElement(.id(StoryID.Notebook.kernel)),
            ]
    }

    static func notebookText(_ cells: [(id: String, kind: String, source: String)]) -> String {
        let list: [NotebookJSON] = cells.map { cell in
            var json: [String: NotebookJSON] = [
                "cell_type": .string(cell.kind), "id": .string(cell.id), "metadata": .object([:]), "source": .lines(cell.source),
            ]
            if cell.kind == "code" {
                json["outputs"] = .array([])
                json["execution_count"] = .null
            }
            return .object(json)
        }
        var nb = Notebook(cells: list.compactMap { $0.object.flatMap { try? NotebookCell(json: $0) } })
        nb.kernel = KernelSpecInfo(name: "python3", displayName: "Python 3 (ipykernel)", language: "python")
        nb.metadata["language_info"] = .object(["name": .string("python"), "file_extension": .string(".py")])
        return String(decoding: nb.data(), as: UTF8.self)
    }

    // MARK: Checks

    @MainActor static func notebook(_ story: StoryContext) -> StoryNotebook? { story.app.workspace?.storyNotebook }

    @MainActor static func cell(_ story: StoryContext, _ id: String) -> StoryNotebook.Cell? {
        notebook(story)?.cells.first { $0.id == id }
    }

    static func ran(_ id: String, _ status: String = "ok", timeout: Duration = .seconds(10)) -> Until {
        Until("cell \(id) to end \(status)", timeout: timeout) { story in cell(story, id)?.run == status }
    }

    static func expectNotebook(_ what: String, _ check: @escaping @MainActor (StoryNotebook) -> Bool) -> Expect {
        Expect(what, found: { story in notebook(story).map { "\($0)" } ?? "no notebook" }) { story in notebook(story).map(check) ?? false }
    }

    static func cellButton(_ id: String) -> Locator { .id(StoryID.Notebook.run(id)) }
}

/// The fixture notebook: the design's sales forecast, its cells scripted on the fake kernel.
@MainActor enum NotebookFixture {
    nonisolated static let cells: [(id: String, kind: String, source: String)] = [
        ("intro", "markdown", "# Sales forecast\nWeekly revenue for 2026, a seasonal baseline, and next quarter's forecast."),
        ("imports", "code", "import pandas as pd\nimport numpy as np"),
        ("quarters", "code", "for q in (1, 2, 3):\n    print(f\"Q{q}\")\nmodel.fit(weekly)"),
        ("total", "code", "weekly.revenue.sum()"),
        ("describe", "code", "sales.describe()"),
        ("baseline", "markdown", "## Seasonal baseline\nA 4-week rolling mean, then the year's shape on top."),
        ("plot", "code", "ax = weekly.plot(figsize=(7, 3))"),
        ("formula", "code", "display(Markdown(best)); display(Math(ets))"),
        ("growth", "code", "growth = weekly.revenue[\"2027-01-03\"]"),
        ("long", "code", "print(sales.to_string())"),
    ]

    static let table = """
    <div><table border="1" class="dataframe"><thead><tr style="text-align: right;"><th></th><th>units</th><th>price</th><th>revenue</th></tr></thead>
    <tbody><tr><th>count</th><td>8,412</td><td>8,412</td><td>8,412</td></tr><tr><th>mean</th><td>3.18</td><td>48.02</td><td>152.68</td></tr>
    <tr><th>std</th><td>2.04</td><td>19.71</td><td>131.40</td></tr><tr><th>min</th><td>1.00</td><td>9.99</td><td>9.99</td></tr>
    <tr><th>max</th><td>24.00</td><td>129.00</td><td>2,844.00</td></tr></tbody></table><p>5 rows × 3 columns</p></div>
    """

    static let traceback = [
        "\u{1B}[0;31m---------------------------------------------------------------------------\u{1B}[0m",
        "\u{1B}[0;31mKeyError\u{1B}[0m                                  Traceback (most recent call last)",
        "\u{1B}[0;32mCell In[8], line 1\u{1B}[0m",
        "\u{1B}[0;32m----> 1\u{1B}[0m growth \u{1B}[38;5;241m=\u{1B}[39m weekly\u{1B}[38;5;241m.\u{1B}[39mrevenue[\u{1B}[38;5;124m\"\u{1B}[39m\u{1B}[38;5;124m2027-01-03\u{1B}[39m\u{1B}[38;5;124m\"\u{1B}[39m]",
        "\u{1B}[0;31mKeyError\u{1B}[0m: Timestamp('2027-01-03 00:00:00')",
    ]

    /// A small line plot on white, as matplotlib draws one.
    static let plot: Data = {
        let size = NSSize(width: 560, height: 220)
        let image = NSImage(size: size, flipped: false) { rect in
            NSColor.white.setFill()
            rect.fill()
            let path = NSBezierPath()
            for i in 0..<52 {
                let x = 40 + CGFloat(i) * 9.6
                let y = 60 + 50 * sin(CGFloat(i) / 6) + CGFloat(i)
                if i == 0 { path.move(to: NSPoint(x: x, y: y)) } else { path.line(to: NSPoint(x: x, y: y)) }
            }
            NSColor(srgbRed: 0.12, green: 0.47, blue: 0.71, alpha: 1).setStroke()
            path.lineWidth = 1.5
            path.stroke()
            return true
        }
        guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff), let png = rep.representation(using: .png, properties: [:]) else { return Data() }
        return png
    }()

    static func bundle(_ items: [String: String]) -> MimeBundle { MimeBundle(items.mapValues { .string($0) }) }

    static func script(_ kernel: FakeKernel) {
        kernel.script["quarters".code] = [
            .output(.stream(name: "stdout", text: "Q1: 301,224\nQ2: 334,980\nQ3: 352,106\n")),
            .output(.stream(name: "stderr", text: "statsmodels/base/model.py:607:\nConvergenceWarning: Maximum Likelihood optimization failed to converge.\n")),
        ]
        kernel.script["total".code] = [.output(.result(count: nil, bundle(["text/plain": "np.float64(1284302.5)"]), metadata: [:]))]
        kernel.script["describe".code] = [.output(.result(count: nil, bundle(["text/html": table, "text/plain": "describe"]), metadata: [:]))]
        kernel.script["plot".code] = [.output(.display(bundle(["image/png": plot.base64EncodedString(), "text/plain": "<Figure size 700x300>"]), metadata: [:], displayID: nil))]
        kernel.script["formula".code] = [
            .output(.display(bundle(["text/markdown": "**Best model:** `ETS(A,A,A)` · MAPE 4.2%", "text/plain": "Markdown"]), metadata: [:], displayID: nil)),
            .output(.display(bundle(["text/latex": #"$\hat{y}_t = \alpha y_t + (1-\alpha)\hat{y}_{t-1}$"#, "text/plain": "Math"]), metadata: [:], displayID: nil)),
        ]
        kernel.script["growth".code] = [
            .output(.error(name: "KeyError", value: "Timestamp('2027-01-03 00:00:00')", traceback: traceback)),
            .finished(.error, executionCount: nil),
        ]
        let rows = (0..<300).map { String(format: "%-5d 2026-01-%02d  A-104  %d  48.00  96.00", $0, $0 % 28 + 1, $0 % 7) }
        kernel.script["long".code] = [.output(.stream(name: "stdout", text: "      date        sku  units   price  revenue\n" + rows.joined(separator: "\n") + "\n"))]
        kernel.frames["weekly"] = "date,revenue\n2026-01-04,21340.50\n2026-01-11,24902.00\n"
        kernel.variableRows = [
            KernelVariable(name: "weekly", type: "DataFrame", size: "(52, 1)", value: "revenue date 2026-01-04 21340.50 …", isDataFrame: true),
            KernelVariable(name: "horizon", type: "int", size: nil, value: "13"),
        ]
    }

    static func engine() -> FakeNotebookEngine {
        FakeNotebookEngine(specs: [
            KernelSpecInfo(name: "python3", displayName: "Python 3.12", language: "python", interpreter: NSHomeDirectory() + "/.venvs/kore/bin/python"),
            KernelSpecInfo(name: "sglang-mlx", displayName: "Python 3.11", language: "python", interpreter: NSHomeDirectory() + "/sglang-mlx/.venv/bin/python"),
        ]) { script($0) }
    }
}

private extension String {
    /// A fixture cell's source by its id.
    var code: String { NotebookFixture.cells.first { $0.id == self }?.source ?? self }
}

// MARK: - Run a cell

/// The run button runs one cell: the kernel starts, the cell shows `[1]`, ✓ and its streams,
/// stderr in its band.
final class NotebookRunCell: NotebookStoryline {
    override func steps() -> [any Step] {
        super.steps() + [
            Press(Self.cellButton("quarters")),
            Self.ran("quarters"),
            Self.expectNotebook("[1], Q1–Q3, then the warning") { nb in
                guard let cell = nb.cells.first(where: { $0.id == "quarters" }) else { return false }
                return cell.count == 1 && cell.outputs.first?.hasPrefix("Q1: 301,224") == true && cell.outputs.last?.contains("ConvergenceWarning") == true
            },
            Self.expectNotebook("the kernel idle, the tab unsaved") { $0.kernel == "idle" && $0.dirty },
            ExpectElement(.id(StoryID.Notebook.status("quarters"))),
            Snapshot("notebook-run-cell"),
        ]
    }
}

// MARK: - Run All, outputs, errors

/// Run All: every code cell runs in order until the error, which stops the rest (Jupyter's
/// stop_on_error); the table, the plot, Markdown and LaTeX show; the long output is cut, then
/// scrolls inside; the traceback keeps its colours.
final class NotebookRunAllOutputs: NotebookStoryline {
    override func steps() -> [any Step] {
        super.steps() + [
            Press(.id(StoryID.Notebook.bar("runall"))),
            Self.ran("growth", "error"),
            Self.expectNotebook("each cell before the error ran, the one after it didn't") { nb in
                let runs = Dictionary(uniqueKeysWithValues: nb.cells.map { ($0.id, $0.run) })
                return ["imports", "quarters", "total", "describe", "plot", "formula"].allSatisfy { runs[$0] == "ok" } && runs["long"] == ""
            },
            Self.expectNotebook("the traceback's text, colours stripped") { nb in
                nb.cells.first { $0.id == "growth" }?.outputs.first?.contains("KeyError: Timestamp('2027-01-03 00:00:00')") == true
            },
            Do("bring the table into view") { $0.app.workspace?.storyNotebookShow("describe") },
            WaitForElement(.id(StoryID.Notebook.output("describe", 0))),
            Do("bring the plot into view") { $0.app.workspace?.storyNotebookShow("plot") },
            WaitForElement(.id(StoryID.Notebook.output("plot", 0))),
            Do("bring the formula into view") { $0.app.workspace?.storyNotebookShow("formula") },
            WaitForElement(.id(StoryID.Notebook.output("formula", 1))),
            Snapshot("notebook-plot-math"),
            Snapshot("notebook-outputs"),
            // The long one: run it alone, cut at 30 lines, then Scroll inside.
            Do("bring the long one into view") { $0.app.workspace?.storyNotebookShow("long") },
            Press(Self.cellButton("long")),
            Self.ran("long"),
            Do("its output into view") { $0.app.workspace?.storyNotebookShow("long") },
            WaitForElement(.id(StoryID.Notebook.outputTool("long", 0, "scroll"))),
            Snapshot("notebook-long-output"),
            Press(.id(StoryID.Notebook.outputTool("long", 0, "scroll"))),
            Expect("the cut line gone: it scrolls inside") { _ in StoryElement(StoryID.Notebook.outputTool("long", 0, "scroll")) == nil },
        ]
    }
}

// MARK: - Interrupt and input()

/// input() shows its field; Run All queues the rest behind it (clocks, "Queued"); Interrupt ends
/// the waiting cell with ✗ and KeyboardInterrupt and drops the queue back to unrun.
final class NotebookInterrupt: NotebookStoryline {
    override class var cells: [(id: String, kind: String, source: String)] {
        [("ask", "code", "horizon = int(input(\"Weeks to forecast: \"))"), ("a", "code", "a = 1"), ("b", "code", "b = 2")]
    }

    @MainActor override class func engine() -> FakeNotebookEngine {
        FakeNotebookEngine { kernel in
            kernel.script["horizon = int(input(\"Weeks to forecast: \"))"] = [.inputRequest(prompt: "Weeks to forecast: ", password: false)]
        }
    }

    override func steps() -> [any Step] {
        super.steps() + [
            Press(.id(StoryID.Notebook.bar("runall"))),
            Until("the first cell waits for input", timeout: .seconds(10)) { Self.cell($0, "ask")?.run == "input" },
            Self.expectNotebook("the others queued") { nb in nb.cells.dropFirst().allSatisfy { $0.run == "queued" } },
            WaitForElement(.id(StoryID.Notebook.input("ask"))),
            Snapshot("notebook-queued-input"),
            Press(.id(StoryID.Notebook.bar("interrupt"))),
            Self.ran("ask", "error"),
            Self.expectNotebook("✗ KeyboardInterrupt, the queue back to unrun") { nb in
                nb.cells[0].outputs.contains { $0.contains("KeyboardInterrupt") } && nb.cells.dropFirst().allSatisfy { $0.run == "" }
            },
        ]
    }
}

/// input(): the field takes the answer on Return, and it stays in the output as plain text.
final class NotebookInputField: NotebookStoryline {
    override class var cells: [(id: String, kind: String, source: String)] { NotebookInterrupt.cells }
    @MainActor override class func engine() -> FakeNotebookEngine {
        FakeNotebookEngine { kernel in
            kernel.script["horizon = int(input(\"Weeks to forecast: \"))"] = [
                .inputRequest(prompt: "Weeks to forecast: ", password: false), .output(.stream(name: "stdout", text: "13 weeks\n")),
            ]
        }
    }

    override func steps() -> [any Step] {
        super.steps() + [
            Press(Self.cellButton("ask")),
            WaitForElement(.id(StoryID.Notebook.input("ask"))),
            Click(.id(StoryID.Notebook.input("ask"))),
            TypeText("13"),
            Key(.returnKey),
            Self.ran("ask"),
            Self.expectNotebook("the answer stays in the output") { nb in
                nb.cells[0].outputs.joined().contains("Weeks to forecast: 13") && nb.cells[0].outputs.joined().contains("13 weeks")
            },
        ]
    }
}

// MARK: - Restart and a dead kernel

/// Restart starts the count again; a kernel that dies says so in the notice bar, the picker turns
/// red, and the notice's Restart brings it back.
final class NotebookRestart: NotebookStoryline {
    override func steps() -> [any Step] {
        super.steps() + [
            Press(Self.cellButton("imports")),
            Self.ran("imports"),
            Press(Self.cellButton("total")),
            Self.ran("total"),
            Self.expectNotebook("[2] before the restart") { $0.cells.first { $0.id == "total" }?.count == 2 },
            Press(.id(StoryID.Notebook.bar("restart"))),
            Until("the kernel idle again", timeout: .seconds(5)) { Self.notebook($0)?.kernel == "idle" },
            Press(Self.cellButton("total")),
            Until("[1] after it", timeout: .seconds(5)) { Self.cell($0, "total")?.count == 1 && Self.cell($0, "total")?.run == "ok" },
            Do("the kernel dies") { _ in
                // The engine's kernel for this tab.
                if let engine = Workspace.storyNotebookEngine as? FakeNotebookEngine { engine.open.last?.die() }
            },
            WaitForElement(.id(StoryID.Notebook.notice)),
            Self.expectNotebook("the notice says so, the picker is red") { $0.notice == "The kernel died, so its variables are gone." && $0.kernel == "dead" },
            Snapshot("notebook-kernel-died"),
            Press(.id(StoryID.Notebook.noticeRestart)),
            Until("the notice gone, the kernel back", timeout: .seconds(5)) { Self.notebook($0)?.notice == nil && Self.notebook($0)?.kernel == "idle" },
        ]
    }
}

// MARK: - Edit and save

/// A click in a cell's source opens its editor; typed text goes in, the tab gets its dot; Esc
/// leaves the editor; ⌘S writes the .ipynb and the dot goes.
final class NotebookEditSave: NotebookStoryline {
    override func steps() -> [any Step] {
        super.steps() + [
            Press(.id(StoryID.Notebook.source("total"))),
            Until("the cell's editor has the keys", timeout: .seconds(5)) { $0.app.workspace?.storyNotebookEditorHasKeys() == true },
            Key(KeyChord(.up, .command)),
            TypeText("best = 1\n"),
            Self.expectNotebook("the source changed, the tab unsaved") { nb in
                nb.cells.first { $0.id == "total" }?.source == "best = 1\nweekly.revenue.sum()" && nb.dirty && nb.editing == "total"
            },
            Snapshot("notebook-editing"),
            Key(.escape),
            Until("command mode: the column has the keys", timeout: .seconds(5)) { $0.app.workspace?.storyNotebookColumnHasKeys() == true },
            Key(KeyChord(.character("s"), .command)),
            Self.expectNotebook("saved") { !$0.dirty },
            Expect("the .ipynb on disk has the edit") { story in
                let url = story.folder.appendingPathComponent(Self.path)
                guard let data = try? Data(contentsOf: url), let nb = try? Notebook(data: data) else { return false }
                return nb.cells.first { $0.id == "total" }?.source == "best = 1\nweekly.revenue.sum()"
            },
            // Source shows the same notebook, and back.
            Press(.id(StoryID.Editor.rendererToggle)),
            Expect("Source shows the file") { $0.app.workspace?.storyActiveFileRaw == true },
            Press(.id(StoryID.Editor.rendererToggle)),
            Expect("back to the notebook") { $0.app.workspace?.storyActiveRenderer == "notebook" },
        ]
    }
}

// MARK: - Keys

/// VS Code's notebook keys (design §6), in-process: command mode's letters act on cells and
/// never type; ⇧↩ runs and moves on; ↩ edits, Esc leaves; ⌘F finds.
final class NotebookCellKeys: NotebookStoryline {
    override func steps() -> [any Step] {
        super.steps() + [
            Press(.id(StoryID.Notebook.cell("imports"))),
            Until("command mode has the keys", timeout: .seconds(5)) { $0.app.workspace?.storyNotebookColumnHasKeys() == true },
            Key(KeyChord(.character("b"))),
            Self.expectNotebook("B: a code cell below, selected") { nb in nb.cells.count == 11 && nb.cells[2].source.isEmpty && nb.cursor == nb.cells[2].id },
            Key(KeyChord(.character("m"))),
            Self.expectNotebook("M: Markdown") { $0.cells[2].kind == "markdown" },
            Key(KeyChord(.character("y"))),
            Self.expectNotebook("Y: code again") { $0.cells[2].kind == "code" },
            Key(KeyChord(.character("d"))),
            Key(KeyChord(.character("d"))),
            Self.expectNotebook("DD: gone") { $0.cells.count == 10 && $0.cursor == "quarters" },
            Key(KeyChord(.character("z"))),
            Self.expectNotebook("Z: back") { $0.cells.count == 11 },
            Key(KeyChord(.character("k"))),
            Self.expectNotebook("K: up to imports (Z selected the cell it brought back)") { $0.cursor == "imports" },
            Key(KeyChord(.character("j"))),
            Key(KeyChord(.down, .shift)),
            Self.expectNotebook("J, ⇧↓: two selected") { $0.selection.count == 2 },
            Key(KeyChord(.character("k"))),
            Key(KeyChord(.character("k"))),
            Self.expectNotebook("K K: one cell again, imports") { $0.cursor == "imports" && $0.selection == ["imports"] },
            Key(KeyChord(.down, .option)),
            Self.expectNotebook("⌥↓ moved the cell down") { nb in nb.cells.firstIndex { $0.id == "imports" } == 2 },
            Key(KeyChord(.up, .option)),
            Key(KeyChord(.character("l"))),
            Self.expectNotebook("L: line numbers off") { !$0.lineNumbers },
            Key(KeyChord(.character("l"))),
            Key(KeyChord(.returnKey, .shift)),
            Self.ran("imports"),
            Self.expectNotebook("⇧↩: ran and selected the next cell") { $0.cursor != "imports" },
            Key(KeyChord(.character("k"))),
            Key(KeyChord(.character("o"))),
            Key(.returnKey),
            Until("↩: the cell's editor", timeout: .seconds(5)) { $0.app.workspace?.storyNotebookEditorHasKeys() == true },
            TypeText("x"),
            Key(.escape),
            Until("Esc: command mode", timeout: .seconds(5)) { $0.app.workspace?.storyNotebookColumnHasKeys() == true },
            Key(KeyChord(.character("x"))),
            Self.expectNotebook("x went into the cell, X in command mode cut it") { nb in
                !nb.cells.contains { $0.source.hasPrefix("x") } && nb.cells.count == 10
            },
            Key(KeyChord(.character("f"), .command)),
            WaitForElement(.id(StoryID.Notebook.Find.field)),
            TypeText("weekly"),
            Self.expectNotebook("Find counts the matches: four in code, one in Markdown") { $0.findCount.hasSuffix("of 5") },
            Snapshot("notebook-find"),
            Key(.escape),
            Expect("Find closed") { _ in StoryElement(StoryID.Notebook.Find.bar) == nil },
        ]
    }
}

// MARK: - The kernel picker

/// The picker lists Jupyter's kernels; picking another starts it and the notebook names it.
/// Variables and Outline open along the bottom and down the right.
final class NotebookPickKernel: NotebookStoryline {
    override func steps() -> [any Step] {
        super.steps() + [
            Press(.id(StoryID.Notebook.kernel)),
            WaitForElement(.id(StoryID.Notebook.pickerSpec("sglang-mlx"))),
            Snapshot("notebook-kernel-picker"),
            Press(.id(StoryID.Notebook.pickerSpec("sglang-mlx"))),
            Until("sglang-mlx started", timeout: .seconds(5)) { Self.notebook($0)?.kernelName == "sglang-mlx" && Self.notebook($0)?.kernel == "idle" },
            Self.expectNotebook("the picker closed, the notebook names its kernel, unsaved") { !$0.pickerOpen && $0.dirty },
            Press(Self.cellButton("imports")),
            Self.ran("imports"),
            Press(.id(StoryID.Notebook.bar("variables"))),
            WaitForElement(.id(StoryID.Notebook.variable("weekly"))),
            Press(.id(StoryID.Notebook.bar("outline"))),
            WaitForElement(.id(StoryID.Notebook.outlineRow("baseline#0"))),
            Snapshot("notebook-panes"),
            Press(.id(StoryID.Notebook.outlineRow("baseline#0"))),
            Self.expectNotebook("the heading's cell selected") { $0.cursor == "baseline" },
            Press(.id(StoryID.Notebook.paneClose("variables"))),
            Press(.id(StoryID.Notebook.paneClose("outline"))),
            Self.expectNotebook("both panes closed") { !$0.variablesOpen && !$0.outlineOpen },
        ]
    }
}

/// Without Jupyter the picker holds one line and Install Jupyter; Kore's card names the command
/// and installs only after Install; then the picker lists the kernel.
final class NotebookInstallJupyter: NotebookStoryline {
    @MainActor override class func engine() -> FakeNotebookEngine {
        let engine = NotebookFixture.engine()
        engine.available = .missing(python: "~/.venvs/kore/bin/python", pythonVersion: "3.12", installCommand: "pip install jupyter_server==2.17 ipykernel==7.1")
        return engine
    }

    override func steps() -> [any Step] {
        super.steps() + [
            Press(.id(StoryID.Notebook.kernel)),
            WaitForElement(.id(StoryID.Notebook.install)),
            Self.expectNotebook("Select a kernel") { $0.kernelName == "Select a kernel" },
            Snapshot("notebook-no-jupyter"),
            Press(.id(StoryID.Notebook.install)),
            WaitForElement(.id(StoryID.Ask.card)),
            ExpectElement(.id(StoryID(.ask, "command"))),
            Snapshot("notebook-install-card"),
            Press(.id(StoryID.Ask.choice("Install"))),
            WaitForElement(.id(StoryID.Notebook.pickerSpec("python3"))),
            Press(.id(StoryID.Notebook.pickerSpec("python3"))),
            Until("python3 started", timeout: .seconds(5)) { Self.notebook($0)?.kernel == "idle" },
        ]
    }
}

// MARK: - Navigation numbers

/// The 500-cell notebook (`NotebookNavFixture`) on the editable view: open and scroll as the
/// read-only view was measured, then 40 keys typed into a cell halfway down, and a run of the
/// cell after it that prints 40 lines.
final class NotebookNavEdit: FilesStoryline {
    override class var tags: Set<Tag> { [.files] }
    override class var files: [(path: String, text: String)] { [(NotebookNavFixture.path, NotebookNavFixture.text)] }

    override func steps() -> [any Step] {
        let engine = FakeNotebookEngine { kernel in
            // 40 lines, one every 10 ms, each joining the stream as a kernel's would.
            kernel.pace = .milliseconds(10)
            kernel.fallback = { _ in (1...40).map { .output(.stream(name: "stdout", text: "line \($0)\n")) } }
        }
        return [Do("the fake notebook engine, the folder trusted") { story in
            FolderTrust.shared.set(story.folder, .trusted)
            Workspace.storyUseNotebookEngine(engine)
        }] + super.steps() + [MeasureNotebookEdit()]
    }
}

private struct MeasureNotebookEdit: Step {
    var label: String { "Measure a 500-cell notebook: open, scroll, typing, a run" }
    var timeout: Duration? { .seconds(300) }

    func run(_ story: StoryContext) async throws {
        guard let workspace = story.app.workspace else { throw StoryFailure.modelMissing("the workspace") }
        var lines = try await NotebookNavFixture.openAndScroll(story)
        let f = NotebookNavFixture.f
        // Typing: a cell halfway down takes 40 keys.
        workspace.storyNotebookEdit("c252")
        try await story.until("the cell's editor has the keys") { workspace.storyNotebookEditorHasKeys() }
        try await story.idle()
        let keys = String(repeating: "x = 1 # ", count: 5)
        let began = CACurrentMediaTime()
        let typing = try await DevNavProbe.recording(workspace) { try await story.input.type(keys) }
        let perKey = (CACurrentMediaTime() - began) * 1000 / Double(keys.count)
        try await story.idle()
        guard workspace.storyNotebook?.cells.first(where: { $0.id == "c252" })?.source.hasPrefix(keys) == true
            || workspace.storyNotebook?.cells.first(where: { $0.id == "c252" })?.source.contains(keys) == true
        else { throw StoryFailure.other("the keys didn't reach the cell") }
        lines.append("typing \(keys.count) keys: \(f(perKey)) ms a key (driver included), frames \(typing.frames), over 33 ms \(typing.over33), p95 \(f(typing.p95)) ms, worst \(f(typing.worst)) ms")
        // A run: the next cell prints 40 lines.
        let run = try await DevNavProbe.recording(workspace) {
            workspace.storyNotebookRun("c253")
            try await story.until("the run to end") { workspace.storyNotebook?.cells.first { $0.id == "c253" }?.run == "ok" }
        }
        try await story.idle()
        lines.append("run (kernel start + 40 lines out): frames \(run.frames), over 33 ms \(run.over33), p95 \(f(run.p95)) ms, worst \(f(run.worst)) ms")
        try NotebookNavFixture.report(story, lines)
    }
}

// MARK: - Narrow window

/// A 460 pt window (design §5a): the bar keeps its order without labels, the picker says only
/// "python3", and Outline floats over the cells.
final class NotebookNarrow: NotebookStoryline {
    override func steps() -> [any Step] {
        super.steps() + [
            Do("a 460 pt window") { story in story.window?.setContentSize(NSSize(width: 460, height: 760)) },
            Press(Self.cellButton("quarters")),
            Self.ran("quarters"),
            Snapshot("notebook-narrow"),
            Press(.id(StoryID.Notebook.bar("outline"))),
            WaitForElement(.id(StoryID.Notebook.outline)),
            Snapshot("notebook-narrow-outline"),
            Press(.id(StoryID.Notebook.paneClose("outline"))),
            Do("the window back") { story in story.window?.setContentSize(story.windowSize) },
        ]
    }
}


// MARK: - A restricted folder

/// A restricted folder's notebook (the owner, 2026-12-03, as VS Code): it opens and edits, but
/// Run gives one line, "This folder is restricted · Trust to run", and starts nothing; Trust
/// (the window's trust card) runs what was asked.
final class NotebookRestricted: NotebookStoryline {
    override class var trusted: Bool { false }

    override func steps() -> [any Step] {
        super.steps() + [
            Expect("restricted", found: { story in FolderTrust.shared.state(story.folder)?.rawValue ?? "undecided" }) { story in
                FolderTrust.shared.isRestricted(story.folder)
            },
            Press(Self.cellButton("imports")),
            WaitForElement(.id(StoryID.Notebook.restricted)),
            Expect("nothing ran, no kernel", found: { story in
                "run “\(Self.cell(story, "imports")?.run ?? "?")”, kernel “\(story.app.workspace?.storyNotebook?.kernel ?? "?")”"
            }) { story in
                Self.cell(story, "imports")?.run == "" && story.app.workspace?.storyNotebook?.kernel == ""
            },
            Snapshot("notebook-restricted"),
            Press(.id(StoryID.Notebook.trustToRun)),
            WaitForElement(.id(StoryID.Ask.card)),
            Press(.id(StoryID.Ask.choice("Trust"))),
            Self.ran("imports"),
            Expect("trusted, and the line gone") { story in FolderTrust.shared.state(story.folder) == .trusted },
            ExpectElement(.id(StoryID.Notebook.restricted), .absent),
        ]
    }
}

// MARK: - Rich outputs, long lines

/// SVG, non-table HTML and tqdm's widget bar draw (design §2c, §2d, §2g); a long source line
/// stays inside the column, clipped at rest and scrolling inside the editor.
final class NotebookRichOutputs: NotebookStoryline {
    static let long = "x = " + String(repeating: "\"a long string literal that goes on\" + ", count: 12) + "\"end\""

    override class var cells: [(id: String, kind: String, source: String)] {
        [("svg", "code", "display(SVG(pipeline_svg))"), ("html", "code", "display(HTML(report))"),
         ("chart", "code", "display(HTML(chart))"), ("bar", "code", "for fold in tqdm(folds): pass"), ("long", "code", long)]
    }

    @MainActor override class func engine() -> FakeNotebookEngine {
        FakeNotebookEngine { kernel in
            let svg = ##"<svg xmlns="http://www.w3.org/2000/svg" width="320" height="60"><rect x="2" y="12" width="90" height="36" rx="6" fill="#1D252A" stroke="#6AB1E7"/><text x="20" y="35" fill="#EDEDED" font-size="13">load</text><path d="M92 30 H140" stroke="#89959F"/><rect x="140" y="12" width="110" height="36" rx="6" fill="#1D252A" stroke="#6AB1E7"/><text x="160" y="35" fill="#EDEDED" font-size="13">ETS fit</text></svg>"##
            kernel.script["display(SVG(pipeline_svg))"] = [.output(.display(NotebookFixture.bundle(["image/svg+xml": svg, "text/plain": "<SVG>"]), metadata: [:], displayID: nil))]
            kernel.script["display(HTML(report))"] = [.output(.display(NotebookFixture.bundle([
                "text/html": "<h3>Report</h3><p>Best model: <b>ETS(A,A,A)</b>, MAPE <i>4.2%</i></p><ul><li>13 weeks</li><li>3 folds</li></ul>",
                "text/plain": "<IPython.core.display.HTML object>"]), metadata: [:], displayID: nil))]
            // Its script grows it: off, it stays a line high.
            kernel.script["display(HTML(chart))"] = [.output(.display(NotebookFixture.bundle([
                "text/html": "<div id=c style=\"height:20px\">chart</div><script>document.getElementById('c').style.height = '300px'</script>",
                "text/plain": "<IPython.core.display.HTML object>"]), metadata: [:], displayID: nil))]
            kernel.widgets.open(commID: "desc", modelName: "HTMLModel", state: ["value": .string("Backtest:&nbsp;62%")])
            kernel.widgets.open(commID: "prog", modelName: "FloatProgressModel", state: ["value": .number("620"), "min": .number("0"), "max": .number("1000")])
            kernel.widgets.open(commID: "count", modelName: "HTMLModel", state: ["value": .string("620/1000 [00:14&lt;00:08, 43.1it/s]")])
            kernel.widgets.open(commID: "bar", modelName: "HBoxModel", state: ["children": .array([.string("IPY_MODEL_desc"), .string("IPY_MODEL_prog"), .string("IPY_MODEL_count")])])
            kernel.script["for fold in tqdm(folds): pass"] = [.output(.display(MimeBundle([
                "application/vnd.jupyter.widget-view+json": .object(["model_id": .string("bar"), "version_major": .number("2")]),
                "text/plain": .string("Backtest:  62%|██████▏   | 620/1000")]), metadata: [:], displayID: nil))]
        }
    }

    @MainActor static func inColumn(_ story: StoryContext, _ id: StoryID) -> Bool {
        guard let frame = StoryElement(id)?.frame, let width = story.window?.contentView?.bounds.width else { return false }
        return frame.maxX <= width
    }

    override func steps() -> [any Step] {
        super.steps() + [
            Expect("the long line stays inside the column", found: { _ in "\(StoryElement(StoryID.Notebook.source("long"))?.frame ?? .zero)" }) {
                Self.inColumn($0, StoryID.Notebook.source("long"))
            },
            Press(.id(StoryID.Notebook.bar("runall"))),
            Self.ran("long"),
            WaitForElement(.id(StoryID.Notebook.output("svg", 0))),
            WaitForElement(.id(StoryID.Notebook.output("html", 0))),
            // WebKit's drawing isn't in a window snapshot: its measured height says it laid out.
            Until("the HTML laid out to its height", timeout: .seconds(10)) { _ in (StoryElement(StoryID.Notebook.output("html", 0))?.frame?.height ?? 0) > 90 },
            // Scripts off (file audit N2): the chart's script hasn't run, and says so with its button.
            WaitForElement(.id(StoryID.Notebook.runScripts("chart#0"))),
            Expect("no Run scripts where there are none", found: { _ in "\(StoryElement(StoryID.Notebook.runScripts("html#0"))?.frame as Any)" }) { _ in
                StoryElement(StoryID.Notebook.runScripts("html#0")) == nil
            },
            Expect("the chart's script hasn't run", found: { _ in "\(StoryElement(StoryID.Notebook.output("chart", 0))?.frame ?? .zero)" }) { _ in
                (StoryElement(StoryID.Notebook.output("chart", 0))?.frame?.height ?? 999) < 120
            },
            Press(.id(StoryID.Notebook.runScripts("chart#0"))),
            Until("Run scripts: it grows", timeout: .seconds(10)) { _ in (StoryElement(StoryID.Notebook.output("chart", 0))?.frame?.height ?? 0) > 290 },
            Expect("its button is gone", found: { _ in "" }) { _ in StoryElement(StoryID.Notebook.runScripts("chart#0")) == nil },
            Do("bring the bar into view") { $0.app.workspace?.storyNotebookShow("bar") },
            WaitForElement(.id(StoryID.Notebook.output("bar", 0))),
            Snapshot("notebook-rich-outputs"),
            Do("bring the long line into view") { $0.app.workspace?.storyNotebookShow("long") },
            WaitForElement(.id(StoryID.Notebook.source("long"))),
            Press(.id(StoryID.Notebook.source("long"))),
            Until("its editor has the keys", timeout: .seconds(5)) { $0.app.workspace?.storyNotebookEditorHasKeys() == true },
            Key(KeyChord(.down, .command)),
            Expect("editing, it still stays inside the column", found: { _ in "\(StoryElement(StoryID.Notebook.editor("long"))?.frame ?? .zero)" }) {
                Self.inColumn($0, StoryID.Notebook.editor("long"))
            },
            Snapshot("notebook-long-line-editing"),
            Key(.escape),
        ]
    }
}

// MARK: - The output toolbar, the grid, the traceback's link

/// The output toolbar (design §2i): Copy Output, Open in a Tab and Clear Output, on a cell's
/// outputs.
final class NotebookOutputToolbar: NotebookStoryline {
    override func steps() -> [any Step] {
        super.steps() + [
            Press(Self.cellButton("quarters")),
            Self.ran("quarters"),
            Do("empty the host's pasteboard") { _ in StoryHost.pasteboard.clearContents() },
            Press(.id(StoryID.Notebook.outputTool("quarters", 0, "copy"))),
            Expect("Copy Output: the outputs' text", found: { _ in StoryHost.pasteboard.string(forType: .string) ?? "nothing" }) { _ in
                StoryHost.pasteboard.string(forType: .string)?.hasPrefix("Q1: 301,224") == true
            },
            Press(.id(StoryID.Notebook.outputTool("quarters", 0, "tab"))),
            Expect("Open in a Tab: the text in a tab of its own", found: { $0.app.workspace?.storyActiveFile ?? "none" }) {
                ($0.app.workspace?.storyActiveFile ?? "").hasSuffix(".txt")
            },
            Do("back to the notebook") { $0.app.workspace?.storySelect(tabAt: 0) },
            Until("the notebook shows again", timeout: .seconds(5)) { $0.app.workspace?.storyActiveRenderer == "notebook" },
            Press(.id(StoryID.Notebook.outputTool("quarters", 0, "clear"))),
            Self.expectNotebook("Clear Output: none left") { $0.cells.first { $0.id == "quarters" }?.outputs.isEmpty == true },
        ]
    }
}

/// "Open in the grid" (design §4g): a DataFrame from Variables opens in Kore's CSV grid.
final class NotebookOpenInGrid: NotebookStoryline {
    override func steps() -> [any Step] {
        super.steps() + [
            Press(Self.cellButton("imports")),
            Self.ran("imports"),
            Press(.id(StoryID.Notebook.bar("variables"))),
            WaitForElement(.id(StoryID.Notebook.variable("weekly"))),
            Press(.id(StoryID.Notebook.variableGrid("weekly"))),
            Until("the frame in the CSV grid", timeout: .seconds(5)) {
                $0.app.workspace?.storyActiveRenderer == "delimited" && ($0.app.workspace?.storyActiveFile ?? "").contains("weekly")
            },
            Snapshot("notebook-open-in-grid"),
        ]
    }
}

/// "Cell In[2], line 2" in a traceback goes to that cell, caret on that line (design §2e).
final class NotebookTracebackLink: NotebookStoryline {
    override class var cells: [(id: String, kind: String, source: String)] {
        [("first", "code", "a = 1"), ("boom", "code", "b = 2\nweekly.revenue[\"2027-01-03\"]")]
    }

    @MainActor override class func engine() -> FakeNotebookEngine {
        FakeNotebookEngine { kernel in
            kernel.script["b = 2\nweekly.revenue[\"2027-01-03\"]"] = [
                .output(.error(name: "KeyError", value: "'2027-01-03'", traceback: [
                    "\u{1B}[0;31mKeyError\u{1B}[0m                                  Traceback (most recent call last)",
                    "\u{1B}[0;32mCell In[2], line 2\u{1B}[0m",
                    "\u{1B}[0;32m----> 2\u{1B}[0m weekly.revenue[\"2027-01-03\"]",
                    "\u{1B}[0;31mKeyError\u{1B}[0m: '2027-01-03'",
                ])),
                .finished(.error, executionCount: nil),
            ]
        }
    }

    override func steps() -> [any Step] {
        super.steps() + [
            Press(Self.cellButton("first")),
            Self.ran("first"),
            Press(Self.cellButton("boom")),
            Self.ran("boom", "error"),
            Press(.id(StoryID.Notebook.tracebackLink("boom"))),
            Until("the cell's editor, caret at line 2", timeout: .seconds(5)) { story in
                Self.notebook(story)?.editing == "boom" && Self.notebook(story)?.caret == "b = 2\n".utf16.count
            },
        ]
    }
}

// MARK: - Jupyter itself

/// Once, on the Mac's real python3 kernel through the UI (`KORE_REAL_JUPYTER=1`): run a cell,
/// a matplotlib plot, interrupt a sleep, then close; no Jupyter or kernel process is left.
final class NotebookRealJupyter: NotebookStoryline {
    override class var real: Bool { true }
    override class var cells: [(id: String, kind: String, source: String)] {
        [("sum", "code", "1 + 1"), ("plot", "code", "import matplotlib.pyplot as plt\nplt.plot([1, 3, 2])\nplt.show()"),
         ("sleep", "code", "import time\ntime.sleep(60)")]
    }

    /// Processes of this run's Jupyter: the server (a child of this process) and kernels whose
    /// connection files are in this run's runtime folder.
    static func leftovers() -> [String] {
        let ps = Process()
        ps.executableURL = URL(fileURLWithPath: "/bin/ps")
        ps.arguments = ["-axo", "pid=,ppid=,command="]
        let pipe = Pipe()
        ps.standardOutput = pipe
        try? ps.run()
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        ps.waitUntilExit()
        let me = String(ProcessInfo.processInfo.processIdentifier)
        let runtime = Workspace.storyJupyterRuntime
        return out.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { line in
            let fields = line.split(separator: " ", maxSplits: 2)
            guard fields.count == 3 else { return false }
            let command = String(fields[2])
            return (fields[1] == me && command.contains("jupyter")) || command.contains(runtime)
        }
    }

    override func steps() -> [any Step] {
        super.steps() + [
            Press(Self.cellButton("sum")),
            Self.ran("sum", timeout: .seconds(120)),
            Self.expectNotebook("1 + 1 is 2") { $0.cells.first { $0.id == "sum" }?.outputs == ["2"] },
            Press(Self.cellButton("plot")),
            Self.ran("plot", timeout: .seconds(120)),
            Self.expectNotebook("the plot: a figure") { $0.cells.first { $0.id == "plot" }?.outputs.contains { $0.contains("Figure") } == true },
            Do("bring the plot into view") { $0.app.workspace?.storyNotebookShow("plot") },
            WaitForElement(.id(StoryID.Notebook.output("plot", 0))),
            Snapshot("notebook-real-plot"),
            Do("bring the sleep cell into view") { $0.app.workspace?.storyNotebookShow("sleep") },
            WaitForElement(Self.cellButton("sleep")),
            Press(Self.cellButton("sleep")),
            Until("the sleep runs", timeout: .seconds(30)) { Self.cell($0, "sleep")?.run == "running" },
            Press(.id(StoryID.Notebook.bar("interrupt"))),
            Self.ran("sleep", "error", timeout: .seconds(30)),
            Self.expectNotebook("KeyboardInterrupt") { $0.cells.first { $0.id == "sleep" }?.outputs.joined().contains("KeyboardInterrupt") == true },
            Key(KeyChord(.character("s"), .command)),
            Self.expectNotebook("saved") { !$0.dirty },
            Do("close the notebook's tab") { $0.app.workspace?.storyCloseActiveTab() },
            Until("no Jupyter server or kernel of this run left", timeout: .seconds(30)) { _ in
                !Workspace.storyJupyterServerRunning && Self.leftovers().isEmpty
            },
        ]
    }
}

// MARK: - An existing Jupyter server

/// "Select another kernel…" (design §3a): Python environments near the notebook, then an
/// existing server's address and token; a wrong token says so in one line; the right one lists
/// that server's kernels, and the picker names the server.
final class NotebookExistingServer: NotebookStoryline {
    @MainActor override class func engine() -> FakeNotebookEngine {
        let engine = NotebookFixture.engine()
        engine.others = [KernelSpecInfo(name: "kore-forecast-1a2b", displayName: "Python 3.12 (forecast)", language: "python", interpreter: NSHomeDirectory() + "/forecast/.venv/bin/python")]
        let remote = FakeNotebookEngine(specs: [KernelSpecInfo(name: "gpu-py", displayName: "Python 3.11 (gpu)", language: "python")])
        remote.server = URL(string: "http://localhost:8899")
        engine.servers["localhost:8899"] = ("abc123", remote)
        return engine
    }

    override func steps() -> [any Step] {
        super.steps() + [
            Press(.id(StoryID.Notebook.kernel)),
            WaitForElement(.id(StoryID.Notebook.pickerOther)),
            Press(.id(StoryID.Notebook.pickerOther)),
            WaitForElement(.id(StoryID.Notebook.pickerSpec("kore-forecast-1a2b"))),
            Press(.id(StoryID.Notebook.pickerExisting)),
            WaitForElement(.id(StoryID.Notebook.serverAddress)),
            Click(.id(StoryID.Notebook.serverAddress)),
            TypeText("localhost:8899"),
            Click(.id(StoryID.Notebook.serverToken)),
            TypeText("wrong"),
            Press(.id(StoryID.Notebook.serverConnect)),
            Until("the refusal, in one line", timeout: .seconds(5)) { story in
                (story.app.workspace?.storyNotebookConnectError ?? "") == "The Jupyter server refused the token."
            },
            Snapshot("notebook-existing-server"),
            Do("the right token") { $0.app.workspace?.storyNotebookConnect("localhost:8899", token: "abc123") },
            WaitForElement(.id(StoryID.Notebook.pickerSpec("gpu-py"))),
            Press(.id(StoryID.Notebook.pickerSpec("gpu-py"))),
            Until("its kernel, named with the server", timeout: .seconds(5)) { story in
                Self.notebook(story)?.kernelName == "gpu-py" && Self.notebook(story)?.kernel == "idle"
            },
            Press(Self.cellButton("imports")),
            Self.ran("imports"),
            Snapshot("notebook-on-server"),
        ]
    }
}

// MARK: - The file audit's HTML proofs

/// The file audit's notebook HTML proofs (N1, N2; scratch/file-audit/poc/nbhtml), on this view:
/// its pages as a notebook's saved outputs, first as they open (scripts off), then after
/// "Run scripts" on each. Only with KORE_NBHTML_POC=<the PoC folder>; its listeners
/// (`listen.py`, `turn.py`) say whether anything got out. What the pages' scripts say goes in
/// the report.
final class NotebookHTMLAudit: NotebookStoryline {
    static let pages = ["output", "exfil", "bypass"]
    static var folder: String? { ProcessInfo.processInfo.environment["KORE_NBHTML_POC"] }
    @MainActor static var said: [String] = []

    override class var cells: [(id: String, kind: String, source: String)] {
        pages.map { ($0, "code", "display(HTML(\($0)))") }
    }

    @MainActor override class func engine() -> FakeNotebookEngine {
        FakeNotebookEngine { kernel in
            for page in pages {
                let html = folder.flatMap { try? String(contentsOfFile: $0 + "/\(page).html", encoding: .utf8) } ?? ""
                kernel.script["display(HTML(\(page)))"] = [.output(.display(NotebookFixture.bundle([
                    "text/html": html, "text/plain": "<IPython.core.display.HTML object>"]), metadata: [:], displayID: nil))]
            }
        }
    }

    override func steps() -> [any Step] {
        [Do("the PoC folder (KORE_NBHTML_POC)") { _ in
            guard Self.folder != nil else { throw StorySkip("runs only with KORE_NBHTML_POC=<folder>") }
            Self.said = []
            Workspace.storyNotebookHTMLLog { Self.said.append($0) }
        }] + super.steps() + [
            Press(.id(StoryID.Notebook.bar("runall"))),
            Self.ran("bypass"),
        ] + Self.pages.map { WaitForElement(.id(StoryID.Notebook.runScripts("\($0)#0"))) } + [
            NotebookPause(.seconds(4)),
            Expect("scripts off: none ran", found: { _ in Self.said.joined(separator: " | ") }) { _ in Self.said.isEmpty },
        ] + Self.pages.flatMap { page -> [any Step] in
            [Do("show \(page)") { $0.app.workspace?.storyNotebookShow(page) },
             WaitForElement(.id(StoryID.Notebook.runScripts("\(page)#0"))),
             Press(.id(StoryID.Notebook.runScripts("\(page)#0")))]
        } + [
            NotebookPause(.seconds(6)),
            Expect("scripts on: no peer connection in any frame", found: { _ in Self.said.joined(separator: " | ") }) { _ in
                Self.said.contains("main RTCPeerConnection=undefined") && Self.said.contains("fresh iframe RTCPeerConnection=undefined")
                    && Self.said.contains { $0.hasPrefix("rtc-throw") } && !Self.said.contains { $0.hasPrefix("ice:") || $0 == "rtc-offer-set" || $0 == "rtc started" }
            },
            Expect("its posted height is its own, not the page's 1e9", found: { _ in "\(StoryElement(StoryID.Notebook.output("output", 0))?.frame ?? .zero)" }) { _ in
                (StoryElement(StoryID.Notebook.output("output", 0))?.frame?.height ?? 0) < 2000
            },
            Do("what the pages said, for the report") { story in
                Workspace.storyNotebookHTMLLog(nil)
                try (Self.said.joined(separator: "\n") + "\n").write(to: story.outputs.appendingPathComponent("html-audit-said.txt"), atomically: true, encoding: .utf8)
            },
        ]
    }
}

/// Waits a set time.
private struct NotebookPause: Step {
    let duration: Duration
    var label: String { "Wait \(duration)" }
    var timeout: Duration? { duration + .seconds(5) }
    init(_ duration: Duration) { self.duration = duration }

    func run(_ story: StoryContext) async throws {
        let end = ContinuousClock.now + duration
        try await story.until("the pause", timeout: duration + .seconds(3)) { ContinuousClock.now >= end }
    }
}
