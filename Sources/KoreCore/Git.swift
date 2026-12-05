import Foundation

/// Runs git for KoreCore's readers (snapshots, status, file lists, diffs), on the Mac and on a
/// box (kore-host reads through the same code).
///
/// Hardened against the folder's own git config (the file audit's X1, 2026-12-03). A folder that
/// arrives with its `.git` (a zip, a shared drive, a box folder someone else changed) names
/// commands git runs as it reads: `core.fsmonitor` on any index read, a filter's `clean` on
/// `status`/`add`/`diff`, `textconv` and external diffs on a diff, hooks on an index write, a
/// lazy fetch's transport. `safe.directory` doesn't help: the owner owns the folder. So every run:
/// - forces those settings off from the command line (`GIT_CONFIG_COUNT`, which beats every
///   config file and include, and reaches the git a submodule's check starts): `forced`;
/// - empties, by name, the filter drivers the repo's own config defines (`repoFilters`), keeping
///   the owner's own (`git lfs install`'s, in their global config);
/// - drops the owner's environment that names programs (pager, editor, askpass, ssh, diff).
/// Callers add `--no-textconv`/`--no-ext-diff` to diffs and `--ignore-submodules=dirty` where git
/// would start another git in a submodule, under that submodule's own config.
enum Git {
    /// Config every run gets, over the repo's: no command git would start for it.
    static let forced: [(key: String, value: String)] = [
        // Paths come back raw (not octal-escaped).
        ("core.quotepath", "false"),
        // A file past this diffs as "binary", not line by line (`FileCap.diffText`).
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
        // A bare repo found by walking up (a folder that is one) isn't used unless named.
        ("safe.bareRepository", "explicit"),
    ]

    /// The owner's environment naming programs git could start, or a repo or config of its own.
    static let dropped: Set<String> = [
        "GIT_ASKPASS", "SSH_ASKPASS", "GIT_SSH", "GIT_SSH_COMMAND", "GIT_PROXY_COMMAND", "GIT_EXTERNAL_DIFF",
        "GIT_PAGER", "PAGER", "GIT_EDITOR", "GIT_SEQUENCE_EDITOR", "EDITOR", "VISUAL",
        "GIT_CONFIG_PARAMETERS", "GIT_CONFIG_COUNT", "GIT_CONFIG", "GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR",
        "GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_ATTR_SOURCE",
    ]

    /// `filters`: the folder's drivers as `filters(in:)` read them for runs close together (a
    /// snapshot's); nil reads them for this run.
    static func run(
        _ args: [String], in folder: URL, env extra: [String: String] = [:], filters: [String]? = nil, max: Int = FileCap.gitOutput
    ) async -> (status: Int32, output: String)? {
        guard let ran = await data(args, in: folder, env: extra, filters: filters, max: max) else { return nil }
        return (ran.status, String(decoding: ran.output, as: UTF8.self))
    }

    /// The same, its output as bytes (a file's content from a tree). Past `max` bytes of output
    /// git is stopped and the run counts as failed: nothing holds more than that.
    static func data(
        _ args: [String], in folder: URL, env extra: [String: String] = [:], filters known: [String]? = nil, max: Int = FileCap.gitOutput
    ) async -> (status: Int32, output: Data)? {
        guard let git = try? await CLIExecutable.resolve("git") else { return nil }
        // The repo's own filter drivers, by name, for every run (even `write-tree` reads a file
        // through one). Can't tell which: it doesn't run.
        var names = known
        if names == nil { names = await repoFilters(git, in: folder) }
        guard let names else { return nil }
        return await spawn(git, args, in: folder, env: environment(git.environment, extra, forced + scrub(names)), max: max)
    }

    /// The filter drivers the folder's own config defines (`repoFilters`), read once for runs
    /// close together. nil when git can't run or read them.
    static func filters(in folder: URL) async -> [String]? {
        guard let git = try? await CLIExecutable.resolve("git") else { return nil }
        return await repoFilters(git, in: folder)
    }

    /// The environment a run gets: the owner's less `dropped`, then `extra` and `config`.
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
        // No prompt or pager can block, no lock is taken for a read, and nothing is fetched.
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["GIT_OPTIONAL_LOCKS"] = "0"
        env["GIT_PAGER"] = "cat"
        env["GIT_EDITOR"] = ":"
        env["GIT_NO_LAZY_FETCH"] = "1"
        env["GIT_ALLOW_PROTOCOL"] = "none"
        return env
    }

    /// Each named driver emptied: no clean, smudge or process command, and not required (git
    /// stops on a required one with none).
    static func scrub(_ names: [String]) -> [(key: String, value: String)] {
        names.flatMap { name in
            [("filter.\(name).clean", ""), ("filter.\(name).smudge", ""), ("filter.\(name).process", ""), ("filter.\(name).required", "false")]
        }
    }

    /// Scopes whose config is the owner's (their `~/.gitconfig`, the system's), not the folder's.
    static let ownersScopes: Set<String> = ["system", "global"]

    /// The filter drivers that config other than the owner's defines here (the repo's
    /// `.git/config`, its worktree config, anything they include). nil when git can't read it.
    static func repoFilters(_ git: CLIExecutable.Launch, in folder: URL) async -> [String]? {
        let env = environment(git.environment, [:], forced)
        if let listed = await spawn(git, ["config", "--list", "--show-scope", "-z"], in: folder, env: env), listed.status == 0 {
            return filters(scoped: String(decoding: listed.output, as: UTF8.self))
        }
        // A git before 2.26 (no `--show-scope`): every driver, the owner's too.
        guard let listed = await spawn(git, ["config", "--list", "--name-only", "-z"], in: folder, env: env), listed.status == 0
        else { return nil }
        let names = String(decoding: listed.output, as: UTF8.self).split(separator: "\0").compactMap { filterName(String($0)) }
        return Array(Set(names)).sorted()
    }

    /// `git config --list --show-scope -z` output ("scope\0key\nvalue\0" each) read as the drivers
    /// with a setting, as git takes it (each key's last), that isn't the owner's.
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

    /// "filter.<name>.<clean|smudge|process|required>" → name.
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
            // Read before waiting, so a large diff can't fill the pipe and stall git.
            let (data, over) = out.fileHandleForReading.readAll(max: max)
            if over { process.terminate() }
            process.waitUntilExit()
            ChildReaper.shared.forget(process.processIdentifier)
            return over ? nil : (process.terminationStatus, data)
        }.value
    }
}
