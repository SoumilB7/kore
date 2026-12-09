import Foundation
import KoreCore
import Testing

@testable import KoreHost
@testable import LinkProtocol
@testable import src

/// 0.3.14, S2 (z-docs/kore-host-replica.md §8): the box's own part of identity, routing and
/// running its chats with no Mac.
extension StreamTests {
    /// F19: a follow never turns the box's own Continue and compaction off; only an older Mac
    /// (no `box-runs`) that drives the chat does, until it lets go.
    @Test func aFollowLeavesContinueAndCompactionToTheBox() async throws {
        let backend = StreamStandIn()
        let (rig, grant, hc) = try rig(backend)
        defer { rig.finish() }
        let current = try await StreamClient(rig, grant: grant, caps: [LinkMessage.Client.boxOpeners, LinkMessage.Client.boxRuns])
        defer { current.close() }
        current.send(ChatFollow(chatId: hc.id, after: nil, log: nil))
        try await until { backend.calls.contains("start") && hc.chat?.automatic == true }
        // Its CLI running, another current Mac follows it: still the box's to run.
        let desk = try GrantStore(rig.paths.grants).allow("desk", control: .full, socket: rig.paths.socket)
        let second = try await StreamClient(rig, grant: desk, caps: [LinkMessage.Client.boxOpeners, LinkMessage.Client.boxRuns])
        defer { second.close() }
        second.send(ChatFollow(chatId: hc.id, after: nil, log: nil))
        try await until { !second.events.isEmpty }
        #expect(hc.chat?.automatic == true)

        let older = try GrantStore(rig.paths.grants).allow("old-laptop", control: .full, socket: rig.paths.socket)
        let old = try await StreamClient(rig, grant: older, caps: nil)
        old.send(ChatFollow(chatId: hc.id, after: nil, log: nil))
        try await until { hc.chat?.automatic == false }
        old.close()
        try await until { hc.chat?.automatic == true }
    }
}

@Suite("kore-host, S2: a box CLI goes before kore-host", .serialized, .ownClock)
struct BoxOOMTests {
    /// F15: a chat's CLI is the OOM killer's first pick over kore-host: its `oom_score_adj` is
    /// raised (written in place, as /proc takes it); a process that's gone is no error.
    @Test func aCLIIsTheOOMKillersFirstPick() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("oom-\(UUID().uuidString.prefix(6))")
        defer { try? FileManager.default.removeItem(at: root) }
        let proc = root.appendingPathComponent("proc/4242")
        try FileManager.default.createDirectory(at: proc, withIntermediateDirectories: true)
        try Data("0\n".utf8).write(to: proc.appendingPathComponent("oom_score_adj"))
        let guardLinux = GuardLinux(root: root.path)
        #expect(guardLinux.preferKilled(4242))
        #expect(try String(contentsOf: proc.appendingPathComponent("oom_score_adj"), encoding: .utf8) == "\(GuardLinux.cliOOMScore)\n")
        #expect(GuardLinux.cliOOMScore > 0)
        #expect(!guardLinux.preferKilled(4243))
    }
}

extension HostToolTests {
    /// F39: a box chat's budgets are the box's alone: a new chat the Mac makes for it counts here,
    /// and past the chat's hour the box refuses the next without asking the Mac.
    @Test func aBoxChatsNewChatsTheMacMakesCountOnTheBox() async throws {
        let made = Made()
        let (rig, grant, hc) = try rig(made)
        defer { rig.finish() }
        let client = try await StreamClient(rig, grant: grant)
        defer { client.close() }
        #expect(try await send(client, hc, "one", arsenal: "own").ok)
        let pass = try #require(hc.chat?.agentPass)
        let socket = rig.paths.agentSocket.path
        for n in 0..<ArsenalRules.newPerHour {
            async let made = ask("kore_new_chat", chat: hc.id, pass: pass, socket: socket, args: ["place": "mac", "text": "hi \(n)"])
            try await until { calls(client).count == n + 1 }
            client.send(BoxToolResult(id: calls(client)[n].id, ok: true, text: "{\"chat\":\"m\(n)\"}"))
            #expect(await made.ok)
        }
        let over = await ask("kore_new_chat", chat: hc.id, pass: pass, socket: socket, args: ["place": "mac", "text": "one more"])
        #expect(!over.ok && over.text.hasPrefix("\(ArsenalRules.newPerHour) new chats an hour at most"), "\(over.text)")
        #expect(calls(client).count == ArsenalRules.newPerHour)
    }
}

extension HostArsenalTests {
    /// F16: a box chat fetches the box's own files on the box, by the Mac's rules: Window its own
    /// folder only, Workspace any folder the box serves; never a secret; a name taken gets "2".
    @Test func aBoxChatFetchesTheBoxsOwnFilesOnTheBox() async throws {
        let made = Made()
        let (rig, hc, _) = try rig(made)
        defer { rig.finish() }
        let me = try caller(rig, hc)
        let socket = rig.paths.agentSocket.path
        try Data("hi".utf8).write(to: rig.folder.appendingPathComponent("notes.txt"))
        rig.host.arsenalSaid("watch", hc)
        #expect(rig.host.tierSaid("own", until: nil, rev: hc.record.arsenalRev, hc) == nil)

        let first = await ask("kore_fetch", me, socket: socket, ["path": "notes.txt"])
        #expect(first.ok, "\(first.text)")
        let inbox = rig.folder.appendingPathComponent(".kore/inbox")
        #expect(try String(contentsOf: inbox.appendingPathComponent("notes.txt"), encoding: .utf8) == "hi")
        #expect(await ask("kore_fetch", me, socket: socket, ["path": "notes.txt"]).ok)
        #expect(FileManager.default.fileExists(atPath: inbox.appendingPathComponent("notes 2.txt").path))
        let secret = await ask("kore_fetch", me, socket: socket, ["path": ".env"])
        #expect(!secret.ok && secret.text == "Not fetched: .env looks like a secret", "\(secret.text)")

        // Another folder the box serves: Workspace's.
        let other = rig.root.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try Data("b".utf8).write(to: other.appendingPathComponent("b.txt"))
        var add = ControlArgs()
        add.path = other.path
        _ = rig.host.apply(.control(.folderAdd, add), id: "f1", control: .full) { _ in }
        #expect(rig.host.config.folders.contains(other.path))
        let window = await ask("kore_fetch", me, socket: socket, ["path": other.appendingPathComponent("b.txt").path])
        #expect(!window.ok && window.text.contains("needs Arsenal's"), "\(window.text)")
        #expect(rig.host.tierSaid("drive", until: nil, rev: hc.record.arsenalRev, hc) == nil)
        #expect(await ask("kore_fetch", me, socket: socket, ["path": other.appendingPathComponent("b.txt").path]).ok)

        // Outside every folder it serves; another device's with no Mac linked.
        let elsewhere = rig.root.appendingPathComponent("elsewhere/c.txt")
        try FileManager.default.createDirectory(at: elsewhere.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("c".utf8).write(to: elsewhere)
        let outside = await ask("kore_fetch", me, socket: socket, ["path": elsewhere.path])
        #expect(!outside.ok && outside.text.contains("is outside"), "\(outside.text)")
        let away = await ask("kore_fetch", me, socket: socket, ["path": "studio:/tmp/x.txt"])
        #expect(!away.ok && away.text == HostDaemon.notConnected, "\(away.text)")
    }
}

extension HostArsenalTests {
    /// F21: the box's `chats.list` has a Mac's shape: who opened each chat (`openedBy`, `mine`)
    /// and the box's windows, the caller's own whole.
    @Test func aBoxChatsListHasTheMacsShape() async throws {
        let made = Made()
        let (rig, hc, target) = try rig(made)
        defer { rig.finish() }
        let me = try caller(rig, hc)
        rig.host.arsenalSaid("own", hc)
        target.setOpener(ArsenalOpener(by: hc.id, turn: nil))
        let listed = await ask("kore_list_chats", me, socket: rig.paths.agentSocket.path)
        #expect(listed.ok, "\(listed.text)")
        let data = Self.data(listed.text)
        let rows = data["chats"] as? [[String: Any]] ?? []
        let helper = try #require(rows.first { $0["id"] as? String == target.id }, "\(rows)")
        #expect(helper["openedBy"] as? String == AgentRefs.short(hc.id) && helper["mine"] as? Bool == true)
        #expect(rows.first { $0["id"] as? String == hc.id }?["mine"] == nil)
        let windows = data["windows"] as? [[String: Any]] ?? []
        #expect(windows.count == 1)
        let window = try #require(windows.first)
        #expect(window["here"] as? Bool == true && (window["folder"] as? String)?.hasPrefix(HostDaemon.boxName + ":") == true)
        #expect(Set(window["tabs"] as? [String] ?? []) == [AgentRefs.short(hc.id), AgentRefs.short(target.id)])
    }
}

extension HostArsenalTests {
    /// F25: Device on a box ends at the earlier of its wall-clock end and the box's own count of
    /// it: a wall clock set back doesn't lengthen it, and the count goes on across a restart.
    @Test func deviceEndsByTheEarlierClock() async throws {
        let made = Made()
        let (rig, hc, _) = try rig(made)
        defer { rig.finish() }
        let mono = HostChat.mono
        let now = HostChat.now
        defer { (HostChat.mono, HostChat.now) = (mono, now) }
        final class Clocks: @unchecked Sendable {
            var ms: Int64 = 1_000_000
            var wall = Date(timeIntervalSince1970: 1_800_000_000)
        }
        let clocks = Clocks()
        HostChat.mono = { ("boot-a", clocks.ms) }
        HostChat.now = { clocks.wall }
        let day: Int64 = 24 * 3600 * 1000
        let until = Int64(clocks.wall.timeIntervalSince1970 * 1000) + day
        #expect(rig.host.tierSaid("device", until: until, rev: hc.record.arsenalRev ?? 0, hc) == nil && hc.arsenal == "device")
        // Twenty hours on, the wall clock set back a day: still Device, by both.
        clocks.ms += 20 * 3600 * 1000
        clocks.wall = clocks.wall.addingTimeInterval(-24 * 3600)
        #expect(!hc.arsenalEnded)
        // A restart in the same boot: the count goes on.
        let back = try #require(HostChat.load(rig.paths.chats.appendingPathComponent(hc.id)))
        let counted: Int64? = back.deviceClock?.spent(at: HostChat.mono())
        #expect(counted == Int64(20 * 3600 * 1000))
        // Past 24 hours by the box's count, the wall clock still a day behind: ended.
        clocks.ms += 4 * 3600 * 1000
        #expect(hc.arsenalEnded && back.arsenalEnded)
    }
}

extension StreamTests {
    /// F40: the box decides its folders' trust: a current Mac says the owner's decision, which
    /// every client sees on the box's window; a Mac from before 0.3.14 (saying its own copy as a
    /// window opens) is refused, saying why, and changes nothing.
    @Test func theBoxDecidesItsFoldersTrust() async throws {
        let (rig, grant, _) = try rig(StreamStandIn())
        defer { rig.finish() }
        let folder = rig.folder.path
        func trust() -> String? { rig.host.windows.first { $0.id == HostDaemon.windowID(folder) }?.trust }
        func said(_ client: StreamClient, _ id: String, on: Bool) async throws -> LinkMessage.Result {
            client.socket.send(.cmd(id: id, .control(.folderTrust, ControlArgs(on: on, path: folder))))
            var found: LinkMessage.Result?
            try await until {
                found = client.frames.lazy.compactMap { data -> LinkMessage.Result? in
                    if case .result(let result)? = try? LinkMessage.decode(data), result.id == id { return result }
                    return nil
                }.first
                return found != nil
            }
            return found!
        }
        let current = try await StreamClient(rig, grant: grant, caps: [LinkMessage.Client.boxOpeners, LinkMessage.Client.deviceIds])
        defer { current.close() }
        // Served before trust, so trusted; the owner restricts it.
        #expect(trust() == "trusted")
        #expect(try await said(current, "t1", on: false).ok && trust() == "restricted")
        // The windows it shows say so, in a delta to every client.
        try await until {
            current.frames.contains { data in
                if case .delta(_, let windows?, _, _, _, _)? = try? LinkMessage.decode(data) { return windows.contains { $0.trust == "restricted" } }
                return false
            }
        }
        let older = try GrantStore(rig.paths.grants).allow("old-laptop", control: .full, socket: rig.paths.socket)
        let old = try await StreamClient(rig, grant: older, caps: nil)
        defer { old.close() }
        let refused = try await said(old, "t2", on: true)
        #expect(!refused.ok && refused.code == .conflict && refused.message == HostDaemon.trustOwnedLine && trust() == "restricted", "\(refused)")
    }
}
