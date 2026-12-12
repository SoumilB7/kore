import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

package enum ClaimCode {
    static let secretDigits = 6
    static let checkDigits = 4

    package static func check(key: Data, secret: String) -> String {
        let digest = SHA256.hash(data: Data("kore claim 1\n".utf8) + key + Data(secret.utf8))
        let n = digest.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        return String(format: "%04d", n % 10_000)
    }

    package static func printed(secret: String, key: Data) -> String { secret + check(key: key, secret: secret) }

    package static func shown(_ code: String) -> String {
        let digits = Array(code)
        guard digits.count == secretDigits + checkDigits else { return code }
        return String(digits[0..<3]) + " " + String(digits[3..<6]) + " " + String(digits[6...])
    }

    package static func digits(_ typed: String) -> String? {
        let digits = typed.filter { $0 != " " && $0 != "-" }
        return digits.count == secretDigits + checkDigits && digits.allSatisfy { $0.isASCII && $0.isNumber } ? digits : nil
    }

    package static func secret(_ typed: String, key: Data) -> String? {
        guard let digits = digits(typed) else { return nil }
        let secret = String(digits.prefix(secretDigits))
        let want = Array(check(key: key, secret: secret).utf8), got = Array(digits.suffix(checkDigits).utf8)
        var diff: UInt8 = 0
        for i in want.indices { diff |= want[i] ^ got[i] }
        return diff == 0 ? secret : nil
    }
}
