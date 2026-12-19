import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

package struct ServiceApproval: Codable, Equatable, Sendable {
    package var name: String
    package var machine: UUID
    package var to: String?
    package var from: String?
    package var passHash: String
    package var made: Int
    package var by: UUID

    package init(name: String, machine: UUID, to: String?, from: String?, passHash: String, made: Int, by: UUID) {
        (self.name, self.machine, self.to, self.from, self.passHash, self.made, self.by) = (name, machine, to, from, passHash, made, by)
    }

    package static let label = "kore.service-approval.v1"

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

    package var digest: Data { Data(SHA256.hash(data: preimage)) }

    package static func hash(_ pass: String) -> String {
        SHA256.hash(data: Data(pass.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    package static func key(of record: DeviceRecord) -> Data? {
        guard !record.isPaused else { return nil }
        switch record.kind {
        case .mac: return record.owner ? record.approvalKey : nil
        case .phone: return record.issuedBy == nil ? nil : record.raiseKey
        default: return nil
        }
    }

    package static func key(of record: DeviceRecord, vouchedBy macKey: Data?) -> Data? {
        guard record.kind == .phone else { return key(of: record) }
        guard let raise = key(of: record), let macKey, let proof = record.approverProof,
            IdentityProof.verify(proof, over: phoneDigest(phone: record.id, raiseKey: raise), key: macKey)
        else { return nil }
        return raise
    }

    static let phoneLabel = "kore.service-approver-phone.v1"

    package static func phoneDigest(phone: UUID, raiseKey: Data) -> Data {
        var bytes = Data(phoneLabel.utf8)
        bytes.append(withUnsafeBytes(of: phone.uuid) { Data($0) })
        var n = UInt32(raiseKey.count).bigEndian
        withUnsafeBytes(of: &n) { bytes.append(contentsOf: $0) }
        bytes.append(raiseKey)
        return Data(SHA256.hash(data: bytes))
    }

    package static func keyPrint(_ key: Data) -> String {
        let hex = SHA256.hash(data: key).prefix(8).map { String(format: "%02x", $0) }.joined()  // not a short id: a key print
        return stride(from: 0, to: hex.count, by: 4).map { i in
            String(hex[hex.index(hex.startIndex, offsetBy: i)..<hex.index(hex.startIndex, offsetBy: i + 4)])
        }.joined(separator: " ")
    }

    static let keyLabel = "kore.service-approval-key.v1"

    package static func keyDigest(device: UUID, key: Data) -> Data {
        var bytes = Data(keyLabel.utf8)
        bytes.append(withUnsafeBytes(of: device.uuid) { Data($0) })
        var n = UInt32(key.count).bigEndian
        withUnsafeBytes(of: &n) { bytes.append(contentsOf: $0) }
        bytes.append(key)
        return Data(SHA256.hash(data: bytes))
    }

    package func verify(_ signature: Data, key: Data) -> Bool { IdentityProof.verify(signature, over: digest, key: key) }
}

package enum ServiceWire {
    package static let ask = "service.ask"
    package static let answer = "service.answer"

    package struct Ask: Codable, Equatable, Sendable {
        package var t = ServiceWire.ask
        package var id: String
        package var approval: ServiceApproval
        package var toTitle: String?
        package var machineName: String
        package var replaces: Bool
        package var learns: Bool?

        package init(id: String, approval: ServiceApproval, toTitle: String?, machineName: String, replaces: Bool) {
            (self.id, self.approval, self.toTitle, self.machineName, self.replaces) = (id, approval, toTitle, machineName, replaces)
        }
    }

    package struct Answer: Codable, Equatable, Sendable {
        package var t = ServiceWire.answer
        package var id: String
        package var by: UUID?
        package var signature: String?
        package var approvalKey: String?
        package var keyProof: String?
        var ok: Bool?
        var line: String?

        package init(id: String, by: UUID?, signature: Data?, approvalKey: Data? = nil, keyProof: Data? = nil, ok: Bool? = nil, line: String? = nil) {
            (self.id, self.by, self.signature, self.ok, self.line) = (id, by, signature?.base64EncodedString(), ok, line)
            (self.approvalKey, self.keyProof) = (approvalKey?.base64EncodedString(), keyProof?.base64EncodedString())
        }
    }
}
