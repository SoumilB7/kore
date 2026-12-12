import Foundation

package struct DeviceRecord: Codable, Hashable, Sendable, Identifiable {
    package var id: UUID
    package var name: String
    package var kind: NodeKind
    package var abilities: Ability
    package var owner: Bool
    package var identityKey: Data
    package var nodeKeys: [String]
    package var userId: Int64?
    package var tags: [String]
    package var fqdn: String
    package var raiseKey: Data?
    package var issuedBy: UUID?
    package var added: Date
    package var lastSeen: Date?
    package var paused: Bool?
    package var model: String?
    package var enclaveKey: Bool?
    package var approvalKey: Data?
    package var approverProof: Data?

    package static let maxNodeKeys = 3

    package var isPaused: Bool { paused == true }

    package init(
        id: UUID, name: String, kind: NodeKind, abilities: Ability, owner: Bool = false, identityKey: Data,
        nodeKeys: [String], userId: Int64?, tags: [String] = [], fqdn: String, raiseKey: Data? = nil,
        issuedBy: UUID? = nil, added: Date, lastSeen: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.abilities = abilities
        self.owner = owner
        self.identityKey = identityKey
        self.nodeKeys = nodeKeys
        self.userId = userId
        self.tags = tags
        self.fqdn = fqdn
        self.raiseKey = raiseKey
        self.issuedBy = issuedBy
        self.added = added
        self.lastSeen = lastSeen
    }

    package var tagged: Bool { !tags.isEmpty }

    package static func cap(_ kind: NodeKind) -> Ability {
        switch kind {
        case .mac: [.read, .ask, .run]
        case .phone: [.read, .ask]
        case .box: [.read]
        }
    }

    package var allowed: Ability { abilities.effective.intersection(Self.cap(kind)) }

    package var sshOnly: Bool { userId == nil && tags.isEmpty && nodeKeys == [Binding.Route.sshNodeKey] }

    package static func code(_ id: UUID) -> String {
        let hex = String(id.uuidString.lowercased().prefix(8))  // not a short id
        return hex.prefix(4) + " " + hex.suffix(4)
    }

    package static func codeDigits(_ typed: String) -> String? {
        let digits = typed.lowercased().filter { $0 != " " && $0 != "-" }
        guard digits.count == 8, digits.allSatisfy(\.isHexDigit) else { return nil }
        return digits
    }

    package static func codePrefix(_ typed: String) -> String? {
        let digits = typed.lowercased().filter { $0 != " " && $0 != "-" }
        guard (4...8).contains(digits.count), digits.allSatisfy(\.isHexDigit) else { return nil }
        return digits
    }

    package func validate() throws {
        guard nodeKeys.count <= Self.maxNodeKeys, Set(nodeKeys).count == nodeKeys.count else { throw TrustError.invalidRecord("nodeKeys") }
        guard !owner || kind == .mac else { throw TrustError.invalidRecord("owner") }
        guard (userId == nil) != tags.isEmpty || sshOnly else { throw TrustError.invalidRecord("userId|tags") }
        guard !tagged || Ability([.read, .ask]).isSuperset(of: abilities) else { throw TrustError.invalidRecord("tagged abilities") }
        guard !identityKey.isEmpty else { throw TrustError.invalidRecord("identityKey") }
    }

    package init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        kind = try c.decode(NodeKind.self, forKey: .kind)
        abilities = try c.decode(Ability.self, forKey: .abilities)
        owner = try c.decodeIfPresent(Bool.self, forKey: .owner) ?? false
        identityKey = try c.decode(Data.self, forKey: .identityKey)
        nodeKeys = try c.decode([String].self, forKey: .nodeKeys)
        userId = try c.decodeIfPresent(Int64.self, forKey: .userId)
        tags = try c.decodeIfPresent([String].self, forKey: .tags) ?? []
        fqdn = try c.decode(String.self, forKey: .fqdn)
        raiseKey = try c.decodeIfPresent(Data.self, forKey: .raiseKey)
        issuedBy = try c.decodeIfPresent(UUID.self, forKey: .issuedBy)
        added = try c.decode(Date.self, forKey: .added)
        lastSeen = try c.decodeIfPresent(Date.self, forKey: .lastSeen)
        paused = try c.decodeIfPresent(Bool.self, forKey: .paused)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        enclaveKey = try c.decodeIfPresent(Bool.self, forKey: .enclaveKey)
        approvalKey = try c.decodeIfPresent(Data.self, forKey: .approvalKey)
        approverProof = try c.decodeIfPresent(Data.self, forKey: .approverProof)
        try validate()
    }
}

package enum TrustError: Error, Equatable, CustomStringConvertible {
    case invalidRecord(String)
    case io(String)
    case badField(String)
    case unknownDevice
    case staleRev
    case refused(String)

    package var description: String {
        switch self {
        case .invalidRecord(let what): "device record: bad \(what)"
        case .io(let what): "device book: \(what)"
        case .badField(let what): "binding: bad \(what)"
        case .unknownDevice: "unknown device"
        case .staleRev: "devices rev is not newer"
        case .refused(let why): "refused: \(why)"
        }
    }
}

package enum TrustJSON {
    package static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        e.dateEncodingStrategy = .iso8601
        return e
    }

    package static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }
}
