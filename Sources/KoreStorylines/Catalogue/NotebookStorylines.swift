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

    override func steps() -> [any Step] {
        let engine = Self.engine()
        return [Do("the fake notebook engine") { _ in Workspace.storyUseNotebookEngine(engine) }]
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
        return [Do("the fake notebook engine") { _ in Workspace.storyUseNotebookEngine(engine) }] + super.steps() + [MeasureNotebookEdit()]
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
