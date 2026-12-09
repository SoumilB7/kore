import Foundation

package enum DevicesWire {
    package struct Set: Codable, Equatable, Sendable {
        package var t = DevicesWire.set
        package var id: String
        package var rev: Int
        package var records: [DeviceRecord]
        package var merge: Bool?
        package var removed: [Removed]?
        package var name: String?

        package init(id: String, rev: Int, records: [DeviceRecord], merge: Bool? = nil, removed: [Removed]? = nil, name: String? = nil) {
            self.id = id
            self.rev = rev
            self.records = records
            self.merge = merge
            self.removed = removed
            self.name = name
        }
    }

    package struct Removed: Codable, Equatable, Sendable {
        package var id: UUID
        package var at: Date
        package var epoch: Int?

        package init(id: UUID, at: Date, epoch: Int? = nil) {
            self.id = id
            self.at = at
            self.epoch = epoch
        }
    }

    package struct Result: Codable, Equatable, Sendable {
        package var t = DevicesWire.result
        package var id: String
        package var ok: Bool
        package var rev: Int
        package var message: String?
        package var revoked: [Removed]?

        package init(id: String, ok: Bool, rev: Int, message: String? = nil, revoked: [Removed]? = nil) {
            self.id = id
            self.ok = ok
            self.rev = rev
            self.message = message
            self.revoked = revoked
        }
    }

    package struct Pending: Codable, Equatable, Sendable {
        package var t = DevicesWire.pending
        package var pending: [PendingDevice]

        package init(pending: [PendingDevice]) { self.pending = pending }
    }

    package static let set = "devices.set"
    package static let mergeCap = "devices.merge"
    package static let vouchCap = "devices.vouch"
    package static let result = "devices.result"
    package static let pending = "devices.pending"

    package static func encode(_ value: some Encodable) -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        e.dateEncodingStrategy = .iso8601
        return (try? e.encode(value)) ?? Data()
    }

    package static func decode<T: Decodable>(_ type: T.Type, _ data: Data) -> T? { try? TrustJSON.decoder().decode(type, from: data) }
}

package struct PendingDevice: Codable, Equatable, Sendable {
    package var nodeKey: String
    package var device: UUID?
    package var name: String
    package var kind: NodeKind?
    package var identityKey: Data?
    package var raiseKey: Data?
    package var userId: Int64?
    package var tags: [String]
    package var fqdn: String
    package var login: String
    package var claim: Bool
    package var firstSeen: Date
    package var lastSeen: Date
    package var notedAt: Date
    package var enclaveKey: Bool?

    package init(
        nodeKey: String, device: UUID?, name: String, kind: NodeKind?, identityKey: Data?, raiseKey: Data? = nil, userId: Int64?, tags: [String],
        fqdn: String, login: String, claim: Bool = false, enclaveKey: Bool? = nil, at: Date
    ) {
        self.enclaveKey = enclaveKey
        self.nodeKey = nodeKey
        self.device = device
        self.name = name
        self.kind = kind
        self.identityKey = identityKey
        self.raiseKey = raiseKey
        self.userId = userId
        self.tags = tags
        self.fqdn = fqdn
        self.login = login
        self.claim = claim
        firstSeen = at
        lastSeen = at
        notedAt = at
    }

    package var code: String? { device.map(DeviceRecord.code) }
}

package enum NetSwitchWire {
    package static let set = "net.set"
    package static let result = "net.result"

    package struct Set: Codable, Equatable, Sendable {
        package var t = NetSwitchWire.set
        package var id: String
        package var on: Bool

        package init(id: String, on: Bool) {
            self.id = id
            self.on = on
        }
    }

    package struct Result: Codable, Equatable, Sendable {
        package var t = NetSwitchWire.result
        package var id: String
        package var ok: Bool
        package var on: Bool
        package var message: String?

        package init(id: String, ok: Bool, on: Bool, message: String? = nil) {
            self.id = id
            self.ok = ok
            self.on = on
            self.message = message
        }
    }
}
