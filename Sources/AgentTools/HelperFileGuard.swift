import Foundation

package enum HelperFileGuard {
    package static let marker = "Kore: "
    package static let flag = "--guard-files"
    static let oldFlag = "--guard-deletes"
    static func isFlag(_ argument: String) -> Bool { argument == flag || argument == oldFlag }

    static func hookReason(
        _ input: [String: Any], exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> String? {
        guard input["tool_name"] as? String == "Bash", let command = (input["tool_input"] as? [String: Any])?["command"] as? String,
            let found = check(command, cwd: input["cwd"] as? String, exists: exists)
        else { return nil }
        return reason(found)
    }

    package struct Found: Equatable, Sendable {
        package var deletes: [String] = []
        package var replaces: [String] = []
        var deletesInput = false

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

    static func there(_ written: String, here: String?, known: [String: String], exists: (String) -> Bool) -> Bool {
        guard !written.hasPrefix("/dev/"), let at = KoreAskList.resolve(written, known: known, here: here), at.hasPrefix("/") || here == nil else { return false }
        return exists(at)
    }

    static func git(_ arguments: [String]) -> [String]? {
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

    static func overwrites(_ arguments: [String], here: String?, known: [String: String], exists: (String) -> Bool) -> [String]? {
        let (flags, paths) = KoreAskList.removalArguments(arguments)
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

    package static func patchDeletes(_ patch: String) -> [String]? {
        let prefix = "*** Delete File: "
        let paths = patch.split(whereSeparator: \.isNewline).compactMap { line -> String? in
            let line = line.trimmingCharacters(in: .whitespaces)
            return line.hasPrefix(prefix) ? String(line.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces) : nil
        }
        return paths.isEmpty ? nil : paths
    }

    package static func line(_ paths: [String]) -> String {
        let named = paths.map(shown)
        guard !named.isEmpty else { return "Deletes the files it's given" }
        if named.count == 1 { return "Deletes \(named[0])" }
        if named.count <= 3 { return "Deletes " + named.dropLast().joined(separator: ", ") + " and " + named.last! }
        return "Deletes " + named.prefix(3).joined(separator: ", ") + " and \(named.count - 3) more"
    }

    static func shown(_ path: String) -> String {
        var path = path
        if path.count >= 2, let first = path.first, (first == "'" || first == "\""), path.last == first { path = String(path.dropFirst().dropLast()) }
        if path.hasPrefix("./"), path.count > 2 { path.removeFirst(2) }
        return path
    }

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

    package static func reason(_ paths: [String]) -> String { marker + line(paths) }
    package static func reason(_ found: Found) -> String { marker + line(found) }

    package static func line(fromReason reason: String?) -> String? {
        guard let reason, reason.hasPrefix(marker) else { return nil }
        return String(reason.dropFirst(marker.count))
    }
}
