import Foundation

// Box names allow only letters, digits and ._- so they can't be ssh options or shell syntax; host goes after --.
package struct BoxAddress: Equatable, Hashable, Sendable {
    package let name: String
    package let user: String?
    package let host: String
    package let port: Int?

    package init?(_ typed: String) {
        let resolved = NodeDirectory.isNodeKey(typed) ? NodeDirectory.shared.sshAlias(forKey: typed) : typed
        guard let resolved else { return nil }
        let text = resolved.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, text.count <= 255, !text.hasPrefix("-") else { return nil }
        var rest = Substring(text)
        var user: String?
        if let at = rest.firstIndex(of: "@") {
            user = String(rest[..<at])
            rest = rest[rest.index(after: at)...]
        }
        var port: Int?
        if let colon = rest.firstIndex(of: ":") {
            let digits = rest[rest.index(after: colon)...]
            guard !digits.isEmpty, digits.count <= 5, digits.allSatisfy(\.isASCII), digits.allSatisfy(\.isNumber), let number = Int(digits), (1...65535).contains(number)
            else { return nil }
            port = number
            rest = rest[..<colon]
        }
        guard Self.word(String(rest)), user.map(Self.word) ?? true else { return nil }
        name = text
        self.user = user
        host = String(rest)
        self.port = port
    }

    package static func valid(_ typed: String) -> Bool { BoxAddress(typed) != nil && typed == typed.trimmingCharacters(in: .whitespaces) }

    private static func word(_ text: String) -> Bool {
        !text.isEmpty && !text.hasPrefix("-") && text.unicodeScalars.allSatisfy {
            ("a"..."z").contains($0) || ("A"..."Z").contains($0) || ("0"..."9").contains($0) || "._-".unicodeScalars.contains($0)
        }
    }

    package var typed: Bool { user != nil || port != nil }

    package var options: [String] {
        (user.map { ["-o", "User=\($0)"] } ?? []) + (port.map { ["-o", "Port=\($0)"] } ?? [])
    }

    package func command(_ program: String = "ssh") -> String {
        ([program] + (port.map { ["-p", "\($0)"] } ?? []) + [(user.map { $0 + "@" } ?? "") + host]).joined(separator: " ")
    }
}
