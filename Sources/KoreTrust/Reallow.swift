import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// The owner's re-allow of a device removed on a box (S5, INV-15): an owner Mac's approval key
/// (Touch ID there) signs "kore.device-reallow.v1", the box's id, the device's id (16 bytes each)
/// and the removal's revocation epoch as a big-endian int64; the signature hashes their SHA-256
/// again, as every identity proof does. The box takes it once (`DeviceBook.reallow`).
package enum Reallow {
    package static let label = "kore.device-reallow.v1"
    /// Mac → box: `{"t":"devices.reallow","id","device","epoch","sig"}`; answered with a
    /// `devices.result` of the same id.
    package static let ask = "devices.reallow"
    /// The welcome cap of a box whose device book is its own (S5): pushes are proposals, removals
    /// made there hold by its revocation epoch, and it takes a signed re-allow.
    package static let cap = "box-trust"

    package static func preimage(box: UUID, device: UUID, epoch: Int) -> Data {
        var bytes = Data(label.utf8)
        for id in [box, device] { withUnsafeBytes(of: id.uuid) { bytes.append(contentsOf: $0) } }
        var e = Int64(epoch).bigEndian
        withUnsafeBytes(of: &e) { bytes.append(contentsOf: $0) }
        return bytes
    }

    package static func digest(box: UUID, device: UUID, epoch: Int) -> Data {
        Data(SHA256.hash(data: preimage(box: box, device: device, epoch: epoch)))
    }

    package struct Ask: Codable, Equatable, Sendable {
        package var t = Reallow.ask
        package var id: String
        package var device: UUID
        package var epoch: Int
        /// DER, base64.
        package var sig: String

        package init(id: String, device: UUID, epoch: Int, signature: Data) {
            (self.id, self.device, self.epoch, sig) = (id, device, epoch, signature.base64EncodedString())
        }
    }
}
