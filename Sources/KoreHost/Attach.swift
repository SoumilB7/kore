import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import KoreNet
import LinkProtocol
import Tailnet

@MainActor
package final class Attach {
    private let socket: HostSocket
    private let grant: Grant
    private var nonce: String?
    private var helloSent = false
    private var input = Data()
    private var stdinSource: DispatchSourceRead?
    private let done: (Int32) -> Void

    package init(grant: Grant, socket path: URL, done: @escaping (Int32) -> Void) throws {
        self.grant = grant
        self.done = done
        socket = try HostListener.connect(to: path.path)
    }

    package func start() {
        socket.start(max: LinkFrame.outboundMax, frame: { [weak self] data in self?.fromHost(data) }, ended: { [weak self] in self?.done(AttachExit.ended.rawValue) })
        let source = DispatchSource.makeReadSource(fileDescriptor: 0, queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                var chunk = [UInt8](repeating: 0, count: 64 * 1024)
                let count = read(0, &chunk, chunk.count)
                guard count > 0 else {
                    self.socket.close()
                    return self.done(AttachExit.ended.rawValue)
                }
                self.input.append(contentsOf: chunk[0..<count])
                guard let frames = try? LinkFrame.take(&self.input, max: LinkFrame.inboundMax) else { return self.done(AttachExit.broken.rawValue) }
                for frame in frames { self.fromClient(frame) }
            }
        }
        stdinSource = source
        source.resume()
    }

    private func fromHost(_ data: Data) {
        if nonce == nil, case .challenge(let n)? = try? LinkMessage.decode(data) { nonce = n }
        guard NetAttach.write(1, LinkFrame.frame(data)) else {
            socket.close()
            return done(AttachExit.ended.rawValue)
        }
    }

    private func fromClient(_ data: Data) {
        guard !helloSent else {
            socket.send(data)
            return
        }
        helloSent = true
        guard let nonce, let secret = Data(base64Encoded: grant.secret),
            case .hello(let proto, let client, _, let commands, _)? = try? LinkMessage.decode(data)
        else {
            socket.send(data)
            return
        }
        let hello = LinkMessage.hello(
            proto: proto, client: client, proof: LinkProof.proof(secret: secret, nonce: nonce), commands: commands, grant: grant.name)
        socket.send(hello)
    }

}

private enum Glue3 {
    static func write(_ fd: Int32, _ buffer: UnsafeRawPointer, _ count: Int) -> Int {
        #if canImport(Darwin)
        Darwin.write(fd, buffer, count)
        #elseif canImport(Glibc)
        Glibc.write(fd, buffer, count)
        #else
        Musl.write(fd, buffer, count)
        #endif
    }
}

// Relays on its own queue, never main: write blocks until the peer reads, which would stall everything else.
package final class NetAttach: @unchecked Sendable {
    private let queue = DispatchQueue(label: "kore.attach.relay")
    private let grant: Grant
    private let fd: Int32
    private let input: Int32
    private let output: Int32
    private var helloSeen = false
    private var held = Data()
    private var sources: [DispatchSourceRead] = []
    private var ended = false
    private let done: (Int32) -> Void

    package init(grant: Grant, socket path: URL, input: Int32 = 0, output: Int32 = 1, done: @escaping (Int32) -> Void) throws {
        self.grant = grant
        self.done = done
        self.input = input
        self.output = output
        fd = try Sockets.connectUnix(path.path)
    }

    nonisolated package static func admits(_ grant: Grant, proto2: Bool, at now: Date) -> Bool {
        !grant.expired(at: now) || (proto2 && grant.device != nil)
    }

    package func start() {
        queue.async { [self] in
            guard let hostSide = Sockets.duplicate(fd), let clientSide = Sockets.duplicate(input) else { return end(AttachExit.ended.rawValue) }
            let fromHost = DispatchSource.makeReadSource(fileDescriptor: hostSide, queue: queue)
            fromHost.setCancelHandler { Sockets.closeFD(hostSide) }
            fromHost.setEventHandler { [weak self] in
                guard let self, !self.ended else { return }
                guard let bytes = try? Sockets.read(hostSide, max: 64 << 10), !bytes.isEmpty else { return self.end(AttachExit.ended.rawValue) }
                guard Self.write(self.output, Data(bytes)) else { return self.end(AttachExit.ended.rawValue) }
            }
            let fromClient = DispatchSource.makeReadSource(fileDescriptor: clientSide, queue: queue)
            fromClient.setCancelHandler { Sockets.closeFD(clientSide) }
            fromClient.setEventHandler { [weak self] in
                guard let self, !self.ended else { return }
                var chunk = [UInt8](repeating: 0, count: 64 << 10)
                let count = read(clientSide, &chunk, chunk.count)
                guard count > 0 else {
                    if count < 0, errno == EINTR || errno == EAGAIN { return }
                    Sockets.shutdownBoth(self.fd)
                    return self.end(AttachExit.ended.rawValue)
                }
                guard self.fromClient(Data(chunk[0..<count])) else { return self.end(AttachExit.ended.rawValue) }
            }
            sources = [fromHost, fromClient]
            fromHost.resume()
            fromClient.resume()
        }
    }

    private func end(_ code: Int32) {
        guard !ended else { return }
        ended = true
        for source in sources { source.cancel() }
        sources = []
        Sockets.closeFD(fd)
        done(code)
    }

    private func fromClient(_ bytes: Data) -> Bool {
        guard !helloSeen else { return Self.write(fd, bytes) }
        held.append(bytes)
        guard let out = Self.inject(held, grant: grant) else { return true }
        helloSeen = true
        held = Data()
        return Self.write(fd, out)
    }

    nonisolated package static func inject(_ bytes: Data, grant: Grant) -> Data? {
        guard bytes.count >= NetFrame.headerSize else { return nil }
        let base = bytes.startIndex
        let length = (0..<4).reduce(0) { $0 << 8 | Int(bytes[base + $1]) }
        guard length <= NetFrame.preAuthMaxFrame else { return bytes }
        guard bytes.count >= NetFrame.headerSize + length else { return nil }
        let payload = bytes.subdata(in: (base + NetFrame.headerSize)..<(base + NetFrame.headerSize + length))
        let rest = bytes.subdata(in: (base + NetFrame.headerSize + length)..<bytes.endIndex)
        guard case .hello(var hello)? = try? NetControl.decode(payload), hello.enroll != nil, hello.legacyGrant == nil,
              let encoded = try? ({ () throws -> Data in
                  hello.legacyGrant = .init(name: grant.name, secret: grant.secret)
                  return try NetControl.hello(hello).encoded()
              })()
        else { return bytes }
        return NetFrame(queue: .interactive, stream: NetFrame.controlStream, payload: encoded).encoded + rest
    }

    nonisolated static func write(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let written = Glue3.write(fd, raw.baseAddress! + offset, raw.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    if errno == EAGAIN || errno == EWOULDBLOCK {
                        guard Sockets.wait(fd, write: true, timeoutMs: -1) else { return false }
                        continue
                    }
                    return false
                }
                offset += written
            }
            return true
        }
    }
}
