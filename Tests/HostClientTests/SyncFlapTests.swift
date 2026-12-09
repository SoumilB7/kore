import Foundation
@testable import HostClient
import KoreCore
@testable import KoreHost
@testable import LinkProtocol
import Synchronization
import Testing

/// 0.3.14 (the owner: wifi that drops a lot, few bytes): a synced folder through a flapping link.
/// The box keeps its watch through each drop and the Mac takes it up again, so a drop costs a few
/// bytes, not the folder's whole list and a round, and opens no pipe. A watch the box couldn't
/// keep is listed again once, after the link has held. A kore-host in this process; the link
/// drops as a network does; rsync (a copy between this Mac's folders) and the pipe are stand-ins
/// that count.
@MainActor
@Suite("sync through a flapping link", .serialized, .timeLimit(.minutes(2)))
struct SyncFlapTests {
    /// The client's end to the in-process box that drops on demand, counting what comes in.
    final class FlapTransport: HostTransport, @unchecked Sendable {
        let events: AsyncStream<TransportEvent>
        private let continuation: AsyncStream<TransportEvent>.Continuation
        private let inner: DaemonTransport
        private let wire: Wire
        private var pump: Task<Void, Never>?

        init(_ inner: DaemonTransport, _ wire: Wire) {
            self.inner = inner
            self.wire = wire
            (events, continuation) = AsyncStream.makeStream()
        }

        func start() throws {
            try inner.start()
            pump = Task { @MainActor [inner, continuation, wire] in
                for await event in inner.events {
                    if case .frame(let data) = event { wire.bytesIn += data.count }
                    continuation.yield(event)
                }
                continuation.finish()
            }
        }

        func send(_ payload: Data) { inner.send(payload) }
        func close() { inner.close() }

        /// The network goes: no bye. The box hears the link end at once, or (`boxSees` false) not
        /// yet: as over wifi, its end stays until a timeout, and what it sends there is lost.
        @MainActor func drop(boxSees: Bool = true) {
            pump?.cancel()
            if boxSees { inner.close() } else { wire.stale.append(inner) }
            continuation.yield(.closed("gone"))
            continuation.finish()
        }
    }

    /// What went over the link, and the stand-ins' counts.
    @MainActor final class Wire {
        var dials = 0
        var bytesIn = 0
        var rsyncs = 0
        var pipes = 0
        weak var live: FlapTransport?
        /// Links the box hasn't heard end.
        var stale: [DaemonTransport] = []
    }

    @MainActor
    final class Rig {
        let box: BoxRig
        let mac: URL
        let wire = Wire()
        let connection: HostConnection
        let sync: HostSync

        init(files: Int, stableAfter: Duration = .seconds(30)) throws {
            box = try BoxRig()
            mac = box.root.appendingPathComponent("mac")
            // The same files on both sides, as two that agree: nothing to carry.
            for i in 0..<files {
                let name = "src/module-\(i / 50)/file-\(i).swift"
                for side in [box.folder, mac] {
                    let url = side.appendingPathComponent(name)
                    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try Data("let x\(i) = \(i)\n".utf8).write(to: url)
                    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_800_000_000)], ofItemAtPath: url.path)
                }
            }
            let (path, grant, wire) = (box.host.paths.socket.path, box.grant, wire)
            // Each rig its own alias: the tests' rigs run beside each other in one process.
            let alias = "kflap-" + UUID().uuidString.prefix(6).lowercased()
            connection = HostConnection(alias: alias, cache: HostCache(alias: alias, root: box.root.appendingPathComponent("cache"))) {
                MainActor.assumeIsolated {
                    wire.dials += 1
                    let transport = FlapTransport(DaemonTransport(path: path, grant: grant), wire)
                    wire.live = transport
                    return transport
                }
            }
            connection.backoff = [.milliseconds(10)]
            var syncBox = try #require(SyncBox.ssh(alias))
            syncBox.pipe = SyncBox.PipeLink(usable: { true }, eCommand: {
                wire.pipes += 1
                return "/usr/bin/false"
            })
            sync = try #require(HostSync(
                pair: SyncPair(mac: mac.path, alias: alias, box: box.folder.path), connection: connection, box: syncBox,
                root: box.root.appendingPathComponent("cache"), defaults: UserDefaults(suiteName: "kflap-\(UUID().uuidString)")!))
            sync.stableAfter = stableAfter
            // No SSH master to a box that isn't there: rounds go straight to the stand-in.
            sync.heldConnection = false
            sync.runRsync = { arguments, _ in
                await MainActor.run { wire.rsyncs += 1 }
                Self.copy(arguments, alias: alias)
                return SyncProcess.Output(status: 0, out: "", err: "")
            }
        }

        /// rsync as a round runs it, between two folders of this Mac: each file its `--files-from`
        /// names, from the source folder to the destination's, times kept (`-a`); the box's side
        /// is `alias:'path'`. A pull that copied nothing would leave the Mac's old copy, and the
        /// round's own echo (the pulled file's quarantine mark) would push it back.
        nonisolated static func copy(_ arguments: [String], alias: String) {
            guard arguments.count >= 2, let list = arguments.first(where: { $0.hasPrefix("--files-from=") }),
                let names = try? String(contentsOfFile: String(list.dropFirst("--files-from=".count)), encoding: .utf8)
            else { return }
            func folder(_ spec: String) -> URL {
                var path = spec.hasPrefix(alias + ":") ? String(spec.dropFirst(alias.count + 1)) : spec
                if path.count >= 2, path.hasPrefix("'"), path.hasSuffix("'") { path = String(path.dropFirst().dropLast()) }
                return URL(fileURLWithPath: path)
            }
            let (from, to) = (folder(arguments[arguments.count - 2]), folder(arguments[arguments.count - 1]))
            for name in names.split(separator: "\n").map(String.init) where !name.isEmpty {
                let (source, target) = (from.appendingPathComponent(name), to.appendingPathComponent(name))
                guard FileManager.default.fileExists(atPath: source.path) else { continue }
                try? FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? FileManager.default.removeItem(at: target)
                try? FileManager.default.copyItem(at: source, to: target)
            }
        }

        /// Linked, and the first whole round done.
        func link(settle settles: Bool = true) async {
            connection.retain()
            sync.start()
            #expect(await until { self.sync.rounds >= 1 && self.sync.wholeLists == 1 })
            if settles { await settle() }
        }

        /// The Mac's watch drained: FSEvents gives a stream's events in order, and one from
        /// writing the files above can still come after the watch began (a round of its own). A
        /// mark made now (an ignored name, never synced) is heard only after all of them; then the
        /// sync is idle.
        func settle() async {
            let mark = "settle-\(UUID().uuidString.prefix(8)).tmp"
            var heard = false
            sync.macHeard = { paths in if paths.contains(mark) { heard = true } }
            defer { sync.macHeard = nil }
            try? Data().write(to: mac.appendingPathComponent(mark))
            #expect(await until { heard && self.sync.idle }, "\(state)")
        }

        /// The network drops the link, and it's back (dialled again at once: the connection's own
        /// backoff, which waits longer after quick drops in a row, is another test's).
        func flap() async {
            let dials = wire.dials
            wire.live?.drop()
            #expect(await until { !self.connection.isOnline })
            connection.retry()
            #expect(await until { self.wire.dials > dials && self.connection.isOnline })
        }

        /// What the sync did, for a failure's message.
        var state: String {
            "rounds \(sync.rounds) rsyncs \(wire.rsyncs) lists \(sync.wholeLists) resumes \(sync.resumes) dials \(wire.dials) pipes \(wire.pipes) notice \(sync.notice ?? "-")"
        }

        func finish() {
            sync.stop()
            connection.release()
            box.host.stop()
            try? FileManager.default.removeItem(at: box.root)
        }
    }

    /// The Mac is back before the box hears its last link end: the watch is handed over from that
    /// link, and a change it sent there (lost) comes again.
    @Test func aWatchStillOnTheDroppedLinkIsHandedOverWithWhatItLost() async throws {
        let rig = try Rig(files: 50)
        defer {
            for stale in rig.wire.stale { stale.close() }
            rig.finish()
        }
        rig.connection.backoff = [.milliseconds(900)]
        await rig.link()
        rig.wire.live?.drop(boxSees: false)
        #expect(await until { !rig.connection.isOnline })
        // Changed on the box: told to the dropped link, which nobody reads.
        try Data("let x7 = 77\n".utf8).write(to: rig.box.folder.appendingPathComponent("src/module-0/file-7.swift"))
        #expect(await until { rig.connection.isOnline && rig.sync.resumes == 1 })
        #expect(rig.box.host.parkedSyncs.isEmpty)
        #expect(await until { rig.wire.rsyncs >= 1 }, "\(rig.state)")
        #expect(rig.sync.wholeLists == 1, "\(rig.state)")
    }

    @Test func aDropTakesTheBoxsWatchUpAgainWithNoListNoRoundNoPipe() async throws {
        let rig = try Rig(files: 400)
        defer { rig.finish() }
        await rig.link()
        let first = rig.wire.bytesIn
        #expect(rig.sync.syncBytes > 400 * 40, "the whole list: \(rig.sync.syncBytes) bytes")
        let listBytes = rig.sync.syncBytes
        for _ in 0..<5 {
            let resumes = rig.sync.resumes
            await rig.flap()
            #expect(await until { rig.sync.resumes == resumes + 1 }, "\(rig.state)")
        }
        // Five drops: five watches taken up, no list again (so no whole round), no rsync, no pipe.
        // (Rounds aren't counted: the Mac's own folder events from setting the files up can come
        // late and run one with nothing to move.)
        #expect(rig.wire.dials == 6, "\(rig.state)")
        #expect(rig.sync.wholeLists == 1, "\(rig.state)")
        #expect(rig.wire.rsyncs == 0 && rig.wire.pipes == 0, "\(rig.state)")
        let perDrop = (rig.sync.syncBytes - listBytes) / 5
        #expect(perDrop < 200, "a taken-up watch costs \(perDrop) bytes of sync (the link \((rig.wire.bytesIn - first) / 5)); the list was \(listBytes)")
    }

    @Test func aBoxChangeDuringTheDropComesWhenTheWatchIsTakenUp() async throws {
        let rig = try Rig(files: 50)
        defer { rig.finish() }
        await rig.link()
        let changed = rig.box.folder.appendingPathComponent("src/module-0/file-3.swift")
        rig.wire.live?.drop()
        #expect(await until { !rig.connection.isOnline })
        // While the Mac is away: the box's watch, kept, sees it.
        try Data("let x3 = 33\n".utf8).write(to: changed)
        #expect(await until { rig.connection.isOnline && rig.sync.resumes == 1 })
        // It comes as a change, and is pulled: no list.
        #expect(await until { rig.wire.rsyncs >= 1 }, "\(rig.state)")
        #expect(rig.sync.wholeLists == 1, "\(rig.state)")
    }

    @Test func aWatchTheBoxDidntKeepIsListedOnceTheLinkHolds() async throws {
        let rig = try Rig(files: 100, stableAfter: .milliseconds(600))
        defer { rig.finish() }
        await rig.link()
        // The box lets its kept watches go (as when it restarted, or one overflowed), before the
        // Mac is back.
        rig.connection.backoff = [.milliseconds(400)]
        rig.wire.live?.drop()
        #expect(await until { !rig.connection.isOnline })
        #expect(await until { !rig.box.host.parkedSyncs.isEmpty })
        for watch in rig.box.host.parkedSyncs.values { watch.stop() }
        rig.box.host.parkedSyncs = [:]
        rig.connection.backoff = [.milliseconds(10)]
        #expect(await until { rig.connection.isOnline })
        // Drops again inside the wait, twice: nothing listed for them.
        await rig.flap()
        await rig.flap()
        #expect(rig.sync.wholeLists == 1)
        // The link holds: one whole list, one round.
        #expect(await until { rig.sync.wholeLists == 2 && rig.sync.rounds >= 2 }, "\(rig.state)")
        #expect(rig.wire.rsyncs == 0 && rig.wire.pipes == 0)
    }

    /// An older Mac (no `watch` in its `sync.watch`): its watch ends with its link, as before.
    @Test func anOlderMacsWatchIsntKept() async throws {
        let rig = try BoxRig()
        defer {
            rig.host.stop()
            try? FileManager.default.removeItem(at: rig.root)
        }
        let connection = rig.connection()
        connection.retain()
        defer { connection.release() }
        #expect(await until { connection.isOnline })
        let result = await connection.command { HostWire.syncWatch(id: $0, folder: rig.folder.path) }
        #expect(result.ok)
        connection.release()
        #expect(await until { !connection.isOnline })
        #expect(rig.host.parkedSyncs.isEmpty)
        // And one naming a watch the box never kept is told so, with no list started.
        connection.retain()
        #expect(await until { connection.isOnline })
        let gone = await connection.command { HostWire.syncWatch(id: $0, folder: rig.folder.path, watch: "nope") }
        #expect(!gone.ok && gone.code == .goneWatch)
    }
}
