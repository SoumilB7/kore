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

/// How much of a file Kore holds in memory at once, by what it's for. A file over its kind's cap
/// is never read whole: its view says it's too large, or shows its start, or reads it in ranges.
public enum FileCap {
    /// Text the editor opens and the renderers draw (Markdown, HTML, Mermaid, SVG).
    public static let text = 5 << 20
    /// "Open Anyway" on a file past `text`: at most this much of its start, read-only.
    public static let readOnlyText = 16 << 20
    /// An image read to show, send or turn into a thumbnail.
    public static let image = 64 << 20
    /// A PDF the viewer opens.
    public static let document = 256 << 20
    /// An untracked file a turn's git snapshot takes in; a bigger one is left out of it (git
    /// would hash and copy it before every send).
    public static let snapshot = 10 << 20
    /// A file git diffs line by line; a bigger one is "binary" to it (`core.bigFileThreshold`).
    public static let diffText = 8 << 20
    /// What Kore takes from one git run (a diff, a blob).
    public static let gitOutput = 64 << 20
    /// Pixels a thumbnail is made from: past it the picture isn't decoded (a 400 KB PNG can say
    /// 20000 × 20000).
    public static let thumbPixels = 100_000_000
}

/// A file's bytes, read safely: the one way Kore reads a file it didn't write. The file is opened
/// without blocking (a FIFO, a device or a socket would hold a thread forever) and must be a
/// regular file once open; its size is the opened file's own (a link's target, never the link's),
/// looked at before any read; no read goes past the cap (a file that grew meanwhile is refused
/// too). Blocking IO on a regular file: call it off the main actor (`off` runs it on Kore's own
/// I/O queue, not the cooperative pool).
public enum FileBytes {
    public enum Refusal: Error, Equatable, Sendable {
        /// Over the cap; the file's size.
        case tooLarge(Int64)
        case missing
        /// Not a regular file (a folder, FIFO, device or socket; a link where `noLinks`), or a
        /// read failed.
        case unreadable
    }

    /// Kore's own queue for file reads: a slow disk or a network file waits here, never on the
    /// main actor or a Swift concurrency thread.
    private static let io = DispatchQueue(label: "kore.file-io", qos: .userInitiated, attributes: .concurrent)

    /// `work` on the I/O queue, its result back to the caller.
    public static func off<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { done in io.async { done.resume(returning: work()) } }
    }

    /// The file's size from its metadata (following links: the target's), nil when it isn't a
    /// regular file. Opens nothing.
    public static func size(_ url: URL) -> Int64? {
        var info = stat()
        guard stat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return Int64(info.st_size)
    }

    /// The whole file when it's at most `cap` bytes. `noLinks`: a link at the path is refused
    /// (a box's served files, already resolved, can't be swapped for one).
    public static func whole(_ url: URL, cap: Int, noLinks: Bool = false) -> Result<Data, Refusal> {
        let opened = open(url, noLinks: noLinks)
        guard case .success(let (fd, size)) = opened else { return .failure(opened.refusal) }
        defer { close(fd) }
        guard size <= Int64(cap) else { return .failure(.tooLarge(size)) }
        guard let data = read(fd, upTo: cap + 1) else { return .failure(.unreadable) }
        guard data.count <= cap else { return .failure(.tooLarge(max(size, Int64(data.count)))) }
        return .success(data)
    }

    /// The whole file, nil when it's over `cap` or can't be read.
    public static func read(_ url: URL, cap: Int) -> Data? {
        try? whole(url, cap: cap).get()
    }

    /// At most the first `count` bytes.
    public static func head(_ url: URL, _ count: Int, noLinks: Bool = false) -> Data? {
        range(url, offset: 0, count: count, noLinks: noLinks)
    }

    /// At most `count` bytes from `offset`.
    public static func range(_ url: URL, offset: UInt64, count: Int, noLinks: Bool = false) -> Data? {
        guard case .success(let (fd, _)) = open(url, noLinks: noLinks) else { return nil }
        defer { close(fd) }
        guard lseek(fd, off_t(offset), SEEK_SET) >= 0 else { return nil }
        return read(fd, upTo: count)
    }

    /// The file at `relative` (its names, in order) under the folder `root`, whole when it's at
    /// most `cap`: opened a name at a time from the root's own descriptor, none of them may be a
    /// link (O_NOFOLLOW at each step), so a folder swapped for a link since the path was checked
    /// can't lead out of `root`; the last must be a regular file (opened without blocking).
    public static func whole(beneath root: String, _ relative: [String], cap: Int) -> Result<Data, Refusal> {
        let opened = open(beneath: root, relative)
        guard case .success(let (fd, size)) = opened else { return .failure(opened.refusal) }
        defer { close(fd) }
        guard size <= Int64(cap) else { return .failure(.tooLarge(size)) }
        guard let data = read(fd, upTo: cap + 1) else { return .failure(.unreadable) }
        guard data.count <= cap else { return .failure(.tooLarge(max(size, Int64(data.count)))) }
        return .success(data)
    }

    /// At most `count` bytes from `offset` of the file at `relative` under `root` (as `whole(beneath:)`).
    public static func range(beneath root: String, _ relative: [String], offset: UInt64, count: Int) -> Data? {
        guard case .success(let (fd, _)) = open(beneath: root, relative) else { return nil }
        defer { close(fd) }
        guard lseek(fd, off_t(offset), SEEK_SET) >= 0 else { return nil }
        return read(fd, upTo: count)
    }

    /// The file at `relative` under `root`, opened as `whole(beneath:)` opens it (no link at any
    /// step, a regular file, reads blocking): its descriptor, the caller's to close, and its size.
    /// For a read too long to hold (a copy, a MiB at a time).
    public static func descriptor(beneath root: String, _ relative: [String]) -> Result<(Int32, Int64), Refusal> {
        open(beneath: root, relative)
    }

    /// The file mapped (its pages read as they're touched, not held), when it's at most `cap`.
    public static func mapped(_ url: URL, cap: Int) -> Result<Data, Refusal> {
        let opened = open(url, noLinks: false)
        guard case .success(let (fd, size)) = opened else { return .failure(opened.refusal) }
        close(fd)
        guard size <= Int64(cap) else { return .failure(.tooLarge(size)) }
        guard let data = try? Data(contentsOf: url, options: .alwaysMapped) else { return .failure(.unreadable) }
        guard data.count <= cap else { return .failure(.tooLarge(Int64(data.count))) }
        return .success(data)
    }

    /// The file's SHA-256 (hex), read a megabyte at a time: any size, never held whole. Nil when
    /// there's no regular file there.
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

    /// Opens without blocking (O_NONBLOCK: a FIFO with no writer doesn't hold the open), then
    /// keeps it only as a regular file, and reads block again (a regular file's always do).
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

    /// Up to `limit` bytes from `fd`'s position.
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

/// libc's `read`, which `FileBytes`'s own `read` hides.
private func sysRead(_ fd: Int32, _ buffer: UnsafeMutableRawPointer, _ count: Int) -> Int { read(fd, buffer, count) }

/// libc's `open`, which `FileBytes`'s own `open` hides.
private func sysOpen(_ path: String, _ flags: Int32) -> Int32 { open(path, flags) }
