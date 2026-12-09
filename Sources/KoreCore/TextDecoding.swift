import Foundation

public enum TextDecoding {
    public struct Decoded: Sendable, Equatable {
        public let text: String
        public let encoding: String.Encoding
        public let hasBOM: Bool
    }

    static let sniffLength = 8000

    public static func decode(_ data: Data) -> Decoded? {
        if data.starts(with: [0xFE, 0xFF]) {
            return String(data: data.dropFirst(2), encoding: .utf16BigEndian).map { Decoded(text: $0, encoding: .utf16BigEndian, hasBOM: true) }
        }
        if data.starts(with: [0xFF, 0xFE]) {
            return String(data: data.dropFirst(2), encoding: .utf16LittleEndian).map { Decoded(text: $0, encoding: .utf16LittleEndian, hasBOM: true) }
        }
        if data.prefix(sniffLength).contains(0) { return nil }
        if data.starts(with: [0xEF, 0xBB, 0xBF]) {
            return String(data: data.dropFirst(3), encoding: .utf8).map { Decoded(text: $0, encoding: .utf8, hasBOM: true) }
        }
        if let text = String(data: data, encoding: .utf8) { return Decoded(text: text, encoding: .utf8, hasBOM: false) }
        return String(data: data, encoding: .isoLatin1).map { Decoded(text: $0, encoding: .isoLatin1, hasBOM: false) }
    }

    public static func isText(head: Data) -> Bool {
        if head.starts(with: [0xFE, 0xFF]) || head.starts(with: [0xFF, 0xFE]) { return true }
        return !head.prefix(sniffLength).contains(0)
    }

    public static func encode(_ text: String, encoding: String.Encoding, hasBOM: Bool) -> Data? {
        guard let body = text.data(using: encoding, allowLossyConversion: false) else { return nil }
        guard hasBOM else { return body }
        switch encoding {
        case .utf8: return Data([0xEF, 0xBB, 0xBF]) + body
        case .utf16BigEndian: return Data([0xFE, 0xFF]) + body
        case .utf16LittleEndian: return Data([0xFF, 0xFE]) + body
        default: return body
        }
    }
}

// Write through symlinks to the target; with several hard links write in place, not by rename.
public enum FileSave {
    public static func write(_ data: Data, to url: URL) throws {
        let target = resolved(url)
        var info = stat()
        guard stat(target.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            try data.write(to: target)
            return
        }
        guard info.st_nlink > 1 else {
            try data.write(to: target, options: .atomic)
            return
        }
        let handle = try FileHandle(forUpdating: target)
        defer { try? handle.close() }
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: data)
        try handle.truncate(atOffset: UInt64(data.count))
        try handle.synchronize()
    }

    public static func resolved(_ url: URL) -> URL {
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFLNK else { return url }
        guard let real = realpath(url.path, nil) else { return url }
        defer { free(real) }
        return URL(fileURLWithPath: String(cString: real))
    }
}
