#if canImport(Darwin)
import Darwin
import Foundation

// Identify processes by pid plus kernel start time: a reused pid must never be signalled.
package struct ProcessChild: Sendable, Equatable {
    package let pid: pid_t
    private let seconds: UInt64
    private let microseconds: UInt64

    package init?(_ pid: pid_t) {
        guard pid > 1, let info = Self.info(pid) else { return nil }
        self.init(pid, info: info)
    }

    private init(_ pid: pid_t, info: proc_bsdinfo) {
        self.pid = pid
        seconds = info.pbi_start_tvsec
        microseconds = info.pbi_start_tvusec
    }

    package var alive: Bool {
        guard let info = Self.info(pid) else { return false }
        return matches(info) && info.pbi_status != SZOMB
    }

    package var executable: String? {
        guard alive else { return nil }
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    package func hasForegroundWork(terminal fd: Int32) -> Bool {
        guard alive, fd >= 0 else { return false }
        let foreground = tcgetpgrp(fd)
        return foreground > 0 && foreground != getpgid(pid)
    }

    // Capture the tree before signalling: children of a dead parent move to launchd.
    package func descendants() -> [ProcessChild] { descendants(stopping: false) }

    private func descendants(stopping: Bool) -> [ProcessChild] {
        guard alive else { return [] }
        var found: [ProcessChild] = []
        var seen: Set<pid_t> = [pid]
        func visit(_ parent: pid_t) {
            let needed = proc_listchildpids(parent, nil, 0)
            guard needed > 0 else { return }
            var children = [pid_t](repeating: 0, count: min(Int(needed) + 32, 65_536))
            let count = proc_listchildpids(parent, &children, Int32(children.count * MemoryLayout<pid_t>.size))
            guard count > 0 else { return }
            for child in children.prefix(Int(count)) where child > 1 && seen.insert(child).inserted {
                guard let info = Self.info(child), info.pbi_ppid == UInt32(parent), info.pbi_status != SZOMB else { continue }
                let identity = ProcessChild(child, info: info)
                if stopping { identity.signal(SIGSTOP) }
                visit(child)
                found.append(identity)
            }
        }
        visit(pid)
        return found
    }

    package func signal(_ signal: Int32) {
        guard let info = Self.info(pid), matches(info), info.pbi_status != SZOMB else { return }
        kill(pid, signal)
    }

    package func close(signal terminationSignal: Int32 = SIGTERM, immediately: Bool = false) {
        let owned = stoppedTree()
        for child in owned { child.signal(terminationSignal); child.signal(SIGCONT) }
        if immediately {
            for child in owned { child.signal(SIGKILL) }
        } else {
            Self.closing.schedule(owned)
        }
    }

    // The caller must signal and resume every returned process, including already-stopped jobs.
    func stoppedTree() -> [ProcessChild] {
        guard alive, Self.info(pid)?.pbi_ppid == UInt32(getpid()) else { return [] }
        signal(SIGSTOP)
        return descendants(stopping: true) + [self]
    }

    package static func finishClosing() { closing.finishAll() }
    private static let closing = Closing()

    private final class Closing: @unchecked Sendable {
        private let lock = NSLock()
        private var trees: [UUID: [ProcessChild]] = [:]

        func schedule(_ children: [ProcessChild]) {
            let id = UUID()
            lock.withLock { trees[id] = children }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(350)) {
                let children = self.lock.withLock { self.trees.removeValue(forKey: id) } ?? []
                for child in children { child.signal(SIGKILL) }
            }
        }
        func finishAll() {
            let children = lock.withLock {
                let children = trees.values.flatMap { $0 }
                trees = [:]
                return children
            }
            for child in children { child.signal(SIGKILL) }
        }
    }

    private func matches(_ info: proc_bsdinfo) -> Bool {
        info.pbi_start_tvsec == seconds && info.pbi_start_tvusec == microseconds
    }

    package static func parent(of pid: pid_t) -> pid_t? {
        guard pid > 1, let info = info(pid), info.pbi_status != SZOMB else { return nil }
        return pid_t(info.pbi_ppid)
    }

    private static func info(_ pid: pid_t) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size ? info : nil
    }
}
#endif
