import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// A device moving to a new identity key without re-pairing (RC1): its old key and its new one
/// both sign the same statement, sent over a session the device proved with the old key. A peer
/// whose record still holds the old key swaps in the new one.
package struct KeyHandover: Codable, Equatable, Sendable {
    package var device: UUID
    /// SubjectPublicKeyInfo DER.
    package var oldKey: Data
    package var newKey: Data
    /// Whole seconds: the signed bytes carry unix seconds.
    package var at: Date

    package init(device: UUID, oldKey: Data, newKey: Data, at: Date) {
        self.device = device
        self.oldKey = oldKey
        self.newKey = newKey
        self.at = Date(timeIntervalSince1970: at.timeIntervalSince1970.rounded(.down))
    }

    package static let label = "kore.key-handover.v1"
    /// How far `at` may sit from the taker's clock.
    package static let skew: TimeInterval = 5 * 60

    /// "kore.key-handover.v1", the device id's 16 bytes, oldKey and newKey each after a 4-byte
    /// big-endian length, `at` as big-endian int64 unix seconds.
    package var preimage: Data {
        var bytes = Data(Self.label.utf8)
        bytes.append(withUnsafeBytes(of: device.uuid) { Data($0) })
        for key in [oldKey, newKey] {
            var n = UInt32(key.count).bigEndian
            withUnsafeBytes(of: &n) { bytes.append(contentsOf: $0) }
            bytes.append(key)
        }
        var seconds = Int64(at.timeIntervalSince1970.rounded(.down)).bigEndian
        withUnsafeBytes(of: &seconds) { bytes.append(contentsOf: $0) }
        return bytes
    }

    /// What both keys sign. `IdentitySigner.sign` hashes its message with SHA-256 again, as every
    /// identity signature does; `verify` checks the same way.
    package var digest: Data { Data(SHA256.hash(data: preimage)) }
}

/// A key that answers per peer: a device mid-handover proves itself to each peer with the key
/// that peer holds for it (the old one until it took the new). `publicKey` and `sign` are the
/// key it gives a device that doesn't know it yet.
package protocol PeerSigner: IdentitySigner {
    func signer(for peer: UUID) -> any IdentitySigner
}

/// The handover's link messages: JSON told apart by `t`, in `DevicesWire`'s form.
package enum RekeyWire {
    /// Device → peer (Mac → box, Mac → phone): take my new key.
    package struct Ask: Codable, Equatable, Sendable {
        package var t = RekeyWire.ask
        package var id: String
        package var handover: KeyHandover
        package var oldSig: Data
        package var newSig: Data

        package init(id: String, handover: KeyHandover, oldSig: Data, newSig: Data) {
            self.id = id
            self.handover = handover
            self.oldSig = oldSig
            self.newSig = newSig
        }

        /// `handover` signed by both keys.
        package init(id: String, device: UUID, old: any IdentitySigner, new: any IdentitySigner, at: Date) throws {
            let handover = KeyHandover(device: device, oldKey: old.publicKey, newKey: new.publicKey, at: at)
            self.init(id: id, handover: handover, oldSig: try old.sign(handover.digest), newSig: try new.sign(handover.digest))
        }
    }

    /// Peer → device: taken or not, with the book's rev now. After an ok the peer ends the
    /// session (`bye rekeyed`) and the device dials again with its new key.
    package struct Result: Codable, Equatable, Sendable {
        package var t = RekeyWire.result
        package var id: String
        package var ok: Bool
        package var rev: Int
        package var message: String?

        package init(id: String, ok: Bool, rev: Int, message: String? = nil) {
            self.id = id
            self.ok = ok
            self.rev = rev
            self.message = message
        }
    }

    package static let ask = "device.rekey"
    package static let result = "device.rekey.result"
    /// The cap a peer lists when it takes `device.rekey`; one without it keeps the old key.
    package static let cap = "device.rekey"
    /// The `bye` reason after a handover is taken.
    package static let bye = "rekeyed"
    package static let changed = "device.keyChanged"

    /// A device's key changed at a box (a handover, or its owner's console): pushed to every owner
    /// device linked there, so a change nobody made is seen, never only journaled (R1-N1, R1-N2).
    package struct Changed: Codable, Equatable, Sendable {
        package var t = RekeyWire.changed
        package var device: UUID
        package var name: String
        package var at: Date

        package init(device: UUID, name: String, at: Date) {
            self.device = device
            self.name = name
            self.at = at
        }

        /// "MacBook's key changed at 14:05. If this wasn't you, remove it." (local time)
        package func line(zone: TimeZone = .current) -> String { RekeyWire.changedLine(name, at: at, zone: zone) }
    }

    /// The one plain line every owner device shows for a key change.
    package static func changedLine(_ name: String, at: Date, zone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let parts = calendar.dateComponents([.hour, .minute], from: at)
        return "\(name)'s key changed at \(String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)). If this wasn't you, remove it."
    }

    /// Why a handover isn't taken, each one line the sender can show as it stands.
    package enum Refusal: Error, Equatable, Sendable, CustomStringConvertible {
        /// The session wasn't proven by the device the handover names (or came over an SSH grant).
        case notThatDevice
        case unknownDevice
        /// The record holds another key than `oldKey`.
        case notTheCurrentKey
        case badSignature
        /// `at` is `by` seconds from the taker's clock (positive: ahead).
        case clockOff(by: TimeInterval)
        /// Another record already holds `newKey`.
        case keyInUse
        /// The record's key moved once already, or is an enclave key from the start (R1-N1):
        /// only the RC1 move from a pre-0.3.12 file key is taken this way, once. Any other change
        /// needs the owner (the box's console, or claiming it again).
        case ownerNeeded

        package var description: String {
            switch self {
            case .notThatDevice: "A key handover only from the device itself."
            case .unknownDevice: "This device isn't in the book."
            case .notTheCurrentKey: "The handover's old key isn't the one on record."
            case .badSignature: "The handover's signatures don't check."
            case .clockOff(let by):
                "This Mac's clock is off by \(Int((abs(by) / 60).rounded(.up))) min \(by > 0 ? "ahead" : "behind"); set it right and try again."
            case .keyInUse: "Another device already has that key."
            case .ownerNeeded: "This Mac's key already moved once: another change needs the owner."
            }
        }
    }

    /// What a peer does with `ask`, from its book alone: `.swap` to take it, `.already` when the
    /// record holds `newKey` now (an ok again, nothing to change). `proven` is the device the
    /// session proved over KoreNet; nil for an SSH grant.
    package enum Verdict: Equatable, Sendable {
        case swap
        case already
    }

    package static func check(_ ask: Ask, proven: UUID?, records: [DeviceRecord], now: Date) throws(Refusal) -> Verdict {
        let handover = ask.handover
        guard let proven, proven == handover.device else { throw .notThatDevice }
        guard let record = records.first(where: { $0.id == handover.device }) else { throw .unknownDevice }
        guard IdentityProof.verify(ask.oldSig, over: handover.digest, key: handover.oldKey),
              IdentityProof.verify(ask.newSig, over: handover.digest, key: handover.newKey),
              handover.oldKey != handover.newKey else { throw .badSignature }
        if record.identityKey == handover.newKey { return .already }
        // Once only, from a file key (R1-N1): an enclave key never moves this way, so a process
        // that can have the enclave sign can't move the Mac's identity to a key of its own.
        guard record.enclaveKey != true else { throw .ownerNeeded }
        guard record.identityKey == handover.oldKey else { throw .notTheCurrentKey }
        let off = handover.at.timeIntervalSince(now)
        guard abs(off) <= KeyHandover.skew else { throw .clockOff(by: off) }
        guard !records.contains(where: { $0.id != handover.device && $0.identityKey == handover.newKey }) else { throw .keyInUse }
        return .swap
    }
}
