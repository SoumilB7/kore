import Foundation

public struct FolderIdentity: Sendable {
    private let bookmark: Data?

    public init(_ folder: URL) {
        #if canImport(Darwin)
        bookmark = try? folder.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        #else
        bookmark = Data(folder.path.utf8)
        #endif
    }

    public func current() -> URL? {
        guard let bookmark else { return nil }
        #if canImport(Darwin)
        var stale = false
        guard let path = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting], relativeTo: nil, bookmarkDataIsStale: &stale)
        else { return nil }
        #else
        let path = URL(fileURLWithPath: String(decoding: bookmark, as: UTF8.self))
        #endif
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path.path, isDirectory: &isFolder), isFolder.boolValue else { return nil }
        if path.pathComponents.contains(".Trash") { return nil }
        return path
    }
}

public func remapped(_ path: String, from old: String, to new: String) -> String? {
    func trimmed(_ path: String) -> String { path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path }
    let path = trimmed(path), old = trimmed(old), new = trimmed(new)
    if path == old { return new }
    guard path.hasPrefix(old + "/") else { return nil }
    return new + path.dropFirst(old.count)
}
