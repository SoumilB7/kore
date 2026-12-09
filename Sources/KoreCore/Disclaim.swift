#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import Foundation

// Activity Monitor charges an app for every process it started; disclaiming responsibility avoids that.
public enum Disclaim {
    public static let flag = "--disclaimed-exec"

    nonisolated(unsafe) public static var trampoline: String?

    package static func wrap(_ executable: String, _ arguments: [String]) -> (executable: String, arguments: [String]) {
        guard let trampoline else { return (executable, arguments) }
        return (trampoline, [flag, executable] + arguments)
    }

    #if canImport(Darwin)
    public static func execIfAsked() {
        let args = CommandLine.arguments
        guard args.count >= 3, args[1] == flag else { return }
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        var none = sigset_t(), all = sigset_t()
        sigemptyset(&none)
        sigfillset(&all)
        posix_spawnattr_setsigmask(&attributes, &none)
        posix_spawnattr_setsigdefault(&attributes, &all)
        // Pass only stdio: SwiftTerm forks close nothing, so a shell would hold every CLI's stdin pipe open.
        posix_spawnattr_setflags(
            &attributes, Int16(POSIX_SPAWN_SETEXEC | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_CLOEXEC_DEFAULT))
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        for fd in Int32(0)...2 { posix_spawn_file_actions_addinherit_np(&actions, fd) }
        _ = setDisclaim.map { $0(&attributes, 1) }
        var argv: [UnsafeMutablePointer<CChar>?] = args.dropFirst(2).map { strdup($0) } + [nil]
        var pid: pid_t = 0
        let error = posix_spawn(&pid, args[2], &actions, &attributes, &argv, environ)
        FileHandle.standardError.write(Data("\(args[2]): \(String(cString: strerror(error)))\n".utf8))
        exit(127)
    }

    static func responsible(for pid: pid_t) -> pid_t? { responsibleFor.map { $0(pid) } }

    private typealias SetDisclaim = @convention(c) (UnsafeMutablePointer<posix_spawnattr_t?>, Int32) -> Int32
    private typealias ResponsibleFor = @convention(c) (pid_t) -> pid_t
    private static let setDisclaim = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_spawnattrs_setdisclaim")
        .map { unsafeBitCast($0, to: SetDisclaim.self) }
    private static let responsibleFor = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid")
        .map { unsafeBitCast($0, to: ResponsibleFor.self) }
    #else
    // Children inherit ignored signals and blocked masks; reset them or SIGTERM never reaches them.
    public static func execIfAsked() {
        let args = CommandLine.arguments
        guard args.count >= 3, args[1] == flag else { return }
        for number: Int32 in 1..<65 where number != SIGKILL && number != SIGSTOP { _ = signal(number, SIG_DFL) }
        var none = sigset_t()
        sigemptyset(&none)
        sigprocmask(SIG_SETMASK, &none, nil)
        var argv: [UnsafeMutablePointer<CChar>?] = args.dropFirst(2).map { strdup($0) } + [nil]
        execv(args[2], &argv)
        FileHandle.standardError.write(Data("\(args[2]): \(String(cString: strerror(errno)))\n".utf8))
        exit(127)
    }

    static func responsible(for pid: pid_t) -> pid_t? { nil }
    #endif
}
