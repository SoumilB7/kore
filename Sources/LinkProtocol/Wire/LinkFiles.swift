import Foundation
import KoreCore

package struct FileEntry: Codable, Sendable, Equatable, Hashable {
    package enum Kind: String, LenientEnum { case dir, file, link, unknown }
    package var name: String
    package var kind: Kind
    package var size: Int64?
    package var dir: Bool?

    package init(name: String, kind: Kind, size: Int64? = nil, dir: Bool? = nil) {
        self.name = name
        self.kind = kind
        self.size = size
        self.dir = dir
    }

    package var isFolder: Bool { kind == .dir || (kind == .link && dir == true) }
}

package struct FileStamp: Codable, Sendable, Equatable, Hashable {
    package var size: Int64
    package var mtime: Int64
    package init(size: Int64, mtime: Int64) {
        self.size = size
        self.mtime = mtime
    }
}

package struct FileHit: Codable, Sendable, Equatable, Hashable {
    package var path: String
    package var line: Int?
    package var text: String?
    package init(path: String, line: Int? = nil, text: String? = nil) {
        self.path = path
        self.line = line
        self.text = text
    }
}

package struct FilesChanged: Codable, Sendable, Equatable {
    package static let type = "fs.changed"
    package var t = FilesChanged.type
    package var folders: [String]
    package var names: [String: [String]]?
    package init(folders: [String], names: [String: [String]]? = nil) {
        self.folders = folders
        self.names = names
    }
}

package struct FilesProgress: Codable, Sendable, Equatable {
    package static let type = "fs.progress"
    package var t = FilesProgress.type
    package var id: String
    package var bytes: Int64
    package var total: Int64
    package init(id: String, bytes: Int64, total: Int64) {
        self.id = id
        self.bytes = bytes
        self.total = total
    }
}

package struct FilesUsage: Codable, Sendable, Equatable {
    package static let type = "fs.usage"
    package var t = FilesUsage.type
    package var id: String
    package var usage: FolderUsage
    package init(id: String, usage: FolderUsage) {
        self.id = id
        self.usage = usage
    }
}

package struct FilesHits: Codable, Sendable, Equatable {
    package static let type = "fs.hits"
    package var t = FilesHits.type
    package var id: String
    package var hits: [FileHit]
    package init(id: String, hits: [FileHit]) {
        self.id = id
        self.hits = hits
    }
}

package enum FileReadKind: String, LenientEnum { case text, image, binary, unknown }

package struct FilesResult: Codable, Sendable, Equatable {
    package var t = "result"
    package var id: String
    package var ok: Bool
    package var code: ResultCode?
    package var message: String?
    package var path: String?
    package var entries: [FileEntry]?
    package var more: Bool?
    package var kind: FileReadKind?
    package var size: Int64?
    package var text: String?
    package var data: String?
    package var truncated: Bool?
    package var mtime: Int64?
    package var hits: [FileHit]?
    package var watching: Bool?
    package var unchanged: Bool?
    package var files: Int?
    package var dir: Bool?
    package var free: Int64?
    package var paths: [String]?
    package var deleted: Int?
    package var made: Int?
    package var skipped: Int?
    package var ticket: String?
    package var status: Int?
    package var usage: FolderUsage?
    package var work: LastWorkSeen?

    package init(
        id: String, ok: Bool, code: ResultCode? = nil, message: String? = nil, path: String? = nil, entries: [FileEntry]? = nil,
        more: Bool? = nil, kind: FileReadKind? = nil, size: Int64? = nil, text: String? = nil, data: String? = nil, truncated: Bool? = nil,
        mtime: Int64? = nil, hits: [FileHit]? = nil, watching: Bool? = nil, unchanged: Bool? = nil
    ) {
        self.unchanged = unchanged
        self.mtime = mtime
        self.hits = hits
        self.watching = watching
        self.id = id
        self.ok = ok
        self.code = code
        self.message = message
        self.path = path
        self.entries = entries
        self.more = more
        self.kind = kind
        self.size = size
        self.text = text
        self.data = data
        self.truncated = truncated
    }

    package static func refused(_ id: String, _ code: ResultCode, _ message: String) -> FilesResult {
        FilesResult(id: id, ok: false, code: code, message: message)
    }
}

package enum LinkFiles {
    package static let listMax = 5000
    package static let readMax = 2 * 1024 * 1024
    package static let bytesCap = "fsBytes"
    package static let pieceMax = 512 * 1024
    package static let searchMax = 1000
    package static let searchSeconds: TimeInterval = 3
    package static let watchMax = 64
    package static let inlineMax = 160 * 1024
    static let pathMax = 4096

    package static func plainPath(_ path: String?) -> Bool {
        guard let path, path.hasPrefix("/"), path.utf8.count <= pathMax else { return false }
        return !path.contains("\0") && !path.contains(where: \.isNewline)
    }

    package static func normalised(_ path: String) -> String {
        var parts: [Substring] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            switch part {
            case ".": continue
            case "..": if !parts.isEmpty { parts.removeLast() }
            default: parts.append(part)
            }
        }
        return "/" + parts.joined(separator: "/")
    }

    package static let notFolder = "Not a folder."

    package static func inside(_ path: String, _ root: String) -> Bool {
        root == "/" || path == root || path.hasPrefix(root + "/")
    }

    package static func copyLanding(_ to: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in to.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        let hex = String(hash & 0xffff_ffff, radix: 16)
        let token = String(repeating: "0", count: 8 - hex.count) + hex
        let name = (to as NSString).lastPathComponent
        return (to as NSString).deletingLastPathComponent + "/." + name + ".kore-" + token
    }
}
