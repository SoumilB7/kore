import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// The program a service sends from (`allow <name> --service --from <program>`): a pass copied
/// out of its file sends nothing from another program. Read from the kernel, never from what the
/// caller says:
/// - a full path: the process that started the sender (`kore send --as` is its child) runs that
///   executable (a Mac's `proc_pidpath`, Linux's `/proc/<pid>/exe`); not any process further up,
///   so a shell or a launcher above it lets nothing through. Never an interpreter, a shell or a
///   launcher (`ServiceCaller.launcher`): they run anything;
/// - on Linux, a systemd unit (`slack-watch.service`): the sender runs in that unit's own cgroup,
///   exactly (`/proc/<pid>/cgroup`: the user manager's slices, then the unit), never one nested
///   under another unit with that name.
/// What it can't stop: a process of the same user that runs the same executable, injects code
/// into it, or moves itself into the unit's cgroup (a user's own systemd tree is theirs to write).
public struct ServiceCaller: Sendable {
    public var parent: @Sendable (Int32) -> Int32?
    public var executable: @Sendable (Int32) -> String?
    public var cgroup: @Sendable (Int32) -> String?

    public init(
        parent: @escaping @Sendable (Int32) -> Int32?, executable: @escaping @Sendable (Int32) -> String?, cgroup: @escaping @Sendable (Int32) -> String?
    ) {
        (self.parent, self.executable, self.cgroup) = (parent, executable, cgroup)
    }

    /// This machine's.
    public static let here = ServiceCaller(
        parent: { GuardHere.process($0)?.parent }, executable: { Self.executablePath($0) },
        cgroup: { pid in (try? String(contentsOfFile: "/proc/\(pid)/cgroup", encoding: .utf8)).flatMap(Self.unified) })

    /// Whether the sender `pid` runs from `from`: a path, its parent's executable; a unit, its
    /// own cgroup. Unreadable is no.
    public func runs(_ from: String, pid: Int32, uid: UInt32 = UInt32(getuid())) -> Bool {
        guard pid > 1 else { return false }
        if !from.hasPrefix("/") {
            guard let path = cgroup(pid) else { return false }
            return Self.unitPath(path, is: from, uid: uid)
        }
        guard let up = parent(pid), up > 1 else { return false }
        return executable(up) == from
    }

    /// A cgroup path that is exactly `unit`'s: under this user's manager
    /// (`/user.slice/user-<uid>.slice/user@<uid>.service/`, then only slices) or a system slice
    /// (`/system.slice/`), ending in the unit itself.
    public static func unitPath(_ path: String, is unit: String, uid: UInt32) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).dropFirst().map(String.init)
        guard parts.last == unit, !path.contains("//") else { return false }
        let user = ["user.slice", "user-\(uid).slice", "user@\(uid).service"]
        if parts.count >= 4, Array(parts.prefix(3)) == user { return parts.dropFirst(3).dropLast().allSatisfy { $0.hasSuffix(".slice") } }
        return parts.count == 2 && parts[0] == "system.slice"
    }

    /// Programs that run what they're told (shells, interpreters, launchers, runners): never a
    /// service's `--from`, since anything run through them would pass. By name, and by what the
    /// file is: the same file or the same bytes as a launcher installed here (`launcherCopy`), so
    /// a renamed copy or link of one is one too.
    public static func launcher(_ path: String) -> Bool {
        launcherName(URL(fileURLWithPath: path).lastPathComponent) || launcherCopy(path)
    }

    static let launchers: Set<String> = [
        // shells, multi-call binaries
        "sh", "bash", "zsh", "dash", "ksh", "mksh", "oksh", "yash", "fish", "tcsh", "csh", "nu", "xonsh", "elvish", "busybox", "toybox", "coreutils",
        // run a command they're given
        "env", "nohup", "sudo", "sudoedit", "doas", "su", "runuser", "pkexec", "xargs", "timeout", "nice", "renice", "ionice", "chrt", "taskset",
        "setsid", "stdbuf", "unbuffer", "time", "watch", "entr", "flock", "parallel", "script", "expect", "caffeinate", "sandbox-exec", "arch",
        "xcrun", "unshare", "nsenter", "chroot", "firejail", "bwrap", "systemd-run", "systemctl", "launchctl", "open", "osascript", "shortcuts",
        "automator", "at", "batch", "tmux", "screen", "ssh", "socat", "find", "sed", "git", "strace", "ltrace", "gdb", "lldb", "valgrind", "wine",
        "docker", "podman", "nix", "nix-shell", "make", "gmake", "just", "rake", "ninja", "awk", "gawk", "mawk", "nawk", "vim", "nvim", "vi", "emacs",
        // language runners and package runners
        "java", "jshell", "kotlin", "scala", "groovy", "clojure", "clj", "lein", "dotnet", "mono", "go", "cargo", "rustc", "swiftc", "bun", "bunx",
        "deno", "node", "nodejs", "npx", "npm", "pnpm", "pnpx", "yarn", "corepack", "tsx", "ts-node", "nodemon", "pm2", "forever", "uv", "uvx",
        "pipx", "poetry", "pdm", "hatch", "conda", "mamba", "micromamba", "rscript", "r", "julia", "octave", "pwsh", "erl", "escript", "elixir",
        "iex", "mix", "ghc", "ghci", "runghc", "runhaskell", "stack", "cabal", "ocaml", "racket", "jruby", "jython", "kore", "kore-host",
    ]
    static let launcherFamilies = [
        "python", "pypy", "pip", "ruby", "irb", "perl", "php", "lua", "luajit", "tclsh", "wish", "node", "swift", "guile", "sbcl", "gawk", "ipython",
    ]

    /// A launcher's name, a version after it allowed (`python3.12`, `node22`).
    static func launcherName(_ file: String) -> Bool {
        let name = file.lowercased()
        if launchers.contains(name) { return true }
        return launcherFamilies.contains { family in name.hasPrefix(family) && name.dropFirst(family.count).allSatisfy { $0.isNumber || $0 == "." || $0 == "-" } }
    }

    /// Where launchers are installed, besides `PATH`.
    static var launcherFolders: [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let path = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        let usual = ["/bin", "/usr/bin", "/usr/local/bin", "/sbin", "/usr/sbin", "/opt/homebrew/bin", "/snap/bin", "/usr/libexec",
                     home + "/.local/bin", home + "/.cargo/bin", home + "/go/bin", home + "/.bun/bin", home + "/.deno/bin", home + "/.volta/bin"]
        var seen = Set<String>()
        return (path + usual).filter { $0.hasPrefix("/") && seen.insert($0).inserted }
    }

    /// Whether `path` is a launcher installed here under another name: the same file (a hard
    /// link), or the same bytes (a copy). Only files of its size are read.
    public static func launcherCopy(_ path: String, folders: [String]? = nil) -> Bool {
        var me = stat()
        guard stat(path, &me) == 0 else { return false }
        var mine: Data?
        for folder in folders ?? launcherFolders {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder) else { continue }
            for name in names where launcherName(name) {
                let other = folder + "/" + name
                var it = stat()
                guard stat(other, &it) == 0, (it.st_mode & S_IFMT) == S_IFREG else { continue }
                if it.st_dev == me.st_dev && it.st_ino == me.st_ino { return true }
                guard it.st_size == me.st_size else { continue }
                if mine == nil { mine = digest(path) }
                if let mine, mine == digest(other) { return true }
            }
        }
        return false
    }

    static func digest(_ path: String) -> Data? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        var hash = SHA256()
        while let chunk = try? handle.read(upToCount: 1 << 20), !chunk.isEmpty { hash.update(data: chunk) }
        return Data(hash.finalize())
    }

    /// Why `from` can't be a service's program, or nil.
    public static func refusal(_ from: String) -> String? {
        launcher(from) ? "--from names the service's own program, never a shell, an interpreter or a launcher (\(URL(fileURLWithPath: from).lastPathComponent) runs anything)." : nil
    }

    /// `--from` as it's kept: a path with its links resolved (what the kernel reports for a
    /// running executable); a unit as given. Nil: a path that isn't an executable file here.
    public static func resolved(_ from: String) -> String? {
        guard from.hasPrefix("/") else { return from }
        let real = URL(fileURLWithPath: from).resolvingSymlinksInPath().path
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: real, isDirectory: &isFolder), !isFolder.boolValue,
            FileManager.default.isExecutableFile(atPath: real)
        else { return nil }
        return real
    }

    /// The unified hierarchy's path (`0::/user.slice/…/slack-watch.service`).
    public static func unified(_ text: String) -> String? {
        text.split(separator: "\n").first { $0.hasPrefix("0::") }.map { String($0.dropFirst(3)) }
    }

    public static func executablePath(_ pid: Int32) -> String? {
        #if canImport(Darwin)
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let n = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard n > 0 else { return nil }
        return String(decoding: buffer.prefix(Int(n)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        #else
        guard let path = try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/\(pid)/exe") else { return nil }
        return path.hasSuffix(" (deleted)") ? nil : path
        #endif
    }
}
