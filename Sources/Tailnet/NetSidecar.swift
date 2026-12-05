import Foundation
import KoreTrust
import Synchronization

/// Where Kore's own `kore-tailnet` says it ended by itself (Kore's KoreNet, kore-host's daemon:
/// whoever runs it listens while it may run, and starts it again).
package final class SidecarExits: Sendable {
    private let heard = Mutex<(@Sendable (String) -> Void)?>(nil)

    package init() {}

    package func listen(_ exited: (@Sendable (String) -> Void)?) { heard.withLock { $0 = exited } }
    /// The program ended by itself, `how` ("signal 15", "exit 1").
    package func fire(_ how: String) { heard.withLock { $0 }?(how) }
}

/// Kore's own `kore-tailnet` (phase 18 step 5a): started only while KoreNet is on and installed
/// Tailscale is absent or its LocalAPI unreadable, stopped when KoreNet turns off. Its state is
/// sealed under a key from Kore's secrets file (`FileSecrets`), handed over its socket (`TailnetSidecar.start`, never
/// argv or env); the connection that sent it keeps the node up, and `stop` (or closing it) ends
/// the program.
package final class NetSidecar: @unchecked Sendable {
    /// What the helper is called in `Kore.app/Contents/Helpers`.
    package static let helperName = "kore-tailnet"

    package let tailnet: TailnetSidecar
    private let process: Process
    private let owner: Int32
    private let planned: Planned

    private init(tailnet: TailnetSidecar, process: Process, owner: Int32, planned: Planned) {
        self.tailnet = tailnet
        self.process = process
        self.owner = owner
        self.planned = planned
    }

    /// Whether the program's end is ours (`stop`, a start given up): only an end that isn't is
    /// told to `exited`.
    package final class Planned: @unchecked Sendable {
        private let lock = NSLock()
        private var stopped = false

        package init() {}

        /// Marks the end as ours; true the first time.
        package func stop() -> Bool { lock.withLock { defer { stopped = true }; return !stopped } }
        package var ended: Bool { lock.withLock { stopped } }
    }

    /// How a program ended, as a log says it: "exit 1", "signal 9".
    package static func describe(_ process: Process) -> String {
        (process.terminationReason == .uncaughtSignal ? "signal " : "exit ") + "\(process.terminationStatus)"
    }

    /// Tells `exited` how `process` ended, unless its end was planned. Set before it runs.
    package static func watch(_ process: Process, planned: Planned, exited: (@Sendable (String) -> Void)?) {
        guard let exited else { return }
        process.terminationHandler = { process in
            guard !planned.ended else { return }
            exited(describe(process))
        }
    }

    /// The helper to run: Kore.app's, else `KORE_TAILNET_BIN`, else a dev build's output
    /// (`scripts/build-tailnet.sh` → `build/release/kore-tailnet-macos-arm64`, found walking up
    /// from the running binary). Nil when there's none: KoreNet then offers SSH only.
    package static func helper(bundle: URL = Bundle.main.bundleURL, executable: URL? = Bundle.main.executableURL, environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        let files = FileManager.default
        let inApp = bundle.appendingPathComponent("Contents/Helpers/" + helperName)
        if files.isExecutableFile(atPath: inApp.path) { return inApp }
        if let set = environment["KORE_TAILNET_BIN"], files.isExecutableFile(atPath: set) { return URL(fileURLWithPath: set) }
        var dir = executable?.deletingLastPathComponent()
        for _ in 0..<5 {
            guard let here = dir else { break }
            for candidate in [here.appendingPathComponent(helperName), here.appendingPathComponent("build/release/kore-tailnet-macos-arm64")]
            where files.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
            dir = here.deletingLastPathComponent()
        }
        return nil
    }

    /// Runs the helper with its socket and state under `folder` (0700), waits for its `ready`,
    /// and brings the node up with `key`. Blocks up to `within`: call it off the main actor.
    /// `arguments` go after the socket and state (`-hostname`, `-ephemeral`: the e2e run's node).
    /// `exited` hears how the program ended when it ends by itself (killed, crashed), never after
    /// `stop`: whoever started it starts it again (2026-12-04: a Mac's helper killed by a SIGTERM
    /// left it off KoreNet until Kore restarted).
    /// Kore's own node's name on the tailnet: this machine's name and "-kore" ("mybox-kore"), so
    /// beside the Tailscale app's node it reads as the same device's. The same node every time:
    /// its state is kept in its folder.
    package static func nodeName(_ host: String) -> String {
        let first = host.split(separator: ".").first.map(String.init) ?? host
        let plain = String(first.lowercased().map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" })
        let trimmed = plain.split(separator: "-").joined(separator: "-")
        return String((trimmed.isEmpty ? "device" : trimmed).prefix(58)) + "-kore"
    }

    package static func start(
        helper: URL, folder: URL, key: Data, arguments: [String] = [], within: TimeInterval = 10, exited: (@Sendable (String) -> Void)? = nil
    ) throws -> NetSidecar {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // A Unix socket's path is at most 104 bytes.
        let socket = folder.appendingPathComponent("kt.sock").path
        guard socket.utf8.count < 100 else { throw TailnetError.sidecar("socket path too long") }
        let process = Process()
        process.executableURL = helper
        process.arguments = ["-socket", socket, "-state", folder.appendingPathComponent("state").path] + arguments
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let planned = Planned()
        watch(process, planned: planned, exited: exited)
        try process.run()
        let ready = DispatchSemaphore(value: 0)
        let said = out.fileHandleForReading
        DispatchQueue.global(qos: .utility).async {
            var seen = Data()
            // A raw read: `availableData` raises on a read error (Kore's crash); an error ends it.
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = buffer.withUnsafeMutableBytes { read(said.fileDescriptor, $0.baseAddress, $0.count) }
                if n < 0, errno == EINTR { continue }
                guard n > 0 else { break }
                let chunk = Data(buffer[0..<n])
                seen.append(chunk)
                if String(decoding: seen, as: UTF8.self).contains("ready") { break }
            }
            ready.signal()
        }
        guard ready.wait(timeout: .now() + within) == .success, process.isRunning else {
            _ = planned.stop()
            process.terminate()
            throw TailnetError.sidecar("didn't start")
        }
        do {
            let tailnet = TailnetSidecar(path: socket)
            let owner = try tailnet.start(key: key)
            return NetSidecar(tailnet: tailnet, process: process, owner: owner, planned: planned)
        } catch {
            _ = planned.stop()
            process.terminate()
            throw error
        }
    }

    /// Whether the program still runs.
    package var running: Bool { process.isRunning }

    /// The node goes down and the program ends (its owner connection closes). Blocks briefly.
    package func stop() {
        guard planned.stop() else { return }
        // `stop` takes the node down cleanly and the program ends; closing the owner connection
        // ends it too when it can't answer.
        try? tailnet.stop()
        Sockets.closeFD(owner)
        if process.isRunning { process.terminate() }
    }

    deinit { stop() }
}
