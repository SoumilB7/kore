#if canImport(CryptoKit)
import CryptoKit
#endif
import Foundation
import KoreCore
import LinkProtocol

package struct BoxFolder: Codable, Sendable, Equatable, Hashable {
    package var path: String
    package var windowId: String?
    package var name: String
    package var missing: Bool?

    package init(path: String, windowId: String? = nil, missing: Bool? = nil) {
        self.path = path
        self.windowId = windowId
        self.missing = missing
        name = BoxFolder.lastPart(path)
    }

    package static func windowId(_ path: String) -> String { StableID.of(path, prefix: "w_") }

    package static func lastPart(_ path: String) -> String {
        let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
        return trimmed.split(separator: "/").last.map(String.init) ?? trimmed
    }
}

package enum HostInbound: Sendable {
    case link(LinkMessage)
    case folders(id: String, [BoxFolder])
    case events(ChatEvents)
    case box(type: String, Data)
}

package enum HostWire {
    package static let proto = LinkVersion(major: 1, minor: 10)

    package static func hello(build: String, clisHash: String? = nil, commandLists: [String]? = nil, deflate: Bool = true, at: LinkMessage.Cursor? = nil) -> Data {
        encode(
            .hello(
                proto: proto,
                client: .init(
                    name: "Kore", build: build, clisHash: clisHash, commandLists: commandLists,
                    caps: [LinkMessage.Client.boxOpeners, LinkMessage.Client.boxRuns, LinkMessage.Client.deviceIds, LayoutExport.authorityCap]
                        + (deflate ? [LinkZip.cap] : []), at: at),
                proof: "", commands: nil))
    }

    package static func command(id: String, _ command: LinkCommand) -> Data { encode(.cmd(id: id, command)) }

    package static func command(id: String, type: String, _ fields: [String: Any]) -> Data {
        var cmd = fields
        cmd["type"] = type
        return json(["t": "cmd", "id": id, "cmd": cmd])
    }

    package static func newChat(
        id: String, folder: String, provider: String, model: String? = nil, fork: (from: String, at: String)? = nil, title: String? = nil,
        mode: String? = nil, effort: String? = nil, settings: ChatSettings? = nil
    ) -> Data {
        var fields: [String: Any] = ["folder": folder, "provider": provider]
        if let model { fields["modelId"] = model }
        if let fork { (fields["sessionId"], fields["entryId"]) = (fork.from, fork.at) }
        if let title { fields["title"] = title }
        if let mode { fields["mode"] = mode }
        if let effort { fields["level"] = effort }
        if let settings, let data = try? JSONEncoder().encode(settings), let object = try? JSONSerialization.jsonObject(with: data) {
            fields["settings"] = object
        }
        return command(id: id, type: "chat.new", fields)
    }


    package static func foldersList(id: String) -> Data { command(id: id, type: "folders.list", [:]) }

    package static func addFolder(id: String, path: String) -> Data { command(id: id, type: "folder.add", ["path": path]) }

    package static func folderTrust(id: String, path: String, trusted: Bool) -> Data { command(id: id, type: "folder.trust", ["path": path, "on": trusted]) }

    package static func folders(_ raw: Data?) -> [BoxFolder]? {
        guard let raw, let peek = try? JSONDecoder().decode(FoldersPeek.self, from: raw), let list = peek.folders else { return nil }
        return list.map { BoxFolder(path: $0.path, windowId: $0.windowId, missing: $0.missing) }
    }

    package static func bye() -> Data { encode(.bye(.quit)) }

    package static func syncWatch(id: String, folder: String, watch: String? = nil, seen: Int? = nil, tree: Bool = false, pace: Int? = nil) -> Data {
        var args: [String: Any] = ["folder": folder]
        if let pace { args["pace"] = pace }
        if let watch { args["watch"] = watch }
        if let seen { args["seen"] = seen }
        if tree { args["tree"] = true }
        return command(id: id, type: "sync.watch", args)
    }

    package static func syncTree(id: String, folder: String, watch: String?, folders: [String]) -> Data {
        var args: [String: Any] = ["folder": folder, "folders": folders]
        if let watch { args["watch"] = watch }
        return command(id: id, type: "sync.tree", args)
    }

    static func syncTreeReply(_ raw: Data) -> [String: SyncFolders.Listing?]? {
        guard let object = try? JSONSerialization.jsonObject(with: raw) as? [String: Any], let tree = object["tree"] as? [String: Any] else { return nil }
        var out: [String: SyncFolders.Listing?] = [:]
        for (path, value) in tree {
            guard let folder = value as? [String: Any] else { return nil }
            if folder["gone"] as? Bool == true {
                out[path] = .some(nil)
                continue
            }
            var files: [String: SyncStat] = [:]
            for item in folder["f"] as? [[Any]] ?? [] {
                guard item.count >= 3, let name = item[0] as? String, let size = (item[1] as? NSNumber)?.int64Value, let mtime = (item[2] as? NSNumber)?.int64Value else { return nil }
                files[name] = SyncStat(size: size, mtime: mtime, hash: item.count > 3 ? item[3] as? String : nil)
            }
            var subs: [String: String] = [:]
            for item in folder["d"] as? [[Any]] ?? [] {
                guard item.count == 2, let name = item[0] as? String, let digest = item[1] as? String else { return nil }
                subs[name] = digest
            }
            out[path] = SyncFolders.Listing(files: files, folders: subs)
        }
        return out
    }
    package static func syncUnwatch(id: String, folder: String) -> Data { command(id: id, type: "sync.unwatch", ["folder": folder]) }

    static let syncChanged = "sync.changed"

    static func syncFolder(_ raw: Data) -> String? { (try? JSONDecoder().decode(SyncPeek.self, from: raw))?.folder }

    package struct SyncChanged: Decodable, Sendable {
        package struct Path: Decodable, Sendable {
            package var p: String
            package var s: Int64?
            package var m: Int64?
            package var gone: Bool?
            package var h: String?
        }
        package var folder: String
        package var paths: [Path]
        package var all: Bool?
        package var more: Bool?
        package var watching: Bool?
        package var limit: Int?
        package var folders: Int?
        package var capped: Int?
        package var missing: Bool?
        package var watch: String?
        package var resumed: Bool?
        package var tree: String?
        package var files: Int?
        var git: SyncGitFacts?
        var biggest: String?
    }

    static func syncChanged(_ raw: Data) -> SyncChanged? { try? JSONDecoder().decode(SyncChanged.self, from: raw) }

    private struct SyncPeek: Decodable { var folder: String? }

    package static let doneSuffix = ":done"

    package static func signIn(id: String, provider: String, login: String? = nil) -> Data {
        var args: [String: Any] = ["provider": provider]
        if let login { args["login"] = login }
        return command(id: id, type: "account.signIn", args)
    }
    package static func submit(id: String, provider: String, input: String) -> Data {
        command(id: id, type: "account.submit", ["provider": provider, "serial": 0, "input": input])
    }
    package static func cancelSignIn(id: String, provider: String) -> Data { command(id: id, type: "account.cancel", ["provider": provider]) }
    package static func refresh(id: String, provider: String) -> Data { command(id: id, type: "account.refresh", ["provider": provider]) }
    package static func refresh(id: String, provider: String, chatId: String) -> Data {
        command(id: id, type: "account.refresh", ["provider": provider, "chatId": chatId])
    }
    package static func accountList(id: String, provider: String, chatId: String?, folder: String?) -> Data {
        var fields: [String: Any] = ["provider": provider]
        if let chatId { fields["chatId"] = chatId }
        if let folder { fields["folder"] = folder }
        return command(id: id, type: "account.list", fields)
    }
    package static func accountSwitch(id: String, provider: String, login: String, chatId: String?, folder: String?) -> Data {
        var fields: [String: Any] = ["provider": provider, "login": login]
        if let chatId { fields["chatId"] = chatId }
        if let folder { fields["folder"] = folder }
        return command(id: id, type: "account.switch", fields)
    }
    package static func accountUsage(id: String, provider: String, login: String) -> Data {
        command(id: id, type: "account.usage", ["provider": provider, "login": login])
    }
    package static func gitHub(id: String) -> Data { command(id: id, type: "auth.gh", [:]) }

    package struct Page: Equatable, Sendable {
        package var url: URL?
        package var code: String?

        package init(url: URL?, code: String?) {
            self.url = url
            self.code = code
        }
    }

    package static func page(_ message: String?) -> Page {
        let words = (message ?? "").split(separator: " ").map(String.init)
        let url = words.last { $0.hasPrefix("https://") || $0.hasPrefix("http://") }.flatMap(URL.init(string:))
        let code = words.firstIndex(of: "code").flatMap { $0 + 1 < words.count ? words[$0 + 1] : nil }
        return Page(url: url, code: code)
    }

    static func gitHubPage(_ raw: Data?) -> Page? {
        guard let raw, let peek = try? JSONDecoder().decode(PagePeek.self, from: raw), let url = peek.url.flatMap(URL.init(string:)) else { return nil }
        return Page(url: url, code: peek.authCode)
    }

    package static func ghSignedIn(_ message: LinkMessage, raw: Data) -> Bool? {
        switch message {
        case .welcome, .snapshot, .delta:
            guard let peek = try? JSONDecoder().decode(GitHubPeek.self, from: raw) else { return nil }
            return peek.host?.ghSignedIn ?? peek.ghSignedIn
        default:
            return nil
        }
    }

    private struct PagePeek: Decodable {
        var url: String?
        var code: String?
        var authCode: String?
    }
    private struct GitHubPeek: Decodable {
        struct Host: Decodable { var ghSignedIn: Bool? }
        var host: Host?
        var ghSignedIn: Bool?
    }

    package static func decode(_ data: Data) throws -> HostInbound {
        let type = StreamWire.type(data)
        if type == "chat.events" { return .events(try JSONDecoder().decode(ChatEvents.self, from: data)) }
        if let type, BoxStreams.pushed.contains(type) { return .box(type: type, data) }
        let message = try LinkMessage.decode(data)
        if case .result(let result) = message, result.ok, let folders = try? JSONDecoder().decode(FoldersPeek.self, from: data).folders {
            return .folders(id: result.id, folders.map { BoxFolder(path: $0.path, windowId: $0.windowId, missing: $0.missing) })
        }
        return .link(message)
    }

    package static func older(_ welcome: LinkMessage.Welcome, mine: String? = appVersion) -> Bool {
        if welcome.proto.major == proto.major, welcome.proto.minor < proto.minor { return true }
        guard let mine else { return false }
        let box = versionParts(welcome.host.koreVersion), ours = versionParts(mine)
        guard !box.isEmpty, !ours.isEmpty else { return false }
        return box.lexicographicallyPrecedes(ours)
    }

    package static var appVersion: String? { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String }

    static func versionParts(_ text: String) -> [Int] {
        let parts = text.split(separator: ".").map { Int($0.prefix { $0.isNumber }) }
        return parts.contains(nil) ? [] : parts.compactMap { $0 }
    }


    private struct FoldersPeek: Decodable {
        struct Folder: Decodable {
            var windowId: String?
            var path: String
            var missing: Bool?
        }
        var folders: [Folder]?
    }

    package static func encode(_ message: LinkMessage) -> Data { (try? message.encoded()) ?? Data() }

    package static func sha256(_ data: Data) -> String { LinkUploads.hex(SHA256.hash(data: data)) }

    private static func json(_ object: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
    }
}
