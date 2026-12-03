import Foundation
#if canImport(UniformTypeIdentifiers)
import UniformTypeIdentifiers
#endif

/// A file as the editor opens it: its text with line endings made `\n`, and what's needed to
/// write it back the way it was (line endings, encoding, byte-order mark). Files that aren't
/// text, or are too large to edit, say so instead.
public struct TextFile: Sendable {
    public enum Content: Sendable, Equatable {
        case text(String)
        case image
        case binary
        /// Over the editor's limit; the size in bytes.
        case tooLarge(Int)
        case missing
        case unreadable(String)
    }

    public enum LineEnding: String, Sendable {
        case lf = "LF"
        case crlf = "CRLF"
    }

    public enum Indent: Sendable, Equatable {
        case tabs
        case spaces(Int)

        public var unit: String {
            switch self {
            case .tabs: "\t"
            case .spaces(let width): String(repeating: " ", count: width)
            }
        }

        /// Columns per level (a tab counts as 4).
        public var width: Int {
            switch self {
            case .tabs: 4
            case .spaces(let width): width
            }
        }

        public var label: String {
            switch self {
            case .tabs: "Tabs"
            case .spaces(let width): "Spaces: \(width)"
            }
        }
    }

    public var content: Content
    public var lineEnding = LineEnding.lf
    public var encoding = String.Encoding.utf8
    public var hasBOM = false
    public var indent = Indent.spaces(4)
    /// What's on disk now, to tell later changes from our own save.
    public var stamp: Stamp?

    /// Modification date and size: enough to see the file changed under us.
    public struct Stamp: Sendable, Equatable {
        public let modified: Date
        public let size: Int

        public static func of(_ url: URL) -> Stamp? {
            // A URL keeps the values it read until the run loop turns: without this, the stamp
            // taken right after our own write is the file as it was before it.
            var url = url
            url.removeAllCachedResourceValues()
            guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
                let modified = values.contentModificationDate
            else { return nil }
            return Stamp(modified: modified, size: values.fileSize ?? 0)
        }
    }

    public init(
        content: Content, lineEnding: LineEnding = .lf, encoding: String.Encoding = .utf8, hasBOM: Bool = false,
        indent: Indent = .spaces(4), stamp: Stamp? = nil
    ) {
        self.content = content
        self.lineEnding = lineEnding
        self.encoding = encoding
        self.hasBOM = hasBOM
        self.indent = indent
        self.stamp = stamp
    }

    /// Text files up to this size open in the editor.
    public static let editLimit = FileCap.text

    public static func read(_ url: URL) -> TextFile { readWithBytes(url).file }

    /// The file, and the bytes it was read from when it was read whole (text up to the edit
    /// limit, or binary): one read for a caller that keeps them too.
    public static func readWithBytes(_ url: URL) -> (file: TextFile, bytes: Data?) {
        let stamp = Stamp.of(url)
        guard let stamp else {
            let exists = FileManager.default.fileExists(atPath: url.path)
            return (TextFile(content: exists ? .unreadable("Kore can't read this file.") : .missing), nil)
        }
        if isImage(url) { return (TextFile(content: .image, stamp: stamp), nil) }
        if stamp.size > editLimit { return (TextFile(content: .tooLarge(stamp.size), stamp: stamp), nil) }
        let data: Data
        switch FileBytes.whole(url, cap: editLimit) {
        case .success(let read): data = read
        // It grew past the limit since the stamp.
        case .failure(.tooLarge(let size)): return (TextFile(content: .tooLarge(Int(size)), stamp: stamp), nil)
        case .failure: return (TextFile(content: .unreadable("Kore can't read this file."), stamp: stamp), nil)
        }
        guard let decoded = TextDecoding.decode(data) else { return (TextFile(content: .binary, stamp: stamp), data) }
        // Every line takes the file's ending, as VS Code does. Latin-1 is the fallback for any
        // 8-bit text: its bytes stay as they were, endings too.
        // Counted in the bytes for UTF-8 (one pass, no String walk); the text is only rewritten
        // when it has a CRLF at all.
        let latin1 = decoded.encoding == .isoLatin1
        let counts = decoded.encoding == .utf8 ? Self.endings(in: data) : Self.endings(in: decoded.text)
        let ending: LineEnding = latin1 || counts.crlf <= counts.lf ? .lf : .crlf
        let normal = latin1 || counts.crlf == 0 ? decoded.text : decoded.text.replacingOccurrences(of: "\r\n", with: "\n")
        let file = TextFile(
            content: .text(normal), lineEnding: ending, encoding: decoded.encoding, hasBOM: decoded.hasBOM,
            indent: detectIndent(normal), stamp: stamp)
        return (file, data)
    }

    /// The ending most of the file's lines have (VS Code's rule): CRLF only when more lines end
    /// in it than in a bare LF, so one stray CRLF doesn't turn a whole LF file into CRLF.
    public static func lineEnding(of text: String) -> LineEnding {
        let counts = endings(in: text)
        return counts.crlf > counts.lf ? .crlf : .lf
    }

    /// Lines ending in CRLF, and in a bare LF.
    static func endings(in data: Data) -> (crlf: Int, lf: Int) {
        data.withUnsafeBytes { raw in
            var crlf = 0
            var lf = 0
            var previous: UInt8 = 0
            for byte in raw.bindMemory(to: UInt8.self) {
                if byte == 0x0A { if previous == 0x0D { crlf += 1 } else { lf += 1 } }
                previous = byte
            }
            return (crlf, lf)
        }
    }

    static func endings(in text: String) -> (crlf: Int, lf: Int) {
        var crlf = 0
        var lf = 0
        var previous: Unicode.Scalar = "\0"
        for scalar in text.unicodeScalars {
            if scalar == "\n" { if previous == "\r" { crlf += 1 } else { lf += 1 } }
            previous = scalar
        }
        return (crlf, lf)
    }

    /// Writes `text` back with the file's own line endings and encoding (`FileSave`: atomic,
    /// in place for a file with other hard links).
    public func write(_ text: String, to url: URL) throws -> Stamp? {
        try FileSave.write(try encoded(text), to: url)
        return Stamp.of(url)
    }

    /// `text` as the file's bytes: its line endings, encoding and byte-order mark.
    public func encoded(_ text: String) throws -> Data {
        let out = lineEnding == .crlf ? text.replacingOccurrences(of: "\n", with: "\r\n") : text
        guard let data = TextDecoding.encode(out, encoding: encoding, hasBOM: hasBOM) else {
            throw CocoaError(.fileWriteInapplicableStringEncoding)
        }
        return data
    }

    // MARK: - Reading

    private static func isImage(_ url: URL) -> Bool {
        #if canImport(UniformTypeIdentifiers)
        guard let type = UTType(filenameExtension: url.pathExtension) else { return false }
        // SVG is text, and edited as such.
        return type.conforms(to: .image) && !type.conforms(to: .svg)
        #else
        return ["png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "bmp", "tif", "tiff"].contains(url.pathExtension.lowercased())
        #endif
    }

    /// Tabs or spaces, from the file's own indented lines; 4 spaces when it has none.
    public static func detectIndent(_ text: String) -> Indent {
        var tabs = 0
        var spaces = 0
        var widths: [Int: Int] = [:]
        var previous = 0
        var lines = 0
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            lines += 1
            if lines > 2000 { break }
            guard let first = line.first else { continue }
            if first == "\t" {
                tabs += 1
                continue
            }
            let count = line.prefix { $0 == " " }.count
            guard count < line.count else { continue }
            if count > 0 { spaces += 1 }
            let step = abs(count - previous)
            if step == 2 || step == 4 || step == 8 { widths[step, default: 0] += 1 }
            previous = count
        }
        if tabs > spaces { return .tabs }
        guard spaces > 0, let width = widths.max(by: { $0.value < $1.value })?.key else { return .spaces(4) }
        return .spaces(width)
    }
}

extension UnifiedDiff {
    /// What changed from `old` to `new`, as one file at `path` (git's own diff, no repository
    /// needed); nil when they're the same or git fails.
    public static func compare(old: String, new: String, path: String) async -> FileChange? {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Kore-compare-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let a = folder.appendingPathComponent("old")
        let b = folder.appendingPathComponent("new")
        guard (try? old.write(to: a, atomically: false, encoding: .utf8)) != nil,
            (try? new.write(to: b, atomically: false, encoding: .utf8)) != nil,
            let diff = await Git.run(["diff", "--no-index", "--no-color", "--no-ext-diff", "--no-textconv", "old", "new"], in: folder),
            let file = files(diff.output).first
        else { return nil }
        return FileChange(path: path, kind: .update, hunks: file.hunks)
    }
}
