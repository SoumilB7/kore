import Foundation
import KoreTrust

/// The session's own messages, JSON on stream 0 (interactive), told apart by `t`
/// (`Tests/Fixtures/link/v2/control.json`). Bytes are base64; device ids are UUID strings.
package enum NetControl: Equatable, Sendable {
    case challenge(Challenge)
    case hello(Hello)
    case welcome(Welcome)
    /// More stream-queue bytes the sender will take.
    case credit(Int)
    /// Client → server, the first message after the welcome when it has any: the cursors it holds
    /// (chat events `{log,s}`, pty byte seq, revs), opaque here, for the service above. Kept out of
    /// the hello so the pre-auth frame stays small.
    case resume([String: JSONValue])
    /// Either side, any time after the welcome: "are you there?" (`n` echoed). Sent only on
    /// demand (an app resume, a command unanswered too long), never on a timer.
    case ping(Int)
    /// The answer to `ping`, with its `n`, on the interactive queue.
    case pong(Int)
    case bye(String)

    package static let version = 2

    /// Server → client, first: the route as the server sees it, its device and nonce; over the
    /// tailnet also its identity key (public), so a Mac claiming a box it has no record of can
    /// pin it once its owner compared the device code (the welcome then proves the key).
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

    /// Client → server: who it is, the service it wants, its signature over B, the stream credit
    /// it gives, and the last session's ticket when it has one.
    package struct Hello: Codable, Equatable, Sendable {
        package var v: Int
        package var service: String
        package var device: UUID
        package var nonce: Data
        package var sig: Data
        package var credit: Int
        package var ticket: Data?
        /// A device the server has no record of says who it is: inside the Mac's Add device
        /// window, a Mac reaching a box it hasn't claimed, or the SSH → KoreNet upgrade.
        package var enroll: Enroll?
        /// The SSH route's upgrade (`kore-host attach --proto 2` fills it in from the grant file,
        /// as `attach` fills in today's proof): the old grant, honoured once.
        package var legacyGrant: LegacyGrant?
        /// 0.3.13, a Mac's `link`: the hash of the box's CLIs it holds (`LinkExtras.clisHash`), so a
        /// box whose CLIs hash the same leaves them out of its snapshot. An older box ignores it.
        package var clisHash: String?
        /// 0.3.13: the "/" lists it holds by hash (`Client.commandLists`); absent from an older one.
        package var commandLists: [String]?
        /// 0.3.14, a link client: what it reads that a link 1.x hello would say (`deflate`: deflated
        /// frames), said here because a server's welcome and snapshot go as soon as the session is up,
        /// before any link message. Not signed: it only asks for a form of what's sent. An older
        /// server ignores it.
        package var linkCaps: [String]?
        /// 0.3.14 (S4, §7b), a link client: the box run (`Welcome.epoch`) and the revision it last
        /// applied, so a box that kept what changed since sends only that. An older server ignores it.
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

    /// What a client resumes from (its setup, not a message): the ticket goes in the hello, the
    /// cursors in the `resume` message after the welcome.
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
        /// SPKI DER: the key the hello's signature is checked against.
        package var identityKey: Data
        package var raiseKey: Data?
        /// A Mac claiming an unclaimed box: its owner Allowed the box's claim card.
        package var claim: Bool?
        /// 0.3.12, with `claim`: the code `kore-host join` printed on the box, as its owner typed
        /// it on the Mac's card. A 0.3.12 box takes a claim only with it (an older one ignores it).
        package var joinCode: String?
        /// 0.3.12: the key is the Mac's Secure Enclave key (`DeviceRecord.enclaveKey`), never
        /// handed over without its owner; false: a file key. Absent from older Macs (a file key).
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

    /// Server → client: its signature over B, the credit it gives, the next resume ticket, whether
    /// the hello's ticket was honoured, and what the client may do.
    package struct Welcome: Codable, Equatable, Sendable {
        package var v: Int
        package var sig: Data
        package var credit: Int
        package var ticket: Data
        package var resumed: Bool
        package var abilities: Ability
        /// The server's device book rev: an owner Mac pushes `devices.set` when it holds a newer
        /// one (a box offline through a change catches up).
        package var devicesRev: Int?
        /// A Mac's welcome to a phone: its own record first, then the boxes it knows (public
        /// data only). The phone pins the Mac from it on first contact.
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

    /// Why a session ended, as `bye` says it.
    package enum Reason {
        package static let unknown = "unknown"
        /// The grant the upgrade named was used already, or doesn't match.
        package static let grant = "grant"
        package static let revoked = "revoked"
        /// The far side ended it, nothing wrong (a phone ends its join link once welcomed).
        package static let quit = "quit"
        /// The device's record is kept but an owner Mac paused it.
        package static let paused = "paused"
        package static let replaced = "replaced"
        package static let proof = "proof"
        /// The owner said no (the Allow card's Deny).
        package static let refused = "refused"
        /// The Mac's KoreNet was switched off: not a refusal, it comes back when switched on (a
        /// phone retries by itself; an older phone reads it as any other end and backs off).
        package static let off = "off"
        /// The Mac is going to sleep: back when it wakes.
        package static let sleep = "sleep"
        /// The Mac moves to another tailnet node (Tailscale started or stopped there): back in
        /// seconds on the new one (a phone tries again from its quick waits).
        package static let restart = "restart"
        package static let service = "service"
        package static let version = "version"
        package static let timeout = "timeout"
        /// An unclaimed box took this Mac as its claimant (`kore-host join`'s window is open):
        /// its owner's Allow, sent as `enroll.claim`, makes this Mac the box's owner.
        package static let claim = "claim"
        /// 0.3.12: a claim whose join code is missing or wrong (`kore-host join` printed it).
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
        // A welcome's directory holds records: their dates as `TrustJSON` writes them.
        e.dateEncodingStrategy = .iso8601
        return try e.encode(self)
    }

    package static func decode(_ data: Data) throws -> NetControl { try TrustJSON.decoder().decode(NetControl.self, from: data) }
}
