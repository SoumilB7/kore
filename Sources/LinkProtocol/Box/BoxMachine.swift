import Foundation

package struct BoxMachine: Codable, Equatable, Sendable {
    package enum System: String, Codable, Sendable { case linux, macOS, other }

    package var system = System.other
    package var uname = ""
    package var arch = ""
    var distro: String?
    var distroID: String?
    var distroLike: String?
    package var macOS: String?
    package var tools: [String: String] = [:]
    package var versions: [String: String] = [:]
    var systemdUser = false
    package var root = false
    package var shell: String?
    package var home: String?
    package var freeKB: Int?
    package var koreHost: String?
    package var gitName: String?
    package var gitEmail: String?
    package var facts: AgentFacts?
    package var hostname: String?

    package init() {}

    package static let looked = [
        "systemctl", "launchctl", "loginctl", "rsync", "git", "curl", "tar", "unzip", "bash", "node", "npm", "gh", "claude", "codex", "brew",
        "apt-get", "dnf", "yum", "apk", "pacman", "zypper",
    ]

    package static let compared = ["claude", "codex", "gh", "git", "node", "rsync"]

    package static let path = #"PATH="$HOME/.local/bin:$HOME/.npm-global/bin:$HOME/.bun/bin:/opt/homebrew/bin:/usr/local/bin:$PATH:/usr/sbin:/sbin"; export PATH"#

    package static func script(deep: Bool = true) -> String {
        var lines = [
            "# kore: detect",
            path,
            #"echo "uname=$(uname -sm)""#,
            #"echo "uid=$(id -u)""#,
            #"echo "shell=$SHELL""#,
            #"echo "home=$HOME""#,
            #"echo "hostname=$(uname -n)""#,
            #"[ -r /etc/os-release ] && grep -E '^(PRETTY_NAME|ID|ID_LIKE)=' /etc/os-release | sed 's/^/os./'"#,
            #"command -v sw_vers >/dev/null 2>&1 && echo "macos=$(sw_vers -productVersion)""#,
            "for t in \(looked.joined(separator: " ")); do p=$(command -v \"$t\" 2>/dev/null) && echo \"has.$t=$p\"; done",
            #"command -v systemctl >/dev/null 2>&1 && systemctl --user show-environment >/dev/null 2>&1 && echo "systemd.user=1""#,
            #"echo "free=$(df -Pk "$HOME" 2>/dev/null | awk 'NR==2 {print $4}')""#,
            #"command -v git >/dev/null 2>&1 && { git config --global user.name | sed 's/^/git.name=/'; git config --global user.email | sed 's/^/git.email=/'; }"#,
            #"k="$HOME/.local/bin/kore-host"; [ -x "$k" ] && echo "korehost=$("$k" --version 2>&1 | head -n 1)""#,
        ]
        if deep {
            lines += [
                "for t in \(compared.joined(separator: " ")); do command -v \"$t\" >/dev/null 2>&1 && echo \"v.$t=$(\"$t\" --version 2>&1 </dev/null | head -n 1)\"; done",
                #"[ -x "$k" ] && "$k" facts 2>/dev/null | head -n 1 | sed 's/^/facts=/'"#,
            ]
        }
        lines.append("exit 0")
        return lines.joined(separator: "\n") + "\n"
    }

    package static func parse(_ output: String) -> BoxMachine? {
        var machine = BoxMachine()
        var sawUname = false
        for raw in output.split(whereSeparator: \.isNewline) {
            guard let eq = raw.firstIndex(of: "=") else { continue }
            let key = String(raw[..<eq])
            let value = String(raw[raw.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            let unquoted = value.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            switch key {
            case "uname":
                sawUname = true
                machine.uname = value
                let words = value.split(separator: " ").map(String.init)
                machine.arch = words.last ?? ""
                machine.system = words.first == "Linux" ? .linux : words.first == "Darwin" ? .macOS : .other
            case "uid": machine.root = value == "0"
            case "shell": machine.shell = value.isEmpty ? nil : value
            case "home": machine.home = value.isEmpty ? nil : value
            case "hostname": machine.hostname = value.isEmpty ? nil : value
            case "os.PRETTY_NAME": machine.distro = unquoted
            case "os.ID": machine.distroID = unquoted.lowercased()
            case "os.ID_LIKE": machine.distroLike = unquoted.lowercased()
            case "macos": machine.macOS = value
            case "systemd.user": machine.systemdUser = true
            case "free": machine.freeKB = Int(value)
            case "git.name": machine.gitName = value.isEmpty ? nil : value
            case "git.email": machine.gitEmail = value.isEmpty ? nil : value
            case "korehost": machine.koreHost = value.hasPrefix("kore-host ") ? value : nil
            case "facts": machine.facts = try? JSONDecoder().decode(AgentFacts.self, from: Data(value.utf8))
            default:
                if key.hasPrefix("has."), !value.isEmpty { machine.tools[String(key.dropFirst(4))] = value }
                if key.hasPrefix("v."), !value.isEmpty { machine.versions[String(key.dropFirst(2))] = value }
            }
        }
        if machine.system == .macOS { machine.distro = machine.macOS.map { "macOS " + $0 } ?? "macOS" }
        return sawUname ? machine : nil
    }

    package func has(_ tool: String) -> Bool { tools[tool] != nil }

    package var cpu: String { ["aarch64", "arm64"].contains(arch) ? "arm64" : arch == "amd64" ? "x86_64" : arch }

    package var kind: String {
        switch system {
        case .linux: (["Linux", cpu] + (distro.map { [$0] } ?? [])).joined(separator: " · ")
        case .macOS: [distro ?? "macOS", cpu].joined(separator: " · ")
        case .other: uname
        }
    }

    package var platform: String? {
        switch (system, cpu) {
        case (.linux, "x86_64"): "linux-x86_64"
        case (.linux, "arm64"): "linux-aarch64"
        case (.macOS, "arm64"): "macos-arm64"
        case (.macOS, "x86_64"): "macos-x86_64"
        default: nil
        }
    }

    package var service: String {
        switch system {
        case .macOS: "launchd"
        case .linux: systemdUser ? "systemd" : "on demand"
        case .other: "none"
        }
    }

    package var koreHostVersion: String? {
        koreHost?.split(separator: " ").dropFirst().first.map(String.init)
    }

    static let oldestMacOS = 15

    package func unsupported(_ name: String) -> String? {
        switch system {
        case .other: return "\(name) runs \(uname.isEmpty ? "a system" : uname) · Kore runs on Linux and macOS boxes"
        case .linux where platform == nil: return "\(name) has a \(arch) CPU · Kore runs on x86_64 and arm64"
        case .macOS:
            if platform == nil { return "\(name) has a \(arch) CPU · Kore runs on arm64 and x86_64" }
            if let major = macOS?.split(separator: ".").first.flatMap({ Int($0) }), major < Self.oldestMacOS {
                return "\(name) runs macOS \(macOS ?? "") · Kore needs macOS \(Self.oldestMacOS) or later"
            }
            return nil
        default: return nil
        }
    }

    package func installCommand(_ package: String) -> String? {
        let sudo = root ? "" : "sudo "
        if system == .macOS {
            if has("brew") { return "brew install \(package)" }
            return package == "git" ? "xcode-select --install" : nil
        }
        let family = [distroID ?? "", distroLike ?? ""].joined(separator: " ")
        if has("apt-get") || family.contains("debian") || family.contains("ubuntu") { return "\(sudo)apt-get install -y \(package)" }
        if has("dnf") { return "\(sudo)dnf install -y \(package)" }
        if has("yum") { return "\(sudo)yum install -y \(package)" }
        if has("apk") { return "\(sudo)apk add \(package)" }
        if has("pacman") { return "\(sudo)pacman -S --noconfirm \(package)" }
        if has("zypper") { return "\(sudo)zypper install -y \(package)" }
        return nil
    }

    package func installsWithoutPassword(_ package: String) -> Bool {
        guard let command = installCommand(package) else { return false }
        return !command.hasPrefix("sudo ") && !command.hasPrefix("xcode-select")
    }

    package func missing(_ name: String) -> (line: String, tool: String, command: String?)? {
        for (tool, why) in [("rsync", "sync needs it"), ("git", "the CLIs need it")] where !has(tool) {
            return ("\(tool) isn't on \(name) · \(why)", tool, installCommand(tool))
        }
        return nil
    }

    package static func versionParts(_ line: String) -> [Int] {
        guard let start = line.firstIndex(where: \.isNumber) else { return [] }
        let digits = line[start...].prefix { $0.isNumber || $0 == "." }
        return digits.split(separator: ".").compactMap { Int($0) }
    }

    package static func older(_ line: String, than other: String) -> Bool {
        let (a, b) = (versionParts(line), versionParts(other))
        guard !a.isEmpty, !b.isEmpty else { return false }
        return a.lexicographicallyPrecedes(b)
    }

    package static func majorMinor(_ line: String) -> String? {
        let scalars = Array(line)
        var i = 0
        while i < scalars.count {
            if scalars[i].isNumber {
                var j = i
                while j < scalars.count, scalars[j].isNumber || scalars[j] == "." { j += 1 }
                let parts = String(scalars[i..<j]).split(separator: ".")
                if parts.count >= 2 { return parts[0] + "." + parts[1] }
                i = j
            } else {
                i += 1
            }
        }
        return nil
    }
}
