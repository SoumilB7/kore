import Foundation

#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

enum HostClock {
    static func mono() -> (boot: String, ms: Int64) {
        var spec = timespec()
        #if os(Linux)
        clock_gettime(CLOCK_BOOTTIME, &spec)
        let boot = (try? String(contentsOfFile: "/proc/sys/kernel/random/boot_id", encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        #else
        clock_gettime(CLOCK_MONOTONIC, &spec)
        let boot = bootTime
        #endif
        return (boot, Int64(spec.tv_sec) * 1000 + Int64(spec.tv_nsec) / 1_000_000)
    }

    #if !os(Linux)
    private static let bootTime: String = {
        var time = timeval()
        var size = MemoryLayout<timeval>.size
        sysctlbyname("kern.boottime", &time, &size, nil, 0)
        return "\(time.tv_sec)"
    }()
    #endif
}
