#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import Foundation

package enum HandleRead: Equatable, Sendable {
    case data(Data)
    case end
    case nothing
    case failed(Int32)

    package var chunk: Data? {
        switch self {
        case .data(let data): data
        case .end, .failed: Data()
        case .nothing: nil
        }
    }

    package var reason: String? {
        guard case .failed(let code) = self else { return nil }
        return String(cString: strerror(code))
    }
}

extension FileHandle {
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

    package func readAll() -> (data: Data, failed: Int32?) {
        var data = Data()
        while true {
            switch readNow() {
            case .data(let chunk): data.append(chunk)
            case .end: return (data, nil)
            case .failed(let code): return (data, code)
            case .nothing:
                var ready = pollfd(fd: fileDescriptor, events: Int16(POLLIN), revents: 0)
                _ = poll(&ready, 1, -1)
            }
        }
    }
}

extension FileHandle {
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

private func readRaw(_ fd: Int32, _ buffer: UnsafeMutableRawPointer?, _ count: Int) -> Int { read(fd, buffer, count) }
