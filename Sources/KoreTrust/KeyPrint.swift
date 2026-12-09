import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

package enum KeyPrint {
    package static func groups(_ key: Data) -> String {
        let hex = String(hex(key).prefix(12))
        return stride(from: 0, to: hex.count, by: 4).map { i in
            let start = hex.index(hex.startIndex, offsetBy: i)
            return String(hex[start..<hex.index(start, offsetBy: 4)])
        }.joined(separator: " ")
    }

    package static func short(_ key: Data) -> String { String(hex(key).prefix(8)) }  // not a short id: a key print

    private static func hex(_ key: Data) -> String { SHA256.hash(data: key).map { String(format: "%02x", $0) }.joined() }
}
