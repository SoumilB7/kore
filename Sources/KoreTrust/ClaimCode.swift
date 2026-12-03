import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// `kore-host join`'s claim code (0.3.12, N4-1): six secret digits the box checks, then four the
/// claiming Mac checks against the key it actually reached (a hash of that key and the six).
/// A code typed on a lookalike node's card doesn't fit its key, so it never leaves the Mac; the
/// lookalike's key was fixed before the six were printed, so it can't be made to fit.
package enum ClaimCode {
    /// The secret's digits, and the check's.
    package static let secretDigits = 6
    package static let checkDigits = 4

    /// The four check digits for `key` and `secret`.
    package static func check(key: Data, secret: String) -> String {
        let digest = SHA256.hash(data: Data("kore claim 1\n".utf8) + key + Data(secret.utf8))
        let n = digest.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        return String(format: "%04d", n % 10_000)
    }

    /// The whole code `join` prints: the secret, then its check for this box's key.
    package static func printed(secret: String, key: Data) -> String { secret + check(key: key, secret: secret) }

    /// "482 913 7051": as `join` prints it.
    package static func shown(_ code: String) -> String {
        let digits = Array(code)
        guard digits.count == secretDigits + checkDigits else { return code }
        return String(digits[0..<3]) + " " + String(digits[3..<6]) + " " + String(digits[6...])
    }

    /// The ten digits of what was typed ("482 913 7051", "482-913-7051"), when it's that.
    package static func digits(_ typed: String) -> String? {
        let digits = typed.filter { $0 != " " && $0 != "-" }
        return digits.count == secretDigits + checkDigits && digits.allSatisfy { $0.isASCII && $0.isNumber } ? digits : nil
    }

    /// The secret to send the box, when the typed code fits `key` (the key the Mac reached); nil
    /// when it doesn't (another box's code, a lookalike's card, or a typo).
    package static func secret(_ typed: String, key: Data) -> String? {
        guard let digits = digits(typed) else { return nil }
        let secret = String(digits.prefix(secretDigits))
        let want = Array(check(key: key, secret: secret).utf8), got = Array(digits.suffix(checkDigits).utf8)
        var diff: UInt8 = 0
        for i in want.indices { diff |= want[i] ^ got[i] }
        return diff == 0 ? secret : nil
    }
}
