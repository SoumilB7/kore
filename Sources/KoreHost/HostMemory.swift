import Foundation
import KoreHostSys
#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

#if os(Linux)
@_silgen_name("mi_collect")
private func mi_collect(_ force: Bool)
#endif

@MainActor
package enum HostMemory {
    private static var due = false

    // Linux: a transparent huge page touched once stays resident whole, so the idle daemon uses small pages.
    package static func smallPages() { _ = kore_host_disable_thp() }

    // PR_SET_DUMPABLE 0 stops same-user processes ptracing or reading /proc/<pid> of the daemon; exec resets it.
    package static func keepPrivate() {
        #if os(Linux)
        if kore_set_dumpable(0) != 0 { HostJournal.note("not private", ["reason": String(cString: strerror(errno))]) }
        #endif
    }

    static var dumpable: Bool? {
        #if os(Linux)
        kore_dumpable() == 1
        #else
        nil
        #endif
    }

    static func releaseSoon() {
        #if os(Linux)
        guard !due else { return }
        due = true
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                due = false
                release()
            }
        }
        #endif
    }

    package static func release() {
        #if os(Linux)
        mi_collect(true)
        guard let maps = try? String(contentsOfFile: "/proc/self/maps", encoding: .utf8),
            let me = try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/exe")
        else { return }
        for line in maps.split(separator: "\n") where line.hasSuffix(me) {
            let range = line.split(separator: " ")[0].split(separator: "-")
            guard range.count == 2, let start = UInt(range[0], radix: 16), let end = UInt(range[1], radix: 16),
                let address = UnsafeMutableRawPointer(bitPattern: start)
            else { continue }
            // 21 is MADV_PAGEOUT (Linux 5.4+): reclaim these pages now; clean file pages just drop.
            _ = madvise(address, Int(end - start), 21)
        }
        #endif
    }
}
