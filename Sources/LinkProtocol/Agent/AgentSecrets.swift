import Foundation

package enum AgentSecrets {
    package static let mask = "[masked]"

    private static let start = #"(?:(?<=\\[nrtbf])|(?<=\\u[0-9a-fA-F]{4})|\b)"#
    private static let gap = #"(?:\s|\\[nrtf])"#

    private static let keys = regex(
        start + #"(?:sk-[A-Za-z0-9_-]{16,}"#
            + #"|(?:sk|rk|pk)_(?:live|test)_[A-Za-z0-9]{16,}"#
            + #"|gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}"#
            + #"|(?:AKIA|ASIA)[0-9A-Z]{16}"#
            + #"|xox[abeprs]-[A-Za-z0-9-]{10,}"#
            + #"|AIza[0-9A-Za-z_-]{30,}"#
            + #"|glpat-[A-Za-z0-9_-]{16,}"#
            + #"|npm_[A-Za-z0-9]{30,}"#
            + #"|hf_[A-Za-z0-9]{30,}"#
            + #"|eyJ[A-Za-z0-9_-]{10,512}\.eyJ[A-Za-z0-9_-]{10,16384}\.[A-Za-z0-9_-]{10,2048})"#)
    private static let privateKeys = regex(#"-----BEGIN [A-Z ]*PRIVATE KEY-----(?:[^"\\]|\\.)*?(?:-----END [A-Z ]*PRIVATE KEY-----|(?=")|\z)"#)
    private static let named = regex(
        #"(?i)((?:api[_-]?key|secret|token|password|passwd|pwd|access[_-]?key|auth[_-]?key)[A-Za-z0-9_-]{0,32}(?:\\?["'])?"# + gap + "{0,3}[:=]" + gap + #"{0,3}(?:\\?["'])?)(?!\d+\b)[^\s"',;\\]{8,}"#)
    private static let bearer = regex("(?i)(" + start + "bearer" + gap + #"{1,4})[A-Za-z0-9._~+/-]{16,}=*"#)
    private static let inURL = regex(#"(://[^/\s:@"\\]+:)[^/\s@"\\]+(@)"#)

    private static func regex(_ pattern: String) -> NSRegularExpression {
        (try? NSRegularExpression(pattern: pattern)) ?? (try! NSRegularExpression(pattern: "(?!)"))
    }

    package static func mask(_ text: String) -> String {
        guard text.utf8.count >= 8 else { return text }
        var out = text
        for (pattern, template) in [
            (privateKeys, mask), (keys, mask), (bearer, "$1" + mask), (named, "$1" + mask), (inURL, "$1" + mask + "$2"),
        ] {
            let whole = NSRange(out.startIndex..., in: out)
            guard pattern.firstMatch(in: out, range: whole) != nil else { continue }
            out = pattern.stringByReplacingMatches(in: out, range: whole, withTemplate: template)
        }
        return out
    }
}
