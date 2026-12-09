import Foundation
import KoreTrust
import Synchronization

package final class SidecarExits: Sendable {
    private let heard = Mutex<(@Sendable (String) -> Void)?>(nil)

    package init() {}

    package func listen(_ exited: (@Sendable (String) -> Void)?) { heard.withLock { $0 = exited } }
    package func fire(_ how: String) { heard.withLock { $0 }?(how) }
}

package final class NetSidecar: @unchecked Sendable {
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

    package final class Planned: @unchecked Sendable {
        private let lock = NSLock()
        private var stopped = false

        package init() {}

        package func stop() -> Bool { lock.withLock { defer { stopped = true }; return !stopped } }
        package var ended: Bool { lock.withLock { stopped } }
    }

    package static func describe(_ process: Process) -> String {
        (process.terminationReason == .uncaughtSignal ? "signal " : "exit ") + "\(process.terminationStatus)"
    }

    package static func watch(_ process: Process, planned: Planned, exited: (@Sendable (String) -> Void)?) {
        guard let exited else { return }
        process.terminationHandler = { process in
            guard !planned.ended else { return }
            exited(describe(process))
        }
    }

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
            // FileHandle.availableData raises on a read error and crashes; use a raw read.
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

    package var running: Bool { process.isRunning }

    package func stop() {
        guard planned.stop() else { return }
        try? tailnet.stop()
        Sockets.closeFD(owner)
        if process.isRunning { process.terminate() }
    }

    deinit { stop() }
}
