#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import Foundation

/// One read of what a handle has now, that never raises. `availableData` and
/// `readDataToEndOfFile` raise an Objective-C exception on a read error (a descriptor closed or
/// invalidated under a readability handler, EIO, ENOENT), which nothing in Swift can catch: Kore
/// or kore-host crashed (0.3.11: KoreUITests at load 77, `PipeTransport`'s handler).
package enum HandleRead: Equatable, Sendable {
    /// Bytes read.
    case data(Data)
    /// The other end closed.
    case end
    /// Nothing there right now (a non-blocking descriptor): read again when it's readable.
    case nothing
    /// The read failed (`errno`): an end, with this reason.
    case failed(Int32)

    /// As `availableData` gave it: the bytes, empty at the end (a failed read is an end too);
    /// nil when there's nothing yet (read again on the next readability).
    package var chunk: Data? {
        switch self {
        case .data(let data): data
        case .end, .failed: Data()
        case .nothing: nil
        }
    }

    /// The failure in words, for an end's reason.
    package var reason: String? {
        guard case .failed(let code) = self else { return nil }
        return String(cString: strerror(code))
    }
}

extension FileHandle {
    /// At most `upTo` bytes of what's readable now (a readability handler's read).
    package func readNow(upTo: Int = 64 << 10) -> HandleRead {
        var buffer = [UInt8](repeating: 0, count: upTo)
        while true {
            let n = buffer.withUnsafeMutableBytes { readRaw(fileDescriptor, $0.baseAddress, upTo) }
            if n > 0 { return .data(Data(buffer[0..<n])) }
            if n == 0 { return .end }
            switch errno {
            case EINTR: continue
            case EAGAIN: return .nothing
            case let code: return .failed(code)
            }
        }
    }

    /// Everything until the other end closes, or what came before a read failed (with its
    /// `errno`): `readDataToEndOfFile` without its exception.
    package func readAll() -> (data: Data, failed: Int32?) {
        var data = Data()
        while true {
            switch readNow() {
            case .data(let chunk): data.append(chunk)
            case .end: return (data, nil)
            case .failed(let code): return (data, code)
            case .nothing:
                // A non-blocking descriptor: wait until it's readable (or closed) and go on.
                var ready = pollfd(fd: fileDescriptor, events: Int16(POLLIN), revents: 0)
                _ = poll(&ready, 1, -1)
            }
        }
    }
}

extension FileHandle {
    /// Everything until the other end closes, at most `max` bytes: `over` when there was more
    /// (the rest isn't read). A failed read is an end.
    package func readAll(max: Int) -> (data: Data, over: Bool) {
        var data = Data()
        while true {
            switch readNow() {
            case .data(let chunk):
                guard data.count + chunk.count <= max else { return (data, true) }
                data.append(chunk)
            case .end, .failed: return (data, false)
            case .nothing:
                var ready = pollfd(fd: fileDescriptor, events: Int16(POLLIN), revents: 0)
                _ = poll(&ready, 1, -1)
            }
        }
    }
}

/// libc's `read`, which a FileHandle extension can't name (its own `read(upToCount:)` hides it).
private func readRaw(_ fd: Int32, _ buffer: UnsafeMutableRawPointer?, _ count: Int) -> Int { read(fd, buffer, count) }
