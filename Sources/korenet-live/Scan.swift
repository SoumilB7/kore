// korenet-live's KoreNet-only rows (the owner, 2026-11-30: KoreNet carries Kore traffic only).
// From the suite's own tailnet node: every TCP port of the box's Kore node and of this Mac's, only
// Kore's own (47470) open; and a client that isn't Kore on 47470 is closed in the pre-auth window
// with nothing said but the box's first challenge. The scans dial from a node whose helper dials
// any port (0.3.10's, on a copy of the suite's node's state while its KoreNet is off): this Mac's
// build of kore-tailnet dials only Kore's port, which the scan reports as not run.
#if os(macOS)
import Darwin
import Foundation
import HostClient
import KoreNet
import Tailnet

/// A TCP scan of `address` over the tailnet: the open ports, and how many dials the scanner's own
/// helper refused (it dials only Kore's port) or ran out of time.
struct PortScan: Sendable {
    var open: [UInt16] = []
    var refusedHere = 0
    var timedOut = 0
    var took = 0.0

    static func run(_ tailnet: any Tailnet, _ address: String, workers: Int = 128, waitMs: Int = 3000) -> PortScan {
        let dialer: any Tailnet = (tailnet as? TailnetSidecar).map { TailnetSidecar(path: $0.path, answerWait: waitMs) } ?? tailnet
        let tally = Tally()
        let start = Date()
        let group = DispatchGroup()
        for _ in 0..<workers {
            group.enter()
            // Threads of their own: each dial blocks for its answer.
            Thread {
                defer { group.leave() }
                while let port = tally.take() {
                    do {
                        Sockets.closeFD(try dialer.dial(address, port: port))
                        tally.note { $0.open.append(port) }
                    } catch {
                        let said = "\(error)"
                        if said.contains("Kore's port") {
                            tally.note { $0.refusedHere += 1 }
                        } else if said.contains("timed out") || said.contains("timeout") {
                            tally.note { $0.timedOut += 1 }
                        }
                    }
                }
            }.start()
        }
        group.wait()
        var scan = tally.read()
        scan.took = Date().timeIntervalSince(start)
        scan.open.sort()
        return scan
    }

    /// The scan's ports to come and what it found, shared by its threads.
    final class Tally: @unchecked Sendable {
        private let lock = NSLock()
        private var next: UInt32 = 1
        private var scan = PortScan()

        func take() -> UInt16? {
            lock.lock()
            defer { lock.unlock() }
            guard next <= 65535 else { return nil }
            next += 1
            return UInt16(next - 1)
        }

        func note(_ change: (inout PortScan) -> Void) {
            lock.lock()
            change(&scan)
            lock.unlock()
        }

        func read() -> PortScan {
            lock.lock()
            defer { lock.unlock() }
            return scan
        }
    }

    /// The row's verdict: only Kore's port open.
    func verdict(_ what: String) -> Verdict {
        let ports = open.isEmpty ? "none" : open.map(String.init).joined(separator: ",")
        let detail = "\(what): open \(ports) · \(timedOut) timed out · " + String(format: "%.1fs", took)
        if refusedHere > 0 { return .skip("the suite's own kore-tailnet dials only Kore's port (\(refusedHere) refused): run with an older helper to scan") }
        return open == [NetListener.port] ? .pass(detail) : .fail(detail)
    }
}

/// What a client that isn't Kore gets on 47470: the bytes it was sent before the close, and how
/// long the close took (nil when it didn't come within `within`).
struct Stranger: Sendable {
    var got = Data()
    var closedAfter: Double?

    static func probe(_ tailnet: any Tailnet, _ address: String, _ bytes: Data, within: Double = 4) -> Stranger {
        var out = Stranger()
        guard let fd = try? tailnet.dial(address, port: NetListener.port) else { return out }
        defer { Sockets.closeFD(fd) }
        var on: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let start = Date()
        _ = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        var buffer = [UInt8](repeating: 0, count: 16 << 10)
        while Date().timeIntervalSince(start) < within {
            var poll = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard Darwin.poll(&poll, 1, 100) > 0 else { continue }
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n <= 0 {
                out.closedAfter = Date().timeIntervalSince(start)
                return out
            }
            out.got.append(contentsOf: buffer[0..<n])
        }
        return out
    }

    /// The frames that came, by their `t` (a control frame's JSON) or what they were instead.
    var frames: [String] {
        var said: [String] = [], at = 0
        while got.count - at >= NetFrame.headerSize {
            let length = got[at..<at + 4].reduce(0) { $0 << 8 | Int($1) }
            let stream = got[at + 6..<at + 10].reduce(0) { $0 << 8 | Int($1) }
            guard got.count - at - NetFrame.headerSize >= length else { break }
            let payload = got.subdata(in: at + NetFrame.headerSize..<at + NetFrame.headerSize + length)
            let object = try? JSONSerialization.jsonObject(with: payload) as? [String: Any]
            let t = (object?["t"] as? String).map { $0 + ((object?["reason"] as? String).map { " " + $0 } ?? "") } ?? "\(length) bytes"
            said.append(stream == 0 ? t : "stream \(stream): \(t)")
            at += NetFrame.headerSize + length
        }
        if at < got.count { said.append("\(got.count - at) bytes, not a frame") }
        return said
    }

    /// Nothing, or the box's challenge, then at most its `bye` as it closes: no welcome, no answer.
    var onlyAChallenge: Bool {
        let said = frames
        guard let first = said.first else { return true }
        return first == "challenge" && said.count <= 2 && said.dropFirst().allSatisfy { $0.hasPrefix("bye") }
    }
}

/// NK1's four strangers: garbage, an HTTP request, a TLS ClientHello, a frame over the pre-auth cap.
func strangers() -> [(name: String, bytes: Data)] {
    var garbage = Data(count: 64)
    garbage.withUnsafeMutableBytes { arc4random_buf($0.baseAddress, 64) }
    var random = Data(count: 32)
    random.withUnsafeMutableBytes { arc4random_buf($0.baseAddress, 32) }
    // TLS 1.2 ClientHello: one suite (TLS_AES_128_GCM_SHA256), no compression, no extensions.
    let body = Data([3, 3]) + random + Data([0, 0, 2, 0x13, 0x01, 1, 0, 0, 0])
    let handshake = Data([1, 0, 0, UInt8(body.count)]) + body
    let hello = Data([0x16, 3, 1, 0, UInt8(handshake.count)]) + handshake
    // 5000 bytes, header included: past the 4 KB one frame a stranger may send.
    let payload = 5000 - NetFrame.headerSize
    let big = Data([0, 0, UInt8(payload >> 8), UInt8(payload & 0xff), 0, 0, 0, 0, 0, 0]) + Data(repeating: 0x7b, count: payload)
    return [("garbage", garbage), ("http", Data("GET / HTTP/1.1\r\nHost: x\r\n\r\n".utf8)), ("tls", hello), ("frame5000", big)]
}

/// This Mac's Kore node on the tailnet: `KORE_LIVE_MAC_NODE` by its name, else the one other
/// online macOS node that isn't a box.
@MainActor func macNode(_ live: Live, box: BoxPhone.Facts) -> TailnetStatus.Peer? {
    let peers = (live.net.status?.peers ?? []).filter { $0.online && !box.box.nodeKeys.contains($0.publicKey) }
    if let name = env["KORE_LIVE_MAC_NODE"], !name.isEmpty { return peers.first { $0.hostName == name } }
    let macs = peers.filter { $0.os == "macOS" }
    return macs.count == 1 ? macs[0] : nil
}

/// The scanning node: the suite's own node's state (a copy) under a helper that dials any port
/// (`KORE_LIVE_SCAN_HELPER`, 0.3.10's), while the suite's KoreNet is off; nil, and why, if it
/// doesn't come up with the box in view.
func scanner(node: URL, name: String, helper: URL, box: Set<String>) -> (sidecar: NetSidecar?, why: String) {
    let fm = FileManager.default
    let folder = node.appendingPathComponent("scan", isDirectory: true)
    try? fm.removeItem(at: folder)
    do {
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.copyItem(at: node.appendingPathComponent("own/state"), to: folder.appendingPathComponent("state"))
    } catch { return (nil, "no copy of the node's state: \(error)") }
    let sealed = (try? String(contentsOf: node.appendingPathComponent("own.key"), encoding: .utf8)).flatMap { Data(base64Encoded: $0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    guard let key = sealed, key.count == 32 else { return (nil, "no node key") }
    let sidecar: NetSidecar
    do { sidecar = try NetSidecar.start(helper: helper, folder: folder, key: key, arguments: ["-hostname", name], within: 30) } catch { return (nil, "didn't start: \(error)") }
    let end = Date().addingTimeInterval(90)
    while Date() < end {
        if let status = try? sidecar.tailnet.status(), status.backendState == .running, status.peers.contains(where: { box.contains($0.publicKey) && $0.online }) {
            return (sidecar, "")
        }
        Thread.sleep(forTimeInterval: 1)
    }
    sidecar.stop()
    return (nil, "not running with the box in view in 90 s")
}

@MainActor
func scanCases(_ suite: Suite, _ live: Live, alias: String) async {
    phase("korenet-only")
    // NK1 on the suite's own node (this Mac's build of kore-tailnet: Kore's port only).
    await suite.run("NK1", "net-safety", "a client that isn't Kore on 47470 (garbage, HTTP, TLS, a 5000-byte frame): closed in 2 s, nothing said but the challenge (and its bye)", owner: "Remote", within: 300) {
        guard let facts = phoneFacts(live, alias) else { return .fail("no facts for a dial: " + live.describe(alias)) }
        // The box takes a few connections a minute from one source: two a minute here, a minute
        // first (the phone's link) and a minute after (the scans' and the restore's dials).
        var seen: [String] = [], wrong: [String] = []
        for (i, stranger) in strangers().enumerated() {
            if i % 2 == 0 { try? await Task.sleep(for: .seconds(61)) }
            let got = await Task.detached { Stranger.probe(facts.tailnet, facts.address, stranger.bytes) }.value
            let took = got.closedAfter.map { String(format: "%.2fs", $0) } ?? "open"
            seen.append("\(stranger.name) \(took) \(got.got.count)B [\(got.frames.joined(separator: ", "))]")
            if (got.closedAfter ?? 99) > 2.5 { wrong.append("\(stranger.name) not closed in time (\(took))") }
            if !got.onlyAChallenge { wrong.append("\(stranger.name) was answered: \(got.frames.joined(separator: ", "))") }
        }
        try? await Task.sleep(for: .seconds(61))
        return wrong.isEmpty ? .pass(seen.joined(separator: " · ")) : .fail(wrong.joined(separator: "; ") + " · " + seen.joined(separator: " · "))
    }
    // The scans: from a node that dials any port, this run's node's own state under 0.3.10's
    // helper while the suite's KoreNet is off (this Mac's build dials only Kore's port).
    guard let facts = phoneFacts(live, alias) else {
        for id in ["PS1", "PS2"] { await suite.run(id, "net-safety", "a full TCP scan", owner: "Remote") { .fail("no facts: " + live.describe(alias)) } }
        return
    }
    let mac = macNode(live, box: facts)
    let helper = env["KORE_LIVE_SCAN_HELPER"].map { URL(fileURLWithPath: $0) }
    var node: NetSidecar?
    var why = "KORE_LIVE_SCAN_HELPER not given"
    if let helper {
        live.net.set(false)
        _ = await until(20, { live.net.state != .sidecar })
        try? await Task.sleep(for: .seconds(2))
        let keys = Set(facts.box.nodeKeys), folder = live.node, name = live.nodeName
        (node, why) = await Task.detached { scanner(node: folder, name: name, helper: helper, box: keys) }.value
    }
    await suite.run("PS1", "net-safety", "every TCP port of the box's Kore node, from a node that dials any port: only 47470 open", owner: "Remote", within: 600) {
        guard let node else { return .fail("no scanning node: " + why) }
        let tailnet = node.tailnet, address = facts.address
        return await Task.detached { PortScan.run(tailnet, address) }.value.verdict("the box")
    }
    await suite.run("PS2", "net-safety", "every TCP port of this Mac's Kore node (the tip's helper, a phone allowed): only 47470 open", owner: "Arsenal") {
        // The scanning node is this run's own identity (one browser sign-in), so the suite's node
        // can't be up beside it to be scanned; the other Mac node is the owner's installed Kore.
        .skip("not run: the scans' node is the suite's own identity (no second sign-in); the only other Mac node is the installed Kore \(mac.map { $0.hostName } ?? "-"), not the tip's helper")
    }
    node?.stop()
    try? FileManager.default.removeItem(at: live.node.appendingPathComponent("scan", isDirectory: true))
    if helper != nil {
        live.net.set(true)
        await suite.run("PS9", "net-safety", "the suite's KoreNet back on after the scans: the link back for restore", owner: "Arsenal", within: 120) {
            if let took = await until(60, { live.onNet(alias) }) { return .pass(String(format: "back in %.1fs", took)) }
            let read = await until(50, {
                live.net.readStatus()
                return live.onNet(alias)
            })
            return read.map { .pass(String(format: "back %.1fs after a status read", $0)) } ?? .fail("not back: " + live.describe(alias))
        }
    }
}
#endif
