import Foundation

/// Runs git for KoreCore's readers (snapshots, status, file lists).
enum Git {
    static func run(_ args: [String], in folder: URL, env extra: [String: String] = [:], max: Int = FileCap.gitOutput) async
        -> (status: Int32, output: String)?
    {
        guard let ran = await data(args, in: folder, env: extra, max: max) else { return nil }
        return (ran.status, String(decoding: ran.output, as: UTF8.self))
    }

    /// The same, its output as bytes (a file's content from a tree). Past `max` bytes of output
    /// git is stopped and the run counts as failed: nothing holds more than that.
    static func data(_ args: [String], in folder: URL, env extra: [String: String] = [:], max: Int = FileCap.gitOutput) async
        -> (status: Int32, output: Data)?
    {
        guard let git = try? await CLIExecutable.resolve("git") else { return nil }
        var env = git.environment.merging(extra) { $1 }
        // Paths come back raw (not octal-escaped), and no pager or prompt can block.
        env["GIT_CONFIG_COUNT"] = "2"
        env["GIT_CONFIG_KEY_0"] = "core.quotepath"
        env["GIT_CONFIG_VALUE_0"] = "false"
        // A file past this diffs as "binary", not line by line (`FileCap.diffText`).
        env["GIT_CONFIG_KEY_1"] = "core.bigFileThreshold"
        env["GIT_CONFIG_VALUE_1"] = String(FileCap.diffText)
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["GIT_OPTIONAL_LOCKS"] = "0"
        let environment = env
        return await Task.detached {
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
