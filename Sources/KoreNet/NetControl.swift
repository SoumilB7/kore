import Foundation
import KoreTrust

package enum NetControl: Equatable, Sendable {
    case challenge(Challenge)
    case hello(Hello)
    case welcome(Welcome)
    case credit(Int)
    case resume([String: JSONValue])
    case ping(Int)
    case pong(Int)
    case bye(String)

    package static let version = 2

    package struct Challenge: Codable, Equatable, Sendable {
        package var v: Int
        package var route: String
        package var device: UUID
        package var nonce: Data
        package var identityKey: Data?

        package init(route: String, device: UUID, nonce: Data, identityKey: Data? = nil) {
            v = NetControl.version
            self.route = route
            self.device = device
            self.nonce = nonce
            self.identityKey = identityKey
        }
    }

    package struct Hello: Codable, Equatable, Sendable {
        package var v: Int
        package var service: String
        package var device: UUID
        package var nonce: Data
        package var sig: Data
        package var credit: Int
        package var ticket: Data?
        package var enroll: Enroll?
        package var legacyGrant: LegacyGrant?
        package var clisHash: String?
        package var commandLists: [String]?
        package var linkCaps: [String]?
        package var linkEpoch: String?
        package var linkRev: Int?

        package init(
            service: String, device: UUID, nonce: Data, sig: Data, credit: Int, ticket: Data? = nil, enroll: Enroll? = nil,
            legacyGrant: LegacyGrant? = nil, clisHash: String? = nil, commandLists: [String]? = nil, linkCaps: [String]? = nil,
            linkEpoch: String? = nil, linkRev: Int? = nil
        ) {
            v = NetControl.version
            self.service = service
            self.device = device
            self.nonce = nonce
            self.sig = sig
            self.credit = credit
            self.ticket = ticket
            self.enroll = enroll
            self.legacyGrant = legacyGrant
            self.clisHash = clisHash
            self.commandLists = commandLists
            self.linkCaps = linkCaps
            self.linkEpoch = linkEpoch
            self.linkRev = linkRev
        }
    }

    package struct LegacyGrant: Codable, Equatable, Sendable {
        package var name: String
        package var secret: String

        package init(name: String, secret: String) {
            self.name = name
            self.secret = secret
        }
    }

    package struct Resume: Codable, Equatable, Sendable {
        package var ticket: Data
        package var cursors: [String: JSONValue]

        package init(ticket: Data, cursors: [String: JSONValue]) {
            self.ticket = ticket
            self.cursors = cursors
        }
    }

    package struct Enroll: Codable, Equatable, Sendable {
        package var name: String
        package var model: String?
        package var kind: NodeKind?
        package var identityKey: Data
        package var raiseKey: Data?
        package var claim: Bool?
        package var joinCode: String?
        package var enclaveKey: Bool?

        package init(
            name: String, model: String? = nil, kind: NodeKind? = nil, identityKey: Data, raiseKey: Data? = nil, claim: Bool? = nil, joinCode: String? = nil,
            enclaveKey: Bool? = nil
        ) {
            self.enclaveKey = enclaveKey
            self.name = name
            self.model = model
            self.kind = kind
            self.identityKey = identityKey
            self.raiseKey = raiseKey
            self.claim = claim
            self.joinCode = joinCode
        }
    }

    package struct Welcome: Codable, Equatable, Sendable {
        package var v: Int
        package var sig: Data
        package var credit: Int
        package var ticket: Data
        package var resumed: Bool
        package var abilities: Ability
        package var devicesRev: Int?
        package var directory: [DeviceRecord]?

        package init(sig: Data, credit: Int, ticket: Data, resumed: Bool, abilities: Ability, devicesRev: Int? = nil, directory: [DeviceRecord]? = nil) {
            v = NetControl.version
            self.sig = sig
            self.credit = credit
            self.ticket = ticket
            self.resumed = resumed
            self.abilities = abilities
            self.devicesRev = devicesRev
            self.directory = directory
        }
    }

    package enum Reason {
        package static let unknown = "unknown"
        package static let grant = "grant"
        package static let revoked = "revoked"
        package static let quit = "quit"
        package static let paused = "paused"
        package static let replaced = "replaced"
        package static let proof = "proof"
        package static let refused = "refused"
        package static let off = "off"
        package static let sleep = "sleep"
        package static let restart = "restart"
        package static let service = "service"
        package static let version = "version"
        package static let timeout = "timeout"
        package static let claim = "claim"
        package static let code = "code"
        package static let limit = "limit"
        package static let protocolError = "protocol"
    }
}

extension NetControl: Codable {
    private enum Key: String, CodingKey { case t, n, reason, cursors }

    package init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        let t = try c.decode(String.self, forKey: .t)
        switch t {
        case "challenge": self = .challenge(try Challenge(from: decoder))
        case "hello": self = .hello(try Hello(from: decoder))
        case "welcome": self = .welcome(try Welcome(from: decoder))
        case "credit":
            let n = try c.decode(Int.self, forKey: .n)
            guard n > 0 else { throw DecodingError.dataCorruptedError(forKey: .n, in: c, debugDescription: "credit \(n)") }
            self = .credit(n)
        case "bye": self = .bye(try c.decode(String.self, forKey: .reason))
        case "resume": self = .resume(try c.decode([String: JSONValue].self, forKey: .cursors))
        case "ping": self = .ping(try c.decode(Int.self, forKey: .n))
        case "pong": self = .pong(try c.decode(Int.self, forKey: .n))
        default: throw DecodingError.dataCorruptedError(forKey: .t, in: c, debugDescription: "unknown control \(t)")
        }
    }

    package func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: Key.self)
        switch self {
        case .challenge(let m):
            try c.encode("challenge", forKey: .t)
            try m.encode(to: encoder)
        case .hello(let m):
            try c.encode("hello", forKey: .t)
            try m.encode(to: encoder)
        case .welcome(let m):
            try c.encode("welcome", forKey: .t)
            try m.encode(to: encoder)
        case .credit(let n):
            try c.encode("credit", forKey: .t)
            try c.encode(n, forKey: .n)
        case .bye(let reason):
            try c.encode("bye", forKey: .t)
            try c.encode(reason, forKey: .reason)
        case .resume(let cursors):
            try c.encode("resume", forKey: .t)
            try c.encode(cursors, forKey: .cursors)
        case .ping(let n):
            try c.encode("ping", forKey: .t)
            try c.encode(n, forKey: .n)
        case .pong(let n):
            try c.encode("pong", forKey: .t)
            try c.encode(n, forKey: .n)
        }
    }

    package func encoded() throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        e.dateEncodingStrategy = .iso8601
        return try e.encode(self)
    }

    package static func decode(_ data: Data) throws -> NetControl { try TrustJSON.decoder().decode(NetControl.self, from: data) }
}
