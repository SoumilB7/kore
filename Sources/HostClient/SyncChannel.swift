import Foundation
import KoreCore
import LinkProtocol

// The master's only session is a remote cat on Kore's pipe, so the ssh master dies with Kore.
@MainActor
package final class SyncChannel {
    package static func folder(root: URL = HostCache.root()) -> URL {
        root.deletingLastPathComponent().appendingPathComponent("ssh", isDirectory: true)
    }

    private static var open: [String: SyncChannel] = [:]

    package let socket: String
    private let base: SyncBox
    private var master: Process?
    private var feed: FileHandle?
    private var users = 0
    private var dialed: TimeInterval?
    private var awaited = false
    package private(set) var dials = 0
    package var retry: TimeInterval = 10
    var now: () -> TimeInterval = SyncClock.now

    private init(base: SyncBox, socket: String) {
        self.base = base
        self.socket = socket
    }

    package static func open(_ box: SyncBox, folder: URL) -> SyncChannel {
        let name = StableID.of(box.channelKey, prefix: "m")
        let socket = folder.appendingPathComponent(name + ".sock").path
        let channel = open[socket] ?? SyncChannel(base: box, socket: socket)
        open[socket] = channel
        if channel.users == 0 {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        channel.users += 1
        return channel
    }

    package func close() {
        users = max(0, users - 1)
        guard users == 0 else { return }
        end(now: false)
        if Self.open[socket] === self { Self.open[socket] = nil }
    }

    package func box() async -> SyncBox {
        dial()
        var waited: TimeInterval = awaited ? Self.patience : 0
        awaited = true
        while let master, master.isRunning, !FileManager.default.fileExists(atPath: socket), waited < Self.patience {
            try? await Task.sleep(for: .milliseconds(20))
            waited += 0.02
        }
        return base.through(socket: socket)
    }

    static let patience: TimeInterval = 10

    package func renew() {
        guard master != nil else { return }
        end(now: true)
        dialed = nil
    }

    package var up: Bool { master?.isRunning == true }

    private func dial() {
        guard users > 0, master == nil else { return }
        let time = now()
        if let dialed, time - dialed < retry { return }
        dialed = time
        try? FileManager.default.removeItem(atPath: socket)
        let argv = base.masterArgv(socket: socket)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: argv[0])
        process.arguments = Array(argv.dropFirst())
        let pipe = Pipe()
        process.standardInput = pipe
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.qualityOfService = .utility
        process.terminationHandler = { [weak self] ended in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.master === ended else { return }
                    self.master = nil
                    try? self.feed?.close()
                    self.feed = nil
                }
            }
        }
        do {
            try process.run()
        } catch {
            return
        }
        try? pipe.fileHandleForReading.close()
        master = process
        awaited = false
        feed = pipe.fileHandleForWriting.noSigPipe()
        dials += 1
    }

    private func end(now: Bool) {
        guard let master else { return }
        self.master = nil
        try? feed?.close()
        feed = nil
        if now {
            master.terminate()
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 30) { if master.isRunning { master.terminate() } }
        }
    }
}
