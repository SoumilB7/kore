import Darwin
import Foundation
import QuartzCore

package final class StallStacks: @unchecked Sendable {
    static let shared = StallStacks()

    let after: Double
    private let period: Double
    private let perMinute: Int
    private var lock = os_unfair_lock()
    private var thread: thread_act_t = 0
    private var stepAt: Double = 0
    private var step: UInt64 = 0
    private var sampledStep: UInt64 = 0
    private var taken: [Double] = []
    private var pending: [String]?
    private(set) var samples = 0
    private var timer: DispatchSourceTimer?
    private var asleep = false
    private var lookedStep: UInt64 = 0
    private(set) var sleeps = 0
    private let quickPeriod: Double
    private var quickUntil: Double = 0
    private let buffer = UnsafeMutablePointer<UInt>.allocate(capacity: StallStacks.depth)
    private static let depth = 64
    static let kept = 30

    package init(after: Double = 0.3, period: Double = 1.0, quickPeriod: Double = 0.05, perMinute: Int = 3) {
        self.after = after
        self.period = period
        self.quickPeriod = quickPeriod
        self.perMinute = perMinute
    }

    package func start() {
        guard timer == nil else { return }
        thread = mach_thread_self()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "kore.stall-stacks", qos: .userInteractive))
        timer.schedule(deadline: .now() + period, repeating: period, leeway: .milliseconds(Int(period * 500)))
        timer.setEventHandler { [weak self] in self?.look() }
        os_unfair_lock_lock(&lock)
        self.timer = timer
        os_unfair_lock_unlock(&lock)
        timer.resume()
    }

    package func quicken(for seconds: Double) {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        guard let timer else { return }
        let quick = quickUntil > 0
        quickUntil = CACurrentMediaTime() + seconds
        if !quick { timer.schedule(deadline: .now() + quickPeriod, repeating: quickPeriod, leeway: .milliseconds(Int(quickPeriod * 200))) }
        if asleep {
            asleep = false
            timer.resume()
        }
    }

    var isQuick: Bool {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return quickUntil > 0
    }

    package func stop() {
        os_unfair_lock_lock(&lock)
        let timer = self.timer
        if asleep { timer?.resume() }
        asleep = false
        quickUntil = 0
        self.timer = nil
        os_unfair_lock_unlock(&lock)
        timer?.cancel()
        if thread != 0 { mach_port_deallocate(mach_task_self_, thread) }
        thread = 0
    }

    package func step(_ now: Double) {
        os_unfair_lock_lock(&lock)
        stepAt = now
        step &+= 1
        if asleep {
            asleep = false
            timer?.resume()
        }
        os_unfair_lock_unlock(&lock)
    }

    package func idle() {
        os_unfair_lock_lock(&lock)
        stepAt = 0
        os_unfair_lock_unlock(&lock)
    }

    package func take() -> [String]? {
        os_unfair_lock_lock(&lock)
        defer { pending = nil; os_unfair_lock_unlock(&lock) }
        return pending
    }

    private func look() {
        let now = CACurrentMediaTime()
        os_unfair_lock_lock(&lock)
        if quickUntil > 0, now > quickUntil, let timer {
            quickUntil = 0
            timer.schedule(deadline: .now() + period, repeating: period, leeway: .milliseconds(Int(period * 500)))
        }
        if stepAt == 0, step == lookedStep, !asleep, let timer {
            asleep = true
            sleeps += 1
            timer.suspend()
            os_unfair_lock_unlock(&lock)
            return
        }
        lookedStep = step
        taken.removeAll { now - $0 > 60 }
        guard thread != 0, stepAt > 0, now - stepAt > after, sampledStep != step, taken.count < perMinute else {
            os_unfair_lock_unlock(&lock)
            return
        }
        sampledStep = step
        taken.append(now)
        let held = step
        os_unfair_lock_unlock(&lock)
        let count = walk()
        guard count > 0 else { return }
        let frames = Self.frames(UnsafeBufferPointer(start: buffer, count: count))
        os_unfair_lock_lock(&lock)
        samples += 1
        if step == held { pending = frames }
        os_unfair_lock_unlock(&lock)
    }

    private func walk() -> Int {
        #if arch(arm64)
        let thread = self.thread
        let buffer = self.buffer
        let depth = Self.depth
        var state = arm_thread_state64_t()
        var size = mach_msg_type_number_t(MemoryLayout<arm_thread_state64_t>.size / MemoryLayout<natural_t>.size)
        var pair: (UInt, UInt) = (0, 0)
        guard thread_suspend(thread) == KERN_SUCCESS else { return 0 }
        defer { thread_resume(thread) }
        let got = withUnsafeMutablePointer(to: &state) {
            $0.withMemoryRebound(to: natural_t.self, capacity: Int(size)) { thread_get_state(thread, thread_state_flavor_t(ARM_THREAD_STATE64), $0, &size) }
        }
        guard got == KERN_SUCCESS else { return 0 }
        let mask: UInt = 0x0000_7FFF_FFFF_FFFF
        var n = 0
        buffer[n] = UInt(state.__pc) & mask
        n += 1
        buffer[n] = UInt(state.__lr) & mask
        n += 1
        var fp = UInt(state.__fp)
        while n < depth, fp != 0, fp & 7 == 0 {
            var read: vm_size_t = 0
            let ok = withUnsafeMutablePointer(to: &pair) {
                vm_read_overwrite(mach_task_self_, vm_address_t(fp), vm_size_t(16), vm_address_t(UInt(bitPattern: $0)), &read)
            }
            guard ok == KERN_SUCCESS, read == 16, pair.1 != 0 else { break }
            buffer[n] = pair.1 & mask
            n += 1
            guard pair.0 > fp else { break }
            fp = pair.0
        }
        return n
        #else
        return 0
        #endif
    }

    static func frames(_ addresses: UnsafeBufferPointer<UInt>) -> [String] {
        var frames: [String] = []
        for address in addresses {
            var info = Dl_info()
            guard dladdr(UnsafeRawPointer(bitPattern: address), &info) != 0, let file = info.dli_fname else { continue }
            let image = (String(cString: file) as NSString).lastPathComponent
            let offset = address - UInt(bitPattern: info.dli_fbase)
            let symbol = info.dli_sname.map { demangle(String(cString: $0)) } ?? "?"
            frames.append("\(symbol) \(image)+0x\(String(offset, radix: 16))")
            if frames.count == kept { break }
        }
        return frames
    }

    private typealias Demangle = @convention(c) (
        UnsafePointer<CChar>?, Int, UnsafeMutablePointer<CChar>?, UnsafeMutablePointer<Int>?, UInt32
    ) -> UnsafeMutablePointer<CChar>?
    private static let swiftDemangle: Demangle? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "swift_demangle")
        .map { unsafeBitCast($0, to: Demangle.self) }

    static func demangle(_ mangled: String) -> String {
        guard let swiftDemangle, let out = mangled.withCString({ swiftDemangle($0, strlen($0), nil, nil, 0) }) else { return mangled }
        defer { free(out) }
        var name = String(cString: out)
        if let paren = name.firstIndex(of: "(") { name = String(name[..<paren]) }
        return String(name.suffix(60))
    }
}
