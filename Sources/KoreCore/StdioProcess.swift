import Foundation

public struct ProcessEnd: Sendable, Equatable {
    public let code: Int32
    public let signal: Bool

    public init(code: Int32, signal: Bool) {
        self.code = code
        self.signal = signal
    }

    public var field: (key: String, value: String) { (signal ? "signal" : "status", String(code)) }
}

package struct PendingCLIShutdown: Error, Sendable {
    private let io: StdioProcess
    init(_ io: StdioProcess) { self.io = io }
    package func wait(within limit: Duration) async -> Bool {
        io.prepareOwnedClose()
        io.close()
        return await io.waitForExit(within: limit)
    }
}

package final class StdioProcess: @unchecked Sendable {
    enum Output: Sendable {
        case line(Data)
        case stderr(String)
        case exited(status: Int32)
    }

    let output: AsyncStream<Output>
    // Only touched from the owning actor or Foundation's handlers; that is what makes unchecked Sendable safe.
    private let process = Process()
    private let stdin: FileHandle
    private let track: CassetteTrack?
    private let ends = ClosedEnds()
    var readEndsClosed: Int { ends.value }

    final class ClosedEnds: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { lock.withLock { count } }
        func bump() { lock.withLock { count += 1 } }
    }

    package static let recorder = HostSetting<CassetteRecorder?>(nil)

    static let running = Running()

    init(executable: URL, arguments: [String], cwd: URL?, environment: [String: String]) throws {
        signal(SIGPIPE, SIG_IGN)

        let stdinPipe = Pipe(), stdoutPipe = Pipe(), stderrPipe = Pipe()
        let started = Disclaim.wrap(executable.path, arguments)
        process.executableURL = URL(fileURLWithPath: started.executable)
        process.arguments = started.arguments
        process.currentDirectoryURL = cwd
        process.environment = environment
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        stdin = stdinPipe.fileHandleForWriting.noSigPipe()
        let track = Self.recorder.value?.begin(executable: executable, arguments: arguments, cwd: cwd)
        self.track = track

        let (output, sink) = AsyncStream<Output>.makeStream(bufferingPolicy: .unbounded)
        self.output = output

        let (chunks, chunkSink) = AsyncStream<Data>.makeStream()
        // Close each read end at EOF; otherwise the pipe descriptor leaks as long as this object lives.
        let closedEnds = ends
        stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
            guard let data = handle.readNow().chunk else { return }
            if data.isEmpty {
                handle.readabilityHandler = nil
                Self.closeAfterHandler(handle) { closedEnds.bump() }
                chunkSink.finish()
            } else {
                chunkSink.yield(data)
            }
        }
        let (stderrEnded, stderrEnd) = AsyncStream<Void>.makeStream()
        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            guard let data = handle.readNow().chunk else { return }
            if data.isEmpty {
                handle.readabilityHandler = nil
                Self.closeAfterHandler(handle) { closedEnds.bump() }
                stderrEnd.finish()
            } else {
                let text = String(decoding: data, as: UTF8.self)
                if let track { for line in text.split(separator: "\n") { track.record(.err, String(line)) } }
                sink.yield(.stderr(text))
            }
        }
        let (exits, exitSink) = AsyncStream<Int32>.makeStream()
        let key = ObjectIdentifier(self)
        let ending = ending
        process.terminationHandler = { process in
            ending.set(ProcessEnd(code: process.terminationStatus, signal: process.terminationReason == .uncaughtSignal))
            Self.running.remove(key)
            ChildReaper.shared.forget(process.processIdentifier)
            AgentPasses.shared.ended(process.processIdentifier)
            GuardRoots.shared.ended(process.processIdentifier)
            exitSink.yield(process.terminationStatus)
            exitSink.finish()
        }

        // Foundation starts each child in its own process group: the group is the CLI and what it runs.
        Self.running.insert(self, key)
        do { try process.run() } catch {
            Self.running.remove(key)
            throw error
        }
        ChildReaper.shared.watch(process.processIdentifier)
        AgentPasses.shared.started(process.processIdentifier, environment: environment)
        #if canImport(Darwin)
        GuardRoots.shared.started(process.processIdentifier, environment: environment, start: GuardDarwin.start(process.processIdentifier))
        #else
        GuardRoots.shared.started(process.processIdentifier, environment: environment, start: GuardLinux().start(process.processIdentifier))
        GuardLinux().preferKilled(process.processIdentifier)
        #endif

        Task {
            var lines = LineSplitter()
            for await chunk in chunks {
                for line in lines.feed(chunk) {
                    track?.record(.out, String(decoding: line, as: UTF8.self))
                    sink.yield(.line(line))
                }
            }
            if let last = lines.finish() {
                track?.record(.out, String(decoding: last, as: UTF8.self))
                sink.yield(.line(last))
            }
            var status: Int32 = -1
            for await s in exits { status = s }
            await withTaskGroup(of: Void.self) { group in
                group.addTask { for await _ in stderrEnded {} }
                group.addTask { try? await Task.sleep(for: .milliseconds(200)) }
                await group.next()
                group.cancelAll()
            }
            track?.exited(status)
            sink.yield(.exited(status: status))
            sink.finish()
        }
    }

    // On Linux FileHandle.close() inside its own readability handler traps in libdispatch; close elsewhere.
    static func closeAfterHandler(_ handle: FileHandle, then closed: (@Sendable () -> Void)? = nil) {
        DispatchQueue.global(qos: .utility).async {
            try? handle.close()
            closed?()
        }
    }

    func write(_ message: JSONValue) throws {
        var data = try message.encoded()
        // An OAuth code is a credential: never record it, even in a requested recording.
        if message["request"]?["subtype"]?.string != "claude_oauth_callback" {
            track?.record(.in, String(decoding: data, as: UTF8.self))
        }
        data.append(0x0A)
        try stdin.write(contentsOf: data)
    }

    var isRunning: Bool { process.isRunning }
    var pid: pid_t { process.processIdentifier }
    var end: ProcessEnd? { ending.value }
    private let ending = Ending()
    private let closingTree = ClosingTree()

    private final class ClosingTree: @unchecked Sendable {
        private let lock = NSLock()
        private var saved: [ProcessChild] = []
        func add(_ children: [ProcessChild]) {
            lock.withLock { for child in children where !saved.contains(child) { saved.append(child) } }
        }
        var all: [ProcessChild] { lock.withLock { saved } }
    }

    private final class Ending: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: ProcessEnd?
        var value: ProcessEnd? { lock.withLock { stored } }
        func set(_ end: ProcessEnd) { lock.withLock { stored = end } }
    }

    func close(grace: Duration = .seconds(5)) {
        if let root = ProcessChild(pid) { closingTree.add(root.descendants() + [root]) }
        try? stdin.close()
        send(SIGTERM)
        let process = process, tree = closingTree, wait = Int(grace / .milliseconds(1))
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(wait)) {
            if process.isRunning {
                let pid = process.processIdentifier
                let all = Self.tree(pid)
                kill(-pid, SIGKILL)
                for pid in all { kill(pid, SIGKILL) }
            }
            let left = tree.all.filter(\.alive)
            guard !left.isEmpty else { return }
            for child in left { child.signal(SIGTERM) }
            DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(1)) {
                for child in left where child.alive { child.signal(SIGKILL) }
            }
        }
    }

    func prepareOwnedClose() {
        if let root = ProcessChild(pid) {
            let owned = root.stoppedTree()
            closingTree.add(owned)
            for child in owned { child.signal(SIGTERM); child.signal(SIGCONT) }
        }
        for child in closingTree.all { child.signal(SIGTERM) }
    }

    func waitForExit(within limit: Duration) async -> Bool {
        await Task.detached { [self] in
            let until = ContinuousClock.now + limit
            let forceAt = ContinuousClock.now + .seconds(5)
            while isRunning || closingTree.all.contains(where: \.alive) {
                guard ContinuousClock.now < until else { return false }
                if ContinuousClock.now >= forceAt {
                    for child in closingTree.all { child.signal(SIGKILL) }
                }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return true
        }.value
    }

    package static func closeAll(waiting limit: Duration = .milliseconds(500)) {
        close(running.all, waiting: limit)
    }

    // Background shells and monitors run in their own process groups; a group signal misses them.
    static func close(_ all: [StdioProcess], waiting limit: Duration) {
        let under = all.filter(\.isRunning).flatMap { tree($0.process.processIdentifier).dropLast() }
        for child in all { child.close() }
        for pid in under { kill(-pid, SIGTERM); kill(pid, SIGTERM) }
        let deadline = ContinuousClock.now + limit
        while all.contains(where: \.isRunning) || under.contains(where: alive), ContinuousClock.now < deadline {
            usleep(10_000)
        }
        for pid in under where alive(pid) { kill(pid, SIGKILL) }
    }

    private static func alive(_ pid: pid_t) -> Bool {
        guard kill(pid, 0) == 0 else { return false }
        #if canImport(Darwin)
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        return !(proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size && info.pbi_status == SZOMB)
        #else
        return ProcessChild(pid)?.alive ?? false
        #endif
    }

    private func send(_ signal: Int32) {
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        kill(-pid, signal)
        kill(pid, signal)
    }

    static func tree(_ pid: pid_t) -> [pid_t] {
        #if canImport(Darwin)
        var buffer = [pid_t](repeating: 0, count: 256)
        _ = proc_listchildpids(pid, &buffer, Int32(buffer.count * MemoryLayout<pid_t>.size))
        return buffer.filter { $0 > 0 }.flatMap(tree) + [pid]
        #else
        return (ProcessChild(pid)?.descendants().map(\.pid) ?? []) + [pid]
        #endif
    }

    final class Running: @unchecked Sendable {
        private let lock = NSLock()
        private var children: [ObjectIdentifier: StdioProcess] = [:]

        var all: [StdioProcess] { lock.withLock { Array(children.values) } }
        func contains(_ child: StdioProcess) -> Bool { lock.withLock { children[ObjectIdentifier(child)] != nil } }
        func insert(_ child: StdioProcess, _ key: ObjectIdentifier) { lock.withLock { children[key] = child } }
        func remove(_ key: ObjectIdentifier) { _ = lock.withLock { children.removeValue(forKey: key) } }
    }
}

// Split on \n only: Foundation's lines also breaks on U+2028/U+2029, which JSON strings may hold raw.
public struct LineSplitter: Sendable {
    private var buffer = Data()

    public init() {}

    public mutating func feed(_ chunk: Data) -> [Data] {
        var from = buffer.count
        buffer.append(chunk)
        var lines: [Data] = []
        var start = 0
        while let newline = Self.newline(in: buffer, from: from) {
            let line = buffer[(buffer.startIndex + start)..<(buffer.startIndex + newline)]
            if !Self.blank(line) { lines.append(Data(line)) }
            start = newline + 1
            from = start
        }
        if start > 0 { buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + start)) }
        return lines
    }

    public mutating func finish() -> Data? {
        defer { buffer = Data() }
        return buffer.isEmpty || Self.blank(buffer[...]) ? nil : buffer
    }

    private static func blank(_ line: Data.SubSequence) -> Bool {
        line.allSatisfy { $0 == 0x20 || $0 == 0x0D }
    }

    private static func newline(in data: Data, from offset: Int) -> Int? {
        guard offset < data.count else { return nil }
        return data.withUnsafeBytes { bytes -> Int? in
            guard let base = bytes.baseAddress, let found = memchr(base + offset, 0x0A, bytes.count - offset) else { return nil }
            return base.distance(to: UnsafeRawPointer(found))
        }
    }
}
