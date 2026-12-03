import Foundation

/// How Kore reads a file's bytes as text, the same for the editor and every renderer: UTF-16
/// with its byte-order mark (either order), UTF-8 with or without one, else Latin-1, which maps
/// every byte and so keeps any other 8-bit text (Shift-JIS, Windows-1252) byte for byte through
/// a save. Bytes holding NUL (outside UTF-16) aren't text.
public enum TextDecoding {
    public struct Decoded: Sendable, Equatable {
        public let text: String
        /// `.utf16BigEndian` / `.utf16LittleEndian` (their mark in `hasBOM`), `.utf8` or `.isoLatin1`.
        public let encoding: String.Encoding
        public let hasBOM: Bool
    }

    /// How far into a file NUL bytes are looked for.
    public static let sniffLength = 8000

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

    /// Whether a file whose first bytes are `head` opens as text: a UTF-16 mark, or no NUL. The
    /// same rule `decode` applies, so what the renderers call text the editor opens.
    public static func isText(head: Data) -> Bool {
        if head.starts(with: [0xFE, 0xFF]) || head.starts(with: [0xFF, 0xFE]) { return true }
        return !head.prefix(sniffLength).contains(0)
    }

    /// `text` as bytes in `encoding`, with its mark when `hasBOM`.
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

/// Writes a file the way an editor's save should, as VS Code does:
/// - through a symbolic link, to the file it points at (any chain of them), so the link stays a
///   link and its target changes (dotfiles, `CLAUDE.md` → `AGENTS.md`);
/// - atomically (a temporary file renamed over it, which keeps a single-link file's mode and
///   owner);
/// - in place when the file has more than one hard link, where a rename would leave the other
///   names on the old bytes and the new file at the default mode.
public enum FileSave {
    public static func write(_ data: Data, to url: URL) throws {
        let target = resolved(url)
        var info = stat()
        guard stat(target.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            // Nothing there yet (a new file, a link to one not made yet): written through the
            // path, which a link follows.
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

    /// The file a path names once every link on it is followed; the path itself when it isn't
    /// a link or its target doesn't exist yet.
    public static func resolved(_ url: URL) -> URL {
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFLNK else { return url }
        guard let real = realpath(url.path, nil) else { return url }
        defer { free(real) }
        return URL(fileURLWithPath: String(cString: real))
    }
}
