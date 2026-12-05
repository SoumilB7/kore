#if canImport(Darwin)  // Kore's notebooks run on the Mac; kore-host (Linux) has none
import Foundation

/// A Jupyter notebook (nbformat 4.x), read from and written to its .ipynb by Kore itself, byte for
/// byte as Jupyter writes it: a notebook Jupyter saved and Kore saves unchanged is the same file.
/// Each cell keeps the JSON it was read from; only what's edited is rewritten, in nbformat's form.
package struct Notebook: Hashable, Sendable {
    package var cells: [NotebookCell]
    /// The notebook's `metadata` (kernelspec, language_info, widgets, …), kept whole.
    package var metadata: [String: NotebookJSON]
    package var nbformat: Int
    package var nbformatMinor: Int
    /// Top-level keys nbformat doesn't name, kept as read.
    private var rest: [String: NotebookJSON]

    package struct ReadError: Error, CustomStringConvertible {
        package let description: String
    }

    package init(cells: [NotebookCell] = [], metadata: [String: NotebookJSON] = [:], nbformat: Int = 4, nbformatMinor: Int = 5) {
        self.cells = cells
        self.metadata = metadata
        self.nbformat = nbformat
        self.nbformatMinor = nbformatMinor
        rest = [:]
    }

    /// A new notebook for a kernel: one empty code cell, the kernel named in its metadata.
    package static func new(kernel: KernelSpecInfo?) -> Notebook {
        var nb = Notebook(cells: [.new(.code)])
        if let kernel { nb.kernel = kernel }
        return nb
    }

    package init(data: Data) throws {
        let json: NotebookJSON
        do { json = try NotebookJSON.parse(data) } catch { throw ReadError(description: "\(error)") }
        guard var top = json.object else { throw ReadError(description: "not a notebook: the file isn't a JSON object") }
        guard let major = top["nbformat"]?.int else { throw ReadError(description: "not a notebook: no nbformat") }
        guard major == 4 else { throw ReadError(description: "nbformat \(major) notebooks aren't supported (only 4.x)") }
        nbformat = major
        nbformatMinor = top["nbformat_minor"]?.int ?? 0
        metadata = top["metadata"]?.object ?? [:]
        guard let list = top["cells"]?.array else { throw ReadError(description: "not a notebook: no cells") }
        cells = try list.enumerated().map { index, cell in
            guard let object = cell.object else { throw ReadError(description: "cell \(index + 1) isn't an object") }
            return try NotebookCell(json: object)
        }
        for key in ["cells", "metadata", "nbformat", "nbformat_minor"] { top[key] = nil }
        rest = top
    }

    /// The .ipynb's bytes: nbformat's `writes` (sorted keys, one-space indent, UTF-8, a newline).
    package func data() -> Data {
        var top = rest
        top["cells"] = .array(cells.map { $0.json(withID: nbformatMinor >= 5) })
        top["metadata"] = .object(metadata)
        top["nbformat"] = .int(nbformat)
        top["nbformat_minor"] = .int(nbformatMinor)
        return Data((NotebookJSON.object(top).pythonJSON() + "\n").utf8)
    }

    /// The kernel the notebook names (`metadata.kernelspec`).
    package var kernel: KernelSpecInfo? {
        get {
            guard let spec = metadata["kernelspec"]?.object, let name = spec["name"]?.string else { return nil }
            return KernelSpecInfo(name: name, displayName: spec["display_name"]?.string ?? name,
                                  language: spec["language"]?.string ?? metadata["language_info"]?["name"]?.string ?? "")
        }
        set {
            guard let k = newValue else { metadata["kernelspec"] = nil; return }
            var spec = metadata["kernelspec"]?.object ?? [:]
            spec["name"] = .string(k.name)
            spec["display_name"] = .string(k.displayName)
            if !k.language.isEmpty { spec["language"] = .string(k.language) }
            metadata["kernelspec"] = .object(spec)
        }
    }

    /// The cell with this id.
    package func index(of id: String) -> Int? { cells.firstIndex { $0.id == id } }
}

/// One cell. `id` is the cell's nbformat id (4.5+); notebooks before 4.5 get one for this session
/// that isn't written.
package struct NotebookCell: Identifiable, Hashable, Sendable {
    package enum Kind: String, Hashable, Sendable { case code, markdown, raw }

    /// The cell's JSON as read; the typed properties read and write it.
    private var raw: [String: NotebookJSON]
    /// `outputs` parsed once (on read and on each change), not at every look.
    private var parsedOutputs: [NotebookOutput]
    package let id: String
    /// Whether `id` came from the file (and so is written back).
    private let savedID: Bool

    package init(json: [String: NotebookJSON]) throws {
        guard let type = json["cell_type"]?.string, Kind(rawValue: type) != nil else {
            throw Notebook.ReadError(description: "a cell has no known cell_type")
        }
        raw = json
        parsedOutputs = (json["outputs"]?.array ?? []).compactMap(NotebookOutput.init(json:))
        if let id = json["id"]?.string, !id.isEmpty { self.id = id; savedID = true } else { id = Self.newID(); savedID = false }
    }

    /// A new, empty cell.
    package static func new(_ kind: Kind, source: String = "") -> NotebookCell {
        var raw: [String: NotebookJSON] = ["cell_type": .string(kind.rawValue), "metadata": .object([:]), "source": .lines(source)]
        if kind == .code { raw["outputs"] = .array([]); raw["execution_count"] = .null }
        // The id is synthesized, so `json(withID:)` writes it only where the format has ids (4.5+).
        return try! NotebookCell(json: raw)
    }

    /// nbformat's `random_cell_id`: eight hex digits.
    package static func newID() -> String { String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(8)) }

    package var kind: Kind {
        get { Kind(rawValue: raw["cell_type"]?.string ?? "") ?? .raw }
        set {
            guard newValue != kind else { return }
            raw["cell_type"] = .string(newValue.rawValue)
            if newValue == .code {
                raw["outputs"] = raw["outputs"] ?? .array([])
                raw["execution_count"] = raw["execution_count"] ?? .null
                raw["attachments"] = nil
            } else {
                raw["outputs"] = nil
                raw["execution_count"] = nil
            }
            parsedOutputs = (raw["outputs"]?.array ?? []).compactMap(NotebookOutput.init(json:))
        }
    }

    package var source: String {
        get { raw["source"]?.text ?? "" }
        set { if newValue != source { raw["source"] = .lines(newValue) } }
    }

    /// Code cells only: [] for the rest.
    package var outputs: [NotebookOutput] {
        get { parsedOutputs }
        set {
            guard kind == .code, newValue != parsedOutputs else { return }
            raw["outputs"] = .array(newValue.map(\.json))
            parsedOutputs = newValue
        }
    }

    /// `[n]` in the gutter; nil before it ran.
    package var executionCount: Int? {
        get { raw["execution_count"]?.int }
        set { if kind == .code, newValue != executionCount { raw["execution_count"] = newValue.map { .int($0) } ?? .null } }
    }

    package var metadata: [String: NotebookJSON] {
        get { raw["metadata"]?.object ?? [:] }
        set { raw["metadata"] = .object(newValue) }
    }

    /// Folded input (`metadata.jupyter.source_hidden`), as VS Code and JupyterLab save it.
    package var sourceHidden: Bool {
        get { metadata["jupyter"]?["source_hidden"]?.bool ?? false }
        set { setJupyterFlag("source_hidden", newValue) }
    }
    /// Folded outputs (`metadata.jupyter.outputs_hidden`).
    package var outputsHidden: Bool {
        get { metadata["jupyter"]?["outputs_hidden"]?.bool ?? false }
        set { setJupyterFlag("outputs_hidden", newValue) }
    }

    private mutating func setJupyterFlag(_ key: String, _ on: Bool) {
        var meta = metadata
        var jupyter = meta["jupyter"]?.object ?? [:]
        jupyter[key] = on ? .bool(true) : nil
        meta["jupyter"] = jupyter.isEmpty ? nil : .object(jupyter)
        metadata = meta
    }

    func json(withID: Bool) -> NotebookJSON {
        var out = raw
        if withID && !savedID { out["id"] = .string(id) }
        if !withID && !savedID { out["id"] = nil }
        return .object(out)
    }
}

/// A MIME bundle (`data`): the same content in several types; a renderer picks the richest.
package struct MimeBundle: Hashable, Sendable {
    package var items: [String: NotebookJSON]

    package init(_ items: [String: NotebookJSON]) { self.items = items }

    /// The text of a type (lists of lines joined).
    package func text(_ mime: String) -> String? { items[mime]?.text }

    /// The richest type present, in Jupyter's and VS Code's order.
    package var richest: String? {
        Self.order.first { items[$0] != nil } ?? items.keys.sorted().first
    }
    package static let order = [
        "application/vnd.jupyter.widget-view+json", "application/javascript", "text/html", "image/svg+xml",
        "image/png", "image/jpeg", "image/gif", "text/markdown", "text/latex", "application/json", "text/plain",
    ]

    /// A type nbformat writes as a list of lines (`text/*`, JavaScript, SVG).
    static func splitsLines(_ mime: String) -> Bool {
        mime.hasPrefix("text/") || mime == "application/javascript" || mime == "image/svg+xml"
    }

    /// As nbformat writes it.
    var json: NotebookJSON {
        .object(items.reduce(into: [:]) { out, item in
            if Self.splitsLines(item.key), let s = item.value.text { out[item.key] = .lines(s) } else { out[item.key] = item.value }
        })
    }
}

/// One output, as saved in the notebook (and as a kernel sends it).
package enum NotebookOutput: Hashable, Sendable {
    /// stdout or stderr text (carriage returns already applied when it came from a kernel).
    case stream(name: String, text: String)
    /// `display_data`; `displayID` (live only, never saved) names it for `update_display_data`.
    case display(MimeBundle, metadata: [String: NotebookJSON], displayID: String?)
    /// `execute_result`: the cell's value.
    case result(count: Int?, MimeBundle, metadata: [String: NotebookJSON])
    /// An exception: the traceback lines carry ANSI colours.
    case error(name: String, value: String, traceback: [String])

    init?(json: NotebookJSON) {
        guard let o = json.object, let type = o["output_type"]?.string else { return nil }
        let data = MimeBundle(o["data"]?.object ?? [:])
        let meta = o["metadata"]?.object ?? [:]
        switch type {
        case "stream": self = .stream(name: o["name"]?.string ?? "stdout", text: o["text"]?.text ?? "")
        case "display_data": self = .display(data, metadata: meta, displayID: nil)
        case "execute_result": self = .result(count: o["execution_count"]?.int, data, metadata: meta)
        case "error":
            self = .error(name: o["ename"]?.string ?? "", value: o["evalue"]?.string ?? "",
                          traceback: (o["traceback"]?.array ?? []).compactMap(\.string))
        default: return nil
        }
    }

    /// As nbformat writes it (no `transient`).
    var json: NotebookJSON {
        switch self {
        case .stream(let name, let text):
            .object(["output_type": .string("stream"), "name": .string(name), "text": .lines(text)])
        case .display(let data, let meta, _):
            .object(["output_type": .string("display_data"), "data": data.json, "metadata": .object(meta)])
        case .result(let count, let data, let meta):
            .object(["output_type": .string("execute_result"), "execution_count": count.map { .int($0) } ?? .null,
                     "data": data.json, "metadata": .object(meta)])
        case .error(let name, let value, let traceback):
            .object(["output_type": .string("error"), "ename": .string(name), "evalue": .string(value),
                     "traceback": .array(traceback.map { .string($0) })])
        }
    }
}
#endif
