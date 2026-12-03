#if canImport(Darwin)  // Kore's notebooks run on the Mac; kore-host (Linux) has none
import Foundation

/// Jupyter's kernel messaging protocol (5.3) as jupyter_server's WebSocket carries it: one JSON
/// object per frame with `channel` (shell, iopub, stdin, control), `header`, `parent_header`,
/// `metadata`, `content`, `buffers`. Pure: frames in, `KernelEvent`s and state out, so tests run on
/// recorded frames with no kernel.
package enum KernelProtocol {
    /// One frame from the socket.
    package struct Frame: Sendable, Hashable {
        package let channel: String
        package let msgType: String
        package let msgID: String
        /// The request this answers (`parent_header.msg_id`); nil for unsolicited messages.
        package let parentID: String?
        package let content: [String: NotebookJSON]
        package let metadata: [String: NotebookJSON]

        package init?(_ data: Data) {
            guard let top = (try? NotebookJSON.parse(data))?.object else { return nil }
            let header = top["header"]?.object ?? [:]
            guard let type = header["msg_type"]?.string ?? top["msg_type"]?.string else { return nil }
            channel = top["channel"]?.string ?? ""
            msgType = type
            msgID = header["msg_id"]?.string ?? ""
            let parent = top["parent_header"]?.object?["msg_id"]?.string
            parentID = parent?.isEmpty == false ? parent : nil
            content = top["content"]?.object ?? [:]
            metadata = top["metadata"]?.object ?? [:]
        }
    }

    /// A request frame for the socket.
    package static func request(_ msgType: String, content: [String: NotebookJSON], channel: String = "shell",
                                session: String, msgID: String = UUID().uuidString.lowercased(),
                                parentID: String? = nil, date: Date = Date()) -> (id: String, data: Data) {
        var parent: [String: NotebookJSON] = [:]
        if let parentID { parent["msg_id"] = .string(parentID) }
        let frame: NotebookJSON = .object([
            "channel": .string(channel),
            "header": .object([
                "msg_id": .string(msgID), "msg_type": .string(msgType), "session": .string(session),
                "username": .string("kore"), "version": .string("5.3"),
                "date": .string(ISO8601DateFormatter().string(from: date)),
            ]),
            "parent_header": .object(parent), "metadata": .object([:]), "content": .object(content), "buffers": .array([]),
        ])
        return (msgID, Data(frame.pythonJSON().utf8))
    }

    /// `execute_request` for a cell: stdin allowed (input()), stop on error (Run All stops at a failure).
    package static func execute(_ code: String, session: String, silent: Bool = false,
                                userExpressions: [String: String] = [:]) -> (id: String, data: Data) {
        request("execute_request", content: [
            "code": .string(code), "silent": .bool(silent), "store_history": .bool(!silent),
            "user_expressions": .object(userExpressions.mapValues { .string($0) }),
            "allow_stdin": .bool(!silent), "stop_on_error": .bool(!silent),
        ], session: session)
    }

    /// The `KernelEvent`s one frame gives the execution `parentID`. Widget and state frames give
    /// none (see `widgetChange`, `state`).
    package static func events(_ f: Frame, for parentID: String) -> [KernelEvent] {
        guard f.parentID == parentID else { return [] }
        let c = f.content
        switch f.msgType {
        case "execute_input": return [.started(executionCount: c["execution_count"]?.int)]
        case "stream": return [.output(.stream(name: c["name"]?.string ?? "stdout", text: c["text"]?.text ?? ""))]
        case "display_data":
            return [.output(.display(MimeBundle(c["data"]?.object ?? [:]), metadata: c["metadata"]?.object ?? [:],
                                     displayID: c["transient"]?["display_id"]?.string))]
        case "update_display_data":
            guard let id = c["transient"]?["display_id"]?.string else { return [] }
            return [.updateDisplay(id: id, MimeBundle(c["data"]?.object ?? [:]), metadata: c["metadata"]?.object ?? [:])]
        case "execute_result":
            return [.output(.result(count: c["execution_count"]?.int, MimeBundle(c["data"]?.object ?? [:]), metadata: c["metadata"]?.object ?? [:]))]
        case "error":
            return [.output(.error(name: c["ename"]?.string ?? "", value: c["evalue"]?.string ?? "",
                                   traceback: (c["traceback"]?.array ?? []).compactMap(\.string)))]
        case "clear_output": return [.clearOutput(wait: c["wait"]?.bool ?? false)]
        case "input_request": return [.inputRequest(prompt: c["prompt"]?.string ?? "", password: c["password"]?.bool ?? false)]
        default: return []
        }
    }

    /// `execute_reply`'s status and count; nil for any other frame.
    package static func reply(_ f: Frame, for parentID: String) -> (ExecutionStatus, Int?)? {
        guard f.parentID == parentID, f.msgType == "execute_reply" else { return nil }
        let status: ExecutionStatus = switch f.content["status"]?.string {
        case "ok": .ok
        case "aborted": .aborted
        default: .error
        }
        return (status, f.content["execution_count"]?.int)
    }

    /// Whether this frame is the kernel going idle after `parentID` (the end of its outputs).
    package static func isIdle(_ f: Frame, after parentID: String) -> Bool {
        f.msgType == "status" && f.parentID == parentID && f.content["execution_state"]?.string == "idle"
    }

    /// The kernel's own state, from iopub `status` frames.
    package static func state(_ f: Frame) -> KernelState? {
        guard f.msgType == "status" else { return nil }
        switch f.content["execution_state"]?.string {
        case "busy": return .busy
        case "idle": return .idle
        case "starting": return .starting
        case "restarting": return .restarting
        case "dead": return .dead(nil)
        default: return nil
        }
    }

    /// A widget comm change, for `WidgetStore`.
    package enum WidgetChange: Hashable, Sendable {
        case open(commID: String, modelName: String, state: [String: NotebookJSON])
        case update(commID: String, state: [String: NotebookJSON])
        case close(commID: String)
    }

    package static func widgetChange(_ f: Frame) -> WidgetChange? {
        let c = f.content
        guard let comm = c["comm_id"]?.string else { return nil }
        switch f.msgType {
        case "comm_open":
            guard c["target_name"]?.string == "jupyter.widget" else { return nil }
            let state = c["data"]?["state"]?.object ?? [:]
            return .open(commID: comm, modelName: state["_model_name"]?.string ?? "", state: state)
        case "comm_msg":
            let data = c["data"]?.object ?? [:]
            guard ["update", "echo_update"].contains(data["method"]?.string ?? "") else { return nil }
            return .update(commID: comm, state: data["state"]?.object ?? [:])
        case "comm_close": return .close(commID: comm)
        default: return nil
        }
    }

    /// Applies a widget change to the store.
    @MainActor
    package static func apply(_ change: WidgetChange, to store: WidgetStore) {
        switch change {
        case .open(let id, let name, let state): store.open(commID: id, modelName: name, state: state)
        case .update(let id, let state): store.update(commID: id, state: state)
        case .close(let id): store.close(commID: id)
        }
    }

    /// Code that defines the Variables pane's reader in the kernel (Python only), and the
    /// expression that returns its rows as JSON.
    package static let variablesSetup = """
        def __kore_variables():
            import json
            ip = get_ipython()
            hidden = set(ip.user_ns_hidden)
            rows = []
            for name, value in list(ip.user_ns.items()):
                if name.startswith('_') or name in hidden or callable(value) or type(value).__name__ == 'module':
                    continue
                kind = type(value).__name__
                try:
                    shape = getattr(value, 'shape', None)
                    size = str(tuple(shape)) if shape is not None else (str(len(value)) if hasattr(value, '__len__') and not isinstance(value, str) else None)
                except Exception:
                    size = None
                try:
                    text = repr(value)
                except Exception as e:
                    text = '<%s>' % type(e).__name__
                text = ' '.join(text.split())[:200]
                rows.append([name, kind, size, text])
            return json.dumps(rows)
        """
    package static let variablesExpression = "__kore_variables()"

    /// Code defining the CSV reader for "Open in the grid", and the expression for one variable.
    package static let csvSetup = """
        def __kore_csv(name, limit=10000):
            value = get_ipython().user_ns[name]
            if not hasattr(value, 'to_csv'):
                raise TypeError('%s is a %s, not a table' % (name, type(value).__name__))
            return value.head(limit).to_csv() if hasattr(value, 'head') else value.to_csv()
        """
    package static func csvExpression(_ name: String) -> String {
        "__kore_csv(\(NotebookJSON.string(name).pythonJSON()))"
    }

    /// A `user_expressions` answer's string value, or its error in one line.
    package static func expressionString(_ f: Frame, key: String) -> Result<String, NotebookEngineError>? {
        guard f.msgType == "execute_reply", let v = f.content["user_expressions"]?[key] else { return nil }
        if v["status"]?.string != "ok" {
            return .failure(NotebookEngineError("\(v["ename"]?.string ?? "Error"): \(v["evalue"]?.string ?? "")"))
        }
        guard let repr = v["data"]?["text/plain"]?.text, let s = pythonStringLiteral(repr) else { return .failure(NotebookEngineError("The kernel's answer wasn't text.")) }
        return .success(s)
    }

    /// The Variables pane's rows from the `user_expressions` answer in `execute_reply`.
    package static func variables(_ f: Frame) -> [KernelVariable]? {
        guard f.msgType == "execute_reply", let v = f.content["user_expressions"]?["rows"],
              v["status"]?.string == "ok", let repr = v["data"]?["text/plain"]?.text else { return nil }
        // text/plain is the repr of the JSON string: '...' with Python's escapes.
        guard let json = pythonStringLiteral(repr), let rows = (try? NotebookJSON.parse(Data(json.utf8)))?.array else { return nil }
        return rows.compactMap { row in
            guard let r = row.array, r.count == 4, let name = r[0].string, let type = r[1].string else { return nil }
            return KernelVariable(name: name, type: type, size: r[2].string, value: r[3].string ?? "", isDataFrame: type == "DataFrame")
        }
    }

    /// The value of a Python string literal (`'…'` or `"…"`), as `repr(str)` writes it.
    package static func pythonStringLiteral(_ s: String) -> String? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.count >= 2, let q = t.first, q == "'" || q == "\"", t.last == q else { return nil }
        var out = ""
        var it = t.dropFirst().dropLast().makeIterator()
        while let c = it.next() {
            guard c == "\\" else { out.append(c); continue }
            guard let e = it.next() else { break }
            switch e {
            case "n": out.append("\n")
            case "t": out.append("\t")
            case "r": out.append("\r")
            case "\\": out.append("\\")
            case "'": out.append("'")
            case "\"": out.append("\"")
            case "x", "u", "U":
                let n = e == "x" ? 2 : e == "u" ? 4 : 8
                var hex = ""
                for _ in 0..<n { if let h = it.next() { hex.append(h) } }
                if let v = UInt32(hex, radix: 16), let u = Unicode.Scalar(v) { out.unicodeScalars.append(u) }
            default: out.append("\\"); out.append(e)
            }
        }
        return out
    }
}
#endif
