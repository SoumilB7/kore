import Foundation
import KoreCore

package struct SessionSettings: Equatable, Sendable {
    package var model: String?
    package var effort: String?
    package var mode: String?
    package var plan: Bool?

    package init(model: String? = nil, effort: String? = nil, mode: String? = nil, plan: Bool? = nil) {
        self.model = model
        self.effort = effort
        self.mode = mode
        self.plan = plan
    }

    package static let reach: UInt64 = 32 * 1024 * 1024
    static let chunk = 512 * 1024

    // Open without blocking on a FIFO, and do this blocking IO off the main actor.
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
    private static let written = ["<command-name>", "<local-command", "[Request interrupted"]

    private struct Scan {
        let codex: Bool
        var found = SessionSettings()
        var modelSettled = false
        var modeSettled = false

        mutating func take(_ line: Data) -> Bool {
            codex ? codexRow(line) : claudeRow(line)
        }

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
