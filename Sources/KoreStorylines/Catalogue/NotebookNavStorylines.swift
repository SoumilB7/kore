import AppKit
import Foundation
import KoreUI

// Navigation numbers for a long notebook (P0: notebooks can be huge): a 500-cell notebook with a
// picture in every fifth cell, opened from the folder and scrolled top to bottom and back. This
// file builds on its own (no notebook UI names), so the same steps measure the read-only view
// it replaced. `NotebookNavEdit` adds typing and a run on the editable one.

enum NotebookNavFixture {
    static let path = "big/long.ipynb"
    static let cellCount = 500

    /// Ten line plots on white, each a little different, as PNGs.
    static let plots: [String] = (0..<10).map { n in
        let size = NSSize(width: 640, height: 260)
        let image = NSImage(size: size, flipped: false) { rect in
            NSColor.white.setFill()
            rect.fill()
            for series in 0..<2 {
                let path = NSBezierPath()
                for i in 0..<120 {
                    let x = 40 + CGFloat(i) * 4.8
                    let y = 80 + 60 * sin(CGFloat(i + n * 7 + series * 30) / 9) + CGFloat(i) * 0.5
                    if i == 0 { path.move(to: NSPoint(x: x, y: y)) } else { path.line(to: NSPoint(x: x, y: y)) }
                }
                (series == 0 ? NSColor.systemBlue : NSColor.systemOrange).setStroke()
                path.lineWidth = 1.5
                path.stroke()
            }
            return true
        }
        guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
            let png = rep.representation(using: .png, properties: [:])
        else { return "" }
        return png.base64EncodedString()
    }

    static func json(_ s: String) -> String {
        let data = try? JSONSerialization.data(withJSONObject: [s], options: [.fragmentsAllowed])
        return data.map { String(decoding: $0, as: UTF8.self).dropFirst().dropLast() }.map(String.init) ?? "\"\""
    }

    /// The notebook's text: Markdown headings every tenth cell, a plot every fifth, code with a
    /// few lines of output in the rest.
    static var text: String {
        var cells: [String] = []
        for i in 0..<cellCount {
            let id = "\"id\": \"c\(i)\""
            if i % 10 == 0 {
                cells.append("{\"cell_type\": \"markdown\", \(id), \"metadata\": {}, \"source\": [\(json("## Section \(i / 10)\n")), \(json("Notes for section \(i / 10): what the next cells load, fit and plot."))]}")
            } else if i % 5 == 1 {
                let output = "{\"output_type\": \"display_data\", \"data\": {\"image/png\": \(json(plots[i % plots.count])), \"text/plain\": [\"<Figure size 640x260>\"]}, \"metadata\": {}}"
                cells.append("{\"cell_type\": \"code\", \(id), \"execution_count\": \(i), \"metadata\": {}, \"outputs\": [\(output)], \"source\": [\(json("ax = frame_\(i).plot(figsize=(7, 3))\n")), \(json("plt.show()"))]}")
            } else {
                let output = "{\"output_type\": \"stream\", \"name\": \"stdout\", \"text\": [\(json("rows: \(i * 37)\n")), \(json("mean: \(Double(i) * 1.5)\n")), \(json("done\n"))]}"
                cells.append("{\"cell_type\": \"code\", \(id), \"execution_count\": \(i), \"metadata\": {}, \"outputs\": [\(output)], \"source\": [\(json("frame_\(i) = load(\"part-\(i).parquet\")\n")), \(json("frame_\(i) = frame_\(i).dropna()\n")), \(json("print(\"rows:\", len(frame_\(i)))"))]}")
            }
        }
        return "{\n \"cells\": [\n" + cells.joined(separator: ",\n") + "\n ],\n \"metadata\": {\"kernelspec\": {\"display_name\": \"Python 3\", \"language\": \"python\", \"name\": \"python3\"}, \"language_info\": {\"name\": \"python\", \"file_extension\": \".py\"}},\n \"nbformat\": 4,\n \"nbformat_minor\": 5\n}\n"
    }

    @MainActor static func f(_ v: Double) -> String { String(format: "%.1f", v) }

    /// Opens the notebook, then scrolls it top to bottom and back at 3000 px/s: the lines for
    /// the report.
    @MainActor static func openAndScroll(_ story: StoryContext) async throws -> [String] {
        guard let workspace = story.app.workspace else { throw StoryFailure.modelMissing("the workspace") }
        var lines: [String] = []
        // Ready once the notebook's column is laid out (taller than a few screens).
        let opened = await DevNavProbe.open(workspace, ready: {
            workspace.storyActiveRenderer == "notebook" && (DevNavProbe.scrollPlace(workspace)?.height ?? 0) > 3000
        }) {
            workspace.storyOpenFile(path)
        }
        try await story.idle()
        lines.append("open: \(opened.map { "\(f($0.ms)) ms, worst frame \(f($0.worst)) ms" } ?? "never settled")")
        let down = await DevNavProbe.scroll(workspace, speed: 3000)
        try await story.idle()
        lines.append("scroll top↔bottom 3000 px/s: \(Int(down.px)) px, frames \(down.frames), over 33 ms \(down.over33), p95 \(f(down.p95)) ms, worst \(f(down.worst)) ms")
        let again = await DevNavProbe.scroll(workspace, speed: 3000)
        try await story.idle()
        lines.append("scroll again (warm): \(Int(again.px)) px, frames \(again.frames), over 33 ms \(again.over33), p95 \(f(again.p95)) ms, worst \(f(again.worst)) ms")
        return lines
    }

    @MainActor static func report(_ story: StoryContext, _ lines: [String]) throws {
        let text = lines.map { "\(story.name) \($0)" }.joined(separator: "\n") + "\n"
        print(text, terminator: "")
        try text.write(to: story.outputs.appendingPathComponent("\(story.name).nav.notes"), atomically: true, encoding: .utf8)
    }
}

/// The 500-cell notebook opened and scrolled: open time, scroll frames.
final class NotebookNavRead: FilesStoryline {
    override class var tags: Set<Tag> { [.files] }
    override class var files: [(path: String, text: String)] { [(NotebookNavFixture.path, NotebookNavFixture.text)] }

    override func steps() -> [any Step] {
        super.steps() + [MeasureNotebookRead()]
    }
}

private struct MeasureNotebookRead: Step {
    var label: String { "Measure opening and scrolling a 500-cell notebook" }
    var timeout: Duration? { .seconds(240) }

    func run(_ story: StoryContext) async throws {
        try NotebookNavFixture.report(story, try await NotebookNavFixture.openAndScroll(story))
    }
}
