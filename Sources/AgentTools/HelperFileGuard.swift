import Foundation

/// The helper file guard, for a chat an Arsenal chat opened (a helper, until the owner takes it
/// over): a command or edit that deletes files, or replaces an existing one whole, asks the
/// owner first, whatever the chat's mode. Replacing (owner, 2026-12-03): `cp`/`mv`/`install`
/// onto it, `>`, `tee` without `-a`, `dd of=`, `truncate`; edits in place don't (`sed -i`, `>>`).
/// What deletes is read with `KoreAskList`'s own reading of a line (its simple commands, `cd`s,
/// variables and `sh -c` scripts): `rm`, `rmdir`, `unlink`, `git rm`, `git clean -f`,
/// `find -delete` / `-exec rm`, and `mv` onto a path that's there. Text only, but for what's
/// replaced, which looks at what's on disk. One line says what would go. Its hook entry is
/// `hookAnswer`, on the Mac (`kore hook pretool`) and the box (`kore-host hook pretool`) alike.
package enum HelperFileGuard {
    /// What a deletion's ask says, before its line: the hook's reason starts with it, so Kore's
    /// card knows its own.
    package static let marker = "Kore: "
    /// The hook's flag for it (`kore hook pretool --guard-files`).
    package static let flag = "--guard-files"
    /// The flag before 0.3.12, still taken for one version: a CLI started by an older Kore or
    /// box keeps its hook line.
    package static let oldFlag = "--guard-deletes"
    package static func isFlag(_ argument: String) -> Bool { argument == flag || argument == oldFlag }

    /// The hook's answer for a guarded chat's call (the PreToolUse input): its reason when a Bash
    /// line deletes or replaces files, so the CLI asks the owner; nil otherwise.
    package static func hookReason(
        _ input: [String: Any], exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> String? {
        guard input["tool_name"] as? String == "Bash", let command = (input["tool_input"] as? [String: Any])?["command"] as? String,
            let found = check(command, cwd: input["cwd"] as? String, exists: exists)
        else { return nil }
        return reason(found)
    }

    /// What a line would delete and what it would replace whole (an existing file a command
    /// writes over), as written.
    package struct Found: Equatable, Sendable {
        package var deletes: [String] = []
        package var replaces: [String] = []
        /// A deletion whose paths come from its input (`xargs rm`).
        package var deletesInput = false

        package init(deletes: [String] = [], replaces: [String] = [], deletesInput: Bool = false) {
            self.deletes = deletes
            self.replaces = replaces
            self.deletesInput = deletesInput
        }

        var isEmpty: Bool { deletes.isEmpty && replaces.isEmpty && !deletesInput }

        mutating func add(_ other: Found) {
            deletes += other.deletes
            replaces += other.replaces
            deletesInput = deletesInput || other.deletesInput
        }
    }

    /// What a Bash line (or a Codex command) deletes or replaces; nil when neither. `cwd`: the
    /// folder it runs in, where an existing file is looked for (`mv`, `cp`, `>`, `tee` …).
    /// Edits in place stay out: `sed -i`, `>>`, `tee -a`, `dd conv=notrunc`.
    package static func check(
        _ command: String, cwd: String?, environment: [String: String] = ProcessInfo.processInfo.environment,
        exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> Found? {
        var known = Dictionary(uniqueKeysWithValues: ["HOME", "TMPDIR"].compactMap { name in
            environment[name].flatMap { $0.isEmpty ? nil : (name, $0) }
        })
        let here = cwd.flatMap { $0.hasPrefix("/") ? KoreAskList.normalized($0) : nil }
        let found = walk(command, here: here, known: &known, exists: exists, depth: 0)
        return found.isEmpty ? nil : found
    }

    /// The paths a line deletes, as written; `[]` for a deletion whose paths come from its input;
    /// nil when it deletes nothing (it may still replace: `check`).
    package static func deletes(
        _ command: String, cwd: String?, environment: [String: String] = ProcessInfo.processInfo.environment,
        exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> [String]? {
        guard let found = check(command, cwd: cwd, environment: environment, exists: exists), !found.deletes.isEmpty || found.deletesInput else { return nil }
        return found.deletes
    }

    static func walk(_ command: String, here start: String?, known: inout [String: String], exists: (String) -> Bool, depth: Int) -> Found {
        var here = start
        var found = Found()
        for part in KoreAskList.parts(command) {
            KoreAskList.assign(part.text, into: &known)
            // `>` onto a file that's there (not `>>`).
            for target in redirects(KoreAskList.words(part.text)) where there(target, here: here, known: known, exists: exists) {
                found.replaces.append(target)
            }
            guard let c = KoreAskList.simple(part.text) else { continue }
            if c.program == "cd" {
                let target = c.arguments.first { !$0.hasPrefix("-") } ?? "~"
                here = target == "-" ? nil : KoreAskList.resolve(target, known: known, here: here).flatMap { $0.hasPrefix("/") ? $0 : nil }
                continue
            }
            found.add(one(c, here: here, known: known, exists: exists, depth: depth))
        }
        return found
    }

    /// What one simple command deletes or replaces.
    static func one(_ c: KoreAskList.Simple, here: String?, known: [String: String], exists: (String) -> Bool, depth: Int) -> Found {
        switch c.program {
        case "rm", "rmdir", "unlink":
            let targets = KoreAskList.removalArguments(c.arguments).targets
            return Found(deletes: targets, deletesInput: targets.isEmpty)
        case "find":
            let found = KoreAskList.findRemoval(c.arguments)
            return found.removes ? Found(deletes: found.paths, deletesInput: found.paths.isEmpty) : Found()
        case "git":
            return Found(deletes: git(c.arguments) ?? [])
        case "mv", "cp":
            return Found(replaces: overwrites(c.arguments, here: here, known: known, exists: exists) ?? [])
        case "install":
            // `install -d` makes folders; otherwise it copies as `cp` does.
            let arguments = dropping(c.arguments, withValue: ["-m", "-o", "-g", "-S", "-M", "-B", "-f", "-T", "-t"])
            guard !arguments.contains(where: { $0 == "-d" || $0 == "--directory" || ($0.hasPrefix("-") && !$0.hasPrefix("--") && $0.contains("d")) }) else { return Found() }
            return Found(replaces: overwrites(arguments, here: here, known: known, exists: exists) ?? [])
        case "tee":
            let (flags, paths) = KoreAskList.removalArguments(c.arguments)
            if flags.contains(where: { $0 == "--append" || (!$0.hasPrefix("--") && $0.contains("a")) }) { return Found() }
            return Found(replaces: paths.filter { there($0, here: here, known: known, exists: exists) })
        case "dd":
            let operands = Dictionary(c.arguments.compactMap { a -> (String, String)? in
                guard let eq = a.firstIndex(of: "=") else { return nil }
                return (String(a[..<eq]), String(a[a.index(after: eq)...]))
            }, uniquingKeysWith: { $1 })
            guard let output = operands["of"], operands["conv"]?.split(separator: ",").contains("notrunc") != true,
                there(output, here: here, known: known, exists: exists)
            else { return Found() }
            return Found(replaces: [output])
        case "truncate":
            let arguments = dropping(c.arguments, withValue: ["-s", "-r", "--size", "--reference"])
            let paths = KoreAskList.removalArguments(arguments).targets
            return Found(replaces: paths.filter { there($0, here: here, known: known, exists: exists) })
        default:
            guard depth < 4, let script = KoreAskList.script(of: c) else { return Found() }
            var inner = known
            return walk(script, here: here, known: &inner, exists: exists, depth: depth + 1)
        }
    }

    /// The arguments without these options and the value after each (`-m 644`).
    static func dropping(_ arguments: [String], withValue options: Set<String>) -> [String] {
        var out: [String] = []
        var skip = false
        for a in arguments {
            if skip { skip = false; continue }
            if options.contains(a) { skip = true; continue }
            if a.hasPrefix("--"), let eq = a.firstIndex(of: "="), options.contains(String(a[..<eq])) { continue }
            out.append(a)
        }
        return out
    }

    /// The files a command's `>` writes over: `> f`, `>f`, `2> f`, `&> f`, `>| f`, `>& f`; not
    /// `>>`, not a descriptor (`2>&1`), not a device.
    static func redirects(_ words: [String]) -> [String] {
        var targets: [String] = []
        var index = 0
        while index < words.count {
            let word = words[index]
            index += 1
            guard !word.contains(">>"), let range = word.range(of: "^([0-9]+|&)?(>\\||>&|>)", options: .regularExpression) else { continue }
            var target = String(word[range.upperBound...])
            if target.isEmpty {
                guard index < words.count else { break }
                target = words[index]
                index += 1
            }
            let dup = word[range].hasSuffix(">&") && (target.allSatisfy(\.isNumber) || target == "-")
            if dup || target.hasPrefix("&") || target.hasPrefix("/dev/") { continue }
            targets.append(target)
        }
        return targets
    }

    /// The path, as the command would see it from `here`, is there.
    static func there(_ written: String, here: String?, known: [String: String], exists: (String) -> Bool) -> Bool {
        guard !written.hasPrefix("/dev/"), let at = KoreAskList.resolve(written, known: known, here: here), at.hasPrefix("/") || here == nil else { return false }
        return exists(at)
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

    /// `mv`'s and `cp`'s targets they would replace: the destination when it's a file that's
    /// there, or each source's name inside a destination folder when that's there.
    static func overwrites(_ arguments: [String], here: String?, known: [String: String], exists: (String) -> Bool) -> [String]? {
        let (flags, paths) = KoreAskList.removalArguments(arguments)
        // `-n` (no clobber) never replaces.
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

    /// "Replaces report.csv", "Deletes old; replaces notes.md": both kinds in one line.
    package static func line(_ found: Found) -> String {
        if found.replaces.isEmpty { return line(found.deletes) }
        let replaces = named("Replaces", found.replaces)
        guard !found.deletes.isEmpty || found.deletesInput else { return replaces }
        return line(found.deletes) + "; " + replaces.prefix(1).lowercased() + replaces.dropFirst()
    }

    private static func named(_ verb: String, _ paths: [String]) -> String {
        let named = paths.map(shown)
        if named.count == 1 { return "\(verb) \(named[0])" }
        if named.count <= 3 { return "\(verb) " + named.dropLast().joined(separator: ", ") + " and " + named.last! }
        return "\(verb) " + named.prefix(3).joined(separator: ", ") + " and \(named.count - 3) more"
    }

    /// The hook's reason: the marker and the line.
    package static func reason(_ paths: [String]) -> String { marker + line(paths) }
    package static func reason(_ found: Found) -> String { marker + line(found) }

    /// The card's line from a reason the hook gave; nil when it isn't the guard's.
    package static func line(fromReason reason: String?) -> String? {
        guard let reason, reason.hasPrefix(marker) else { return nil }
        return String(reason.dropFirst(marker.count))
    }
}
