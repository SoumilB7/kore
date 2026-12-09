import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

struct Prefixed: Sendable {
    package private(set) var bytes = Data()

    package init() {}

    package mutating func add(_ field: Data) {
        var n = UInt32(field.count).bigEndian
        withUnsafeBytes(of: &n) { bytes.append(contentsOf: $0) }
        bytes.append(field)
    }

    package mutating func add(_ text: String) { add(Data(text.utf8)) }

    package mutating func add(_ id: UUID) { add(withUnsafeBytes(of: id.uuid) { Data($0) }) }

    package var sha256: Data { Data(SHA256.hash(data: bytes)) }
}

package struct Binding: Hashable, Sendable {
    package static let label = "kore-bind/2"
    package static let nonceSize = 32

    package var route: String
    package var nonceS: Data
    package var nonceC: Data
    package var deviceC: UUID
    package var deviceS: UUID
    package var nodeKeyC: String
    package var nodeKeyS: String

    package init(route: String, nonceS: Data, nonceC: Data, deviceC: UUID, deviceS: UUID, nodeKeyC: String, nodeKeyS: String) throws {
        guard Route(rawValue: route) != nil else { throw TrustError.badField("route") }
        guard nonceS.count == Self.nonceSize else { throw TrustError.badField("nonceS") }
        guard nonceC.count == Self.nonceSize else { throw TrustError.badField("nonceC") }
        guard deviceC != deviceS else { throw TrustError.badField("devices") }
        guard !nodeKeyC.isEmpty, !nodeKeyS.isEmpty else { throw TrustError.badField("nodeKey") }
        self.route = route
        self.nonceS = nonceS
        self.nonceC = nonceC
        self.deviceC = deviceC
        self.deviceS = deviceS
        self.nodeKeyC = nodeKeyC
        self.nodeKeyS = nodeKeyS
    }

    package var preimage: Data {
        var p = Prefixed()
        p.add(Self.label)
        p.add(route)
        p.add(nonceS)
        p.add(nonceC)
        p.add(deviceC)
        p.add(deviceS)
        p.add(nodeKeyC)
        p.add(nodeKeyS)
        return p.bytes
    }

    package var digest: Data { Data(SHA256.hash(data: preimage)) }

    package enum Route: String, Sendable, CaseIterable {
        case tailnet, ssh
        package static let sshNodeKey = "ssh"
    }
}

package func secureRandom(_ count: Int) -> Data {
    var g = SystemRandomNumberGenerator()
    return Data((0..<count).map { _ in UInt8.random(in: 0...255, using: &g) })
}
