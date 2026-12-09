#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import Foundation

public enum FileCap {
    public static let text = 5 << 20
    public static let readOnlyText = 16 << 20
    public static let image = 64 << 20
    public static let document = 256 << 20
    public static let snapshot = 10 << 20
    static let diffText = 8 << 20
    static let gitOutput = 64 << 20
    public static let thumbPixels = 100_000_000
}

public enum FileBytes {
    public enum Refusal: Error, Equatable, Sendable {
        case tooLarge(Int64)
        case missing
        case unreadable
    }

    private static let io = DispatchQueue(label: "kore.file-io", qos: .userInitiated, attributes: .concurrent)

    public static func off<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { done in io.async { done.resume(returning: work()) } }
    }

    public static func size(_ url: URL) -> Int64? {
        var info = stat()
        guard stat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return Int64(info.st_size)
    }

    public static func whole(_ url: URL, cap: Int, noLinks: Bool = false) -> Result<Data, Refusal> {
        let opened = open(url, noLinks: noLinks)
        guard case .success(let (fd, size)) = opened else { return .failure(opened.refusal) }
        defer { close(fd) }
        guard size <= Int64(cap) else { return .failure(.tooLarge(size)) }
        guard let data = read(fd, upTo: cap + 1) else { return .failure(.unreadable) }
        guard data.count <= cap else { return .failure(.tooLarge(max(size, Int64(data.count)))) }
        return .success(data)
    }

    public static func read(_ url: URL, cap: Int) -> Data? {
        try? whole(url, cap: cap).get()
    }

    public static func head(_ url: URL, _ count: Int, noLinks: Bool = false) -> Data? {
        range(url, offset: 0, count: count, noLinks: noLinks)
    }

    public static func range(_ url: URL, offset: UInt64, count: Int, noLinks: Bool = false) -> Data? {
        guard case .success(let (fd, _)) = open(url, noLinks: noLinks) else { return nil }
        defer { close(fd) }
        guard lseek(fd, off_t(offset), SEEK_SET) >= 0 else { return nil }
        return read(fd, upTo: count)
    }

    public static func whole(beneath root: String, _ relative: [String], cap: Int) -> Result<Data, Refusal> {
        let opened = open(beneath: root, relative)
        guard case .success(let (fd, size)) = opened else { return .failure(opened.refusal) }
        defer { close(fd) }
        guard size <= Int64(cap) else { return .failure(.tooLarge(size)) }
        guard let data = read(fd, upTo: cap + 1) else { return .failure(.unreadable) }
        guard data.count <= cap else { return .failure(.tooLarge(max(size, Int64(data.count)))) }
        return .success(data)
    }

    public static func range(beneath root: String, _ relative: [String], offset: UInt64, count: Int) -> Data? {
        guard case .success(let (fd, _)) = open(beneath: root, relative) else { return nil }
        defer { close(fd) }
        guard lseek(fd, off_t(offset), SEEK_SET) >= 0 else { return nil }
        return read(fd, upTo: count)
    }

    public static func descriptor(beneath root: String, _ relative: [String]) -> Result<(Int32, Int64), Refusal> {
        open(beneath: root, relative)
    }

    public static func mapped(_ url: URL, cap: Int) -> Result<Data, Refusal> {
        let opened = open(url, noLinks: false)
        guard case .success(let (fd, size)) = opened else { return .failure(opened.refusal) }
        close(fd)
        guard size <= Int64(cap) else { return .failure(.tooLarge(size)) }
        guard let data = try? Data(contentsOf: url, options: .alwaysMapped) else { return .failure(.unreadable) }
        guard data.count <= cap else { return .failure(.tooLarge(Int64(data.count))) }
        return .success(data)
    }

    public static func sha256(_ url: URL) -> String? {
        guard case .success(let (fd, _)) = open(url, noLinks: false) else { return nil }
        defer { close(fd) }
        var hasher = SHA256()
        let chunk = 1 << 20
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: chunk, alignment: 16)
        defer { buffer.deallocate() }
        while true {
            let n = sysRead(fd, buffer, chunk)
            if n < 0, errno == EINTR { continue }
            guard n >= 0 else { return nil }
            if n == 0 { break }
            hasher.update(bufferPointer: UnsafeRawBufferPointer(start: buffer, count: n))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func open(_ url: URL, noLinks: Bool) -> Result<(Int32, Int64), Refusal> {
        let fd = sysOpen(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | (noLinks ? O_NOFOLLOW : 0))
        guard fd >= 0 else { return .failure(errno == ENOENT ? .missing : .unreadable) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            close(fd)
            return .failure(.unreadable)
        }
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK) }
        return .success((fd, Int64(info.st_size)))
    }

    private static func open(beneath root: String, _ relative: [String]) -> Result<(Int32, Int64), Refusal> {
        guard let last = relative.last, !relative.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." || $0.contains("/") }) else {
            return .failure(.unreadable)
        }
        var dir = sysOpen(root, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard dir >= 0 else { return .failure(errno == ENOENT ? .missing : .unreadable) }
        for name in relative.dropLast() {
            let next = openat(dir, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            close(dir)
            guard next >= 0 else { return .failure(errno == ENOENT ? .missing : .unreadable) }
            dir = next
        }
        let fd = openat(dir, last, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        close(dir)
        guard fd >= 0 else { return .failure(errno == ENOENT ? .missing : .unreadable) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            close(fd)
            return .failure(.unreadable)
        }
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK) }
        return .success((fd, Int64(info.st_size)))
    }

    private static func read(_ fd: Int32, upTo limit: Int) -> Data? {
        var data = Data()
        let chunk = min(max(limit, 1), 1 << 20)
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: chunk, alignment: 16)
        defer { buffer.deallocate() }
        while data.count < limit {
            let n = sysRead(fd, buffer, min(chunk, limit - data.count))
            if n < 0, errno == EINTR { continue }
            guard n >= 0 else { return nil }
            if n == 0 { break }
            data.append(buffer.assumingMemoryBound(to: UInt8.self), count: n)
        }
        return data
    }
}

extension Result where Failure == FileBytes.Refusal {
    fileprivate var refusal: FileBytes.Refusal {
        if case .failure(let refusal) = self { return refusal }
        return .unreadable
    }
}

private func sysRead(_ fd: Int32, _ buffer: UnsafeMutableRawPointer, _ count: Int) -> Int { read(fd, buffer, count) }

private func sysOpen(_ path: String, _ flags: Int32) -> Int32 { open(path, flags) }
