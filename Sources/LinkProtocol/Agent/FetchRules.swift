import Foundation

package enum FetchRules {
    package static let cap: Int64 = 50 * 1024 * 1024
    package static let inbox = ".kore/inbox"
    package static let fetchesPerHour = 50

    package static func secret(_ path: String) -> Bool {
        let parts = path.split(separator: "/").map { $0.lowercased() }
        for part in parts {
            if part.hasPrefix(".env") || part.hasPrefix("credentials") || part.hasPrefix("id_") || part == ".netrc" { return true }
            if part.hasSuffix(".pem") || part.hasSuffix(".key") || part.hasSuffix(".keychain") || part.hasSuffix(".keychain-db") { return true }
            if [".ssh", ".aws", ".gnupg", "keychains", ".azure"].contains(part) { return true }
            if part.hasPrefix(".credentials") || part.hasPrefix(".claude.json") || part.hasPrefix(".git-credentials") { return true }
            if [".npmrc", ".pypirc", ".pgpass"].contains(part) { return true }
        }
        let joined = "/" + parts.joined(separator: "/") + "/"
        return secretPlaces.contains { joined.contains("/" + $0 + "/") }
    }

    static let secretPlaces = [
        ".codex/auth.json", ".config/gh/hosts.yml", ".config/claude-accounts", ".docker/config.json", ".kube/config", ".config/gcloud",
        ".local/state/kore-host", ".config/kore-host", "application support/kore-host", "application support/kore",
    ]

    package static func normalized(_ path: String) -> String {
        var parts: [Substring] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            if part == "." { continue }
            if part == ".." {
                if !parts.isEmpty, parts.last != "~" { parts.removeLast() }
                continue
            }
            parts.append(part)
        }
        let joined = parts.joined(separator: "/")
        return path.hasPrefix("/") ? "/" + joined : joined
    }
}

package enum CopyNames {
    package static func free(_ name: String, duplicate: Bool, taken: (String) -> Bool) -> String {
        if !duplicate, !taken(name) { return name }
        let ext = (name as NSString).pathExtension
        let stem = ext.isEmpty ? name : (name as NSString).deletingPathExtension
        let suffix = ext.isEmpty || stem.isEmpty ? "" : "." + ext
        let base = stem.isEmpty ? name : stem
        var n = duplicate ? 1 : 2
        while true {
            let candidate = base + (duplicate ? (n == 1 ? " copy" : " copy \(n)") : " \(n)") + suffix
            if !taken(candidate) { return candidate }
            n += 1
        }
    }
}
