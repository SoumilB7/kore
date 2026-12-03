import AppKit
import Foundation
import KoreUI

// A notebook's LaTeX, typeset as VS Code shows it (the owner via Kore-main, 2026-12-03): every
// formula of the table shows typeset in `text/latex` outputs and in Markdown, an unknown command
// as written with its reason, and a notebook with 50 formulas scrolls with no worse frames than
// the same notebook with none.

enum NotebookMathFixture {
    /// What notebooks ask for: fractions, roots, limits, matrices, aligned, cases, accents, colour.
    static let formulas: [String] = [
        #"\frac{a+b}{2}"#,
        #"\sqrt[3]{x^2+1}"#,
        #"\sum_{i=1}^{n} i^2 = \frac{n(n+1)(2n+1)}{6}"#,
        #"\int_0^\infty e^{-x^2}\,dx = \frac{\sqrt{\pi}}{2}"#,
        #"\lim_{x \to 0} \frac{\sin x}{x} = 1"#,
        #"\begin{pmatrix} a & b \\ c & d \end{pmatrix}"#,
        #"\begin{aligned} f(x) &= (x+1)^2 \\ &= x^2 + 2x + 1 \end{aligned}"#,
        #"|x| = \begin{cases} x & x \ge 0 \\ -x & x < 0 \end{cases}"#,
        #"\hat{y}_t = \alpha y_t + (1-\alpha)\hat{y}_{t-1}"#,
        #"\color{red}{x} + \textcolor{blue}{y} \in \mathbb{R}"#,
    ]
    static let unknown = #"\frobnicate{x}"#

    static func output(latex: String?, plain: String) -> String {
        let data = latex.map { "\"text/latex\": \(NotebookNavFixture.json("$$\($0)$$")), " } ?? ""
        return "{\"output_type\": \"display_data\", \"data\": {\(data)\"text/plain\": \(NotebookNavFixture.json(plain))}, \"metadata\": {}}"
    }

    static func code(_ id: String, _ count: Int, outputs: [String]) -> String {
        "{\"cell_type\": \"code\", \"id\": \"\(id)\", \"execution_count\": \(count), \"metadata\": {}, \"outputs\": [\(outputs.joined(separator: ", "))], \"source\": [\(NotebookNavFixture.json("display(Math(f\(count)))"))]}"
    }

    static func markdown(_ id: String, _ text: String) -> String {
        "{\"cell_type\": \"markdown\", \"id\": \"\(id)\", \"metadata\": {}, \"source\": [\(NotebookNavFixture.json(text))]}"
    }

    static func notebook(_ cells: [String]) -> String {
        "{\n \"cells\": [\n" + cells.joined(separator: ",\n")
            + "\n ],\n \"metadata\": {\"kernelspec\": {\"display_name\": \"Python 3\", \"language\": \"python\", \"name\": \"python3\"}, \"language_info\": {\"name\": \"python\"}},\n \"nbformat\": 4,\n \"nbformat_minor\": 5\n}\n"
    }

    static let tablePath = "math/table.ipynb"
    /// The Markdown cell: a formula in a line, one as a block, money and code left alone.
    static let prose = #"The model is $y = X\beta + \varepsilon$, fit by least squares:"# + "\n\n"
        + #"$$\hat{\beta} = (X^\top X)^{-1} X^\top y$$"# + "\n\nIt cost $5 to run; `price = $x$` stays code."

    /// The table: the Markdown cell, then one output per formula, then the unknown one.
    static var table: String {
        var cells = [markdown("prose", prose)]
        for (n, tex) in formulas.enumerated() { cells.append(code("f\(n)", n + 1, outputs: [output(latex: tex, plain: "<Math>")])) }
        cells.append(code("unknown", formulas.count + 1, outputs: [output(latex: unknown, plain: "<Math>")]))
        return notebook(cells)
    }

    static let withPath = "math/with.ipynb"
    static let withoutPath = "math/without.ipynb"

    /// 200 cells, a heading every tenth; 50 of them a formula (`math`), else the same plain text.
    static func long(math: Bool) -> String {
        var cells: [String] = []
        var formula = 0
        for i in 0..<200 {
            if i % 10 == 0 {
                cells.append(markdown("c\(i)", "## Section \(i / 10)\n" + (math ? #"Where $\sigma_\#(i)$ is the spread and $\mu$ the mean."# : "Where the spread and the mean are as above.")))
            } else if i % 4 == 1, formula < 45 {
                // Each a little different, as a notebook's are (none is already kept).
                let tex = formulas[formula % formulas.count] + #" + c_{\#(formula)}"#
                cells.append(code("c\(i)", i, outputs: [output(latex: math ? tex : nil, plain: tex)]))
                formula += 1
            } else {
                cells.append(code("c\(i)", i, outputs: ["{\"output_type\": \"stream\", \"name\": \"stdout\", \"text\": [\(NotebookNavFixture.json("rows: \(i * 37)\n")), \(NotebookNavFixture.json("done\n"))]}"]))
            }
        }
        return notebook(cells)
    }
}

/// Every formula of the table typeset in its output, the Markdown cell's two typeset and its
/// money and code left as text; the unknown command as written, saying it couldn't be.
final class NotebookMathTable: FilesStoryline {
    override class var tags: Set<Tag> { [.files] }
    override class var files: [(path: String, text: String)] { [(NotebookMathFixture.tablePath, NotebookMathFixture.table)] }

    override func steps() -> [any Step] {
        var steps = super.steps() + FileTabState.open(NotebookMathFixture.tablePath) + [
            Expect("the notebook in its renderer") { $0.app.workspace?.storyActiveRenderer == "notebook" },
            Expect("the formula in the line typeset") { _ in MathTypeset.typesetLately(#"y = X\beta + \varepsilon"#) },
            WaitForElement(.id(StoryID.Notebook.math(#"\hat{\beta} = (X^\top X)^{-1} X^\top y"#))),
            Snapshot("notebook-math-markdown"),
        ]
        for (n, tex) in NotebookMathFixture.formulas.enumerated() {
            steps += [
                Do("bring formula \(n) into view") { $0.app.workspace?.storyNotebookShow("f\(n)") },
                WaitForElement(.id(StoryID.Notebook.math(tex))),
            ]
            if n == 4 { steps.append(Snapshot("notebook-math-limits")) }
            if n == 7 { steps.append(Snapshot("notebook-math-matrices")) }
        }
        steps += [
            Snapshot("notebook-math-accents-colour"),
            Do("bring the unknown one into view") { $0.app.workspace?.storyNotebookShow("unknown") },
            WaitForElement(.id(StoryID.Notebook.mathUnrendered(NotebookMathFixture.unknown))),
            ExpectElement(.id(StoryID.Notebook.math(NotebookMathFixture.unknown)), .absent),
            Snapshot("notebook-math-unknown"),
        ]
        return steps
    }
}

/// The same 200-cell notebook with 45 formula outputs and 20 Markdown cells with math, and
/// without: opened and scrolled top to bottom and back, twice each. With math, no more dropped
/// frames than without (longer than 1.5 × the screen's usual frame, so a 30 Hz or 120 Hz screen
/// reads the same; two of slack for a busy Mac), p95 within 2 ms, and the single worst frame
/// within one 60 Hz frame (it moves by that between runs of the same notebook).
final class NotebookMathNav: FilesStoryline {
    override class var tags: Set<Tag> { [.files] }
    override class var files: [(path: String, text: String)] {
        [(NotebookMathFixture.withoutPath, NotebookMathFixture.long(math: false)), (NotebookMathFixture.withPath, NotebookMathFixture.long(math: true))]
    }

    final class Seen: @unchecked Sendable { var runs: [String: [DevNavProbe.Frames]] = [:] }

    /// Frames longer than 1.5 × the median one.
    static func dropped(_ frames: DevNavProbe.Frames) -> Int {
        let sorted = frames.ms.sorted()
        guard !sorted.isEmpty else { return 0 }
        let usual = sorted[sorted.count / 2]
        return sorted.filter { $0 > usual * 1.5 }.count
    }

    override func steps() -> [any Step] {
        super.steps() + [
            MeasureMathNotebook(path: NotebookMathFixture.withoutPath, name: "without"),
            MeasureMathNotebook(path: NotebookMathFixture.withPath, name: "with"),
            Expect("with math: no more dropped frames, p95 within 2 ms, worst within 16 ms", found: { story in
                let seen = story.stash(Seen.self) { Seen() }.runs
                return seen.sorted { $0.key < $1.key }.map { run in
                    "\(run.key): " + run.value.map { "\(Self.dropped($0)) dropped, p95 \(Int($0.p95)), worst \(Int($0.worst)) ms" }.joined(separator: "; ")
                }.joined(separator: " | ")
            }) { story in
                let seen = story.stash(Seen.self) { Seen() }.runs
                guard let with = seen["with"], let without = seen["without"], with.count == 2, without.count == 2 else { return false }
                return zip(with, without).allSatisfy { Self.dropped($0) <= Self.dropped($1) + 2 && $0.p95 <= $1.p95 + 2 && $0.worst <= $1.worst + 16 }
            },
        ]
    }
}

private struct MeasureMathNotebook: Step {
    let path: String
    let name: String
    var label: String { "Open and scroll the notebook \(name) math" }
    var timeout: Duration? { .seconds(180) }

    func run(_ story: StoryContext) async throws {
        guard let workspace = story.app.workspace else { throw StoryFailure.modelMissing("the workspace") }
        let opened = await DevNavProbe.open(workspace, ready: {
            workspace.storyActiveRenderer == "notebook" && (DevNavProbe.scrollPlace(workspace)?.height ?? 0) > 3000
        }) {
            workspace.storyOpenFile(path)
        }
        try await story.idle()
        var lines = ["open: \(opened.map { "\(NotebookNavFixture.f($0.ms)) ms, worst frame \(NotebookNavFixture.f($0.worst)) ms" } ?? "never settled")"]
        for pass in ["cold", "warm"] {
            let frames = await DevNavProbe.scroll(workspace, speed: 3000)
            try await story.idle()
            story.stash(NotebookMathNav.Seen.self) { NotebookMathNav.Seen() }.runs[name, default: []].append(frames)
            lines.append("scroll \(pass): \(Int(frames.px)) px, frames \(frames.frames), dropped \(NotebookMathNav.dropped(frames)), over 33 ms \(frames.over33), p95 \(NotebookNavFixture.f(frames.p95)) ms, worst \(NotebookNavFixture.f(frames.worst)) ms")
        }
        let text = lines.map { "\(story.name) \(name) \($0)" }.joined(separator: "\n") + "\n"
        print(text, terminator: "")
        let file = story.outputs.appendingPathComponent("\(story.name).nav.notes")
        let before = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        try (before + text).write(to: file, atomically: true, encoding: .utf8)
    }
}
