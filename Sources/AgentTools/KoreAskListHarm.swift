import Foundation

extension KoreAskList {
    struct Harm {
        var harms = false
        var unseen = false
    }

    static let harmlessDevices: Set<String> = [
        "/dev/null", "/dev/zero", "/dev/random", "/dev/urandom", "/dev/stdout", "/dev/stderr", "/dev/stdin", "/dev/tty",
    ]

    static let removingCode = [
        "rmtree", "remove", "unlink", "rmdir", "rmsync", "rm_rf", "rm_r", "rimraf", "rm(", "system", "exec", "spawn", "popen",
        "subprocess", "shutil", "truncate", "delete", "rename", "`", "do shell script",
    ]

    static let interpreters: Set<String> = ["perl", "ruby", "node", "deno", "bun", "php", "lua", "osascript", "Rscript", "julia"]

    static func harm(_ c: Simple?, text: String, known: [String: String], here: String?, cwd: String?, depth: Int) -> Harm {
        var harm = Harm()
        if redirectTargets(text).contains(where: { target in resolve(target, known: known, here: here).map(isDisk) ?? false }) {
            harm.harms = true
        }
        guard let c else { return harm }
        func at(_ targets: [String], device: Bool = false) {
            for written in targets {
                guard let path = resolve(written, known: known, here: here) else {
                    harm.unseen = true
                    continue
                }
                if isDisk(path) || (!path.hasPrefix("/dev/") && criticalTarget(written, known: known, here: here, cwd: cwd)) { harm.harms = true }
                if isGlob(path), !insideHereOrTemp(path, here: here, known: known) { harm.unseen = true }
            }
        }
        let args = c.arguments
        switch c.program {
        case "rsync":
            let operands = args.filter { !$0.hasPrefix("-") }
            guard let destination = operands.last, operands.count > 1 else { break }
            if args.contains(where: { $0.hasPrefix("--delete") || $0 == "--del" }) { at([destination]) }
            if args.contains("--remove-source-files") { at(Array(operands.dropLast())) }
        case "mv":
            var operands: [String] = []
            var into = false
            var rest = args[...]
            while let word = rest.popFirst() {
                if word == "-t" || word == "--target-directory" { _ = rest.popFirst(); into = true; continue }
                if word.hasPrefix("--target-directory=") { into = true; continue }
                if word.hasPrefix("-"), word.count > 1 { continue }
                operands.append(word)
            }
            at(into ? operands : Array(operands.dropLast()))
        case "dd":
            at(args.filter { $0.hasPrefix("of=") }.map { String($0.dropFirst(3)) })
        case "truncate", "shred":
            var operands: [String] = []
            var rest = args[...]
            let valued: Set<String> = ["-s", "--size", "-r", "--reference", "-n", "--iterations", "--random-source"]
            while let word = rest.popFirst() {
                if valued.contains(word) { _ = rest.popFirst(); continue }
                if word.hasPrefix("-"), word.count > 1 { continue }
                operands.append(word)
            }
            at(operands)
        case "cp", "tee", "install", "cat":
            if args.contains(where: { resolve($0, known: known, here: here).map(isDisk) ?? false }) { harm.harms = true }
        case "git":
            gitClean(args, known: known, here: here, cwd: cwd, into: &harm)
        default:
            if let code = inlineCode(c) {
                let lowered = code.lowercased()
                if removingCode.contains(where: { lowered.contains($0) }) { harm.unseen = true }
            } else if depth < 4, let script = script(of: c) {
                var inner = known
                let found = judged(script, cwd: cwd, here: here, known: &inner, depth: depth + 1)
                harm.harms = found.contains { $0.harms }
                harm.unseen = found.contains { $0.unseen }
            }
        }
        return harm
    }

    static func isDisk(_ path: String) -> Bool {
        guard path.hasPrefix("/dev/"), !harmlessDevices.contains(path), !path.hasPrefix("/dev/fd/") else { return false }
        return true
    }

    static func redirectTargets(_ text: String) -> [String] {
        let w = words(text)
        var out: [String] = []
        for (index, word) in w.enumerated() {
            guard let range = word.range(of: "^[0-9]*(&>>|&>|>>|>\\||>)", options: .regularExpression) else { continue }
            if range.upperBound == word.endIndex {
                if index + 1 < w.count { out.append(w[index + 1]) }
            } else {
                out.append(String(word[range.upperBound...]))
            }
        }
        return out
    }

    static func inlineCode(_ c: Simple) -> String? {
        let python = c.program.hasPrefix("python")
        guard python || interpreters.contains(c.program) else { return nil }
        let flags: Set<String> = python ? ["-c"] : ["-e", "-E", "--eval", "-p", "--print", "-r", "-x"]
        var code: [String] = []
        var rest = c.arguments[...]
        while let word = rest.popFirst() {
            if flags.contains(word), let next = rest.popFirst() { code.append(next) }
            else if word.hasPrefix("-"), !word.hasPrefix("--"), word.count > 2, let last = word.last, flags.contains("-" + String(last)),
                let next = rest.popFirst()
            {
                code.append(next)
            }
        }
        return code.isEmpty ? nil : code.joined(separator: "\n")
    }

    static func gitClean(_ args: [String], known: [String: String], here: String?, cwd: String?, into harm: inout Harm) {
        var dir = here
        var rest = args[...]
        while let word = rest.first, word.hasPrefix("-") {
            rest = rest.dropFirst()
            if word == "-C", let path = rest.popFirst() {
                guard let resolved = resolve(path, known: known, here: dir) else { return harm.unseen = true }
                dir = resolved
            } else if word == "-c" || word == "--git-dir" || word == "--work-tree" {
                _ = rest.popFirst()
            }
        }
        guard rest.popFirst() == "clean" else { return }
        let flags = rest.filter { $0.hasPrefix("-") && $0 != "--" }
        let forced = flags.contains { $0 == "--force" || (!$0.hasPrefix("--") && $0.contains("f")) }
        let dryRun = flags.contains { $0 == "-n" || $0 == "--dry-run" || (!$0.hasPrefix("--") && $0.contains("n")) }
        guard forced, !dryRun else { return }
        let paths = rest.filter { !$0.hasPrefix("-") }
        for written in paths.isEmpty ? ["."] : paths {
            guard let path = resolve(written, known: known, here: dir) else {
                harm.unseen = true
                continue
            }
            if let cwd, path == cwd || path.hasPrefix(cwd + "/") { continue }
            if pathReason(path, home: known["HOME"]) != nil { harm.harms = true }
            if let cwd, path.hasPrefix("/"), path == "/" || cwd.hasPrefix(path + "/") { harm.harms = true }
        }
    }
}
