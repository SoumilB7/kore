import Foundation
import Testing

@testable import HostClient

/// 0.3.10, the owner's "sync chats + files broken": every ssh, scp and rsync Kore runs to a box
/// takes the route the tailnet takes now (`BoxSSH`, `SSHTailnetRoute`), as the link does; a
/// stopped one says why in a plain line; a sync paused on an unreachable box goes again by itself.
@Suite("Box SSH: one route for every ssh", .serialized)
@MainActor
struct BoxSSHTests {
    /// This suite's own alias: the route is the process's, and other suites' boxes (`mybox`) run
    /// meanwhile.
    nonisolated static let alias = "routedbox"
    /// Its alias names a box's Tailscale node that's offline; the box is up on its other one.
    /// (Never through Kore's own tailnet: it carries Kore's traffic only, owner 0.3.10b.)
    nonisolated static let route = ["-o", "HostName=100.87.122.76", "-o", "HostKeyAlias=100.91.66.71"]

    func routed<T>(_ body: () async throws -> T) async rethrows -> T {
        let before = BoxSSH.route
        BoxSSH.route = { $0 == Self.alias ? Self.route : before?($0) ?? [] }
        defer { BoxSSH.route = before }
        return try await body()
    }

    @Test func theSyncAndEveryCopyGoOnTheRoute() async throws {
        try await routed {
            let box = try #require(SyncBox.ssh(Self.alias))
            // ssh, Kore's options, then the route, then `--` and the alias.
            #expect(box.ssh == ["/usr/bin/ssh"] + SyncBox.sshOptions + BoxSSH.closed + Self.route)
            #expect(box.shellArgv("true").suffix(3) == ["--", Self.alias, "sh -c 'true' sh"])
            #expect(box.shellArgv("true").contains(Self.route[3]))
            #expect(box.masterArgv(socket: "/s").contains(Self.route[3]))
            // rsync's -e: the route's options in it.
            let e = try #require(box.rsyncOptions(false).last)
            #expect(e.contains("HostKeyAlias=100.91.66.71") && !e.contains("ProxyCommand"))
            // Through the held connection: still routed, the same channel whatever the route.
            let held = box.through(socket: "/sock")
            #expect(held.ssh.suffix(4) == ["-o", "ControlMaster=no", "-o", "ControlPath=/sock"] && held.ssh.contains(Self.route[1]))
            let key = box.channelKey
            BoxSSH.route = { _ in [] }
            #expect(box.ssh == ["/usr/bin/ssh"] + SyncBox.sshOptions + BoxSSH.closed && box.channelKey == key)
        }
    }

    @Test func theAttachSetUpAndKeyScanGoOnTheRouteToo() async {
        await routed {
            let attach = SSHTransport.arguments(alias: Self.alias, grant: "mac")
            // RC6 (LS2-2): the long-lived link forwards no agent and no ports.
            #expect(attach.contains("ForwardAgent=no") && attach.contains("ClearAllForwardings=yes"))
            #expect(attach.starts(with: ["-T"]) && attach.contains(Self.route[3]) && attach.suffix(5) == [Self.alias, SSHTransport.defaultCommand, "attach", "--as", "mac"])
            let ran = await BoxSSH.argv(Self.alias, program: "/bin/ssh", options: ["-T"], ["sh -s"])
            #expect(ran == ["/bin/ssh", "-T"] + BoxSSH.closed + Self.route + ["--", Self.alias, "sh -s"])
            // A typed destination: its user and port before the route, its host after `--`.
            #expect(await BoxSSH.argv("me@box.lan:2222", options: [], ["x"]).suffix(3) == ["--", "box.lan", "x"])
        }
    }

    /// openrsync (macOS's /usr/bin/rsync) hands ssh the route's options.
    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/rsync")))
    func rsyncCarriesTheRoute() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kbs-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let said = dir.appendingPathComponent("argv"), fake = dir.appendingPathComponent("fake ssh")
        try "#!/bin/sh\nfor a in \"$@\"; do printf '%s\\n' \"$a\"; done > '\(said.path)'\nexit 255\n".write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        try await routed {
            let box = try #require(SyncBox.ssh(Self.alias, program: fake.path))
            _ = await SyncProcess.run("/usr/bin/rsync", ["-a"] + box.rsyncOptions(false) + [box.spec("/x/"), dir.appendingPathComponent("to").path + "/"])
            let words = try String(contentsOf: said, encoding: .utf8).split(separator: "\n").map(String.init)
            #expect(words.contains(Self.route[3]), "\(words)")
            #expect(words.contains("HostName=100.87.122.76"))
            // RC6: no agent or port forwarding, whatever the user's config says for the host.
            #expect(words.contains("ForwardAgent=no") && words.contains("ClearAllForwardings=yes"))
        }
    }

    @Test func aStoppedCopySaysWhyPlainly() {
        let rows: [(Int32, String, BoxCopyWords.Why)] = [
            (12, "ssh: connect to host 100.91.66.71 port 22: Operation timed out\nrsync(1234): error: unexpected end of file", .unreachable),
            (255, "ssh: Could not resolve hostname mybox: nodename nor servname provided", .unreachable),
            (255, "ssh: connect to host 10.0.0.2 port 22: Connection refused", .unreachable),
            (255, "me@mybox: Permission denied (publickey).", .keyRefused),
            (255, "Host key verification failed.", .hostKey),
            (127, "sh: rsync: command not found", .noRsync),
            (12, "bash: line 1: rsync: command not found", .noRsync),
            (30, "rsync error: timeout in data send/receive (code 30)", .stalled),
            (11, "rsync: write failed on \"/x\": No space left on device (28)", .full),
            // A full disk as the Mac's openrsync ends on it (Spawn's last lines, " | "-joined): the
            // box's words first, then the connection's end, which must not read as unreachable.
            (1, "rsync: write failed on \"/x/.proj\": No space left on device (28) | rsync(4102): error: unexpected end of file", .full),
            (11, "rsync: [receiver] write failed on \"/x/a\": No space left on device (28) | rsync error: error in file IO (code 11) at receiver.c(381) [receiver=3.2.7] | rsync(4102): error: unexpected end of file", .full),
            (12, "rsync: write failed on \"/x\": Disk quota exceeded (122) | rsync(1): error: connection closed", .full),
            (23, "rsync: open \"/x\" failed: Permission denied (13)", .permission),
            (2, "rsync: protocol version mismatch", .other(2)),
        ]
        for (status, said, why) in rows { #expect(BoxCopyWords.why(status: status, said: said) == why, "\(status) \(said)") }
        #expect(BoxCopyWords.line(status: 12, said: rows[0].1, box: "mybox") == "mybox can't be reached over SSH right now")
        // A pipe's failures (KoreNet) never name SSH; rsync's own line follows the helper's.
        let pipes: [(String, BoxCopyWords.Why, String)] = [
            ("kore pipe: the pipe ended: closed\nrsync(1): error: unexpected end of file", .pipeBroke, "mybox can't be reached right now"),
            ("kore pipe: no pipe to the box right now\nrsync: error: unexpected end of file", .pipeBroke, "mybox can't be reached right now"),
            ("kore pipe: this Mac's access to the box was revoked", .revoked, "mybox no longer lets this Mac in"),
            ("kore pipe: Two copies to this box are running already; it takes the next when one ends.", .busy, "two copies with mybox are running already"),
        ]
        for (said, why, line) in pipes {
            #expect(BoxCopyWords.why(status: 255, said: said) == why && BoxCopyWords.line(status: 255, said: said, box: "mybox") == line)
            #expect(!line.contains("SSH"))
        }
        #expect(BoxCopyWords.waitsForRoute(.busy) && BoxCopyWords.waitsForRoute(.pipeBroke) && !BoxCopyWords.waitsForRoute(.revoked))
        #expect(BoxCopyWords.line(.noRsync, box: "mybox") == "rsync isn't installed on mybox")
        #expect(BoxCopyWords.waitsForRoute(.unreachable) && BoxCopyWords.waitsForRoute(.stalled) && !BoxCopyWords.waitsForRoute(.hostKey))
    }

    /// No ssh or rsync to a box is built outside `BoxSSH`: the route can't drift again.
    @Test func everySSHToABoxGoesThroughBoxSSH() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let sources = root.appendingPathComponent("Sources")
        let walk = try #require(FileManager.default.enumerator(atPath: sources.path))
        var found: [String: String] = [:]
        while let path = walk.nextObject() as? String {
            guard path.hasSuffix(".swift"), !path.hasPrefix("KoreStorylines/"), !path.hasPrefix("korenet-rig/"), !path.hasPrefix("korenet-e2e/") else { continue }
            found[path] = try String(contentsOf: sources.appendingPathComponent(path), encoding: .utf8)
        }
        #expect(found.count > 100)
        // The route is read only by BoxSSH (and its own file).
        let routeReaders = found.filter { $0.value.contains("SSHTailnetRoute.options(") }.keys.sorted()
        #expect(routeReaders == ["HostClient/BoxSSH.swift"], "\(routeReaders)")
        // An alias's options are put in an ssh line only by BoxSSH; elsewhere only for `ssh -G`.
        for (path, text) in found where path != "HostClient/BoxSSH.swift" {
            for line in text.split(separator: "\n") where line.contains("address?.options") || line.contains("address.options") {
                #expect(line.contains("\"-G\"") || line.contains("hostName") || path == "HostClient/SSHTailnetRoute.swift", "\(path): \(line)")
            }
        }
        // Every rsync to a box takes its -e from SyncBox (BoxSSH's words).
        for (path, text) in found where text.contains("\"/usr/bin/rsync\"") {
            #expect(text.contains("rsyncOptions(") || text.contains("runRsync"), "\(path) runs rsync without SyncBox's -e")
        }
        // Only HostSync makes a SyncBox.
        let makers = found.filter { $0.value.contains("SyncBox(alias:") }.keys.sorted()
        #expect(makers == ["HostClient/HostSync.swift"], "\(makers)")
    }
}
