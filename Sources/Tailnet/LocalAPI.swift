import Foundation
import Synchronization

package enum LocalAPIEndpoint: Equatable, Sendable {
    case unix(String)
    case tcp(port: UInt16, token: String)
    case unavailable(Missing)

    package enum Missing: String, Sendable {
        case absent
        // App Store Tailscale keeps its token in another app's group container; reading it triggers a TCC prompt.
        case appStore
        case unreadable
        case notRunning
    }
}

package struct LocalAPIDiscovery: Sendable {
    package enum Platform: Sendable { case mac, linux }

    package var platform: Platform
    package var root: String
    package var answers: @Sendable (String) -> Bool

    package init(platform: Platform = Self.here, root: String = "", answers: @escaping @Sendable (String) -> Bool = Self.socketAnswers) {
        self.platform = platform
        self.root = root
        self.answers = answers
    }

    #if os(macOS)
    package static let here = Platform.mac
    #else
    package static let here = Platform.linux
    #endif

    package static let linuxSocket = "/var/run/tailscale/tailscaled.sock"
    static let linuxDaemons = ["/usr/sbin/tailscaled", "/usr/bin/tailscaled", "/usr/local/sbin/tailscaled", "/usr/local/bin/tailscaled"]
    package static let macSocket = "/var/run/tailscaled.socket"
    static let macPortLink = "/Library/Tailscale/ipnport"
    static let macTokenPrefix = "/Library/Tailscale/sameuserproof-"
    package static let macApp = "/Applications/Tailscale.app"
    static let macDaemon = "/Library/LaunchDaemons/com.tailscale.tailscaled.plist"
    static let standaloneID = "io.tailscale.ipn.macsys"
    static let appStoreID = "io.tailscale.ipn.macos"

    package enum MacApp: Equatable, Sendable {
        case none
        case standalone
        case appStore
    }

    package func app() -> MacApp {
        let bundle = root + Self.macApp
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: bundle, isDirectory: &isDir), isDir.boolValue else { return .none }
        guard let data = FileManager.default.contents(atPath: bundle + "/Contents/Info.plist"),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let id = plist["CFBundleIdentifier"] as? String
        else { return .standalone }
        return id == Self.appStoreID ? .appStore : .standalone
    }

    package func find() -> LocalAPIEndpoint {
        let fm = FileManager.default
        switch platform {
        case .linux:
            if fm.fileExists(atPath: root + Self.linuxSocket) { return .unix(root + Self.linuxSocket) }
            return Self.linuxDaemons.contains { fm.isExecutableFile(atPath: root + $0) } ? .unavailable(.notRunning) : .unavailable(.absent)
        case .mac:
            switch app() {
            case .appStore:
                return .unavailable(.appStore)
            case .none:
                if answers(root + Self.macSocket) { return .unix(root + Self.macSocket) }
                if fm.fileExists(atPath: root + Self.macDaemon) { return .unavailable(.notRunning) }
                return .unavailable(.absent)
            case .standalone:
                if let target = try? fm.destinationOfSymbolicLink(atPath: root + Self.macPortLink), let port = UInt16(target) {
                    let token = root + Self.macTokenPrefix + target
                    guard fm.fileExists(atPath: token) else { return .unavailable(.notRunning) }
                    guard let text = try? String(contentsOfFile: token, encoding: .utf8) else { return .unavailable(.unreadable) }
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    return trimmed.isEmpty ? .unavailable(.unreadable) : .tcp(port: port, token: trimmed)
                }
                if answers(root + Self.macSocket) { return .unix(root + Self.macSocket) }
                return .unavailable(.notRunning)
            }
        }
    }

    @Sendable package static func socketAnswers(_ path: String) -> Bool {
        guard FileManager.default.fileExists(atPath: path), let fd = try? Sockets.connectUnix(path) else { return false }
        Sockets.closeFD(fd)
        return true
    }

    package var appPath: String? {
        platform == .mac && app() != .none ? root + Self.macApp : nil
    }
}

package final class LocalAPIClient: Sendable {
    private let discover: @Sendable () -> LocalAPIEndpoint
    private let connect: @Sendable (LocalAPIEndpoint) throws -> Int32
    private let endpoint = Mutex<LocalAPIEndpoint?>(nil)

    package init(
        discover: @escaping @Sendable () -> LocalAPIEndpoint = { LocalAPIDiscovery().find() },
        connect: @escaping @Sendable (LocalAPIEndpoint) throws -> Int32 = LocalAPIClient.connect
    ) {
        self.discover = discover
        self.connect = connect
    }

    package var current: LocalAPIEndpoint {
        endpoint.withLock { held in
            if let held { return held }
            let found = discover()
            held = found
            return found
        }
    }

    private func rediscover() -> LocalAPIEndpoint {
        let found = discover()
        endpoint.withLock { $0 = found }
        return found
    }

    package func get(_ path: String) throws -> Data {
        let (fd, reader) = try open(path, readTimeout: 5)
        defer { Sockets.closeFD(fd) }
        var body = reader
        return try body.body()
    }

    package func post(_ path: String, body: Data) throws -> Data {
        let (fd, reader) = try open(path, readTimeout: 10, body: body)
        defer { Sockets.closeFD(fd) }
        var answer = reader
        return try answer.body()
    }

    func open(_ path: String, readTimeout: Int?, body: Data? = nil) throws -> (Int32, HTTP1.Reader) {
        var target = current
        if case .unavailable = target { target = rediscover() }
        for attempt in 0..<2 {
            let last = attempt == 1
            if case .unavailable(let why) = target { throw TailnetError.unavailable(why) }
            let fd: Int32
            do {
                fd = try connect(target)
            } catch {
                if last { throw error }
                target = rediscover()
                continue
            }
            if let readTimeout { Sockets.setReadTimeout(fd, seconds: readTimeout) }
            do {
                try Sockets.writeAll(fd, HTTP1.request(path, authorization: authorization(target), body: body))
                var reader = HTTP1.Reader(fd: fd)
                let head = try reader.head()
                switch head.status {
                case 200:
                    return (fd, reader)
                case 401, 403:
                    if last { throw TailnetError.unauthorized }
                    target = rediscover()
                default:
                    throw TailnetError.http(head.status)
                }
            } catch {
                Sockets.closeFD(fd)
                throw error
            }
            Sockets.closeFD(fd)
        }
        throw TailnetError.unauthorized
    }

    private func authorization(_ endpoint: LocalAPIEndpoint) -> String? {
        if case .tcp(_, let token) = endpoint { return HTTP1.basic(token: token) }
        return nil
    }

    @Sendable package static func connect(_ endpoint: LocalAPIEndpoint) throws -> Int32 {
        switch endpoint {
        case .unix(let path): return try Sockets.connectUnix(path)
        case .tcp(let port, _): return try Sockets.connectTCP(IPAddress("127.0.0.1")!, port: port)
        case .unavailable(let why): throw TailnetError.unavailable(why)
        }
    }
}
