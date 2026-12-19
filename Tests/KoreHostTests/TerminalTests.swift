import Foundation
import KoreTrust
import Testing

@testable import KoreHost
@testable import LinkProtocol

@Suite("kore-host terminals", .serialized)
@MainActor
struct TerminalTests {
    @MainActor private final class Rig {
        let rig: HostRig
        let store: GrantStore
        var client: Client!
        var grant: Grant!

        init() throws {
            rig = try HostRig()
            try rig.host.start()
            rig.host.terminals.base = ["HOME": rig.root.path, "PATH": "/usr/bin:/bin", "PS1": "$ "]
            store = GrantStore(rig.paths.grants)
        }

        func connect(_ name: String = "mac", control: GrantControl = .full) async throws {
            grant = try store.load(name) ?? store.allow(name, control: control, socket: rig.paths.socket)
            client = try Client(rig.paths.socket)
            try await until { !self.client.got.isEmpty }
            client.hello(grant: grant)
            try await until { self.client.got.count >= 3 }
        }

        func send<T: Encodable>(_ value: T) { client.socket.send(StreamWire.encode(value)) }

        func results() -> [PtyResult] {
            client.raws.filter { StreamWire.type($0) == "result" }.compactMap { try? JSONDecoder().decode(PtyResult.self, from: $0) }
        }

        func result(_ id: String) async throws -> PtyResult {
            try await until { self.results().contains { $0.id == id } }
            return results().first { $0.id == id }!
        }

        func outputs(_ ptyId: String) -> [PtyOutput] {
            client.raws.filter { StreamWire.type($0) == PtyOutput.type }.compactMap { try? JSONDecoder().decode(PtyOutput.self, from: $0) }
                .filter { $0.ptyId == ptyId }
        }

        func text(_ ptyId: String) -> String {
            String(decoding: outputs(ptyId).compactMap(\.bytes).reduce(Data(), +), as: UTF8.self)
        }

        func open(_ id: String, cols: Int = 80, rows: Int = 24) async throws -> String {
            send(PtyOpen(id: id, cwd: rig.folder.path, cols: cols, rows: rows, shell: "/bin/sh"))
            let result = try await result(id)
            #expect(result.ok, "\(result.message ?? "")")
            return result.ptyId ?? ""
        }

        func type(_ ptyId: String, _ text: String) { send(PtyInput(ptyId: ptyId, data: Data(text.utf8))) }

        func finish() { rig.finish() }
    }

    @Test func aShellEchoesResizesAndSaysItsExit() async throws {
        let rig = try Rig()
        defer { rig.finish() }
        try await rig.connect()
        let pty = try await rig.open("o1")
        #expect(rig.results().first?.shell == "sh")
        rig.type(pty, "echo h''i\r")
        try await until { rig.text(pty).contains("hi\r\n") }
        rig.type(pty, "pwd\r")
        try await until { rig.text(pty).contains("/work\r\n") }
        rig.send(PtyResize(ptyId: pty, cols: 101, rows: 33))
        rig.type(pty, "stty size\r")
        try await until { rig.text(pty).contains("33 101") }
        let outputs = rig.outputs(pty)
        for (a, b) in zip(outputs, outputs.dropFirst()) { #expect(b.seq == a.seq + Int64(a.bytes?.count ?? 0)) }
        rig.type(pty, "exit 3\r")
        try await until { rig.client.raws.contains { StreamWire.type($0) == PtyExit.type } }
        let exit = rig.client.raws.first { StreamWire.type($0) == PtyExit.type }.flatMap { try? JSONDecoder().decode(PtyExit.self, from: $0) }
        #expect(exit == PtyExit(ptyId: pty, code: 3))
        try await until { rig.rig.host.terminals.count == 0 }
    }

    @Test func aReattachReplaysWhatTheShellWroteMeanwhile() async throws {
        let rig = try Rig()
        defer { rig.finish() }
        try await rig.connect()
        let pty = try await rig.open("o1")
        rig.type(pty, "echo fir''st\r")
        try await until { rig.text(pty).contains("first\r\n") }
        let stood = rig.outputs(pty).last.map { $0.seq + Int64($0.bytes?.count ?? 0) } ?? 0
        rig.type(pty, "sleep 0.3; echo sec''ond\r")
        try await until { !rig.text(pty).isEmpty }
        rig.client.socket.close()
        try await until { rig.rig.host.terminals.kept(pty).contains("second\r\n") }
        #expect(rig.rig.host.terminals.count == 1)

        try await rig.connect()
        rig.send(PtyAttach(id: "a1", ptyId: pty, after: stood))
        #expect(try await rig.result("a1").ok)
        try await until { rig.text(pty).contains("second\r\n") }
        #expect(rig.outputs(pty).first?.reset == nil)
        #expect(rig.outputs(pty).first?.seq == stood)
        #expect(!rig.text(pty).contains("first\r\n"))

        rig.client.socket.close()
        try await rig.connect()
        rig.send(PtyAttach(id: "a2", ptyId: pty, after: nil, cols: 90, rows: 20))
        #expect(try await rig.result("a2").ok)
        try await until { rig.text(pty).contains("second\r\n") }
        #expect(rig.outputs(pty).first?.reset == true)
        #expect(rig.text(pty).contains("first\r\n"))
        rig.type(pty, "stty size\r")
        try await until { rig.text(pty).contains("20 90") }

        rig.send(PtyAttach(id: "a3", ptyId: "pnope", after: 0))
        #expect(try await rig.result("a3").gone == true)
        rig.send(PtyClose(ptyId: pty))
        try await until { rig.rig.host.terminals.count == 0 && rig.rig.host.terminals.reaping == 0 }
    }

    @Test func anUpdateWaitsWhileAShellRunsSomethingEvenLeft() async throws {
        let rig = try Rig()
        defer { rig.finish() }
        try await rig.connect()
        let idle = try await rig.open("o0")
        #expect(rig.rig.host.restartBusy() == nil, "an idle shell held the update")
        let pty = try await rig.open("o1")
        rig.type(pty, "sleep 300\r")
        try await until { busy(rig, pty) }
        try await until { HostUpdate.chats(rig.rig.paths)?.terminals == 1 }
        rig.send(UpdateWire.Update(id: "u1", version: "99.0.0", by: "mac"))
        try await until { rig.client.raws.contains { StreamWire.id($0) == "u1" } }
        let answer = rig.client.raws.first { StreamWire.id($0) == "u1" }.flatMap { try? JSONDecoder().decode(UpdateWire.Result.self, from: $0) }
        #expect(answer?.outcome == .busy && answer?.line == "1 terminal is running a command")
        rig.client.socket.close()
        try await until { rig.rig.host.terminals.left(grant: "mac").count == 2 }
        #expect(rig.rig.host.restartBusy() == "1 terminal is running a command")
        rig.rig.host.terminals.stopAll()
        #expect(rig.rig.host.restartBusy() == nil && HostUpdate.chats(rig.rig.paths)?.terminals == 0)
        _ = idle
    }

    @Test func aGoodbyeLeavesItsShellsListedToAttachAgain() async throws {
        let rig = try Rig()
        defer { rig.finish() }
        try await rig.connect()
        let pty = try await rig.open("o1")
        rig.type(pty, "echo fir''st\r")
        try await until { rig.text(pty).contains("first\r\n") }
        rig.client.socket.send(.bye(.quit))
        try await until { rig.client.ended || rig.rig.host.terminals.left(grant: "mac").count == 1 }
        #expect(rig.rig.host.terminals.count == 1)
        #expect(rig.rig.host.terminals.left(grant: "other").isEmpty)
        try await rig.connect()
        rig.send(PtyList(id: "l1"))
        try await until { rig.client.raws.contains { StreamWire.id($0) == "l1" } }
        let listed = try #require(rig.client.raws.first { StreamWire.id($0) == "l1" }.flatMap { try? JSONDecoder().decode(PtyListed.self, from: $0) })
        #expect(listed.ptys.map(\.ptyId) == [pty] && listed.ptys.first?.cwd == rig.rig.folder.path && listed.ptys.first?.shell == "sh")
        rig.send(PtyAttach(id: "a1", ptyId: pty, after: nil))
        #expect(try await rig.result("a1").ok)
        try await until { rig.text(pty).contains("first\r\n") }
        rig.send(PtyList(id: "l2"))
        try await until { rig.client.raws.contains { StreamWire.id($0) == "l2" } }
        #expect(rig.client.raws.first { StreamWire.id($0) == "l2" }.flatMap { try? JSONDecoder().decode(PtyListed.self, from: $0) }?.ptys == [])
        rig.send(PtyClose(ptyId: pty))
        try await until { rig.rig.host.terminals.count == 0 }
    }

    @Test func aRemovedDevicesShellsEndAtOnce() async throws {
        let rig = try Rig()
        defer { rig.finish() }
        let gone = UUID(), live = UUID()
        try await rig.connect("gone")
        let first = try await rig.open("o1")
        rig.rig.host.terminals.rehome("gone", to: gone.uuidString.lowercased())
        try await rig.connect("live")
        let second = try await rig.open("o2")
        rig.rig.host.terminals.rehome("live", to: live.uuidString.lowercased())
        try await rig.connect("plain")
        let third = try await rig.open("o3")
        let record = DeviceRecord(
            id: live, name: "mac", kind: .mac, abilities: [.read, .ask, .run], owner: true, identityKey: SoftwareIdentity().publicKey,
            nodeKeys: ["nodekey:m"], userId: 7, fqdn: "m.", added: Date())
        try DeviceStore(paths: rig.rig.paths).book.update { $0 = [record] }
        rig.rig.host.devicesChanged()
        #expect(rig.rig.host.terminals.count == 2)
        #expect(!rig.rig.host.terminals.ids.contains(first) && rig.rig.host.terminals.ids.contains(second) && rig.rig.host.terminals.ids.contains(third))
        rig.rig.host.terminals.stopAll()
    }

    @Test func aRevokedGrantsShellsEndAtOnce() async throws {
        let rig = try Rig()
        defer { rig.finish() }
        try await rig.connect("legacy")
        let shown = try await rig.open("o1")
        let first = rig.client!
        try await rig.connect("kept")
        let kept = try await rig.open("o2")
        try await rig.connect("legacy")
        let left = try await rig.open("o3")
        rig.client.socket.close()
        try await until { rig.rig.host.terminals.left(grant: "legacy").count == 1 }
        #expect(rig.store.revoke("legacy"))
        rig.rig.host.devicesChanged()
        let ids = rig.rig.host.terminals.ids
        #expect(!ids.contains(shown) && !ids.contains(left) && ids.contains(kept))
        _ = first
        rig.rig.host.terminals.stopAll()
    }

    @Test func aGrantHoldsEightAndAShellNoClientShowsGivesWay() async throws {
        let rig = try Rig()
        defer { rig.finish() }
        try await rig.connect()
        var ids: [String] = []
        for n in 0..<PtyWire.maxPerGrant { ids.append(try await rig.open("o\(n)")) }
        rig.send(PtyOpen(id: "over", cwd: rig.rig.folder.path, cols: 80, rows: 24, shell: "/bin/sh"))
        let over = try await rig.result("over")
        #expect(!over.ok)
        #expect(over.code == .busy)
        rig.client.socket.close()
        try await until { rig.rig.host.terminals.count == PtyWire.maxPerGrant }
        try await rig.connect()
        _ = try await rig.open("again")
        #expect(rig.rig.host.terminals.count == PtyWire.maxPerGrant)
        rig.rig.host.terminals.stopAll()
    }

    private func busy(_ rig: Rig, _ pty: String) -> Bool {
        rig.client.raws.filter { StreamWire.type($0) == PtyState.type }.compactMap { try? JSONDecoder().decode(PtyState.self, from: $0) }
            .last { $0.ptyId == pty }?.busy == true
    }

    @Test func aNinthShellNeverEndsALeftShellThatRunsSomething() async throws {
        let rig = try Rig()
        defer { rig.finish() }
        try await rig.connect()
        var ids: [String] = []
        for n in 0..<PtyWire.maxPerGrant { ids.append(try await rig.open("o\(n)")) }
        rig.type(ids[0], "sleep 300\r")
        try await until { busy(rig, ids[0]) }
        rig.client.socket.close()
        try await until { rig.rig.host.terminals.left(grant: "mac").count == PtyWire.maxPerGrant }
        try await rig.connect()
        _ = try await rig.open("again")
        #expect(rig.rig.host.terminals.ids.contains(ids[0]), "the busy shell gave way")
        #expect(!rig.rig.host.terminals.ids.contains(ids[1]))
        rig.rig.host.terminals.stopAll()
    }

    @Test func aNinthShellIsRefusedWhenEveryLeftShellRunsSomething() async throws {
        let rig = try Rig()
        defer { rig.finish() }
        try await rig.connect()
        var ids: [String] = []
        for n in 0..<PtyWire.maxPerGrant { ids.append(try await rig.open("o\(n)")) }
        for id in ids { rig.type(id, "sleep 300\r") }
        try await until { ids.allSatisfy { busy(rig, $0) } }
        rig.client.socket.close()
        try await until { rig.rig.host.terminals.left(grant: "mac").count == PtyWire.maxPerGrant }
        try await rig.connect()
        rig.send(PtyOpen(id: "over", cwd: rig.rig.folder.path, cols: 80, rows: 24, shell: "/bin/sh"))
        let over = try await rig.result("over")
        #expect(!over.ok && over.code == .busy)
        #expect(over.message == "\(PtyWire.maxPerGrant) terminals are open on this box, each running something.")
        #expect(Set(rig.rig.host.terminals.ids) == Set(ids))
        rig.rig.host.terminals.stopAll()
    }

    @Test func onlyAFullGrantGetsAShellAndOnlyInAServedFolder() async throws {
        let rig = try Rig()
        defer { rig.finish() }
        try await rig.connect("act", control: .act)
        rig.send(PtyOpen(id: "a", cwd: rig.rig.folder.path, cols: 80, rows: 24))
        #expect(try await rig.result("a").code == .deniedControl)
        rig.client.socket.close()

        try await rig.connect()
        let outside = rig.rig.root.appendingPathComponent("away")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: rig.rig.folder.path + "/out", withDestinationPath: outside.path)
        let asks: [(String, PtyOpen, ResultCode)] = [
            ("outside", PtyOpen(id: "outside", cwd: outside.path, cols: 80, rows: 24), .deniedPath),
            ("link", PtyOpen(id: "link", cwd: rig.rig.folder.path + "/out", cols: 80, rows: 24), .deniedPath),
            ("climb", PtyOpen(id: "climb", cwd: rig.rig.folder.path + "/../away", cols: 80, rows: 24), .deniedPath),
            ("relative", PtyOpen(id: "relative", cwd: "work", cols: 80, rows: 24), .invalid),
            ("size", PtyOpen(id: "size", cwd: rig.rig.folder.path, cols: 0, rows: 24), .invalid),
            ("shell", PtyOpen(id: "shell", cwd: rig.rig.folder.path, cols: 80, rows: 24, shell: "/usr/bin/python3"), .invalid),
        ]
        for (id, ask, code) in asks {
            rig.send(ask)
            let result = try await rig.result(id)
            #expect(!result.ok, "\(id)")
            #expect(result.code == code, "\(id)")
        }
        #expect(rig.rig.host.terminals.count == 0)
        let pty = try await rig.open("mine")
        rig.client.socket.close()
        try await rig.connect("other")
        rig.send(PtyAttach(id: "theirs", ptyId: pty, after: 0))
        #expect(try await rig.result("theirs").gone == true)
        rig.send(PtyClose(ptyId: pty))
        try await Task.sleep(for: .milliseconds(100))
        #expect(rig.rig.host.terminals.count == 1)
        rig.rig.host.terminals.stopAll()
    }

    @Test func noAgentCredentialReachesAShellOrAChild() throws {
        let base = ["PATH": "/usr/bin:/bin", "HOME": "/home/me", "KORE_AGENT_PASS": "chats-pass", "KORE_AGENT_SOCKET": "/run/kore.sock", "KORE_AGENT_CHAT": "c1"]
        let env = HostTerminals.environment(shell: "/bin/sh", cwd: "/home/me", base: base)
        #expect(!env.keys.contains { $0.hasPrefix("KORE_AGENT_") }, "\(env.keys.sorted())")
        #expect(env["PATH"] == "/usr/bin:/bin")
        setenv("KORE_AGENT_PASS", "chats-pass", 1)
        setenv("KORE_AGENT_LATER", "x", 1)
        HostDaemon.dropInheritedAgentCredentials()
        #expect(getenv("KORE_AGENT_PASS") == nil && getenv("KORE_AGENT_LATER") == nil)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        #expect(!out.contains("KORE_AGENT_"), "\(out)")
    }
}
