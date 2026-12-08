import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// A service's approval (the owner, 2026-12-06: "who creates a pass: you, on Mac or phone"): what
/// the owner allowed on an Allow card, signed by the device they allowed it on (a Mac's identity
/// key, a phone's fingerprint key). The machine the service works on keeps it beside the pass and
/// checks it at every send against its own record of that device; a pass whose approval is
/// missing, unsigned, signed by a key it doesn't know, or made for another machine sends nothing.
package struct ServiceApproval: Codable, Equatable, Sendable {
    /// The service's name.
    package var name: String
    /// The device it works on (a Mac's, a box's): a pass copied to another machine is refused there.
    package var machine: UUID
    /// The one chat it may send to, as resolved when it was allowed (a box chat's id, a Mac chat's
    /// CLI session id), matched exactly; nil: any chat.
    package var to: String?
    /// The program it sends from (`ServiceCaller`), nil: any program.
    package var from: String?
    /// SHA-256 of its pass, hex: the pass itself never leaves the machine.
    package var passHash: String
    /// Unix seconds.
    package var made: Int
    /// The owner device that allowed it.
    package var by: UUID

    package init(name: String, machine: UUID, to: String?, from: String?, passHash: String, made: Int, by: UUID) {
        (self.name, self.machine, self.to, self.from, self.passHash, self.made, self.by) = (name, machine, to, from, passHash, made, by)
    }

    package static let label = "kore.service-approval.v1"

    /// "kore.service-approval.v1", then name, machine, to, from, passHash and by, each after a
    /// 4-byte big-endian length (an absent one as length 0xFFFFFFFF), then `made` as big-endian
    /// int64.
    package var preimage: Data {
        var bytes = Data(Self.label.utf8)
        func field(_ value: String?) {
            guard let value else {
                var none = UInt32.max.bigEndian
                return withUnsafeBytes(of: &none) { bytes.append(contentsOf: $0) }
            }
            let data = Data(value.utf8)
            var n = UInt32(data.count).bigEndian
            withUnsafeBytes(of: &n) { bytes.append(contentsOf: $0) }
            bytes.append(data)
        }
        for value in [name, machine.uuidString.lowercased(), to, from, passHash, by.uuidString.lowercased()] { field(value) }
        var seconds = Int64(made).bigEndian
        withUnsafeBytes(of: &seconds) { bytes.append(contentsOf: $0) }
        return bytes
    }

    /// What the owner device signs (`IdentitySigner.sign` hashes it again, as every identity
    /// signature does).
    package var digest: Data { Data(SHA256.hash(data: preimage)) }

    /// A pass's hash as `passHash` holds it.
    package static func hash(_ pass: String) -> String {
        SHA256.hash(data: Data(pass.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// The key an owner device signs approvals with, each signature needing the owner there: an
    /// owner Mac's approval key (Touch ID or its password), a phone's fingerprint key. Never an
    /// identity key. Nil for any other device, a paused one, or one without that key yet.
    /// A phone's counts as the book says it: where an owner Mac's approval key is held, use
    /// `key(of:vouchedBy:)`, so a phone written into the book counts only once that Mac vouched.
    package static func key(of record: DeviceRecord) -> Data? {
        guard !record.isPaused else { return nil }
        switch record.kind {
        case .mac: return record.owner ? record.approvalKey : nil
        case .phone: return record.issuedBy == nil ? nil : record.raiseKey
        default: return nil
        }
    }

    /// As `key(of:)`, but a phone's fingerprint key only with `approverProof`: the Mac whose
    /// approval key is `macKey` signed that phone's id and that key, at the owner's Touch ID. The
    /// book is a file its user can write; a phone added there signs nothing that counts.
    package static func key(of record: DeviceRecord, vouchedBy macKey: Data?) -> Data? {
        guard record.kind == .phone else { return key(of: record) }
        guard let raise = key(of: record), let macKey, let proof = record.approverProof,
            IdentityProof.verify(proof, over: phoneDigest(phone: record.id, raiseKey: raise), key: macKey)
        else { return nil }
        return raise
    }

    package static let phoneLabel = "kore.service-approver-phone.v1"

    /// What a Mac's approval key signs to let a phone allow its services: the label, the phone's
    /// id and its fingerprint key, length-prefixed, hashed once. A new fingerprint key needs it again.
    package static func phoneDigest(phone: UUID, raiseKey: Data) -> Data {
        var bytes = Data(phoneLabel.utf8)
        bytes.append(withUnsafeBytes(of: phone.uuid) { Data($0) })
        var n = UInt32(raiseKey.count).bigEndian
        withUnsafeBytes(of: &n) { bytes.append(contentsOf: $0) }
        bytes.append(raiseKey)
        return Data(SHA256.hash(data: bytes))
    }

    /// A key's print, to compare by eye: its SHA-256's first 8 bytes, as four groups of hex.
    package static func keyPrint(_ key: Data) -> String {
        let hex = SHA256.hash(data: key).prefix(8).map { String(format: "%02x", $0) }.joined()  // not a short id: a key print
        return stride(from: 0, to: hex.count, by: 4).map { i in
            String(hex[hex.index(hex.startIndex, offsetBy: i)..<hex.index(hex.startIndex, offsetBy: i + 4)])
        }.joined(separator: " ")
    }

    package static let keyLabel = "kore.service-approval-key.v1"

    /// What a Mac's identity key signs to give a box its approval key: the label, the Mac's id
    /// and the key, length-prefixed, hashed once.
    package static func keyDigest(device: UUID, key: Data) -> Data {
        var bytes = Data(keyLabel.utf8)
        bytes.append(withUnsafeBytes(of: device.uuid) { Data($0) })
        var n = UInt32(key.count).bigEndian
        withUnsafeBytes(of: &n) { bytes.append(contentsOf: $0) }
        bytes.append(key)
        return Data(SHA256.hash(data: bytes))
    }

    /// Whether `signature` (DER) is `key`'s over this approval.
    package func verify(_ signature: Data, key: Data) -> Bool { IdentityProof.verify(signature, over: digest, key: key) }
}

/// A service's approval on the link: the machine asks its owner devices, one answers.
package enum ServiceWire {
    package static let ask = "service.ask"
    package static let answer = "service.answer"

    /// Machine → owner device: show the Allow card for this approval (`by` left for the answer).
    package struct Ask: Codable, Equatable, Sendable {
        package var t = ServiceWire.ask
        package var id: String
        package var approval: ServiceApproval
        /// The chat `to` names, by its title then, for the card.
        package var toTitle: String?
        /// The machine's name, for the card.
        package var machineName: String
        /// It replaces a service of that name (a new pass: the old one stops).
        package var replaces: Bool
        /// To an owner Mac: the machine holds no approval key for it yet, so this Allow teaches it
        /// the Mac's (first, or after `forget-approval`). Absent otherwise.
        package var learns: Bool?

        package init(id: String, approval: ServiceApproval, toTitle: String?, machineName: String, replaces: Bool) {
            (self.id, self.approval, self.toTitle, self.machineName, self.replaces) = (id, approval, toTitle, machineName, replaces)
        }
    }

    /// Owner device → machine: allowed (the approval with its `by`, and the signature), or not.
    package struct Answer: Codable, Equatable, Sendable {
        package var t = ServiceWire.answer
        package var id: String
        package var by: UUID?
        /// DER, base64.
        package var signature: String?
        /// A Mac's: its approval key (SPKI DER, base64), and its identity key's signature over
        /// `keyDigest` (base64), for a box that doesn't hold it yet.
        package var approvalKey: String?
        package var keyProof: String?

        package init(id: String, by: UUID?, signature: Data?, approvalKey: Data? = nil, keyProof: Data? = nil) {
            (self.id, self.by, self.signature) = (id, by, signature?.base64EncodedString())
            (self.approvalKey, self.keyProof) = (approvalKey?.base64EncodedString(), keyProof?.base64EncodedString())
        }
    }
}
