import Foundation

package enum SecretFile {
    package static func write(_ data: Data, to url: URL, narrow: Bool = false) throws {
        let temp = try staged(data, beside: url, narrow: narrow)
        if rename(temp.path, url.path) != 0 {
            let problem = errno
            unlink(temp.path)
            throw POSIXError(POSIXErrorCode(rawValue: problem) ?? .EIO)
        }
    }

    package static func create(_ data: Data, at url: URL, narrow: Bool = false) throws -> Data {
        let temp = try staged(data, beside: url, narrow: narrow)
        defer { unlink(temp.path) }
        if link(temp.path, url.path) == 0 { return data }
        let problem = errno
        guard problem == EEXIST else { throw POSIXError(POSIXErrorCode(rawValue: problem) ?? .EIO) }
        guard let winner = try read(url) else { throw POSIXError(.ENOENT) }
        return winner
    }

    private static func staged(_ data: Data, beside url: URL, narrow: Bool) throws -> URL {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if narrow, chmod(dir.path, 0o700) != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EPERM) }
        let temp = dir.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString.prefix(8))")
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        var problem: Int32 = 0
        if fchmod(fd, 0o600) != 0 { problem = errno }
        if problem == 0 {
            data.withUnsafeBytes { raw in
                var offset = 0
                while offset < raw.count {
                    let written = Foundation.write(fd, raw.baseAddress! + offset, raw.count - offset)
                    if written < 0 {
                        if errno == EINTR { continue }
                        problem = errno
                        return
                    }
                    offset += written
                }
            }
        }
        if problem == 0, fsync(fd) != 0 { problem = errno }
        close(fd)
        if problem != 0 {
            unlink(temp.path)
            throw POSIXError(POSIXErrorCode(rawValue: problem) ?? .EIO)
        }
        return temp
    }

    package static func read(_ url: URL) throws -> Data? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_mode & 0o077 == 0 else { throw Loose(name: url.lastPathComponent) }
        return try Data(contentsOf: url)
    }

    package struct Loose: LocalizedError, Equatable {
        package let name: String
        package var errorDescription: String? { "\(name) is readable by others: Kore won't use it" }
    }
}
