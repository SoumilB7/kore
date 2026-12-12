import Foundation
import Tailnet

package struct SignatureRow: Identifiable, Equatable, Sendable {
    package var nodeKey: String
    package var name: String
    package var canSign: Bool

    package init(nodeKey: String, name: String, canSign: Bool) {
        self.nodeKey = nodeKey
        self.name = name
        self.canSign = canSign
    }

    package var id: String { nodeKey }
    package var phone: Bool { name.hasPrefix("kore-") }

    package static let detail = "needs a signature"
    package static let sign = "Sign"
    package static let help = "Sign it from a device that holds your lock key"

    package static func rows(_ lock: TailnetLock?) -> [SignatureRow] {
        guard let lock, lock.enabled else { return [] }
        var seen = Set<String>()
        return lock.filtered.filter { !$0.nodeKey.isEmpty && seen.insert($0.nodeKey).inserted }.prefix(DevicesPicture.pendingCap).map {
            SignatureRow(nodeKey: $0.nodeKey, name: String($0.name.split(separator: ".").first ?? Substring($0.name)), canSign: lock.canSign)
        }
    }
}

extension KoreNetSwitch {
    package var lock: (read: @Sendable () -> TailnetLock?, sign: @Sendable (String) throws -> Void)? {
        guard state.reaches, let tailnet else { return nil }
        return ({ try? tailnet.lockStatus() }, { try tailnet.lockSign($0) })
    }
}
