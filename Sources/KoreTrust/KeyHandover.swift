import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

package struct KeyHandover: Codable, Equatable, Sendable {
    package var device: UUID
    package var oldKey: Data
    package var newKey: Data
    package var at: Date

    package init(device: UUID, oldKey: Data, newKey: Data, at: Date) {
        self.device = device
        self.oldKey = oldKey
        self.newKey = newKey
        self.at = Date(timeIntervalSince1970: at.timeIntervalSince1970.rounded(.down))
    }

    package static let label = "kore.key-handover.v1"
    package static let skew: TimeInterval = 5 * 60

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

    package var digest: Data { Data(SHA256.hash(data: preimage)) }
}

package protocol PeerSigner: IdentitySigner {
    func signer(for peer: UUID) -> any IdentitySigner
}

package enum RekeyWire {
    package struct Ask: Codable, Equatable, Sendable {
        package var t = RekeyWire.ask
        package var id: String
        package var handover: KeyHandover
        var oldSig: Data
        package var newSig: Data

        package init(id: String, handover: KeyHandover, oldSig: Data, newSig: Data) {
            self.id = id
            self.handover = handover
            self.oldSig = oldSig
            self.newSig = newSig
        }

        package init(id: String, device: UUID, old: any IdentitySigner, new: any IdentitySigner, at: Date) throws {
            let handover = KeyHandover(device: device, oldKey: old.publicKey, newKey: new.publicKey, at: at)
            self.init(id: id, handover: handover, oldSig: try old.sign(handover.digest), newSig: try new.sign(handover.digest))
        }
    }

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
    package static let cap = "device.rekey"
    package static let bye = "rekeyed"
    package static let changed = "device.keyChanged"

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

        package func line(zone: TimeZone = .current) -> String { RekeyWire.changedLine(name, at: at, zone: zone) }
    }

    static func changedLine(_ name: String, at: Date, zone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let parts = calendar.dateComponents([.hour, .minute], from: at)
        return "\(name)'s key changed at \(String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)). If this wasn't you, remove it."
    }

    package enum Refusal: Error, Equatable, Sendable, CustomStringConvertible {
        case notThatDevice
        case unknownDevice
        case notTheCurrentKey
        case badSignature
        case clockOff(by: TimeInterval)
        case keyInUse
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
        guard record.enclaveKey != true else { throw .ownerNeeded }
        guard record.identityKey == handover.oldKey else { throw .notTheCurrentKey }
        let off = handover.at.timeIntervalSince(now)
        guard abs(off) <= KeyHandover.skew else { throw .clockOff(by: off) }
        guard !records.contains(where: { $0.id != handover.device && $0.identityKey == handover.newKey }) else { throw .keyInUse }
        return .swap
    }
}
