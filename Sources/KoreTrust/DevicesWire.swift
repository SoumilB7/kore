import Foundation

/// The device directory's link messages (phase 18 §1 "Allow flow"): JSON told apart by `t`, in
/// `TrustJSON`'s form (ISO 8601 dates, base64 bytes), public data only.
package enum DevicesWire {
    /// Mac → box: the whole directory at `rev`, taken only from an owner Mac.
    package struct Set: Codable, Equatable, Sendable {
        package var t = DevicesWire.set
        package var id: String
        package var rev: Int
        package var records: [DeviceRecord]
        /// Only the records the sending Mac issued (its phones) are set; the rest of the box's
        /// book stays. Sent to boxes that say `devices.merge` in their caps. To a box that says
        /// `devices.vouch` too, `rev` is the Mac's book rev: never lower than the last it took
        /// from that Mac (0: an older Mac, not compared).
        package var merge: Bool?
        /// 0.3.12 (merge, to `devices.vouch` boxes): devices this Mac removed, of any kind or
        /// issuer (a second Mac too), each gone from the box unless allowed again after `at`.
        package var removed: [Removed]?
        /// 0.3.14 (S5): the owner's name for the box this push goes to (`BoxName`); the box keeps
        /// it and tells its links. An older box reads past it; an older Mac sends none.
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

    /// A device an owner Mac removed, and when.
    package struct Removed: Codable, Equatable, Sendable {
        package var id: UUID
        package var at: Date
        /// 0.3.14 (S5): a removal made on a box, the box's revocation epoch it raised (what the
        /// owner's re-allow names). Absent from a Mac's removals and from an older box.
        package var epoch: Int?

        package init(id: UUID, at: Date, epoch: Int? = nil) {
            self.id = id
            self.at = at
            self.epoch = epoch
        }
    }

    /// Box → Mac: a `devices.set`'s answer, with the rev the box holds now.
    package struct Result: Codable, Equatable, Sendable {
        package var t = DevicesWire.result
        package var id: String
        package var ok: Bool
        package var rev: Int
        package var message: String?
        /// 0.3.13 (H1): devices the push still holds that were removed on the box itself, and
        /// when (the box's clock): kept out there until allowed again.
        package var revoked: [Removed]?

        package init(id: String, ok: Bool, rev: Int, message: String? = nil, revoked: [Removed]? = nil) {
            self.id = id
            self.ok = ok
            self.rev = rev
            self.message = message
            self.revoked = revoked
        }
    }

    /// Box → owner Macs: the devices waiting for an Allow, newest last.
    package struct Pending: Codable, Equatable, Sendable {
        package var t = DevicesWire.pending
        package var pending: [PendingDevice]

        package init(pending: [PendingDevice]) { self.pending = pending }
    }

    package static let set = "devices.set"
    /// The cap a box lists when it takes a merging `devices.set`.
    package static let mergeCap = "devices.merge"
    /// 0.3.12: the box takes a merge's `rev` (never lower than the Mac's last) and `removed`,
    /// keeps when each owner Mac last vouched for its book, and refuses phones when none has for
    /// `DeviceBook.vouchFor`.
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

/// A device that reached this one without a record (phase 18 §1): Tailscale's facts about it
/// (never only the name it gives itself) and, when its hello carried `enroll`, its keys. Listed
/// in Devices, never an automatic card.
package struct PendingDevice: Codable, Equatable, Sendable {
    /// Pending devices are told apart by node key.
    package var nodeKey: String
    package var device: UUID?
    /// The name its enroll gave, else the node's Tailscale name.
    package var name: String
    package var kind: NodeKind?
    package var identityKey: Data?
    package var raiseKey: Data?
    package var userId: Int64?
    package var tags: [String]
    package var fqdn: String
    /// The Tailscale login it's signed in as.
    package var login: String
    /// The first Mac of this box's own user while the box has no owner: it becomes the owner once
    /// that Mac's owner Allows it (or `kore-host devices allow` does).
    package var claim: Bool
    package var firstSeen: Date
    package var lastSeen: Date
    /// When it was last noted (journal line, push to the owner Macs): once per cool-down.
    package var notedAt: Date
    /// Its enroll said its key is a Secure Enclave key (`DeviceRecord.enclaveKey`).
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

    /// The 8-hex code of its device id, when it gave one.
    package var code: String? { device.map(DeviceRecord.code) }
}

/// `net.set{on}` (owner Mac → box): KoreNet off for the box (any route), or on again (only over
/// SSH: a box that's off has no tailnet port).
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
        /// Whether KoreNet is on now.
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
