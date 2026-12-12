import AppKit
import KoreCore
import LinkProtocol

enum ChatLink: Equatable {
    case file(URL, line: Int?)
    case folder(URL)
    case system(URL)

    private static let web: Set<String> = ["http", "https", "mailto"]

    init(_ url: URL, folder: URL?) {
        let scheme = url.scheme?.lowercased()
        let path: String
        var line: Int?
        switch scheme {
        case "file", nil:
            path = url.path(percentEncoded: false)
            line = Self.line(fragment: url.fragment(percentEncoded: false))
        case let scheme? where Self.web.contains(scheme):
            self = .system(url)
            return
        default:
            let text = url.absoluteString.removingPercentEncoding ?? url.absoluteString
            let parts = text.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
            path = String(parts[0])
            line = parts.count > 1 ? Self.line(fragment: String(parts[1])) : nil
        }
        self = Self.existing(path, line: line, folder: folder) ?? .system(url)
    }

    private static func existing(_ path: String, line: Int?, folder: URL?) -> ChatLink? {
        guard !path.isEmpty else { return nil }
        if let found = find(path, folder: folder) { return found.directory ? .folder(found.url) : .file(found.url, line: line) }
        guard let (bare, named) = trailingLine(path), let found = find(bare, folder: folder), !found.directory else { return nil }
        return .file(found.url, line: named)
    }

    private static func find(_ path: String, folder: URL?) -> (url: URL, directory: Bool)? {
        let expanded = (path as NSString).expandingTildeInPath
        let url: URL
        if expanded.hasPrefix("/") {
            url = URL(fileURLWithPath: expanded)
        } else if let folder {
            url = folder.appendingPathComponent(expanded)
        } else {
            return nil
        }
        let resolved = url.standardizedFileURL
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved.path, isDirectory: &directory) else { return nil }
        return (resolved, directory.boolValue)
    }

    static func trailingLine(_ path: String) -> (String, Int)? {
        var rest = Substring(path)
        var numbers: [Int] = []
        while numbers.count < 2, let colon = rest.lastIndex(of: ":"), let n = Int(rest[rest.index(after: colon)...]), n > 0 {
            numbers.insert(n, at: 0)
            rest = rest[..<colon]
        }
        guard let first = numbers.first, !rest.isEmpty else { return nil }
        return (String(rest), first)
    }

    static func line(fragment: String?) -> Int? {
        guard let fragment, fragment.first == "L" || fragment.first == "l" else { return nil }
        let digits = fragment.dropFirst().prefix { $0.isASCII && $0.isNumber }
        return Int(digits).flatMap { $0 > 0 ? $0 : nil }
    }
}

extension Workspace {
    func openLink(_ url: URL, from chatFolder: URL?) {
        if let box {
            if SafeOpen.web.contains(url.scheme?.lowercased() ?? "") {
                StoryHost.open(url)
                return
            }
            if let (path, line) = Self.boxFile(url, box: box) {
                openBoxFile(path, preview: true)
                if let line { activeFile?.reveal(FileDocument.Place(line: line, columns: 0..<0)) }
            } else if case .other = SafeOpen.step(url, base: nil, folder: nil) {
                follow(url, base: nil, source: .chat)
            }
            return
        }
        follow(url, base: chatFolder ?? folder, source: .chat)
    }

    static func boxFile(_ url: URL, box: BoxBinding) -> (String, Int?)? {
        let scheme = url.scheme?.lowercased()
        var text: String
        var line: Int?
        if scheme == "file" || scheme == nil {
            text = url.path(percentEncoded: false)
            line = ChatLink.line(fragment: url.fragment(percentEncoded: false))
        } else {
            let whole = url.absoluteString.removingPercentEncoding ?? url.absoluteString
            let parts = whole.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
            text = String(parts[0])
            line = parts.count > 1 ? ChatLink.line(fragment: String(parts[1])) : nil
        }
        if let (bare, named) = ChatLink.trailingLine(text) {
            text = bare
            line = named
        }
        guard !text.isEmpty else { return nil }
        let standIn = box.folderURL.standardizedFileURL.path
        let path: String
        if text == standIn || text.hasPrefix(standIn + "/") {
            path = box.boxPath(URL(fileURLWithPath: text))
        } else if text.hasPrefix("/") {
            path = LinkFiles.normalised(text)
        } else {
            path = LinkFiles.normalised(box.folder + "/" + text)
        }
        guard path.hasPrefix(box.folder + "/") else { return nil }
        return (path, line)
    }
}
