import Foundation
import KoreCore
import KoreHostSys
import LinkProtocol
import Tailnet
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

@MainActor
final class HostTerminals {
    var sides: HostSides?
    private var ptys: [String: HostPty] = [:]
    var ran: ((String) -> Void)?
    var changed: (() -> Void)?
    var base: [String: String]?

    func busy(in folder: String) -> Bool {
        ptys.values.contains { $0.busy && ($0.cwd == folder || $0.cwd.hasPrefix(folder.hasSuffix("/") ? folder : folder + "/")) }
    }

    func rehome(_ grant: String, to holder: String) {
        for pty in ptys.values where pty.grant == grant { pty.grant = holder }
    }

    func open(_ ask: PtyOpen, grant: String, client: LinkClient, served: [String]) -> PtyResult {
        guard let cwd = ServedPath.inside(ask.cwd, served: served, folder: true) else {
            return .refused(ask.id, .deniedPath, "Only folders this box serves.")
        }
        guard let shell = Self.shell(ask.shell) else { return .refused(ask.id, .invalid, "That shell isn't one this box lists.") }
        if let refusal = sides?.refusal(cwd) { return .refused(ask.id, refusal.code, refusal.message) }
        let live = ptys.values.filter { $0.grant == grant && $0.exitCode == nil }
        if live.count >= PtyWire.maxPerGrant {
            let left = live.filter { $0.client == nil }
            guard let oldest = left.filter({ !$0.busy }).min(by: { $0.opened < $1.opened }) else {
                let line = left.isEmpty ? "\(PtyWire.maxPerGrant) terminals are open on this box already."
                    : "\(PtyWire.maxPerGrant) terminals are open on this box, each running something."
                return .refused(ask.id, .busy, line)
            }
            close(oldest.id)
        }
        let id = "p" + String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16)).lowercased()
        guard let pty = HostPty(id: id, grant: grant, cwd: cwd, shell: shell, cols: ask.cols, rows: ask.rows, environment: Self.environment(shell: shell, cwd: cwd, base: base ?? ProcessInfo.processInfo.environment)) else {
            return .refused(ask.id, .busy, "The box couldn't start a shell.")
        }
        pty.onExit = { [weak self] pty in self?.exited(pty) }
        pty.onRan = { [weak self] folder in
            self?.ran?(folder)
            self?.changed?()
        }
        ptys[id] = pty
        GuardRoots.shared.register(pty.pid, start: GuardHere.start(pty.pid), owner: .terminal(id))
        HostResourceGuard.current?.track()
        pty.attach(client, after: 0)
        HostJournal.note("pty open", ["grant": grant, "pty": id, "shell": pty.shellName])
        return PtyResult(id: ask.id, ok: true, ptyId: id, shell: pty.shellName)
    }

    func attach(_ ask: PtyAttach, grant: String, client: LinkClient) -> PtyResult {
        guard let pty = ptys[ask.ptyId], pty.grant == grant else {
            return .refused(ask.id, .invalid, "That terminal isn't on the box any more.", gone: true)
        }
        if let cols = ask.cols, let rows = ask.rows { pty.resize(cols: cols, rows: rows) }
        let result = PtyResult(id: ask.id, ok: true, ptyId: pty.id, shell: pty.shellName, exited: pty.exitCode)
        client.sendRaw(StreamWire.encode(result))
        pty.attach(client, after: ask.after)
        if pty.exitCode != nil { ptys[pty.id] = nil }
        return result
    }

    func input(_ ask: PtyInput, grant: String) {
        guard let pty = ptys[ask.ptyId], pty.grant == grant, let bytes = ask.bytes else { return }
        pty.write(bytes)
    }

    func resize(_ ask: PtyResize, grant: String) {
        guard let pty = ptys[ask.ptyId], pty.grant == grant else { return }
        pty.resize(cols: ask.cols, rows: ask.rows)
    }

    func close(_ ask: PtyClose, grant: String) {
        guard let pty = ptys[ask.ptyId], pty.grant == grant else { return }
        close(pty.id)
    }

    func stop(in folder: String) -> [HostPty] {
        let inside = ptys.values.filter { SyncPaths.within($0.cwd, folder) }
        for pty in inside { close(pty.id) }
        return inside.filter { $0.exitCode == nil }
    }

    func ended(_ pty: HostPty, within limit: Duration = .seconds(5)) async {
        guard pty.exitCode == nil else { return }
        let gone = AsyncStream<Void> { done in
            let before = pty.onExit
            pty.onExit = { pty in
                before?(pty)
                done.finish()
            }
            Task {
                try? await Task.sleep(for: limit)
                done.finish()
            }
        }
        for await _ in gone {}
    }

    private func close(_ id: String) {
        guard let pty = ptys.removeValue(forKey: id) else { return }
        HostJournal.note("pty close", ["grant": pty.grant, "pty": id])
        defer { changed?() }
        if pty.exitCode == nil {
            closing[id] = pty
            let client = pty.client
            pty.onExit = { [weak self, weak client] pty in
                self?.closing[pty.id] = nil
                self?.exited(pty)
                if let code = pty.exitCode { client?.sendRaw(StreamWire.encode(PtyExit(ptyId: pty.id, code: code))) }
            }
        }
        pty.hangUp()
    }

    private var closing: [String: HostPty] = [:]

    func detach(_ client: LinkClient) {
        for pty in ptys.values where pty.client === client {
            pty.detach()
            pty.armExpiry { [weak self] in self?.close(pty.id) }
        }
    }

    func drained(_ client: LinkClient) {
        for pty in ptys.values where pty.client === client { pty.resume() }
    }

    func closeAll(of client: LinkClient) { detach(client) }

    func left(grant: String) -> [PtyListed.Entry] {
        ptys.values.filter { $0.grant == grant && $0.client == nil && $0.exitCode == nil }
            .sorted { ($0.detachedAt ?? .distantPast) < ($1.detachedAt ?? .distantPast) }
            .map { PtyListed.Entry(ptyId: $0.id, cwd: $0.cwd, shell: $0.shellName, left: Int64(($0.detachedAt ?? Date()).timeIntervalSince1970 * 1000)) }
    }

    func stopAll() {
        for id in Array(ptys.keys) { close(id) }
    }

    func end(heldBy gone: (UUID) -> Bool, grantGone: (String) -> Bool = { _ in false }) {
        for pty in Array(ptys.values) {
            if let device = UUID(uuidString: pty.grant) {
                guard gone(device) else { continue }
            } else {
                guard grantGone(pty.grant) else { continue }
            }
            close(pty.id)
        }
    }

    private func exited(_ pty: HostPty) {
        GuardRoots.shared.ended(pty.pid)
        HostJournal.note("pty exit", ["grant": pty.grant, "pty": pty.id, "code": "\(pty.exitCode ?? -1)"])
        if pty.client != nil { ptys[pty.id] = nil }
        changed?()
    }

    var ids: [String] { ptys.values.filter { $0.exitCode == nil }.map(\.id) }
    var running: Int { ptys.values.filter(\.busy).count }

    func showGuardLine(_ id: String, _ line: String) { ptys[id]?.showGuardLine(line) }

    var count: Int { ptys.count }
    func kept(_ id: String) -> String { ptys[id].map { String(decoding: $0.keptBytes, as: UTF8.self) } ?? "" }
    var reaping: Int { closing.count }

    static func shell(_ asked: String?) -> String? {
        let listed = (try? String(contentsOfFile: "/etc/shells", encoding: .utf8))?
            .split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.hasPrefix("/") } ?? []
        if let asked {
            return listed.contains(asked) && FileManager.default.isExecutableFile(atPath: asked) ? asked : nil
        }
        if let entry = getpwuid(getuid()), let pw = entry.pointee.pw_shell {
            let own = String(cString: pw)
            if own.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: own) { return own }
        }
        return ["/bin/bash", "/bin/sh"].first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static func environment(shell: String, cwd: String, base: [String: String]) -> [String: String] {
        var env = CLIExecutable.withoutHostSession(base)
        for name in ["CODEX_THREAD_ID", "INVOCATION_ID", "JOURNAL_STREAM", "NOTIFY_SOCKET", "LISTEN_FDS", "LISTEN_PID", "LISTEN_FDNAMES", "MANAGERPID", "SYSTEMD_EXEC_PID"] {
            env[name] = nil
        }
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env["SHELL"] = shell
        env["PWD"] = cwd
        if env["LANG"] == nil, env["LC_ALL"] == nil, env["LC_CTYPE"] == nil { env["LANG"] = "C.UTF-8" }
        if let entry = getpwuid(getuid()) {
            if env["USER"] == nil, let name = entry.pointee.pw_name { env["USER"] = String(cString: name) }
            if env["LOGNAME"] == nil { env["LOGNAME"] = env["USER"] }
            if env["HOME"] == nil, let dir = entry.pointee.pw_dir { env["HOME"] = String(cString: dir) }
        }
        return env
    }
}

@MainActor
final class HostPty {
    let id: String
    var grant: String
    let cwd: String
    let shellName: String
    let pid: pid_t
    private var fd: Int32
    private var identity: Sockets.Identity?
    private var reader: DispatchSourceRead?
    private var reading = false
    private var writer: DispatchSourceWrite?
    private var exitWatch: DispatchSourceProtocol?
    private var pidfd: Int32 = -1
    private(set) var exitCode: Int32?
    private(set) weak var client: LinkClient?
    private(set) var detachedAt: Date?
    let opened = DispatchTime.now().uptimeNanoseconds
    private var expiry: DispatchWorkItem?
    private var killLater: DispatchWorkItem?

    private var ring = Data()
    var keptBytes: Data { ring }
    private var kept: Int64 = 0
    private var written: Int64 = 0
    private var sentTo: Int64 = 0
    private var flush: DispatchWorkItem?
    private var lastFlush = DispatchTime(uptimeNanoseconds: 0)
    private var unwritten = Data()
    private var ranCommand = false
    private var settle: DispatchWorkItem?
    private var saidBusy: Bool?

    var onExit: ((HostPty) -> Void)?
    var onRan: ((String) -> Void)?

    init?(id: String, grant: String, cwd: String, shell: String, cols: Int, rows: Int, environment: [String: String]) {
        self.id = id
        self.grant = grant
        self.cwd = cwd
        shellName = (shell as NSString).lastPathComponent
        let argv = ["-" + shellName]
        let envp = environment.map { "\($0.key)=\($0.value)" }.sorted()
        var master: Int32 = -1
        let child = withCStrings(argv) { argvp in
            withCStrings(envp) { envpp in
                kore_pty_spawn(shell, argvp, envpp, cwd, UInt16(clamping: cols), UInt16(clamping: rows), &master)
            }
        }
        guard child > 0, master >= 0 else { return nil }
        pid = child
        fd = master
        identity = Sockets.identity(master)
        startReading()
        watchExit()
    }

    func attach(_ client: LinkClient, after: Int64?) {
        self.client = client
        detachedAt = nil
        expiry?.cancel()
        expiry = nil
        if let after, after >= kept, after <= written {
            sentTo = after
            send(reset: false)
        } else {
            sentTo = kept
            send(reset: true)
        }
        if let code = exitCode { client.sendRaw(StreamWire.encode(PtyExit(ptyId: id, code: code))) }
        saidBusy = nil
        tellBusy()
        resume()
    }

    var busy: Bool {
        guard exitCode == nil, fd >= 0 else { return false }
        let group = tcgetpgrp(fd)
        return group > 0 && group != pid
    }

    private func tellBusy() {
        guard let client, exitCode == nil, fd >= 0 else { return }
        let group = tcgetpgrp(fd)
        let busy = group > 0 && group != pid
        guard busy != saidBusy else { return }
        saidBusy = busy
        client.sendRaw(StreamWire.encode(PtyState(ptyId: id, busy: busy)))
    }

    func detach() {
        client = nil
        detachedAt = Date()
        flush?.cancel()
        flush = nil
        resume()
    }

    func armExpiry(_ expired: @escaping @MainActor () -> Void) {
        expiry?.cancel()
        let work = DispatchWorkItem { MainActor.assumeIsolated { expired() } }
        expiry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + PtyWire.detachedLife, execute: work)
    }

    func write(_ bytes: Data) {
        guard exitCode == nil, fd >= 0, !bytes.isEmpty else { return }
        if bytes.contains(13) || bytes.contains(10) { ranCommand = true }
        unwritten.append(bytes)
        drainInput()
    }

    private func drainInput() {
        while !unwritten.isEmpty, fd >= 0 {
            let done = unwritten.withUnsafeBytes { raw in sysWrite(fd, raw.baseAddress!, raw.count) }
            if done > 0 {
                unwritten.dropFront(done)
                continue
            }
            if done < 0, errno == EINTR { continue }
            if done < 0, errno == EAGAIN || errno == EWOULDBLOCK { break }
            unwritten = Data()
        }
        if unwritten.isEmpty {
            writer?.cancel()
            writer = nil
        } else if writer == nil {
            let watched = dup(fd)
            guard watched >= 0 else { return }
            let source = DispatchSource.makeWriteSource(fileDescriptor: watched, queue: .main)
            source.setCancelHandler { _ = sysClose(watched) }
            source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.drainInput() } }
            writer = source
            source.resume()
        }
    }

    func resize(cols: Int, rows: Int) {
        guard fd >= 0, PtyWire.validSize(cols, rows) else { return }
        _ = kore_pty_resize(fd, UInt16(cols), UInt16(rows))
    }

    private func startReading() {
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.read() } }
        let fd = fd
        source.setCancelHandler { _ = sysClose(fd) }
        reader = source
        reading = true
        source.resume()
    }

    private func pause() {
        guard reading else { return }
        reading = false
        reader?.suspend()
    }

    func resume() {
        guard !reading, let reader, fd >= 0 else { return }
        if let client, client.backlog >= HostSocket.lowWater { return }
        reading = true
        reader.resume()
    }

    private func read() {
        guard let identity, Sockets.identity(fd) == identity else {
            HostJournal.note("terminal fd lost", ["pty": id])
            endReading()
            return
        }
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var took = 0
        while took < 256 * 1024 {
            let count = buffer.withUnsafeMutableBytes { raw in sysRead(fd, raw.baseAddress, raw.count) }
            if count > 0 {
                took += count
                keep(buffer[0..<count])
                continue
            }
            if count < 0, errno == EINTR { continue }
            if count < 0, errno == EAGAIN || errno == EWOULDBLOCK { break }
            endReading()
            return
        }
        if ranCommand { armSettle() }
        guard let client else { return }
        if written - sentTo >= Int64(PtyWire.chunkMax) * 2 || client.backlog >= HostSocket.lowWater { pause() }
        schedule()
    }

    private(set) var guardLines: [String] = []

    func showGuardLine(_ line: String) {
        guardLines.append(line)
        keep(Array("\r\n\u{1B}[33m\(line)\u{1B}[0m\r\n".utf8)[...])
        if client != nil { schedule() }
    }

    private func keep(_ bytes: ArraySlice<UInt8>) {
        ring.append(contentsOf: bytes)
        written += Int64(bytes.count)
        if ring.count > PtyWire.scrollback + 64 * 1024 {
            let drop = ring.count - PtyWire.scrollback
            ring.dropFront(drop)
            kept += Int64(drop)
        }
    }

    private func schedule() {
        guard client != nil, written > sentTo, flush == nil else { return }
        let next = lastFlush.uptimeNanoseconds + UInt64(PtyWire.coalesce * 1_000_000_000)
        let now = DispatchTime.now()
        if now.uptimeNanoseconds >= next { return send(reset: false) }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.flush = nil
                self?.send(reset: false)
            }
        }
        flush = work
        DispatchQueue.main.asyncAfter(deadline: DispatchTime(uptimeNanoseconds: next), execute: work)
    }

    private func send(reset: Bool) {
        flush?.cancel()
        flush = nil
        guard let client else { return }
        lastFlush = .now()
        var first = reset
        if sentTo < kept { sentTo = kept }
        while sentTo < written || first {
            let start = Int(sentTo - kept)
            let end = min(ring.count, start + PtyWire.chunkMax)
            let piece = ring.subdata(in: (ring.startIndex + start)..<(ring.startIndex + end))
            client.sendRaw(StreamWire.encode(PtyOutput(ptyId: id, seq: sentTo, data: piece, reset: first)))
            sentTo += Int64(piece.count)
            first = false
            if piece.isEmpty { break }
        }
        tellBusy()
        resume()
    }

    private func armSettle() {
        settle?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.settle = nil
                self.ranCommand = false
                self.tellBusy()
                self.onRan?(self.cwd)
            }
        }
        settle = work
        DispatchQueue.main.asyncAfter(deadline: .now() + GitWire.settle, execute: work)
    }

    private func endReading() {
        writer?.cancel()
        writer = nil
        if !reading { reader?.resume() }
        reading = true
        reader?.cancel()
        reader = nil
        fd = -1
    }

    private func watchExit() {
        let pid = pid
        #if canImport(Darwin)
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.reap() } }
        exitWatch = source
        source.resume()
        #else
        let pidfd = kore_pidfd_open(pid)
        if pidfd >= 0 {
            self.pidfd = pidfd
            let source = DispatchSource.makeReadSource(fileDescriptor: pidfd, queue: .main)
            source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.reap() } }
            source.setCancelHandler { _ = sysClose(pidfd) }
            exitWatch = source
            source.resume()
        } else {
            Thread.detachNewThread { [weak self] in
                var status: Int32 = 0
                while waitpid(pid, &status, 0) < 0, errno == EINTR {}
                let code = Self.code(status)
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.ended(code) } }
            }
        }
        #endif
    }

    private func reap() {
        var status: Int32 = 0
        let got = waitpid(pid, &status, WNOHANG)
        guard got == pid else { return }
        ended(Self.code(status))
    }

    private func ended(_ code: Int32) {
        guard exitCode == nil else { return }
        exitWatch?.cancel()
        exitWatch = nil
        killLater?.cancel()
        if fd >= 0, reader != nil { read() }
        exitCode = code
        endReading()
        settle?.cancel()
        if ranCommand { onRan?(cwd) }
        if let client {
            send(reset: false)
            client.sendRaw(StreamWire.encode(PtyExit(ptyId: id, code: code)))
        }
        onExit?(self)
    }

    nonisolated static func code(_ status: Int32) -> Int32 {
        let signal = status & 0x7f
        return signal == 0 ? (status >> 8) & 0xff : 128 + signal
    }

    func hangUp() {
        flush?.cancel()
        settle?.cancel()
        expiry?.cancel()
        client = nil
        guard exitCode == nil else { return }
        endReading()
        kill(-pid, SIGHUP)
        kill(pid, SIGHUP)
        let pid = pid
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.exitCode == nil else { return }
                kill(-pid, SIGKILL)
                kill(pid, SIGKILL)
            }
        }
        killLater = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
    }
}

enum ServedPath {
    static func inside(_ path: String, served: [String], folder: Bool = false) -> String? {
        guard LinkFiles.plainPath(path) else { return nil }
        let path = LinkFiles.normalised(path)
        let roots = served.map(LinkFiles.normalised).filter { LinkFiles.inside(path, $0) }
        guard !roots.isEmpty, let real = real(path) else { return nil }
        guard roots.contains(where: { LinkFiles.inside(real, Self.real($0) ?? $0) }) else { return nil }
        if folder {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: real, isDirectory: &isDir), isDir.boolValue else { return nil }
        }
        return path
    }

    static func real(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}

private func withCStrings<R>(_ strings: [String], _ body: (UnsafePointer<UnsafeMutablePointer<CChar>?>) -> R) -> R {
    var pointers: [UnsafeMutablePointer<CChar>?] = strings.map { strdup($0) }
    pointers.append(nil)
    defer { for pointer in pointers { free(pointer) } }
    return pointers.withUnsafeBufferPointer { body($0.baseAddress!) }
}

private func sysRead(_ fd: Int32, _ buffer: UnsafeMutableRawPointer?, _ count: Int) -> Int { read(fd, buffer, count) }
private func sysWrite(_ fd: Int32, _ buffer: UnsafeRawPointer, _ count: Int) -> Int { write(fd, buffer, count) }
private func sysClose(_ fd: Int32) -> Int32 { close(fd) }
