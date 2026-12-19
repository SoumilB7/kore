import Foundation
import KoreCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

package struct UpdateState: Codable, Equatable, Sendable {
    package var checked: Date?
    package var latest: String?
    package var released: Date?
    var keptBy: String?
    var keptAt: Date?
    package var pushed: Pushed?

    package struct Pushed: Codable, Equatable, Sendable {
        package var from: String
        package var to: String
        package var by: String
        package var at: Date
        package var unsigned: Bool?
        package var device: String?

        package init(from: String, to: String, by: String, at: Date, unsigned: Bool? = nil, device: String? = nil) {
            self.from = from
            self.to = to
            self.by = by
            self.at = at
            self.unsigned = unsigned
            self.device = device
        }
    }

    package func unsignedBy(current: String) -> String? {
        guard let pushed, pushed.unsigned == true, pushed.to == current else { return nil }
        return pushed.by
    }

    package init() {}

    package static func load(_ paths: HostPaths) -> UpdateState {
        guard let data = try? Data(contentsOf: paths.updateState) else { return UpdateState() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return (try? decoder.decode(UpdateState.self, from: data)) ?? UpdateState()
    }

    package func save(_ paths: HostPaths) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = .sortedKeys
        if let data = try? encoder.encode(self) { try? HostPaths.privateFile(data, to: paths.updateState) }
    }

    package static let keptFor: TimeInterval = 14 * 86_400

    package func rows(current: String, now: Date) -> [(String, String)] {
        var rows: [(String, String)] = []
        if let by = keptBy, let at = keptAt, now.timeIntervalSince(at) < Self.keptFor {
            rows.append(("update", "kept up to date by \(by)"))
        } else if let latest, ReleaseManifest.newer(latest, than: current) {
            rows.append(("update", "\(latest) available · kore-host update"))
        } else if latest != nil {
            rows.append(("update", "latest" + (checked.map { ", checked \(Self.ago($0, now: now))" } ?? "")))
        } else {
            rows.append(("update", "not checked · kore-host update --check"))
        }
        if let pushed, pushed.to == current {
            let what = pushed.unsigned == true ? "unsigned build" : "updated"
            rows.append((what, "to \(pushed.to) by \(pushed.by), \(Self.ago(pushed.at, now: now))"))
        }
        return rows
    }

    package static func ago(_ date: Date, now: Date) -> String {
        let s = max(0, Int(now.timeIntervalSince(date)))
        switch s {
        case ..<60: return "just now"
        case ..<3600: return "\(s / 60) min ago"
        case ..<86_400: return "\(s / 3600) h ago"
        case ..<172_800: return "yesterday"
        default: return "\(s / 86_400) days ago"
        }
    }
}

extension HostUpdate {
    package static func chats(_ paths: HostPaths) -> (working: Int, open: Int, terminals: Int)? {
        guard HostLock.held(paths.lock) else { return nil }
        let words = (try? String(contentsOf: paths.chatsState, encoding: .utf8))?.split(separator: " ").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard let words, words.count >= 2, let working = Int(words[0]), let open = Int(words[1]) else { return (0, 0, 0) }
        return (working, open, words.count > 4 ? Int(words[4]) ?? 0 : 0)
    }

    static func busyLine(working: Int, terminals: Int) -> String? {
        var parts: [String] = []
        if working > 0 { parts.append(working == 1 ? "1 chat is working" : "\(working) chats are working") }
        if terminals > 0 { parts.append(terminals == 1 ? "1 terminal is running a command" : "\(terminals) terminals are running commands") }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    static func busyShort(working: Int, terminals: Int) -> String {
        [working > 0 ? (working == 1 ? "1 chat working" : "\(working) chats working") : nil,
         terminals > 0 ? (terminals == 1 ? "1 terminal busy" : "\(terminals) terminals busy") : nil].compactMap { $0 }.joined(separator: ", ")
    }

    static func running(_ paths: HostPaths) -> String? {
        guard HostLock.held(paths.lock), let said = try? String(contentsOf: paths.chatsState, encoding: .utf8),
              let pid = try? String(contentsOf: paths.pid, encoding: .utf8) else { return nil }
        let words = said.split(separator: " ").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        return words.count >= 4 && words[3] == pid.trimmingCharacters(in: .whitespacesAndNewlines) ? words[2] : nil
    }

    func fetchManifest(into folder: URL, from base: String) throws {
        for name in ["SHA256SUMS", "SHA256SUMS.sig"] {
            let ran = run(["curl", "-fsSLR", "--retry", "2", "-o", folder.appendingPathComponent(name).path, base + "/" + name])
            guard ran.ok else { throw HostUpdateError.failed("downloading \(name)", ran.status == 127 ? "needs curl" : ran.lastLine) }
        }
    }

    func fetchAsset(into folder: URL, from base: String) throws -> URL {
        let file = folder.appendingPathComponent(asset)
        let ran = run(["curl", "-fsSL", "--retry", "2", "-o", file.path, base + "/" + asset])
        guard ran.ok else { throw HostUpdateError.failed("downloading \(asset)", ran.status == 127 ? "needs curl" : ran.lastLine) }
        return file
    }
}

package struct UpdateFlow {
    package var updater: HostUpdate
    package var paths: HostPaths
    package var base: String
    package var scratch: URL
    package var tty: Bool
    package var say: (String) -> Void
    package var now: () -> Date = Date.init
    package var chats: () -> (working: Int, open: Int, terminals: Int)?
    package var restart: () -> (running: Bool, line: String)
    var running: () -> String?
    package var signer = "SoumilB7 release key"

    package init(
        updater: HostUpdate, paths: HostPaths, base: String, scratch: URL, tty: Bool, say: @escaping (String) -> Void,
        chats: @escaping () -> (working: Int, open: Int, terminals: Int)?, restart: @escaping () -> (running: Bool, line: String)
    ) {
        self.updater = updater
        self.paths = paths
        self.base = base
        self.scratch = scratch
        self.tty = tty
        self.say = say
        self.chats = chats
        self.restart = restart
        self.running = { HostUpdate.running(paths) }
    }

    var source: String {
        if base == HostUpdate.latest { return "github.com/SoumilB7/kore" }
        guard let url = URL(string: base), let host = url.host else { return base }
        return host + (url.port.map { ":\($0)" } ?? "")
    }

    private func step(_ words: String, _ key: String, _ value: String) { say(tty ? "  ✓ " + words : "\(key): \(value)") }
    private func line(_ words: String, _ key: String, _ value: String) { say(tty ? words : "\(key): \(value)") }
    private func refuse(_ words: String) -> Int32 {
        say(tty ? "  ✗ " + words : "error: " + words)
        return 1
    }

    private func chatsWord(_ n: Int) -> String { n == 1 ? "1 chat" : "\(n) chats" }

    private func busy(now: Bool) -> Int32? {
        guard let said = chats(), let words = HostUpdate.busyLine(working: said.working, terminals: said.terminals) else { return nil }
        line("\(words) · run again when they finish\(now ? ", or --now" : "")", "error", HostUpdate.busyShort(working: said.working, terminals: said.terminals))
        return 1
    }

    private func offline(_ error: Error, hint: Bool) -> Int32 {
        let why: String
        if case .failed(_, let said)? = error as? HostUpdateError { why = said } else { why = "\(error)" }
        line("can't reach \(source) (\(why)) · nothing changed", "error", "can't reach \(source): \(why)")
        if hint {
            let page = base == HostUpdate.latest ? "https://github.com/SoumilB7/kore/releases/latest" : base
            line(
                "  elsewhere, download SHA256SUMS, SHA256SUMS.sig and \(updater.asset) from \(page), copy them here, then: kore-host update --file \(updater.asset)",
                "hint", "kore-host update --file \(updater.asset) (with SHA256SUMS and SHA256SUMS.sig beside it, from \(page))")
        }
        return 1
    }

    static func diskFull(_ error: Error) -> Bool {
        HostJournal.code(error) == ENOSPC || HostJobs.diskFull("\(error)")
    }

    static let fullLine = "the box's disk is full · nothing changed"

    private func refused(_ error: Error) -> Int32 {
        if Self.diskFull(error) { return refuse(Self.fullLine) }
        return switch error as? ReleaseError {
        case .badSignature?, .noKey?: refuse("SHA256SUMS isn't signed by Kore's release key · nothing changed")
        case .mismatch(let name)?: refuse("\(name) doesn't match its signed hash · nothing changed")
        case .missing(let name)?: refuse("the release has no \(name) · nothing changed")
        case .malformed?: refuse("SHA256SUMS isn't a Kore release · nothing changed")
        case .wrongBinary(let said)?: refuse("the new kore-host doesn't run here (\(said.isEmpty ? "no answer" : said)) · nothing changed")
        default: refuse("\(error) · nothing changed")
        }
    }

    private func manifest(beside file: URL) throws -> (ReleaseManifest, released: Date?) {
        let manifest = try updater.manifest(beside: file)
        let sums = file.deletingLastPathComponent().appendingPathComponent("SHA256SUMS")
        let time = (try? FileManager.default.attributesOfItem(atPath: sums.path))?[.modificationDate] as? Date
        let released = time.flatMap { now().timeIntervalSince($0) > 120 ? $0 : nil }
        return (manifest, released)
    }

    private func remember(_ manifest: ReleaseManifest, released: Date?) {
        var state = UpdateState.load(paths)
        state.checked = now()
        state.latest = manifest.version
        state.released = released
        state.save(paths)
    }

    package func check() -> Int32 {
        let current = updater.current
        let sums = scratch.appendingPathComponent("SHA256SUMS")
        do { try updater.fetchManifest(into: scratch, from: base) } catch { return offline(error, hint: false) }
        let found: (ReleaseManifest, released: Date?)
        do { found = try self.manifest(beside: sums) } catch { return refused(error) }
        let (manifest, released) = found
        remember(manifest, released: released)
        let latest = manifest.version
        if ReleaseManifest.newer(latest, than: current) {
            line("\(latest) is out (you have \(current)) · kore-host update", "update", "\(latest) available (have \(current))")
        } else if latest == current {
            line("kore-host \(current) is the latest", "update", "latest (\(current))")
        } else {
            line("kore-host \(current) is newer than the latest release (\(latest))", "update", "newer than the latest release (\(latest))")
        }
        return 0
    }

    package func update(file given: URL? = nil, now anyway: Bool = false, force: Bool = false, by: String? = nil) -> Int32 {
        let current = updater.current
        if !anyway, let refused = busy(now: true) { return refused }

        let sumsAt: URL
        if let given {
            sumsAt = given
        } else {
            do { try updater.fetchManifest(into: scratch, from: base) } catch { return offline(error, hint: true) }
            sumsAt = scratch.appendingPathComponent("SHA256SUMS")
        }
        let found: (ReleaseManifest, released: Date?)
        do { found = try self.manifest(beside: sumsAt) } catch { return refused(error) }
        let (manifest, released) = found
        if given == nil { remember(manifest, released: released) }
        let latest = manifest.version
        let folder = sumsAt.deletingLastPathComponent()
        if !force {
            if latest == current {
                if let running = running(), ReleaseManifest.newer(current, than: running) {
                    line("kore-host \(running) is still running, \(current) is installed · restarting", "update", "restart \(running) → \(current)")
                    return restartNow(current)
                }
                line("kore-host \(current) is the latest", "update", "latest (\(current))")
                if !FileManager.default.isExecutableFile(atPath: updater.tailnetTarget.path),
                   let said = updater.placeTailnet(manifest, folder: folder, base: given == nil ? base : nil, pin: paths.tailnetPin) {
                    step(said, "tailnet", said)
                }
                return 0
            }
            if ReleaseManifest.newer(current, than: latest) {
                line("kore-host \(current) is newer than \(latest) · --force installs \(latest)", "error", "\(latest) is older than \(current)")
                return 1
            }
        }

        line("kore-host \(current) → \(latest)", "update", "\(current) → \(latest)")
        let file: URL
        if let given {
            file = given
            step("read \(given.lastPathComponent) (\(size(given)))", "file", "\(given.path) \(size(given))")
        } else {
            let when = released.map { ", released \(UpdateState.ago($0, now: now()))" } ?? ""
            step("found \(latest) (\(source)\(when))", "found", "\(latest) \(source)")
            do { file = try updater.fetchAsset(into: scratch, from: base) } catch { return offline(error, hint: true) }
            step("downloaded \(updater.asset.replacingOccurrences(of: ".xz", with: "")) (\(size(file)))", "downloaded", "\(updater.asset) \(size(file))")
        }
        do { try manifest.check(file, as: updater.asset) } catch { return refused(error) }
        step("signature checks out (\(signer))", "signature", "ok")

        switch chats() {
        case nil:
            step("kore-host isn't running, safe to swap", "chats", "none (not running)")
        case let (working, open, terminals)? where working > 0 || terminals > 0:
            if !anyway, let refused = busy(now: true) { return refused }
            step("--now: \(chatsWord(working)) of \(open) stop mid-turn", "chats", "\(working) working, --now")
        case let (_, open, _)?:
            step(open == 0 ? "no chats open, safe to restart" : "\(chatsWord(open)) idle, safe to restart", "chats", "\(open) idle")
        }

        do {
            switch try updater.apply(file, force: true) {
            case .same:
                line("kore-host \(current) is the latest", "update", "latest (\(current))")
                return 0
            case .updated: break
            }
        } catch { return refused(error) }
        if let said = updater.placeTailnet(manifest, folder: folder, base: given == nil ? base : nil, pin: paths.tailnetPin) { step(said, "tailnet", said) }
        var state = UpdateState.load(paths)
        state.pushed = by.map { .init(from: current, to: latest, by: $0, at: now()) }
        state.save(paths)
        if let by { HostJournal.note("updated", ["from": current, "to": latest, "by": by]) }
        step("swapped, restarting… phones and Macs reconnect by themselves", "swapped", latest)
        return restartNow(latest)
    }

    private func restartNow(_ version: String) -> Int32 {
        let restarted = restart()
        if restarted.running {
            line("kore-host \(version) is running", "running", version)
            return 0
        }
        if restarted.line.hasPrefix("restart it:") { return refuse(restarted.line) }
        line(restarted.line, "restart", restarted.line)
        return 0
    }

    package func updateUnsigned(file: URL, want: String, sha256: String, commit: String?, by: String, device: String? = nil, downgrade: Bool) -> Int32 {
        let current = updater.current
        if let refused = busy(now: false) { return refused }
        line("kore-host \(current) → \(want), \(by)'s own build", "update", "\(current) → \(want) (unsigned, from \(by))")
        do {
            _ = try updater.applyUnsigned(file, want: want, sha256: sha256, downgrade: downgrade)
        } catch let error as ReleaseError {
            switch error {
            case .mismatch: return refuse("\(by)'s build didn't arrive whole (its checksum differs) · nothing changed")
            case .downgrade(let older, let have): return refuse("\(older) is older than \(have) here · nothing changed")
            case .wrongBinary(let said): return refuse("\(by)'s build doesn't run here as \(want) (\(said.isEmpty ? "no answer" : said)) · nothing changed")
            default: return refuse("\(error) · nothing changed")
            }
        } catch {
            return refuse(Self.diskFull(error) ? Self.fullLine : "\(error) · nothing changed")
        }
        var state = UpdateState.load(paths)
        state.pushed = .init(from: current, to: want, by: by, at: now(), unsigned: true, device: device)
        state.save(paths)
        HostJournal.audit("updated", [
            "from": current, "to": want, "by": by, "device": device, "commit": commit, "sha256": sha256, "unsigned": "1", "kept": updater.previous.lastPathComponent,
        ])
        step("swapped (\(current) kept as \(updater.previous.lastPathComponent)), restarting… phones and Macs reconnect by themselves", "swapped", want)
        return restartNow(want)
    }

    private func size(_ file: URL) -> String {
        let bytes = ((try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? Int) ?? 0
        return bytes >= 1_048_576 ? "\(Int((Double(bytes) / 1_048_576).rounded())) MB" : "\(max(1, bytes / 1024)) KB"
    }
}
