import Foundation
import KoreCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

package struct HostUpdate {
    package static let latest = "https://github.com/SoumilB7/kore/releases/latest/download"

    package var current = HostVersion.string
    package var target: URL
    package var key = KoreReleaseKey.base64
    package var platform = HostUpdate.platform
    package var run: HostRunner = HostService.system
    package var unpack: @Sendable (_ xz: URL, _ to: URL) throws -> Void = HostUpdate.unxz

    package init(target: URL) {
        self.target = target
    }

    package var asset: String { "kore-host-\(platform).xz" }

    package static var platform: String {
        #if os(Linux)
        #if arch(arm64)
        "linux-aarch64"
        #else
        "linux-x86_64"
        #endif
        #else
        "macos-arm64"
        #endif
    }

    var tailnetAsset: String { "kore-tailnet-\(platform)" + (platform.hasPrefix("linux-") ? ".xz" : "") }
    package var tailnetTarget: URL { target.deletingLastPathComponent().appendingPathComponent(BoxTailnet.helperName) }

    func placeTailnet(_ manifest: ReleaseManifest, folder: URL, base: String?, pin: URL? = nil) -> String? {
        guard manifest.files[tailnetAsset] != nil else { return nil }
        let file = folder.appendingPathComponent(tailnetAsset)
        if !FileManager.default.fileExists(atPath: file.path) {
            guard let base else { return nil }
            let ran = run(["curl", "-fsSL", "--retry", "2", "-o", file.path, base + "/" + tailnetAsset])
            guard ran.ok else { return "kore-tailnet not downloaded (\(ran.status == 127 ? "needs curl" : ran.lastLine))" }
        }
        do { try manifest.check(file, as: tailnetAsset) } catch { return "kore-tailnet refused: it doesn't match its signed hash" }
        let staged = target.deletingLastPathComponent().appendingPathComponent(".kore-tailnet.new-\(getpid())")
        try? FileManager.default.removeItem(at: staged)
        do {
            if tailnetAsset.hasSuffix(".xz") { try unpack(file, staged) } else { try FileManager.default.copyItem(at: file, to: staged) }
            if let pin { try BoxTailnet.pin(try ReleaseManifest.sha256(staged), to: pin) }
            guard chmod(staged.path, 0o755) == 0, rename(staged.path, tailnetTarget.path) == 0 else {
                throw HostUpdateError.failed("kore-tailnet", String(cString: strerror(errno)))
            }
        } catch {
            try? FileManager.default.removeItem(at: staged)
            return "kore-tailnet not put in place (\(error))"
        }
        return "kore-tailnet \(manifest.version)"
    }

    package func manifest(beside file: URL) throws -> ReleaseManifest {
        let folder = file.deletingLastPathComponent()
        let sums = folder.appendingPathComponent("SHA256SUMS"), sig = folder.appendingPathComponent("SHA256SUMS.sig")
        guard let sumsData = try? Data(contentsOf: sums) else { throw ReleaseError.missing("SHA256SUMS") }
        guard let sigData = try? Data(contentsOf: sig) else { throw ReleaseError.missing("SHA256SUMS.sig") }
        return try ReleaseManifest.verified(sums: sumsData, signature: sigData, key: key)
    }

    package func verify(_ file: URL) throws -> [String] {
        let manifest = try manifest(beside: file)
        let folder = file.deletingLastPathComponent()
        let names = file.lastPathComponent == "SHA256SUMS"
            ? manifest.files.keys.sorted().filter { FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path) }
            : [file.lastPathComponent]
        for name in names { try manifest.check(folder.appendingPathComponent(name), as: name) }
        return ["kore \(manifest.version) (\(manifest.commit.prefix(7))): signed by Kore's release key"] + names.map { "ok \($0)" }
    }

    package enum Outcome: Equatable {
        case updated(from: String, to: String)
        case same(String)
    }

    package func apply(_ file: URL, force: Bool) throws -> Outcome {
        let manifest = try manifest(beside: file)
        try manifest.check(file, as: asset)
        if !force {
            if ReleaseManifest.newer(current, than: manifest.version) { throw ReleaseError.downgrade(manifest.version, current) }
            if manifest.version == current { return .same(current) }
        }
        let staged = target.deletingLastPathComponent().appendingPathComponent(".kore-host.new-\(getpid())")
        try? FileManager.default.removeItem(at: staged)
        do {
            try unpack(file, staged)
            guard chmod(staged.path, 0o755) == 0 else { throw HostUpdateError.failed("chmod", String(cString: strerror(errno))) }
            let said = run([staged.path, "--version"])
            guard said.ok, said.output.hasPrefix("kore-host \(manifest.version) ") else {
                throw ReleaseError.wrongBinary(said.lastLine)
            }
            guard rename(staged.path, target.path) == 0 else { throw HostUpdateError.failed("rename", String(cString: strerror(errno))) }
        } catch {
            try? FileManager.default.removeItem(at: staged)
            throw error
        }
        return .updated(from: current, to: manifest.version)
    }

    package var previous: URL { target.deletingLastPathComponent().appendingPathComponent(target.lastPathComponent + ".prev") }

    func applyUnsigned(_ file: URL, want: String, sha256: String, downgrade: Bool) throws -> Outcome {
        guard try ReleaseManifest.sha256(file) == sha256.lowercased() else { throw ReleaseError.mismatch(file.lastPathComponent) }
        if !downgrade, ReleaseManifest.newer(current, than: want) { throw ReleaseError.downgrade(want, current) }
        let staged = target.deletingLastPathComponent().appendingPathComponent(".kore-host.new-\(getpid())")
        try? FileManager.default.removeItem(at: staged)
        do {
            if file.pathExtension == "xz" {
                try unpack(file, staged)
            } else {
                try FileManager.default.copyItem(at: file, to: staged)
            }
            guard chmod(staged.path, 0o755) == 0 else { throw HostUpdateError.failed("chmod", String(cString: strerror(errno))) }
            let said = run([staged.path, "--version"])
            guard said.ok, said.output.hasPrefix("kore-host \(want) ") else { throw ReleaseError.wrongBinary(said.lastLine) }
            try? FileManager.default.removeItem(at: previous)
            if FileManager.default.fileExists(atPath: target.path) { try FileManager.default.copyItem(at: target, to: previous) }
            guard rename(staged.path, target.path) == 0 else { throw HostUpdateError.failed("rename", String(cString: strerror(errno))) }
        } catch {
            try? FileManager.default.removeItem(at: staged)
            throw error
        }
        return .updated(from: current, to: want)
    }

    package func download(into folder: URL, from base: String = ProcessInfo.processInfo.environment["KORE_RELEASE_URL"] ?? HostUpdate.latest) throws -> URL {
        for name in ["SHA256SUMS", "SHA256SUMS.sig", asset] {
            let ran = run(["curl", "-fsSL", "--retry", "2", "-o", folder.appendingPathComponent(name).path, base + "/" + name])
            guard ran.ok else { throw HostUpdateError.failed("downloading \(name)", ran.status == 127 ? "needs curl" : ran.lastLine) }
        }
        return folder.appendingPathComponent(asset)
    }

    package static func restart(
        paths: HostPaths, home: URL, executable: String = HostService.executable(), user: String = HostService.user(), run: HostRunner = HostService.system,
        environment: [String: String] = ProcessInfo.processInfo.environment, signal: (pid_t) -> Bool = { kill($0, SIGTERM) == 0 }
    ) -> String {
        if HostLock.held(paths.lock) { try? HostPaths.privateFile(Data(), to: paths.restarting) }
        if byExit(paths: paths, home: home, environment: environment) {
            // systemctl restart from inside the unit waits on its own stop until SIGKILL; exit and let Restart=always.
            let lines: [String]
            do {
                lines = try HostService.install(executable: executable, home: home, user: user, restart: false, run: run)
            } catch {
                return "restart it: kore-host install-service (\(error))"
            }
            guard let pid = daemonPid(paths), signal(pid) else { return "restart it: systemctl --user restart kore-host" }
            return (lines + ["kore-host restarts on the new one (its service starts it again)"]).joined(separator: "\n")
        }
        switch HostService.installed(paths) {
        case nil, .systemd?:
            if FileManager.default.fileExists(atPath: HostService.unitFile(home: home).path) {
                do {
                    return try HostService.install(executable: executable, home: home, user: user, run: run).joined(separator: "\n")
                } catch {
                    return "restart it: kore-host install-service (\(error))"
                }
            }
            guard HostLock.held(paths.lock) else { return "kore-host isn't running: it starts on the new one" }
            return run(["systemctl", "--user", "restart", HostService.unitName]).ok
                ? "kore-host restarted" : "restart it: systemctl --user restart kore-host"
        case .launchd?:
            do {
                return try HostService.install(.launchd, executable: executable, home: home, user: user, paths: paths, run: run).joined(separator: "\n")
            } catch {
                return "restart it: kore-host install-service (\(error))"
            }
        case .onDemand?:
            HostService.stopOnDemand(paths)
            return "kore-host stopped: it starts on the new one when Kore connects"
        }
    }

    package static func byExit(paths: HostPaths, home: URL, environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        let kind = HostService.installed(paths)
        guard environment["INVOCATION_ID"] != nil, kind == nil || kind == .systemd else { return false }
        return HostLock.held(paths.lock) && FileManager.default.fileExists(atPath: HostService.unitFile(home: home).path)
    }

    static func daemonPid(_ paths: HostPaths) -> pid_t? {
        (try? String(contentsOf: paths.pid, encoding: .utf8)).flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }.flatMap { $0 > 1 ? $0 : nil }
    }

    package static let unxz: @Sendable (URL, URL) throws -> Void = { xz, to in
        guard FileManager.default.createFile(atPath: to.path, contents: nil, attributes: [.posixPermissions: 0o700]) else {
            throw HostUpdateError.failed("writing \(to.lastPathComponent)", "no room or no permission")
        }
        let out = try FileHandle(forWritingTo: to)
        defer { try? out.close() }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["xz", "-dc", xz.path]
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { throw HostUpdateError.failed("xz", "needs xz (xz-utils)") }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw HostUpdateError.failed("xz", process.terminationStatus == 127 ? "needs xz (xz-utils)" : "couldn't unpack \(xz.lastPathComponent)")
        }
    }
}

enum HostUpdateError: Error, Equatable, CustomStringConvertible {
    case failed(String, String)
    package var description: String {
        switch self {
        case .failed(let what, let why): "\(what) failed: \(why)"
        }
    }
}
