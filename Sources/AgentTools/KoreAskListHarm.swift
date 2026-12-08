import Foundation

/// Destruction by other means than `rm` and `find` (Edge Cases, 0.3.13's recheck): what an agent
/// never allows in another chat's card, as it never allows a critical removal. A write or removal
/// at the working folder or one above it, a home folder or a system path, or onto a disk device
/// (`harms`); or one whose target Kore can't read, or code run inline that may remove (`unseen`).
/// The person's own Allow is as it was.
extension KoreAskList {
    struct Harm {
        var harms = false
        var unseen = false
    }

    /// Devices whose writes destroy nothing.
    static let harmlessDevices: Set<String> = [
        "/dev/null", "/dev/zero", "/dev/random", "/dev/urandom", "/dev/stdout", "/dev/stderr", "/dev/stdin", "/dev/tty",
    ]

    /// Inline code an interpreter runs (`python3 -c`, `perl -e`, `node -e`, …) that may remove or
    /// run other commands: Kore doesn't read the language, so it can't tell what it removes.
    static let removingCode = [
        "rmtree", "remove", "unlink", "rmdir", "rmsync", "rm_rf", "rm_r", "rimraf", "rm(", "system", "exec", "spawn", "popen",
        "subprocess", "shutil", "truncate", "delete", "rename", "`", "do shell script",
    ]

    static let interpreters: Set<String> = ["perl", "ruby", "node", "deno", "bun", "php", "lua", "osascript", "Rscript", "julia"]

    /// What one simple command (`text`, as written) does to paths besides `rm` and `find`.
    static func harm(_ c: Simple?, text: String, known: [String: String], here: String?, cwd: String?, depth: Int) -> Harm {
        var harm = Harm()
        // `… > /dev/disk2`: a redirect onto a disk.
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
            // `--delete…` empties what isn't in the source from the destination; `--remove-source-files` takes the sources.
            let operands = args.filter { !$0.hasPrefix("-") }
            guard let destination = operands.last, operands.count > 1 else { break }
            if args.contains(where: { $0.hasPrefix("--delete") || $0 == "--del" }) { at([destination]) }
            if args.contains("--remove-source-files") { at(Array(operands.dropLast())) }
        case "mv":
            // The sources leave where they are: `mv ~ /tmp/x`, `mv . ../x`.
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
            // Onto a disk.
            if args.contains(where: { resolve($0, known: known, here: here).map(isDisk) ?? false }) { harm.harms = true }
        case "git":
            gitClean(args, known: known, here: here, cwd: cwd, into: &harm)
        default:
            if let code = inlineCode(c) {
                let lowered = code.lowercased()
                if removingCode.contains(where: { lowered.contains($0) }) { harm.unseen = true }
            } else if depth < 4, let script = script(of: c) {
                // `sh -c '…'`, `eval …`: the line it runs.
                var inner = known
                let found = judged(script, cwd: cwd, here: here, known: &inner, depth: depth + 1)
                harm.harms = found.contains { $0.harms }
                harm.unseen = found.contains { $0.unseen }
            }
        }
        return harm
    }

    /// A disk or partition: `/dev/disk2`, `/dev/rdisk0s1`, `/dev/sda`, `/dev/nvme0n1`; not
    /// `/dev/null` and its like.
    static func isDisk(_ path: String) -> Bool {
        guard path.hasPrefix("/dev/"), !harmlessDevices.contains(path), !path.hasPrefix("/dev/fd/") else { return false }
        return true
    }

    /// Where `>`, `>>`, `>|` and `&>` send output on a line as written.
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

    /// The code an interpreter runs from its line: `python3 -c '…'`, `perl -e '…'`, `node -e`/`-p`,
    /// `ruby -e`, `php -r`, `osascript -e`.
    static func inlineCode(_ c: Simple) -> String? {
        let python = c.program.hasPrefix("python")
        guard python || interpreters.contains(c.program) else { return nil }
        let flags: Set<String> = python ? ["-c"] : ["-e", "-E", "--eval", "-p", "--print", "-r", "-x"]
        var code: [String] = []
        var rest = c.arguments[...]
        while let word = rest.popFirst() {
            if flags.contains(word), let next = rest.popFirst() { code.append(next) }
            // `perl -we '…'`, `ruby -rjson -e …`: the flag at the end of a cluster.
            else if word.hasPrefix("-"), !word.hasPrefix("--"), word.count > 2, let last = word.last, flags.contains("-" + String(last)),
                let next = rest.popFirst()
            {
                code.append(next)
            }
        }
        return code.isEmpty ? nil : code.joined(separator: "\n")
    }

    /// `git clean` with force, run in (or with `-C`, or pathspecs reaching) a folder above the
    /// working folder, a home folder or a system path; one whose folder Kore can't read is unseen.
    static func gitClean(_ args: [String], known: [String: String], here: String?, cwd: String?, into harm: inout Harm) {
        var dir = here
        var rest = args[...]
        // git's own options before the subcommand.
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
            // The working folder and what's in it are the repository's to clean; above it, a home
            // folder or a system path aren't.
            if let cwd, path == cwd || path.hasPrefix(cwd + "/") { continue }
            if pathReason(path, home: known["HOME"]) != nil { harm.harms = true }
            if let cwd, path.hasPrefix("/"), path == "/" || cwd.hasPrefix(path + "/") { harm.harms = true }
        }
    }
}
