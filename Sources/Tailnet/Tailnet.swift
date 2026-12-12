import Foundation
import KoreTrust

package protocol Tailnet: Sendable {
    func status() throws -> TailnetStatus
    func whois(_ address: String) throws -> TailnetWhoIs
    func events() -> AsyncStream<TailnetEvent>
    func listen(port: UInt16) throws -> [TailnetListenSocket]
    func dial(_ address: String, port: UInt16) throws -> Int32
    func lockStatus() throws -> TailnetLock?
    func lockSign(_ nodeKey: String) throws
}

extension Tailnet {
    package func lockStatus() throws -> TailnetLock? { nil }
    package func lockSign(_ nodeKey: String) throws { throw TailnetError.http(404) }
}

package struct TailnetLock: Decodable, Sendable, Equatable {
    package var enabled: Bool
    package var publicKey: String
    package var trustedKeys: [String]
    package var filtered: [Filtered]

    package struct Filtered: Decodable, Sendable, Equatable {
        package var name: String
        package var nodeKey: String

        package init(name: String, nodeKey: String) {
            self.name = name
            self.nodeKey = nodeKey
        }

        enum CodingKeys: String, CodingKey { case name = "Name", nodeKey = "NodeKey" }
    }

    private struct Key: Decodable {
        var key: String
        enum CodingKeys: String, CodingKey { case key = "Key" }
    }

    enum CodingKeys: String, CodingKey { case enabled = "Enabled", publicKey = "PublicKey", trustedKeys = "TrustedKeys", filtered = "FilteredPeers" }

    package init(enabled: Bool, publicKey: String, trustedKeys: [String], filtered: [Filtered]) {
        self.enabled = enabled
        self.publicKey = publicKey
        self.trustedKeys = trustedKeys
        self.filtered = filtered
    }

    package init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        publicKey = try c.decodeIfPresent(String.self, forKey: .publicKey) ?? ""
        trustedKeys = (try c.decodeIfPresent([Key].self, forKey: .trustedKeys) ?? []).map(\.key)
        filtered = try c.decodeIfPresent([Filtered].self, forKey: .filtered) ?? []
    }

    package var canSign: Bool { enabled && !publicKey.isEmpty && trustedKeys.contains(publicKey) }
}

package enum TailnetError: Error, Equatable, CustomStringConvertible {
    case unavailable(LocalAPIEndpoint.Missing)
    case unauthorized
    case http(Int)
    case malformed(String)
    case notTailnet(String)
    case sidecar(String)
    case notRunning(BackendState)

    package static let wrongStateKey = "the state key doesn't open the saved state"

    package var wrongKey: Bool { if case .sidecar(let why) = self { why == Self.wrongStateKey } else { false } }

    package var description: String {
        switch self {
        case .unavailable(let why): "Tailscale's LocalAPI is unavailable (\(why))"
        case .unauthorized: "Tailscale's LocalAPI refused this user"
        case .http(let code): "Tailscale's LocalAPI answered \(code)"
        case .malformed(let what): "Tailscale's LocalAPI sent bad \(what)"
        case .notTailnet(let address): "\(address) isn't a tailnet address"
        case .sidecar(let why): "kore-tailnet: \(why)"
        case .notRunning(let state): "Tailscale is \(state.rawValue)"
        }
    }
}

package enum BackendState: String, Sendable, Equatable {
    case noState = "NoState"
    case inUseOtherUser = "InUseOtherUser"
    case needsLogin = "NeedsLogin"
    case needsMachineAuth = "NeedsMachineAuth"
    case stopped = "Stopped"
    case starting = "Starting"
    case running = "Running"
    case unknown = "Unknown"

    package init(bus: Int) {
        self = switch bus {
        case 0: .noState
        case 1: .inUseOtherUser
        case 2: .needsLogin
        case 3: .needsMachineAuth
        case 4: .stopped
        case 5: .starting
        case 6: .running
        default: .unknown
        }
    }
}

extension BackendState: Decodable {
    package init(from decoder: any Decoder) throws {
        self = BackendState(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
    }
}

package struct TailnetStatus: Decodable, Sendable, Equatable {
    package var backendState: BackendState
    package var selfNode: SelfNode?
    package var peers: [Peer]
    package var authURL: String?

    package struct SelfNode: Decodable, Sendable, Equatable {
        package var publicKey: String
        package var tailscaleIPs: [String]
        package var userID: Int64?
        package var tags: [String]?
        package var dnsName: String
        package var hostName: String?
        package var keyExpiry: Date?

        enum CodingKeys: String, CodingKey {
            case publicKey = "PublicKey", tailscaleIPs = "TailscaleIPs", userID = "UserID", tags = "Tags", dnsName = "DNSName"
            case hostName = "HostName", keyExpiry = "KeyExpiry"
        }

        package init(publicKey: String, tailscaleIPs: [String], userID: Int64?, tags: [String]? = nil, dnsName: String = "") {
            self.publicKey = publicKey
            self.tailscaleIPs = tailscaleIPs
            self.userID = userID
            self.tags = tags
            self.dnsName = dnsName
        }

        package init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            publicKey = try c.decode(String.self, forKey: .publicKey)
            tailscaleIPs = try c.decodeIfPresent([String].self, forKey: .tailscaleIPs) ?? []
            userID = try c.decodeIfPresent(Int64.self, forKey: .userID)
            tags = try c.decodeIfPresent([String].self, forKey: .tags)
            dnsName = try c.decodeIfPresent(String.self, forKey: .dnsName) ?? ""
            hostName = try c.decodeIfPresent(String.self, forKey: .hostName)
            keyExpiry = TailnetTime.date(try c.decodeIfPresent(String.self, forKey: .keyExpiry))
        }

        package var owner: Int64? { (tags ?? []).isEmpty ? userID : nil }
    }

    package struct Peer: Decodable, Sendable, Equatable {
        package var publicKey: String
        package var tailscaleIPs: [String]
        package var online: Bool
        package var userID: Int64?
        package var tags: [String]
        package var hostName: String
        package var os: String
        package var relayed: Bool
        package var keyExpiry: Date?
        package var lastSeen: Date?
        package var shared: Bool
        package var nodeID: Int64?

        enum CodingKeys: String, CodingKey {
            case publicKey = "PublicKey", tailscaleIPs = "TailscaleIPs", online = "Online", userID = "UserID", tags = "Tags", nodeID = "NodeID"
            case hostName = "HostName", os = "OS", relay = "Relay", curAddr = "CurAddr", keyExpiry = "KeyExpiry", lastSeen = "LastSeen"
            case shareeNode = "ShareeNode"
        }

        package init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            publicKey = try c.decode(String.self, forKey: .publicKey)
            tailscaleIPs = try c.decodeIfPresent([String].self, forKey: .tailscaleIPs) ?? []
            online = try c.decodeIfPresent(Bool.self, forKey: .online) ?? false
            userID = try c.decodeIfPresent(Int64.self, forKey: .userID)
            tags = try c.decodeIfPresent([String].self, forKey: .tags) ?? []
            hostName = try c.decodeIfPresent(String.self, forKey: .hostName) ?? ""
            os = try c.decodeIfPresent(String.self, forKey: .os) ?? ""
            let relay = try c.decodeIfPresent(String.self, forKey: .relay) ?? ""
            let direct = try c.decodeIfPresent(String.self, forKey: .curAddr) ?? ""
            relayed = online && !relay.isEmpty && direct.isEmpty
            keyExpiry = TailnetTime.date(try c.decodeIfPresent(String.self, forKey: .keyExpiry))
            lastSeen = TailnetTime.date(try c.decodeIfPresent(String.self, forKey: .lastSeen))
            shared = try c.decodeIfPresent(Bool.self, forKey: .shareeNode) ?? false
            nodeID = try c.decodeIfPresent(Int64.self, forKey: .nodeID)
        }
    }

    package var health: [String] = []
    package var logins: [Int64: String] = [:]

    package var login: String? { selfNode?.owner.flatMap { logins[$0] } }
    package var signedIn: Bool { backendState == .running && !(login ?? "").isEmpty && authURL == nil }

    package var lockedOut: Bool { health.contains { $0.localizedCaseInsensitiveContains("locked out") } }

    enum CodingKeys: String, CodingKey {
        case backendState = "BackendState", selfNode = "Self", peers = "Peer", authURL = "AuthURL", health = "Health", users = "User"
    }

    private struct User: Decodable {
        var id: Int64
        var loginName: String?
        enum CodingKeys: String, CodingKey { case id = "ID", loginName = "LoginName" }
    }

    package init(backendState: BackendState, selfNode: SelfNode?, peers: [Peer] = [], authURL: String? = nil) {
        self.backendState = backendState
        self.selfNode = selfNode
        self.peers = peers
        self.authURL = authURL
    }

    package init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        backendState = try c.decode(BackendState.self, forKey: .backendState)
        selfNode = try c.decodeIfPresent(SelfNode.self, forKey: .selfNode)
        let map = try c.decodeIfPresent([String: Peer].self, forKey: .peers) ?? [:]
        peers = map.keys.sorted().compactMap { map[$0] }
        authURL = try c.decodeIfPresent(String.self, forKey: .authURL).flatMap { $0.isEmpty ? nil : $0 }
        health = try c.decodeIfPresent([String].self, forKey: .health) ?? []
        let users = (try? c.decodeIfPresent([String: User].self, forKey: .users)) ?? [:]
        for user in users.values { if let name = user.loginName, !name.isEmpty { logins[user.id] = name } }
    }
}

package enum TailnetTime {
    package static func date(_ text: String?) -> Date? {
        guard let text, !text.isEmpty, !text.hasPrefix("0001-") else { return nil }
        let plain = ISO8601DateFormatter()
        if let date = plain.date(from: text) { return date }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: text) { return date }
        guard let dot = text.firstIndex(of: "."), let end = text[dot...].firstIndex(where: { !$0.isNumber && $0 != "." }) else { return nil }
        let trimmed = String(text[..<dot]) + String(text[dot...].prefix(4)) + String(text[end...])
        return fractional.date(from: trimmed)
    }
}

package struct TailnetWhoIs: Decodable, Sendable, Equatable {
    package var node: Node
    package var user: UserProfile
    package var capMap: [String: [JSONValue]]

    package struct Node: Decodable, Sendable, Equatable {
        package var key: String
        package var name: String
        package var tags: [String]

        enum CodingKeys: String, CodingKey { case key = "Key", name = "Name", tags = "Tags" }

        package init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            key = try c.decode(String.self, forKey: .key)
            name = try c.decode(String.self, forKey: .name)
            tags = try c.decodeIfPresent([String].self, forKey: .tags) ?? []
        }
    }

    package struct UserProfile: Decodable, Sendable, Equatable {
        package var id: Int64
        package var loginName: String

        enum CodingKeys: String, CodingKey { case id = "ID", loginName = "LoginName" }
    }

    enum CodingKeys: String, CodingKey { case node = "Node", user = "UserProfile", capMap = "CapMap" }

    package init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        node = try c.decode(Node.self, forKey: .node)
        user = try c.decode(UserProfile.self, forKey: .user)
        let raw = try c.decodeIfPresent([String: JSONValue].self, forKey: .capMap) ?? [:]
        capMap = raw.mapValues { if case .array(let list) = $0 { list } else { [] } }
    }

    // A tagged node's UserID is Tailscale's "tagged-devices" stand-in, never a person.
    package var userId: Int64? { node.tags.isEmpty ? user.id : nil }
}

package enum TailnetEvent: Equatable, Sendable {
    case state(BackendState)
    case status(TailnetStatus)
    case peer(nodeID: Int64, key: String?, online: Bool?)
    case error(String)
    case loginFinished
    case peersChanged
}

extension TailnetEvent {
    package static let signInRereads: [Duration] = [
        .milliseconds(250), .milliseconds(250), .milliseconds(500), .milliseconds(500), .seconds(1), .seconds(2), .seconds(4), .seconds(8),
    ]
}

extension TailnetStatus {
    package var loggedIn: Bool {
        guard authURL == nil else { return false }
        return backendState == .running || (backendState == .starting && !(login ?? "").isEmpty)
    }
}

package enum TailnetListenSocket: Equatable, Sendable {
    case tcp(Int32)
    case handoff(Int32)

    package var fd: Int32 {
        switch self {
        case .tcp(let fd), .handoff(let fd): fd
        }
    }
}

struct BusNotify: Decodable {
    var state: Int?
    var initialStatus: TailnetStatus?
    var peerChanges: [PeerChange]?
    var peersRemoved: [Int64]?
    var errMessage: String?
    var browseToURL: String?
    var loginFinished: JSONValue?
    var peersChanged: [JSONValue]?
    var selfChange: JSONValue?

    struct PeerChange: Decodable {
        var nodeID: Int64
        var key: String?
        var online: Bool?
        enum CodingKeys: String, CodingKey { case nodeID = "NodeID", key = "Key", online = "Online" }
    }

    enum CodingKeys: String, CodingKey {
        case state = "State", initialStatus = "InitialStatus", peerChanges = "PeerChangedPatch", errMessage = "ErrMessage",
            browseToURL = "BrowseToURL", peersRemoved = "PeersRemoved", loginFinished = "LoginFinished", peersChanged = "PeersChanged",
            selfChange = "SelfChange"
    }

    static let mask = 49154

    static func mayCarry(_ line: [UInt8]) -> Bool {
        keys.contains { key in line.withUnsafeBufferPointer { contains($0, key) } }
    }

    private static let keys: [[UInt8]] = ["\"State\"", "\"InitialStatus\"", "\"PeerChangedPatch\"", "\"ErrMessage\"", "\"BrowseToURL\"", "\"PeersRemoved\"", "\"LoginFinished\"",
        "\"PeersChanged\"", "\"SelfChange\""].map {
        Array($0.utf8)
    }

    private static func contains(_ hay: UnsafeBufferPointer<UInt8>, _ needle: [UInt8]) -> Bool {
        guard hay.count >= needle.count, let first = needle.first else { return false }
        var i = 0
        let last = hay.count - needle.count
        while i <= last {
            if hay[i] == first {
                var j = 1
                while j < needle.count, hay[i + j] == needle[j] { j += 1 }
                if j == needle.count { return true }
            }
            i += 1
        }
        return false
    }

    var events: [TailnetEvent] {
        var out: [TailnetEvent] = []
        if let state { out.append(.state(BackendState(bus: state))) }
        if state == nil, let browseToURL, !browseToURL.isEmpty { out.append(.state(.needsLogin)) }
        if let initialStatus { out.append(.status(initialStatus)) }
        for change in peerChanges ?? [] { out.append(.peer(nodeID: change.nodeID, key: change.key, online: change.online)) }
        for id in peersRemoved ?? [] { out.append(.peer(nodeID: id, key: nil, online: false)) }
        if let errMessage, !errMessage.isEmpty { out.append(.error(errMessage)) }
        if loginFinished != nil { out.append(.loginFinished) }
        if !(peersChanged ?? []).isEmpty || selfChange != nil { out.append(.peersChanged) }
        return out
    }
}

extension TailnetStatus: CustomStringConvertible, CustomDebugStringConvertible {
    package var description: String {
        let me = selfNode.map { " self=\($0.publicKey) \($0.tailscaleIPs.joined(separator: ","))" } ?? ""
        return "TailnetStatus(\(backendState.rawValue)\(me) peers=\(peers.count)\(authURL == nil ? "" : " authURL=<hidden>"))"
    }

    package var debugDescription: String { description }
}
