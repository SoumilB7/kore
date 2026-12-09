import Darwin

enum CrashTrap {
    private static let signals: [Int32] = [SIGTRAP, SIGABRT, SIGILL, SIGSEGV, SIGBUS, SIGFPE]
    private nonisolated(unsafe) static let current = UnsafeMutablePointer<CChar>.allocate(capacity: 256)
    private nonisolated(unsafe) static let words = UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>.allocate(capacity: 32)
    private nonisolated(unsafe) static let frames = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: 128)
    private nonisolated(unsafe) static var installed = false

    static func install() {
        guard !installed else { return }
        installed = true
        current.initialize(to: 0)
        words.initialize(repeating: nil, count: 32)
        let names: [Int32: String] = [
            SIGTRAP: "SIGTRAP, a Swift runtime trap", SIGABRT: "SIGABRT, an abort", SIGILL: "SIGILL",
            SIGSEGV: "SIGSEGV, a bad access", SIGBUS: "SIGBUS, a bad access", SIGFPE: "SIGFPE",
        ]
        for (number, name) in names { words[Int(number)] = strdup(name) }
        let size = Int(SIGSTKSZ) * 4
        var stack = stack_t(ss_sp: malloc(size), ss_size: size, ss_flags: 0)
        sigaltstack(&stack, nil)
        for number in signals {
            var action = sigaction()
            action.__sigaction_u.__sa_handler = crashTrapped
            action.sa_flags = SA_ONSTACK
            sigemptyset(&action.sa_mask)
            sigaction(number, &action, nil)
        }
    }

    static func running(_ name: String) {
        guard installed else { return }
        _ = name.withCString { strlcpy(current, $0, 256) }
    }

    fileprivate static func report(_ number: Int32) {
        func put(_ fd: Int32, _ text: StaticString) { _ = write(fd, text.utf8Start, text.utf8CodeUnitCount) }
        func put(_ fd: Int32, _ text: UnsafePointer<CChar>) { _ = write(fd, text, strlen(text)) }
        func line(_ fd: Int32) {
            put(fd, "\nFAIL ")
            if current.pointee == 0 { put(fd, "(between storylines)") } else { put(fd, UnsafePointer(current)) }
            put(fd, "  the storyline host crashed (")
            if number >= 0, number < 32, let what = words[Int(number)] { put(fd, UnsafePointer(what)) } else { put(fd, "a signal") }
            put(fd, "); it exits without a crash report\n")
        }
        line(1)
        line(2)
        let count = backtrace(frames, 128)
        backtrace_symbols_fd(frames, count, 2)
        _exit(128 + number)
    }
}

private func crashTrapped(_ number: Int32) {
    CrashTrap.report(number)
}
