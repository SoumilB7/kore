import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// The program a service sends from (`allow <name> --service --from <program>`): a pass copied
/// out of its file sends nothing from another program. Read from the kernel, never from what the
/// caller says:
/// - a full path: the caller (`kore send --as`) or a process above it runs that executable (a
///   Mac's `proc_pidpath`, Linux's `/proc/<pid>/exe`);
/// - on Linux, a systemd unit (`slack-watch.service`): the caller runs in that unit's cgroup
///   (`/proc/<pid>/cgroup`), as everything a unit starts does.
/// What it can't stop: a process of the same user that runs the same executable (an interpreter
/// named as the program lets in any script it runs), or that moves itself into the unit's cgroup
/// (a user's own systemd tree is theirs to write).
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

    /// Whether the process `pid` runs from `from`. Unreadable is no.
    public func runs(_ from: String, pid: Int32) -> Bool {
        guard pid > 1 else { return false }
        if !from.hasPrefix("/") {
            guard let path = cgroup(pid) else { return false }
            return path.split(separator: "/").contains { $0 == from }
        }
        var at = pid
        var seen: Set<Int32> = []
        for _ in 0..<64 where at > 1 && seen.insert(at).inserted {
            if executable(at) == from { return true }
            guard let up = parent(at) else { return false }
            at = up
        }
        return false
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
