import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

// Signatures are DER-encoded ECDSA P-256 over SHA-256, as Android's SHA256withECDSA expects.
package protocol IdentitySigner: Sendable {
    var publicKey: Data { get }
    func sign(_ message: Data) throws -> Data
}

// swift-crypto's P-256 key type isn't Sendable on Linux; keep the raw 32-byte scalar instead.
package struct SoftwareIdentity: IdentitySigner {
    package let raw: Data
    package let publicKey: Data

    package init() {
        let key = P256.Signing.PrivateKey()
        raw = key.rawRepresentation
        publicKey = key.publicKey.derRepresentation
    }

    package init(raw: Data) throws {
        let key = try P256.Signing.PrivateKey(rawRepresentation: raw)
        self.raw = key.rawRepresentation
        publicKey = key.publicKey.derRepresentation
    }

    package func sign(_ message: Data) throws -> Data {
        try P256.Signing.PrivateKey(rawRepresentation: raw).signature(for: message).derRepresentation
    }
}

package enum IdentityKeyFile {
    package static func loadOrCreate(at url: URL) throws -> SoftwareIdentity {
        if let raw = try PrivateFile.read(url) { return try SoftwareIdentity(raw: raw) }
        let made = SoftwareIdentity()
        try PrivateFile.write(made.raw, to: url)
        return made
    }
}

package struct VerifiedPeer: Hashable, Sendable {
    package let device: UUID
    package let identityKey: Data
    package let binding: Binding
    package let nodeKey: String

    fileprivate init(device: UUID, identityKey: Data, binding: Binding, nodeKey: String) {
        self.device = device
        self.identityKey = identityKey
        self.binding = binding
        self.nodeKey = nodeKey
    }
}

package enum IdentityProof {
    package enum Side: Sendable { case client, server }

    package static func sign(_ binding: Binding, with signer: some IdentitySigner) throws -> Data {
        try signer.sign(binding.digest)
    }

    package static func verify(_ signature: Data, binding: Binding, side: Side, record: DeviceRecord) -> VerifiedPeer? {
        let (device, nodeKey) = side == .client ? (binding.deviceC, binding.nodeKeyC) : (binding.deviceS, binding.nodeKeyS)
        guard record.id == device, verify(signature, over: binding.digest, key: record.identityKey) else { return nil }
        return VerifiedPeer(device: device, identityKey: record.identityKey, binding: binding, nodeKey: nodeKey)
    }

    package static func verify(_ signature: Data, over message: Data, key: Data) -> Bool {
        guard let publicKey = try? P256.Signing.PublicKey(derRepresentation: key),
              let sig = try? P256.Signing.ECDSASignature(derRepresentation: signature) else { return false }
        return publicKey.isValidSignature(sig, for: message)
    }
}
