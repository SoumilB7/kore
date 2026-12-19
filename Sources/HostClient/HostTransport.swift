import Foundation
import KoreCore
import LinkProtocol

package enum TransportEvent: Sendable {
    case frame(Data)
    case closed(String?)
}

package protocol HostTransport: AnyObject, Sendable {
    var events: AsyncStream<TransportEvent> { get }
    func start() throws
    func send(_ payload: Data)
    func send(_ payload: Data, urgent: Bool)
    func close()
    func drain(timeout: TimeInterval)
}

extension HostTransport {
    package func drain(timeout: TimeInterval) {}
    package func send(_ payload: Data, urgent: Bool) { send(payload) }
}

package final class ClosedTransport: HostTransport, @unchecked Sendable {
    package let events: AsyncStream<TransportEvent>
    private let continuation: AsyncStream<TransportEvent>.Continuation
    private let reason: String

    package init(_ reason: String) {
        self.reason = reason
        (events, continuation) = AsyncStream.makeStream(of: TransportEvent.self)
    }

    package func start() throws {
        continuation.yield(.closed(reason))
        continuation.finish()
    }

    package func send(_ payload: Data) {}
    package func close() { continuation.finish() }
}

package final class PipeTransport: HostTransport, @unchecked Sendable {
    package let events: AsyncStream<TransportEvent>
    private let continuation: AsyncStream<TransportEvent>.Continuation
    private let input: FileHandle
    private let output: FileHandle
    private let writes = DispatchQueue(label: "kore.host.transport.write")
    private let lock = NSLock()
    private var buffer = Data()
    private var ended = false
    package var reason: (@Sendable () -> String?)?

    package init(input: FileHandle, output: FileHandle) {
        self.input = input
        self.output = output
        (events, continuation) = AsyncStream.makeStream(of: TransportEvent.self)
        // Without F_SETNOSIGPIPE a write after the other end closes raises SIGPIPE and kills Kore.
        _ = fcntl(output.fileDescriptor, F_SETNOSIGPIPE, 1)
    }

    package func start() throws {
        input.readabilityHandler = { [weak self] handle in
            guard let self, let read = lock.withLock({ ended ? nil : handle.readNow() }) else { return }
            switch read {
            case .data(let data): self.take(data)
            case .nothing: break
            case .end: self.end(self.reason?() ?? nil)
            case .failed: self.end(self.reason?() ?? "the connection broke: \(read.reason ?? "read failed")")
            }
        }
    }

    private func take(_ data: Data) {
        let frames: [Data]
        do {
            frames = try lock.withLock {
                buffer.append(data)
                return try LinkFrame.take(&buffer, max: LinkFrame.outboundMax)
            }
        } catch {
            end("a frame over the limit")
            return
        }
        for frame in frames { continuation.yield(.frame(frame)) }
    }

    package func send(_ payload: Data) {
        let framed = LinkFrame.frame(payload)
        writes.async { [weak self] in
            guard let self, !self.outputClosed else { return }
            do {
                try self.output.write(contentsOf: framed)
            } catch {
                self.end("the connection broke")
            }
        }
    }

    package func close() { end(nil) }

    package func fail(_ reason: String) { end(reason) }

    package func drain(timeout: TimeInterval) {
        let done = DispatchSemaphore(value: 0)
        writes.async { done.signal() }
        _ = done.wait(timeout: .now() + timeout)
    }

    private var outputClosed = false

    private func end(_ reason: String?) {
        let first = lock.withLock {
            guard !ended else { return false }
            ended = true
            input.readabilityHandler = nil
            try? input.close()
            return true
        }
        guard first else { return }
        writes.async { [self] in
            outputClosed = true
            try? output.close()
        }
        continuation.yield(.closed(reason))
        continuation.finish()
    }
}

// ssh runs the remote command without a login shell; PATH often lacks ~/.local/bin, so use the full path.
package final class SSHTransport: HostTransport, @unchecked Sendable {
    nonisolated(unsafe) package static var ssh = "/usr/bin/ssh"
    nonisolated(unsafe) package static var scp = "/usr/bin/scp"

    private let process = Process()
    private let pipe: PipeTransport
    private let stderr = Pipe()
    private let lock = NSLock()
    private var said = Data()
    private var closed = false

    package var events: AsyncStream<TransportEvent> { pipe.events }

    package static let defaultCommand = "~/.local/bin/kore-host"

    package static func arguments(alias: String, grant: String, command: String = defaultCommand) -> [String] {
        let head = BoxSSH.head(alias, options: ["-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=5", "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=2"])
        return Array(head.dropFirst()) + ["--", BoxSSH.host(alias), command, "attach", "--as", grant]
    }

    package static func hostName(alias: String) -> String? {
        let target = BoxAddress(alias)?.host ?? alias
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ssh)
        process.arguments = (BoxAddress(alias)?.options ?? []) + ["-G", "--", target]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let timer = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 3, execute: timer)
        let data = out.fileHandleForReading.readAll().data
        process.waitUntilExit()
        timer.cancel()
        return parseHostName(String(decoding: data, as: UTF8.self))
    }

    package static func parseHostName(_ text: String) -> String? {
        for line in text.split(whereSeparator: \.isNewline) where line.hasPrefix("hostname ") {
            let host = line.dropFirst("hostname ".count).trimmingCharacters(in: .whitespaces)
            return host.isEmpty ? nil : host
        }
        return nil
    }

    package convenience init(alias: String, grant: String, command: String = defaultCommand) {
        self.init(executable: Self.ssh, arguments: Self.arguments(alias: alias, grant: grant, command: command))
    }

    package init(executable: String, arguments: [String], environment: [String: String]? = nil) {
        let stdin = Pipe()
        let stdout = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let environment { process.environment = environment }
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        pipe = PipeTransport(input: stdout.fileHandleForReading, output: stdin.fileHandleForWriting)
        pipe.reason = { [weak self] in self?.lastWords() }
    }

    package func start() throws {
        stderr.fileHandleForReading.readabilityHandler = { [weak self] handle in
            guard case .data(let data) = handle.readNow() else {
                handle.readabilityHandler = nil
                return
            }
            guard let self else { return }
            self.lock.withLock {
                self.said.append(data)
                if self.said.count > 4096 { self.said = self.said.suffix(2048) }
            }
        }
        try pipe.start()
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            guard !lock.withLock({ closed }) else { return }
            do {
                try process.run()
            } catch {
                return pipe.fail("couldn't start ssh: \(error.localizedDescription)")
            }
            if lock.withLock({ closed }) { process.terminate() }
        }
    }

    package func send(_ payload: Data) { pipe.send(payload) }

    package func drain(timeout: TimeInterval) { pipe.drain(timeout: timeout) }

    package func close() {
        lock.withLock { closed = true }
        pipe.close()
        if process.isRunning { process.terminate() }
    }

    private func lastWords() -> String? {
        let end = Date().addingTimeInterval(1)
        while process.isRunning, Date() < end { Thread.sleep(forTimeInterval: 0.02) }
        Thread.sleep(forTimeInterval: 0.05)
        let text = lock.withLock { String(decoding: said, as: UTF8.self) }
        let line = text.split(whereSeparator: \.isNewline).last.map { String($0).trimmingCharacters(in: .whitespaces) }
        guard !process.isRunning, process.terminationReason == .exit else { return line }
        return Self.ended(status: process.terminationStatus, line: line)
    }

    package static func ended(status: Int32, line: String?) -> String { "exit \(status)" + (line.map { ": " + $0 } ?? "") }

    package static func exit(of reason: String?) -> (status: Int32, line: String)? {
        guard let reason, reason.hasPrefix("exit ") else { return nil }
        let rest = reason.dropFirst(5)
        let number = rest.prefix { $0.isNumber || $0 == "-" }
        guard let status = Int32(number) else { return nil }
        let line = rest.dropFirst(number.count).drop { $0 == ":" || $0 == " " }
        return (status, String(line))
    }
}
