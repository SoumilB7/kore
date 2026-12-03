import Foundation
import KoreCore

/// The model, effort and mode a session last ran with, as its own files say: what a copy or move
/// of a chat whose tab is closed carries (an open tab says its own). Claude keeps them on its main
/// rows (an assistant's `message.model` and `effort`, a user's `permissionMode`), Codex on each
/// `turn_context`. Read back from the end, as far as they're found: a session can be hundreds of MB.
package struct SessionSettings: Equatable, Sendable {
    package var model: String?
    package var effort: String?
    package var mode: String?
    /// Codex's Plan, beside its mode.
    package var plan: Bool?

    package init(model: String? = nil, effort: String? = nil, mode: String? = nil, plan: Bool? = nil) {
        self.model = model
        self.effort = effort
        self.mode = mode
        self.plan = plan
    }

    /// Read no further back than this from the end.
    package static let reach: UInt64 = 32 * 1024 * 1024
    static let chunk = 512 * 1024

    /// The last settings in `file`, a Claude transcript or a Codex rollout; empty when it says none
    /// or isn't a regular file. Opened as `FileBytes` opens (never blocking on a FIFO), and read
    /// back a chunk at a time only until each setting is settled. Blocking IO: off the main actor.
    package static func last(provider: String, file: URL) -> SessionSettings {
        guard var end = FileBytes.size(file).map(UInt64.init) else { return SessionSettings() }
        var scan = Scan(codex: provider == ProviderDescriptor.codex.id)
        let floor = end > reach ? end - reach : 0
        var carry = Data()
        while end > floor {
            let start = max(floor, end > UInt64(chunk) ? end - UInt64(chunk) : 0)
            guard let read = FileBytes.range(file, offset: start, count: Int(end - start)) else { break }
            end = start
            var lines = (read + carry).split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
            // The first line may begin in the bytes before: it waits for them.
            carry = end > floor ? Data(lines.removeFirst()) : Data()
            for line in lines.reversed() where !line.isEmpty {
                if scan.take(Data(line)) { return scan.found }
            }
        }
        return scan.found
    }

    private static let assistant = Data(#""assistant""#.utf8)
    private static let user = Data(#""user""#.utf8)
    private static let turnContext = Data(#""turn_context""#.utf8)
    /// User rows the CLI writes itself, never with a mode: a local command, its output, an interrupt.
    private static let written = ["<command-name>", "<local-command", "[Request interrupted"]

    /// The newest rows, read backward; each setting is settled once the one row that says it is
    /// passed, said or not (an older CLI writes no effort or mode: the scan doesn't go looking).
    private struct Scan {
        let codex: Bool
        var found = SessionSettings()
        var modelSettled = false
        var modeSettled = false

        /// True once every setting is settled.
        mutating func take(_ line: Data) -> Bool {
            codex ? codexRow(line) : claudeRow(line)
        }

        /// Model and effort from the newest main assistant row; the mode from the newest prompt
        /// (a sub-agent's rows, `isSidechain`, run its own model; a tool result says no mode).
        private mutating func claudeRow(_ line: Data) -> Bool {
            guard line.range(of: assistant) != nil || line.range(of: user) != nil, let row = try? JSONValue.parse(line),
                row["isSidechain"]?.bool != true
            else { return false }
            switch row["type"]?.string {
            case "assistant" where !modelSettled:
                guard let model = row["message"]?["model"]?.string, model != "<synthetic>" else { break }
                found.model = model
                found.effort = row["effort"]?.string
                modelSettled = true
            case "user" where !modeSettled:
                if let mode = row["permissionMode"]?.string {
                    found.mode = mode
                    modeSettled = true
                } else if SessionSettings.prompt(row) {
                    modeSettled = true
                }
            default:
                break
            }
            return modelSettled && modeSettled
        }

        /// The newest `turn_context` says them all.
        private mutating func codexRow(_ line: Data) -> Bool {
            guard line.range(of: turnContext) != nil, let row = try? JSONValue.parse(line), row["type"]?.string == "turn_context" else { return false }
            let payload = row["payload"] ?? .null
            found.model = payload["model"]?.string
            found.effort = payload["effort"]?.string ?? payload["reasoning_effort"]?.string
            if let settings = CodexTurnSettings(payload) {
                found.mode = settings.permissions.rawValue
                found.plan = settings.plan
            }
            return true
        }
    }

    /// A user row someone sent: not the CLI's own (meta, a compact summary, a tool's result, a
    /// command's lines).
    private static func prompt(_ row: JSONValue) -> Bool {
        guard row["isMeta"]?.bool != true, row["isCompactSummary"]?.bool != true else { return false }
        let content = row["message"]?["content"]
        let text: String
        if let string = content?.string {
            text = string
        } else if let parts = content?.array {
            if parts.contains(where: { $0["type"]?.string == "tool_result" }) { return false }
            text = parts.first { $0["type"]?.string == "text" }?["text"]?.string ?? ""
        } else {
            return false
        }
        return !written.contains { text.hasPrefix($0) }
    }
}
