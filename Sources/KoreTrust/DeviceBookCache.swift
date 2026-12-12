import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

package final class DeviceBookCache: @unchecked Sendable {
    package let book: DeviceBook
    private let lock = NSLock()
    private var stamp: Stamp?
    private var kept: DeviceBook.Contents?

    private struct Stamp: Equatable {
        var inode: UInt64
        var size: Int64
        var seconds: Int
        var nanos: Int
    }

    package init(_ book: DeviceBook) { self.book = book }

    package func read() -> DeviceBook.Contents {
        lock.lock()
        defer { lock.unlock() }
        let now = Self.stamp(book.url)
        if let kept, !book.folder, now == stamp { return kept }
        do {
            let contents = try book.read()
            kept = contents
            stamp = now
            return contents
        } catch {
            return kept ?? .empty
        }
    }

    package func forget() {
        lock.lock()
        defer { lock.unlock() }
        stamp = nil
        kept = nil
    }

    private static func stamp(_ url: URL) -> Stamp? {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        #if canImport(Darwin)
        let time = info.st_mtimespec
        #else
        let time = info.st_mtim
        #endif
        return Stamp(inode: UInt64(info.st_ino), size: Int64(info.st_size), seconds: time.tv_sec, nanos: time.tv_nsec)
    }
}
