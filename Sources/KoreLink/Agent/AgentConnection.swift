import Darwin
import Foundation
import LinkProtocol
import Tailnet

final class AgentConnection: @unchecked Sendable {
    static let backlogMax = 4 * 1024 * 1024
    static let batchLines = 32
    static let batchBytes = AgentProto.lineMax

    private let fd: Int32
    private let queue: DispatchQueue
    private var reader: DispatchSourceRead?
    private var writer: DispatchSourceWrite?
    private var inbox = Data()
    private var outbox = Data()
    private var closed = false
    private var waiting = false
    private var toldMoved = false
    private let peerToken: @Sendable (Int32) -> Data?
    private let token: Data
    private let onLines: @Sendable ([Data]) -> Void
    private let onMoved: @Sendable () -> Void
    private let onClose: @Sendable () -> Void
    private let onGone: @Sendable () -> Void

    init(
        fd: Int32, queue: DispatchQueue, token: Data, peerToken: @escaping @Sendable (Int32) -> Data?,
        onLines: @escaping @Sendable ([Data]) -> Void, onMoved: @escaping @Sendable () -> Void,
        onClose: @escaping @Sendable () -> Void, onGone: @escaping @Sendable () -> Void
    ) {
        self.fd = fd
        self.queue = queue
        self.token = token
        self.peerToken = peerToken
        self.onLines = onLines
        self.onMoved = onMoved
        self.onClose = onClose
        self.onGone = onGone
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
    }

    func start() {
        queue.async { [self] in
            guard !closed else { return }
            let reader = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            reader.setEventHandler { [weak self] in self?.read() }
            let fd = self.fd
            reader.setCancelHandler { Darwin.close(fd) }
            self.reader = reader
            reader.resume()
        }
    }

    private func read() {
        guard !waiting, !closed else { return }
        var chunk = [UInt8](repeating: 0, count: 16 * 1024)
        let n = Darwin.read(fd, &chunk, chunk.count)
        if n > 0 {
            inbox.append(contentsOf: chunk[0..<n])
            return deliver()
        }
        if n == 0 || (errno != EAGAIN && errno != EWOULDBLOCK) { shut() }
    }

    private func deliver() {
        guard !waiting, !closed else { return }
        var lines: [Data] = []
        var bytes = 0
        var start = inbox.startIndex
        while lines.count < Self.batchLines, bytes < Self.batchBytes, let end = inbox[start...].firstIndex(of: 0x0A) {
            guard end - start <= AgentProto.lineMax else { return shut() }
            if end > start {
                lines.append(Data(inbox[start..<end]))
                bytes += end - start
            }
            start = end + 1
        }
        inbox.removeSubrange(inbox.startIndex..<start)
        if lines.count < Self.batchLines, bytes < Self.batchBytes, inbox.count > AgentProto.lineMax { return shut() }
        guard !lines.isEmpty else { return }
        waiting = true
        reader?.suspend()
        switch peerToken(fd) {
        case token: onLines(lines)
        case nil: shut()
        default:
            toldMoved = true
            onMoved()
        }
    }

    func batchDone() {
        queue.async { [self] in
            guard waiting, !closed else { return }
            waiting = false
            reader?.resume()
            deliver()
        }
    }

    func send(_ line: @escaping @Sendable () -> Data) {
        queue.async { [weak self] in
            guard let self, !self.closed else { return }
            switch self.peerToken(self.fd) {
            case self.token: break
            case nil: return self.shut()
            default:
                if !self.toldMoved {
                    self.toldMoved = true
                    self.onMoved()
                }
                return
            }
            self.outbox.append(line())
            self.outbox.append(0x0A)
            guard self.outbox.count <= Self.backlogMax else { return self.shut() }
            self.flush()
        }
    }

    private func flush() {
        while !outbox.isEmpty {
            let n = outbox.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
            if n > 0 {
                outbox.dropFront(n)
                continue
            }
            if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) { return waitWritable() }
            return shut()
        }
    }

    private func waitWritable() {
        guard writer == nil else { return }
        // The watcher needs its own dup'd fd: the reader's cancel closes fd before this source's cancel may finish.
        guard let watched = Sockets.duplicate(fd) else { return shut() }
        let writer = DispatchSource.makeWriteSource(fileDescriptor: watched, queue: queue)
        writer.setCancelHandler { Sockets.closeFD(watched) }
        writer.setEventHandler { [weak self] in
            guard let self else { return }
            self.writer?.cancel()
            self.writer = nil
            self.flush()
        }
        self.writer = writer
        writer.resume()
    }

    func finish(after last: Data? = nil) {
        queue.async { [self] in
            guard !closed else { return }
            var owed = outbox
            if let last {
                owed.append(last)
                owed.append(0x0A)
            }
            SocketEnd.start(copying: fd, owed: owed)
            close(notify: false)
        }
    }

    private func shut() { close(notify: true) }

    private func close(notify: Bool) {
        guard !closed else { return }
        closed = true
        writer?.cancel()
        writer = nil
        if waiting { reader?.resume() }
        waiting = false
        if let reader { reader.cancel() } else { Darwin.close(fd) }
        reader = nil
        outbox = Data()
        inbox = Data()
        onGone()
        if notify { onClose() }
    }
}
