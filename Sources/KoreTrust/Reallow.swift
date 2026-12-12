import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

package enum Reallow {
    package static let label = "kore.device-reallow.v1"
    package static let ask = "devices.reallow"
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
        package var sig: String

        package init(id: String, device: UUID, epoch: Int, signature: Data) {
            (self.id, self.device, self.epoch, sig) = (id, device, epoch, signature.base64EncodedString())
        }
    }
}
