import Foundation
import KoreCore

/// A CLI Kore puts on a box itself, under the user's home and without sudo: claude through its
/// own installer, codex through its npm package (a user prefix) or its standalone binary, and
/// gh's release binary. Each lands where the box's service looks (`~/.local/bin`,
/// `~/.npm-global/bin`). Nothing of this Mac's (no login, no key) goes with it: each signs in on
/// the box.
package enum BoxAgent: String, CaseIterable, Sendable, Codable {
    case claude, codex, gh

    /// Its key among the box's logins (`BoxAccounts`: `claude`, `codex`, and `gh` for GitHub's).
    package var account: String { rawValue }

    /// What its install there lacks: a tool to add first, or a build for the machine.
    package enum Lack: Error, Equatable, Sendable {
        case tool(String)
        case noBuild
    }

    /// The script that installs (or updates) it there, run as `sh -s` (by SSH, or by the box
    /// itself for `host.job`); or what it lacks.
    package func script(on machine: BoxMachine) -> Result<String, Lack> {
        let base = "set -e\nmkdir -p \"$HOME/.local/bin\"\nt=$(mktemp -d)\ntrap 'rm -rf \"$t\"' EXIT\n"
        let start = base + Self.fetch
        switch self {
        case .claude:
            guard machine.has("curl") else { return .failure(.tool("curl")) }
            guard machine.has("bash") else { return .failure(.tool("bash")) }
            return .success(start + "get https://claude.ai/install.sh \"$t/install.sh\" \(Self.small) claude.ai\nbash \"$t/install.sh\"\n")
        case .codex:
            if machine.has("npm") {
                // npm's own bound on each fetch (5 min), tried once more at most.
                return .success(base + "npm install -g --prefix \"$HOME/.npm-global\" --fetch-timeout=300000 --fetch-retries=1 @openai/codex\n")
            }
            guard let target = Self.codexTarget(machine.platform) else { return .failure(.noBuild) }
            guard machine.has("curl") else { return .failure(.tool("curl")) }
            guard machine.has("tar") else { return .failure(.tool("tar")) }
            return .success(
                start + "get https://github.com/openai/codex/releases/latest/download/codex-\(target).tar.gz \"$t/codex.tgz\" \(Self.large) github.com\n"
                    + "tar -xzf \"$t/codex.tgz\" -C \"$t\"\nmv -f \"$t/codex-\(target)\" \"$HOME/.local/bin/codex\"\nchmod 755 \"$HOME/.local/bin/codex\"\n")
        case .gh:
            guard machine.has("curl") else { return .failure(.tool("curl")) }
            let latest = "get https://api.github.com/repos/cli/cli/releases/latest \"$t/latest.json\" \(Self.small) api.github.com\n"
                + #"v=$(sed -n 's/.*"tag_name": *"v\([^"]*\)".*/\1/p' "$t/latest.json" | head -n 1)"#
                + "\n[ -n \"$v\" ] || { echo \"couldn't read gh's latest release\" >&2; exit 1; }\n"
            switch machine.platform {
            case "linux-x86_64"?, "linux-aarch64"?:
                guard machine.has("tar") else { return .failure(.tool("tar")) }
                let arch = machine.platform == "linux-x86_64" ? "amd64" : "arm64"
                return .success(
                    start + latest + "get \"https://github.com/cli/cli/releases/download/v$v/gh_${v}_linux_\(arch).tar.gz\" \"$t/gh.tgz\" \(Self.large) github.com\n"
                        + "tar -xzf \"$t/gh.tgz\" -C \"$t\"\nmv -f \"$t/gh_${v}_linux_\(arch)/bin/gh\" \"$HOME/.local/bin/gh\"\n")
            case "macos-arm64"?, "macos-x86_64"?:
                guard machine.has("unzip") else { return .failure(.tool("unzip")) }
                return .success(
                    start + latest + "get \"https://github.com/cli/cli/releases/download/v$v/gh_${v}_macOS_universal.zip\" \"$t/gh.zip\" \(Self.large) github.com\n"
                        + "unzip -q \"$t/gh.zip\" -d \"$t\"\nmv -f \"$t/gh_${v}_macOS_universal/bin/gh\" \"$HOME/.local/bin/gh\"\n")
            default:
                return .failure(.noBuild)
            }
        }
    }

    /// The longest a small download (an installer script, a release's name) may take, in seconds.
    package static let small = 60
    /// The longest a CLI's archive may take, in seconds.
    package static let large = 300

    /// `get <url> <file> <seconds> <site>`: one download with a bound on connecting and on the
    /// whole, its failure one line the card shows ("the download from github.com timed out after
    /// 300 s"), never a hang.
    package static let fetch = #"""
        get() {
          curl -fsSL --connect-timeout 20 --max-time "$3" -o "$2" "$1" && return 0
          s=$?
          case $s in
            28) echo "the download from $4 timed out after $3 s" >&2 ;;
            6|7) echo "couldn't reach $4" >&2 ;;
            22) echo "$4 refused the download" >&2 ;;
            *) echo "the download from $4 failed (curl $s)" >&2 ;;
          esac
          exit 1
        }

        """#

    /// codex's standalone build for a platform.
    package static func codexTarget(_ platform: String?) -> String? {
        switch platform {
        case "linux-x86_64": "x86_64-unknown-linux-musl"
        case "linux-aarch64": "aarch64-unknown-linux-musl"
        case "macos-arm64": "aarch64-apple-darwin"
        case "macos-x86_64": "x86_64-apple-darwin"
        default: nil
        }
    }
}

extension BoxMachine {
    /// The tools Kore installs there itself when they need no password (Homebrew, or root):
    /// what sync, git and the agents' installers use. Nothing else goes by `host.job`.
    package static let installable: Set<String> = ["rsync", "git", "node", "curl", "bash", "tar", "unzip"]

    /// The script that installs `tool` there without a password, run as `sh -s`; nil when it
    /// can't (not one Kore installs, or only with sudo).
    package func toolScript(_ tool: String) -> String? {
        guard Self.installable.contains(tool), installsWithoutPassword(tool), let command = installCommand(tool) else { return nil }
        return Self.path + "\n" + command + "\n"
    }

    /// The git identity set there: `git config --global` for each, quoted.
    package static func gitScript(name: String?, email: String?) -> String {
        var lines = ["set -e"]
        if let name { lines.append("git config --global user.name " + ShellQuote.single(name)) }
        if let email { lines.append("git config --global user.email " + ShellQuote.single(email)) }
        return lines.joined(separator: "\n") + "\n"
    }
}
