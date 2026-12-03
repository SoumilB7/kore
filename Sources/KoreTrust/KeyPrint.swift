import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// An identity key as people compare it by eye: the first hex digits of its SHA-256 (the key's
/// SPKI DER), never the key itself. A device can choose its id; it can't choose its key's hash.
package enum KeyPrint {
    /// "a1b2 c3d4 e5f6": 12 hex digits in groups of four, for cards and `kore-host status`.
    package static func groups(_ key: Data) -> String {
        let hex = String(hex(key).prefix(12))
        return stride(from: 0, to: hex.count, by: 4).map { i in
            let start = hex.index(hex.startIndex, offsetBy: i)
            return String(hex[start..<hex.index(start, offsetBy: 4)])
        }.joined(separator: " ")
    }

    /// "a1b2c3d4": 8 hex digits, for journal lines.
    package static func short(_ key: Data) -> String { String(hex(key).prefix(8)) }  // not a short id: a key print

    private static func hex(_ key: Data) -> String { SHA256.hash(data: key).map { String(format: "%02x", $0) }.joined() }
}
