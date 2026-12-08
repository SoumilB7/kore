import Foundation

/// `file.fetch`'s rules, the same on the Mac (`ArsenalFetch`) and on a box (`HostFetch`): one file
/// copied into the asker's `.kore/inbox/`, `cap` at most, never a path that looks like a secret.
package enum FetchRules {
    package static let cap: Int64 = 50 * 1024 * 1024
    /// Inside the asker's folder.
    package static let inbox = ".kore/inbox"
    /// A chat's fetches an hour.
    package static let fetchesPerHour = 50

    /// Looks like a secret: any part of the path is a `.env*` file, a key (`*.pem`, `*.key`,
    /// `id_*`), `credentials*`, `.netrc`, a keychain, or inside `.ssh/`, `.aws/`, `.gnupg/` or a
    /// Keychains folder; or a CLI's sign-in or token file (LS3-9): Claude's `.credentials.json`
    /// and `.claude.json`, Codex's `auth.json`, gh's `hosts.yml`, git's, npm's, PyPI's, Docker's,
    /// kube's and gcloud's, the box's Claude accounts, and Kore's and kore-host's own stores.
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

    /// Token files and stores known by where they are (`secret`), lowercased.
    static let secretPlaces = [
        ".codex/auth.json", ".config/gh/hosts.yml", ".config/claude-accounts", ".docker/config.json", ".kube/config", ".config/gcloud",
        ".local/state/kore-host", ".config/kore-host", "application support/kore-host", "application support/kore",
    ]

    /// A path with `.` and `..` worked out, as text: a box's (its own checks keep a copy inside
    /// the folders it serves).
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

/// Names Finder gives: a copy in its own folder is "name copy.ext", then "name copy 2.ext"…; a
/// name taken elsewhere is kept as "name 2.ext", "name 3.ext"….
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

