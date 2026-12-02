import Foundation

/// Kore's delete guard for a chat an Arsenal chat opened (a helper, until the owner takes it
/// over): a command or edit that deletes files asks the owner first, whatever the chat's mode.
/// What deletes is read with `KoreAskList`'s own reading of a line (its simple commands, `cd`s,
/// variables and `sh -c` scripts): `rm`, `rmdir`, `unlink`, `git rm`, `git clean -f`,
/// `find -delete` / `-exec rm`, and `mv` onto a path that's there. Text only, but for `mv`, which
/// looks at what's on disk. One line says what would go.
package enum KoreDeleteGuard {
    /// What a deletion's ask says, before its line: the hook's reason starts with it, so Kore's
    /// card knows its own.
    package static let marker = "Kore: "
    /// The hook's flag for it (`kore hook pretool --guard-deletes`).
    package static let flag = "--guard-deletes"

    /// The paths a Bash line (or a Codex command) would delete, as written; `[]` for a deletion
    /// whose paths come from its input (`xargs rm`); nil when it deletes nothing.
    /// `cwd`: the folder it runs in. `exists`: whether a path is there (`mv`'s target).
    package static func deletes(
        _ command: String, cwd: String?, environment: [String: String] = ProcessInfo.processInfo.environment,
        exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> [String]? {
        var known = Dictionary(uniqueKeysWithValues: ["HOME", "TMPDIR"].compactMap { name in
            environment[name].flatMap { $0.isEmpty ? nil : (name, $0) }
        })
        let here = cwd.flatMap { $0.hasPrefix("/") ? KoreAskList.normalized($0) : nil }
        return deletes(command, here: here, known: &known, exists: exists, depth: 0)
    }

    static func deletes(_ command: String, here start: String?, known: inout [String: String], exists: (String) -> Bool, depth: Int) -> [String]? {
        var here = start
        var found: [String]?
        for part in KoreAskList.parts(command) {
            KoreAskList.assign(part.text, into: &known)
            guard let c = KoreAskList.simple(part.text) else { continue }
            if c.program == "cd" {
                let target = c.arguments.first { !$0.hasPrefix("-") } ?? "~"
                here = target == "-" ? nil : KoreAskList.resolve(target, known: known, here: here).flatMap { $0.hasPrefix("/") ? $0 : nil }
                continue
            }
            if let paths = deletes(c, here: here, known: known, exists: exists, depth: depth) { found = (found ?? []) + paths }
        }
        return found
    }

    /// What one simple command deletes.
    static func deletes(_ c: KoreAskList.Simple, here: String?, known: [String: String], exists: (String) -> Bool, depth: Int) -> [String]? {
        switch c.program {
        case "rm", "rmdir", "unlink":
            return KoreAskList.removalArguments(c.arguments).targets
        case "find":
            let found = KoreAskList.findRemoval(c.arguments)
            return found.removes ? found.paths : nil
        case "git":
            return git(c.arguments)
        case "mv":
            return overwrites(c.arguments, here: here, known: known, exists: exists)
        default:
            guard depth < 4, let script = KoreAskList.script(of: c) else { return nil }
            var inner = known
            return deletes(script, here: here, known: &inner, exists: exists, depth: depth + 1)
        }
    }

    /// `git rm` (not `--cached`: the files stay) and `git clean` with `-f` (not `-n`): what goes.
    static func git(_ arguments: [String]) -> [String]? {
        // Git's own options before the subcommand (`-C dir`, `-c key=value`).
        var rest = arguments[...]
        while let flag = rest.first, flag.hasPrefix("-") {
            rest = rest.dropFirst()
            if ["-C", "-c", "--git-dir", "--work-tree", "--namespace"].contains(flag) { rest = rest.dropFirst() }
        }
        guard let verb = rest.first else { return nil }
        let (flags, paths) = KoreAskList.removalArguments(Array(rest.dropFirst()))
        switch verb {
        case "rm":
            guard !flags.contains("--cached") else { return nil }
            return paths
        case "clean":
            let short = flags.filter { !$0.hasPrefix("--") }.joined()
            guard flags.contains("--force") || short.contains("f"), !flags.contains("--dry-run"), !short.contains("n") else { return nil }
            return paths.isEmpty ? ["untracked files"] : paths.map { "untracked files in \($0)" }
        default:
            return nil
        }
    }

    /// `mv`'s targets it would replace: the destination when it's a file that's there, or each
    /// source's name inside a destination folder when that's there.
    static func overwrites(_ arguments: [String], here: String?, known: [String: String], exists: (String) -> Bool) -> [String]? {
        let (flags, paths) = KoreAskList.removalArguments(arguments)
        // `-n` (no clobber) never replaces; `-t dir` names the folder first.
        if flags.contains(where: { $0 == "-n" || $0 == "--no-clobber" || (!$0.hasPrefix("--") && $0.contains("n")) }) { return nil }
        guard paths.count >= 2, let destination = paths.last else { return nil }
        let sources = paths.dropLast()
        guard let at = KoreAskList.resolve(destination, known: known, here: here), at.hasPrefix("/") || here == nil else { return nil }
        var isFolder: ObjCBool = false
        if FileManager.default.fileExists(atPath: at, isDirectory: &isFolder), isFolder.boolValue {
            let replaced = sources.compactMap { source -> String? in
                let name = (source as NSString).lastPathComponent
                return exists((at as NSString).appendingPathComponent(name)) ? (destination as NSString).appendingPathComponent(name) : nil
            }
            return replaced.isEmpty ? nil : replaced
        }
        return exists(at) && sources.count == 1 ? [destination] : nil
    }

    // MARK: Codex's patches

    /// The files a Codex `apply_patch` deletes (`*** Delete File: <path>`); nil for none.
    package static func patchDeletes(_ patch: String) -> [String]? {
        let prefix = "*** Delete File: "
        let paths = patch.split(whereSeparator: \.isNewline).compactMap { line -> String? in
            let line = line.trimmingCharacters(in: .whitespaces)
            return line.hasPrefix(prefix) ? String(line.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces) : nil
        }
        return paths.isEmpty ? nil : paths
    }

    // MARK: The line

    /// "Deletes old/, old-backup/ and old-notes.md": the card's one line (up to three named).
    package static func line(_ paths: [String]) -> String {
        let named = paths.map(shown)
        guard !named.isEmpty else { return "Deletes the files it's given" }
        if named.count == 1 { return "Deletes \(named[0])" }
        if named.count <= 3 { return "Deletes " + named.dropLast().joined(separator: ", ") + " and " + named.last! }
        return "Deletes " + named.prefix(3).joined(separator: ", ") + " and \(named.count - 3) more"
    }

    /// A path as the card shows it: as written, without quotes or a leading `./`.
    static func shown(_ path: String) -> String {
        var path = path
        if path.count >= 2, let first = path.first, (first == "'" || first == "\""), path.last == first { path = String(path.dropFirst().dropLast()) }
        if path.hasPrefix("./"), path.count > 2 { path.removeFirst(2) }
        return path
    }

    /// The hook's reason for a deletion: the marker and the line.
    package static func reason(_ paths: [String]) -> String { marker + line(paths) }

    /// The card's line from a reason the hook gave; nil when it isn't the guard's.
    package static func line(fromReason reason: String?) -> String? {
        guard let reason, reason.hasPrefix(marker) else { return nil }
        return String(reason.dropFirst(marker.count))
    }
}
