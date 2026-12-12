import Foundation
import KoreCore
import LinkProtocol
#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

package struct HostFiles: Sendable {
    package let home: String
    package let served: [String]

    package init(home: String, served: [String]) {
        self.home = LinkFiles.normalised(home)
        self.served = served.map(LinkFiles.normalised)
    }

    enum Need { case homeOrServed, served }

    struct Refusal: Error {
        let code: ResultCode
        let message: String
    }

    package func list(id: String, path: String?, hidden: Bool) -> FilesResult {
        let asked = path ?? home
        let place: (path: String, real: String)
        switch self.place(asked, .homeOrServed) {
        case .failure(let refusal): return .refused(id, refusal.code, refusal.message)
        case .success(let found): place = found
        }
        guard Self.look(place.real)?.kind == .dir else { return .refused(id, .invalid, LinkFiles.notFolder) }
        guard var names = try? FileManager.default.contentsOfDirectory(atPath: place.real) else {
            return .refused(id, .deniedPath, "Can't read that folder on this box.")
        }
        if !hidden { names.removeAll { $0.hasPrefix(".") } }
        names.sort(by: Self.byName)
        var more = false
        if names.count > Self.statMax {
            names = Array(names.prefix(Self.statMax))
            more = true
        }
        var entries = names.compactMap { name -> FileEntry? in
            guard let found = Self.look(place.real + "/" + name) else { return nil }
            switch found.kind {
            case .link:
                return FileEntry(name: name, kind: .link, dir: Self.isFolder(place.real + "/" + name) ? true : nil)
            case .file:
                return FileEntry(name: name, kind: .file, size: found.size)
            default:
                return FileEntry(name: name, kind: found.kind)
            }
        }
        entries.sort { a, b in a.isFolder != b.isFolder ? a.isFolder : Self.byName(a.name, b.name) }
        if entries.count > LinkFiles.listMax {
            entries = Array(entries.prefix(LinkFiles.listMax))
            more = true
        }
        return FilesResult(id: id, ok: true, path: place.path, entries: entries, more: more ? true : nil)
    }

    package func folders(id: String, path: String?) -> FilesResult {
        var listed = list(id: id, path: path, hidden: false)
        guard listed.ok, let at = listed.path else { return listed }
        let root = Self.real(home) ?? home
        listed.entries = listed.entries?.filter { entry in
            guard entry.isFolder else { return false }
            guard entry.kind == .link else { return true }
            guard let real = Self.real(at + "/" + entry.name) else { return false }
            return LinkFiles.inside(real, root)
        }
        return listed
    }

    package func read(id: String, path: String, max: Int?, base: FileStamp? = nil) -> FilesResult {
        let place: (path: String, real: String)
        switch self.place(path, .served) {
        case .failure(let refusal): return .refused(id, refusal.code, refusal.message)
        case .success(let found): place = found
        }
        guard let found = Self.look(place.real), found.kind == .file, let size = found.size else {
            return .refused(id, .invalid, "Not a file.")
        }
        if let base, base == FileStamp(size: size, mtime: found.mtime) {
            return FilesResult(id: id, ok: true, path: place.path, size: size, mtime: found.mtime, unchanged: true)
        }
        let limit = Swift.min(Swift.max(max ?? LinkFiles.readMax, 0), LinkFiles.readMax)
        let cut = size > Int64(limit)
        if Self.isImage(place.path) {
            guard !cut, size <= Int64(LinkFiles.pieceMax), let names = beneath(place, .served),
                let bytes = try? FileBytes.whole(beneath: names.root, names.names, cap: LinkFiles.pieceMax).get()
            else {
                return FilesResult(id: id, ok: true, path: place.path, kind: .image, size: size, truncated: true, mtime: found.mtime)
            }
            return FilesResult(id: id, ok: true, path: place.path, kind: .image, size: size, data: bytes.base64EncodedString(), mtime: found.mtime)
        }
        guard let names = beneath(place, .served), let bytes = FileBytes.range(beneath: names.root, names.names, offset: 0, count: limit) else {
            return .refused(id, .deniedPath, "Can't read that file on this box.")
        }
        if bytes.prefix(8192).contains(0) { return FilesResult(id: id, ok: true, path: place.path, kind: .binary, size: size, mtime: found.mtime) }
        return FilesResult(
            id: id, ok: true, path: place.path, kind: .text, size: size, text: Self.text(bytes, cut: cut), truncated: cut ? true : nil,
            mtime: found.mtime)
    }

    package func bytes(id: String, path: String, offset: Int64, max: Int?, base: FileStamp? = nil) -> FilesResult {
        let place: (path: String, real: String)
        switch self.place(path, .served) {
        case .failure(let refusal): return .refused(id, refusal.code, refusal.message)
        case .success(let found): place = found
        }
        guard let found = Self.look(place.real), found.kind == .file, let size = found.size else {
            return .refused(id, .invalid, "Not a file.")
        }
        if let base, base == FileStamp(size: size, mtime: found.mtime) {
            return FilesResult(id: id, ok: true, path: place.path, size: size, mtime: found.mtime, unchanged: true)
        }
        guard offset >= 0, offset <= size else { return .refused(id, .invalid, "Past the end of the file.") }
        let limit = Swift.min(Swift.max(max ?? LinkFiles.pieceMax, 0), LinkFiles.pieceMax)
        guard let names = beneath(place, .served),
            let bytes = FileBytes.range(beneath: names.root, names.names, offset: UInt64(offset), count: limit)
        else {
            return .refused(id, .deniedPath, "Can't read that file on this box.")
        }
        let kind: FileReadKind = Self.isImage(place.path) ? .image : .binary
        return FilesResult(
            id: id, ok: true, path: place.path, kind: kind, size: size, data: bytes.base64EncodedString(),
            truncated: offset + Int64(bytes.count) < size ? true : nil, mtime: found.mtime)
    }

    package func mkdir(id: String, path: String) -> FilesResult {
        let wanted = LinkFiles.normalised(path)
        let name = (wanted as NSString).lastPathComponent
        let parent = (wanted as NSString).deletingLastPathComponent
        guard wanted != "/", !name.isEmpty else { return .refused(id, .invalid, "Name the new folder.") }
        let place: (path: String, real: String)
        switch self.place(parent, .homeOrServed) {
        case .failure(let refusal): return .refused(id, refusal.code, refusal.message)
        case .success(let found): place = found
        }
        let made = place.real + "/" + name
        if Self.look(made) != nil { return .refused(id, .invalid, "\(name) is already there.") }
        do {
            try FileManager.default.createDirectory(atPath: made, withIntermediateDirectories: false)
        } catch {
            return .refused(id, .deniedPath, "Can't make \(name) there.")
        }
        return FilesResult(id: id, ok: true, path: place.path + "/" + name)
    }

    func roots(_ path: String, _ need: Need) -> [String] {
        var roots = served.filter { LinkFiles.inside(path, $0) }.sorted { $0.count > $1.count }
        if need == .homeOrServed, LinkFiles.inside(path, home) { roots.append(home) }
        return roots
    }

    func place(_ path: String, _ need: Need) -> Result<(path: String, real: String), Refusal> {
        guard LinkFiles.plainPath(path) else { return .failure(Refusal(code: .invalid, message: "An absolute path.")) }
        let path = LinkFiles.normalised(path)
        let roots = roots(path, need)
        guard !roots.isEmpty else {
            return .failure(Refusal(
                code: .deniedPath,
                message: need == .served ? "Only files in the folders this box serves." : "Outside your home and the folders this box serves."))
        }
        guard let real = Self.real(path) else { return .failure(Refusal(code: .goneFile, message: "Not there on this box.")) }
        guard roots.contains(where: { LinkFiles.inside(real, Self.real($0) ?? $0) }) else {
            return .failure(Refusal(code: .deniedPath, message: "A link out of the folder, not followed."))
        }
        return .success((path, real))
    }

    func beneath(_ place: (path: String, real: String), _ need: Need) -> (root: String, names: [String])? {
        for root in roots(place.path, need) {
            let top = Self.real(root) ?? root
            guard LinkFiles.inside(place.real, top) else { continue }
            let names = place.real.dropFirst(top.count).split(separator: "/").map(String.init)
            if !names.isEmpty { return (top, names) }
        }
        return nil
    }

    static let statMax = 50_000

    struct Found {
        let kind: FileEntry.Kind
        let size: Int64?
        var mtime: Int64 = 0
    }

    static func look(_ path: String) -> Found? {
        guard let info = linkInfo(path) else { return nil }
        switch info.st_mode & mode_t(S_IFMT) {
        case mode_t(S_IFDIR): return Found(kind: .dir, size: nil)
        case mode_t(S_IFLNK): return Found(kind: .link, size: nil)
        case mode_t(S_IFREG): return Found(kind: .file, size: Int64(info.st_size), mtime: millis(info))
        default: return Found(kind: .unknown, size: nil)
        }
    }

    static func isFolder(_ path: String) -> Bool {
        guard let info = targetInfo(path) else { return false }
        return info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR)
    }

    static func real(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    static func byName(_ a: String, _ b: String) -> Bool {
        let (x, y) = (a.lowercased(), b.lowercased())
        return x == y ? a < b : x < y
    }

    private static let images: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "bmp", "tif", "tiff", "heic", "heif", "ico"]

    static func isImage(_ path: String) -> Bool { images.contains((path as NSString).pathExtension.lowercased()) }

    static func text(_ bytes: Data, cut: Bool) -> String {
        if let text = String(data: bytes, encoding: .utf8) { return text }
        if cut {
            for drop in 1...3 where bytes.count > drop {
                if let text = String(data: bytes.dropLast(drop), encoding: .utf8) { return text }
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}

func millis(_ info: stat) -> Int64 {
    #if canImport(Darwin)
    let time = info.st_mtimespec
    #else
    let time = info.st_mtim
    #endif
    return Int64(time.tv_sec) * 1000 + Int64(time.tv_nsec) / 1_000_000
}

func linkInfo(_ path: String) -> stat? {
    var info = stat()
    return lstat(path, &info) == 0 ? info : nil
}

func targetInfo(_ path: String) -> stat? {
    var info = stat()
    return stat(path, &info) == 0 ? info : nil
}
