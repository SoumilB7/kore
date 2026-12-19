import Darwin
import Foundation
import HostClient
import KoreCore
import Testing

@Suite("reads that fail")
struct TransportReadErrorTests {
    static func failingHandle() throws -> (FileHandle, URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("kre-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let fd = open(folder.path, O_RDONLY)
        try #require(fd >= 0)
        return (FileHandle(fileDescriptor: fd, closeOnDealloc: true), folder)
    }

    static func resetConnection() throws -> (reader: FileHandle, reset: () -> Void) {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        try withUnsafeMutablePointer(to: &address) { pointer in
            try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                try #require(bind(listener, $0, length) == 0 && listen(listener, 1) == 0 && getsockname(listener, $0, &length) == 0)
            }
        }
        let client = socket(AF_INET, SOCK_STREAM, 0)
        try withUnsafePointer(to: &address) { pointer in
            try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { try #require(connect(client, $0, length) == 0) }
        }
        let peer = accept(listener, nil, nil)
        close(listener)
        try #require(client >= 0 && peer >= 0)
        return (FileHandle(fileDescriptor: client, closeOnDealloc: true), {
            var linger = Darwin.linger(l_onoff: 1, l_linger: 0)
            setsockopt(peer, SOL_SOCKET, SO_LINGER, &linger, socklen_t(MemoryLayout<Darwin.linger>.size))
            close(peer)
        })
    }

    @Test(.timeLimit(.minutes(1))) func aLinkWhoseReadFailsEndsAndSaysWhy() async throws {
        let (input, reset) = try Self.resetConnection()
        let output = Pipe()
        let transport = PipeTransport(input: input, output: output.fileHandleForWriting)
        try transport.start()
        reset()
        var ended: String??
        for await event in transport.events {
            if case .closed(let reason) = event { ended = reason }
        }
        #expect(ended == .some("the connection broke: \(String(cString: strerror(ECONNRESET)))"), "\(String(describing: ended))")
    }

    @Test func aFailedReadIsAnEndAndReadAllKeepsWhatCame() throws {
        let (handle, folder) = try Self.failingHandle()
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(handle.readNow() == .failed(EISDIR))
        #expect(handle.readNow().chunk == Data())
        #expect(handle.readAll().failed == EISDIR)
        let pipe = Pipe()
        try pipe.fileHandleForWriting.write(contentsOf: Data("said".utf8))
        try pipe.fileHandleForWriting.close()
        let all = pipe.fileHandleForReading.readAll()
        #expect(all.data == Data("said".utf8) && all.failed == nil)
        #expect(pipe.fileHandleForReading.readNow() == .end)
    }

    @Test func aReadAlreadyUnderWayWhenTheLinkClosesNeverReadsTheClosedHandle() async throws {
        let input = Pipe()
        let output = Pipe()
        let transport = PipeTransport(input: input.fileHandleForReading, output: output.fileHandleForWriting)
        try transport.start()
        let read = try #require(input.fileHandleForReading.readabilityHandler)
        transport.close()
        read(input.fileHandleForReading)
        var got: [TransportEvent] = []
        for await event in transport.events {
            got.append(event)
            if case .closed = event { break }
        }
        #expect(got.count == 1)
    }
}
