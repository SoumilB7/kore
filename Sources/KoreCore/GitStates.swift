import Foundation

extension GitStatus {
    public static func prefix(of folder: URL) async -> String? {
        guard let info = await Git.run(["rev-parse", "--show-prefix"], in: folder), info.status == 0 else { return nil }
        return info.output.trimmingCharacters(in: .newlines)
    }

    public static func states(in folder: URL, prefix: String) async -> [String: State]? {
        guard
            let status = await Git.run(
                ["--no-optional-locks", "status", "--porcelain=v2", "-z", "--ignored", "--untracked-files=normal", "--ignore-submodules=dirty", "--", "."], in: folder),
            status.status == 0
        else { return nil }
        return parseV2(status.output, prefix: prefix)
    }

    public static func parseV2(_ output: String, prefix: String) -> [String: State] {
        var states: [String: State] = [:]
        var fields = output.split(separator: "\0", omittingEmptySubsequences: true).makeIterator()
        func relative(_ path: Substring) -> String? {
            guard path.hasPrefix(prefix) else { return nil }
            let rest = String(path.dropFirst(prefix.count))
            return rest.isEmpty ? nil : rest
        }
        while let field = fields.next() {
            guard let kind = field.first else { continue }
            switch kind {
            case "1", "2", "u":
                let parts = field.split(separator: " ", maxSplits: kind == "1" ? 8 : kind == "2" ? 9 : 10, omittingEmptySubsequences: false)
                if kind == "2" { _ = fields.next() }
                guard parts.count >= 2, let path = parts.last, let name = relative(path) else { continue }
                let code = Array(parts[1])
                guard code.count == 2 else { continue }
                let x: Character = code[0] == "." ? " " : code[0]
                let y: Character = code[1] == "." ? " " : code[1]
                states[name] = kind == "u" ? .conflicted : state(x, y)
            case "?", "!":
                guard field.count > 2, let name = relative(field.dropFirst(2)) else { continue }
                states[name] = kind == "?" ? .untracked : .ignored
            default:
                continue
            }
        }
        return states
    }
}

public enum GitDiff {
    public static func text(in folder: URL, path: String?, staged: Bool) async -> String? {
        var args = ["--no-optional-locks", "diff", "--relative", "-M", "--no-color", "--no-ext-diff", "--no-textconv", "--ignore-submodules=dirty"]
        if staged { args.append("--cached") }
        args += ["--", path ?? "."]
        guard let diff = await Git.run(args, in: folder), diff.status == 0 else { return nil }
        return diff.output
    }
}
