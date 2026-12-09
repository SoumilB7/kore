#if canImport(Darwin)
import Foundation

package struct Notebook: Hashable, Sendable {
    package var cells: [NotebookCell]
    package var metadata: [String: NotebookJSON]
    package var nbformat: Int
    var nbformatMinor: Int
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

    package func data() -> Data {
        var top = rest
        top["cells"] = .array(cells.map { $0.json(withID: nbformatMinor >= 5) })
        top["metadata"] = .object(metadata)
        top["nbformat"] = .int(nbformat)
        top["nbformat_minor"] = .int(nbformatMinor)
        return Data((NotebookJSON.object(top).pythonJSON() + "\n").utf8)
    }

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

    package func index(of id: String) -> Int? { cells.firstIndex { $0.id == id } }
}

package struct NotebookCell: Identifiable, Hashable, Sendable {
    package enum Kind: String, Hashable, Sendable { case code, markdown, raw }

    private var raw: [String: NotebookJSON]
    private var parsedOutputs: [NotebookOutput]
    package let id: String
    private let savedID: Bool

    package init(json: [String: NotebookJSON]) throws {
        guard let type = json["cell_type"]?.string, Kind(rawValue: type) != nil else {
            throw Notebook.ReadError(description: "a cell has no known cell_type")
        }
        raw = json
        parsedOutputs = (json["outputs"]?.array ?? []).compactMap(NotebookOutput.init(json:))
        if let id = json["id"]?.string, !id.isEmpty { self.id = id; savedID = true } else { id = Self.newID(); savedID = false }
    }

    package static func new(_ kind: Kind, source: String = "") -> NotebookCell {
        var raw: [String: NotebookJSON] = ["cell_type": .string(kind.rawValue), "metadata": .object([:]), "source": .lines(source)]
        if kind == .code { raw["outputs"] = .array([]); raw["execution_count"] = .null }
        return try! NotebookCell(json: raw)
    }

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

    package var outputs: [NotebookOutput] {
        get { parsedOutputs }
        set {
            guard kind == .code, newValue != parsedOutputs else { return }
            raw["outputs"] = .array(newValue.map(\.json))
            parsedOutputs = newValue
        }
    }

    package var executionCount: Int? {
        get { raw["execution_count"]?.int }
        set { if kind == .code, newValue != executionCount { raw["execution_count"] = newValue.map { .int($0) } ?? .null } }
    }

    package var metadata: [String: NotebookJSON] {
        get { raw["metadata"]?.object ?? [:] }
        set { raw["metadata"] = .object(newValue) }
    }

    package var sourceHidden: Bool {
        get { metadata["jupyter"]?["source_hidden"]?.bool ?? false }
        set { setJupyterFlag("source_hidden", newValue) }
    }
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

package struct MimeBundle: Hashable, Sendable {
    package var items: [String: NotebookJSON]

    package init(_ items: [String: NotebookJSON]) { self.items = items }

    package func text(_ mime: String) -> String? { items[mime]?.text }

    package var richest: String? {
        Self.order.first { items[$0] != nil } ?? items.keys.sorted().first
    }
    package static let order = [
        "application/vnd.jupyter.widget-view+json", "application/javascript", "text/html", "image/svg+xml",
        "image/png", "image/jpeg", "image/gif", "text/markdown", "text/latex", "application/json", "text/plain",
    ]

    static func splitsLines(_ mime: String) -> Bool {
        mime.hasPrefix("text/") || mime == "application/javascript" || mime == "image/svg+xml"
    }

    var json: NotebookJSON {
        .object(items.reduce(into: [:]) { out, item in
            if Self.splitsLines(item.key), let s = item.value.text { out[item.key] = .lines(s) } else { out[item.key] = item.value }
        })
    }
}

package enum NotebookOutput: Hashable, Sendable {
    case stream(name: String, text: String)
    case display(MimeBundle, metadata: [String: NotebookJSON], displayID: String?)
    case result(count: Int?, MimeBundle, metadata: [String: NotebookJSON])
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
