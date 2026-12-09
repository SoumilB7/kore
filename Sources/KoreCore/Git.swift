import Foundation

// A repo's own git config can run commands (fsmonitor, filters, textconv, hooks); force them off per run.
enum Git {
    static let forced: [(key: String, value: String)] = [
        ("core.quotepath", "false"),
        ("core.bigFileThreshold", String(FileCap.diffText)),
        ("core.fsmonitor", "false"),
        ("core.hooksPath", "/dev/null"),
        ("core.pager", "cat"),
        ("core.editor", ":"),
        ("sequence.editor", ":"),
        ("core.askPass", ""),
        ("credential.helper", ""),
        ("core.sshCommand", "false"),
        ("diff.external", ""),
        ("protocol.allow", "never"),
        ("gc.auto", "0"),
        ("maintenance.auto", "false"),
        ("log.showSignature", "false"),
        ("status.submoduleSummary", "false"),
        ("submodule.recurse", "false"),
        ("safe.bareRepository", "explicit"),
    ]

    static let dropped: Set<String> = [
        "GIT_ASKPASS", "SSH_ASKPASS", "GIT_SSH", "GIT_SSH_COMMAND", "GIT_PROXY_COMMAND", "GIT_EXTERNAL_DIFF",
        "GIT_PAGER", "PAGER", "GIT_EDITOR", "GIT_SEQUENCE_EDITOR", "EDITOR", "VISUAL",
        "GIT_CONFIG_PARAMETERS", "GIT_CONFIG_COUNT", "GIT_CONFIG", "GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR",
        "GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_ATTR_SOURCE",
    ]

    static func run(
        _ args: [String], in folder: URL, env extra: [String: String] = [:], filters: [String]? = nil, max: Int = FileCap.gitOutput
    ) async -> (status: Int32, output: String)? {
        guard let ran = await data(args, in: folder, env: extra, filters: filters, max: max) else { return nil }
        return (ran.status, String(decoding: ran.output, as: UTF8.self))
    }

    static func data(
        _ args: [String], in folder: URL, env extra: [String: String] = [:], filters known: [String]? = nil, max: Int = FileCap.gitOutput
    ) async -> (status: Int32, output: Data)? {
        guard let git = try? await CLIExecutable.resolve("git") else { return nil }
        var names = known
        if names == nil { names = await repoFilters(git, in: folder) }
        guard let names else { return nil }
        return await spawn(git, args, in: folder, env: environment(git.environment, extra, forced + scrub(names)), max: max)
    }

    static func filters(in folder: URL) async -> [String]? {
        guard let git = try? await CLIExecutable.resolve("git") else { return nil }
        return await repoFilters(git, in: folder)
    }

    static func environment(_ base: [String: String], _ extra: [String: String], _ config: [(key: String, value: String)])
        -> [String: String]
    {
        var env = base.filter { key, _ in
            !dropped.contains(key) && !key.hasPrefix("GIT_CONFIG_KEY_") && !key.hasPrefix("GIT_CONFIG_VALUE_")
        }
        env.merge(extra) { $1 }
        env["GIT_CONFIG_COUNT"] = String(config.count)
        for (i, entry) in config.enumerated() {
            env["GIT_CONFIG_KEY_\(i)"] = entry.key
            env["GIT_CONFIG_VALUE_\(i)"] = entry.value
        }
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["GIT_OPTIONAL_LOCKS"] = "0"
        env["GIT_PAGER"] = "cat"
        env["GIT_EDITOR"] = ":"
        env["GIT_NO_LAZY_FETCH"] = "1"
        env["GIT_ALLOW_PROTOCOL"] = "none"
        return env
    }

    static func scrub(_ names: [String]) -> [(key: String, value: String)] {
        names.flatMap { name in
            [("filter.\(name).clean", ""), ("filter.\(name).smudge", ""), ("filter.\(name).process", ""), ("filter.\(name).required", "false")]
        }
    }

    static let ownersScopes: Set<String> = ["system", "global"]

    static func repoFilters(_ git: CLIExecutable.Launch, in folder: URL) async -> [String]? {
        let env = environment(git.environment, [:], forced)
        if let listed = await spawn(git, ["config", "--list", "--show-scope", "-z"], in: folder, env: env), listed.status == 0 {
            return filters(scoped: String(decoding: listed.output, as: UTF8.self))
        }
        guard let listed = await spawn(git, ["config", "--list", "--name-only", "-z"], in: folder, env: env), listed.status == 0
        else { return nil }
        let names = String(decoding: listed.output, as: UTF8.self).split(separator: "\0").compactMap { filterName(String($0)) }
        return Array(Set(names)).sorted()
    }

    static func filters(scoped output: String) -> [String] {
        let fields = output.split(separator: "\0", omittingEmptySubsequences: false)
        var scopes: [String: String] = [:]
        var i = 0
        while i + 1 < fields.count {
            let key = fields[i + 1].split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
            scopes[key] = String(fields[i])
            i += 2
        }
        let names = scopes.compactMap { key, scope in ownersScopes.contains(scope) ? nil : filterName(key) }
        return Array(Set(names)).sorted()
    }

    static func filterName(_ key: String) -> String? {
        guard key.lowercased().hasPrefix("filter."), let dot = key.lastIndex(of: ".") else { return nil }
        guard ["clean", "smudge", "process", "required"].contains(key[key.index(after: dot)...].lowercased()) else { return nil }
        let start = key.index(key.startIndex, offsetBy: 7)
        guard start < dot else { return nil }
        return String(key[start..<dot])
    }

    private static func spawn(
        _ git: CLIExecutable.Launch, _ args: [String], in folder: URL, env environment: [String: String], max: Int = FileCap.gitOutput
    ) async -> (status: Int32, output: Data)? {
        await Task.detached {
            let process = Process()
            process.executableURL = git.url
            process.arguments = args
            process.currentDirectoryURL = folder
            process.environment = environment
            let out = Pipe()
            process.standardOutput = out
            process.standardError = FileHandle.nullDevice
            process.standardInput = FileHandle.nullDevice
            do { try process.run() } catch { return nil }
            ChildReaper.shared.watch(process.processIdentifier)
            let (data, over) = out.fileHandleForReading.readAll(max: max)
            if over { process.terminate() }
            process.waitUntilExit()
            ChildReaper.shared.forget(process.processIdentifier)
            return over ? nil : (process.terminationStatus, data)
        }.value
    }
}
