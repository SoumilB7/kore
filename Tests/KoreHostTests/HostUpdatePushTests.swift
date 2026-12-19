import CryptoKit
import Foundation
import KoreNet
import KoreTrust
import Tailnet
import Testing

@testable import KoreHost
@testable import LinkProtocol
@testable import src

@Suite("box updates from a Mac", .serialized)
@MainActor
struct HostUpdatePushTests {
    func up(_ rig: NetRig, _ device: Device) async throws -> Dialled {
        let dialled = try rig.dial(device, route: .tailnet, whois: nil)
        try await dialled.until { dialled.types.contains("snapshot") || dialled.closed != nil }
        #expect(dialled.up, "\(dialled.closed ?? "")")
        return dialled
    }

    func results(_ dialled: Dialled) -> [UpdateWire.Result] { dialled.decoded(UpdateWire.Result.self).filter { $0.t == UpdateWire.result } }

    @Test func aFullMacKeepsTheBoxAndAFailedUpdateIsAnswered() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let host = rig.rig.host
        host.updateAsset = "kore-host-linux-x86_64.xz"
        var spawned: [[String]] = []
        host.updateSpawn = { arguments, out in
            spawned.append(arguments)
            return HostDaemon.spawnDetached("/bin/sh", ["-c", "echo 'update: 0.2.3 → 99.0.0'; echo \"error: can't reach github.com\"; exit 1"], out: out)
        }
        let mac = Device("mac")
        try rig.allow(mac)
        let dialled = try await up(rig, mac)
        #expect(host.welcome(control: .full).caps.contains(UpdateWire.cap))
        #expect(!host.welcome(control: .act).caps.contains(UpdateWire.cap))

        try dialled.send(UpdateWire.Keep(on: true, by: "Soumil's MacBook Air"))
        try await dialled.until { UpdateState.load(rig.rig.paths).keptBy != nil }
        #expect(UpdateState.load(rig.rig.paths).rows(current: HostVersion.string, now: rig.clock.now).first! == ("update", "kept up to date by Soumil's MacBook Air"))

        try dialled.send(UpdateWire.Update(id: "u1", version: "0.0.1", by: "Soumil's MacBook Air"))
        try await dialled.until { !results(dialled).isEmpty }
        #expect(results(dialled).map(\.outcome) == [.current])

        try dialled.send(UpdateWire.Update(id: "u2", version: "99.0.0", by: "Soumil's MacBook Air"))
        try await dialled.until { results(dialled).count == 3 }
        #expect(spawned == [["update", "--by", "Soumil's MacBook Air"]])
        #expect(results(dialled).dropFirst().map(\.outcome) == [.started, .offline])
        #expect(results(dialled).last == UpdateWire.Result(id: "u2", outcome: .offline, line: "can't reach github.com", asset: "kore-host-linux-x86_64.xz"))

        try dialled.send(UpdateWire.Keep(on: false, by: "Soumil's MacBook Air"))
        try await dialled.until { UpdateState.load(rig.rig.paths).keptBy == nil }
    }

    @Test func aBoxOnAPushedBuildTakesTheSignedReleaseOfItsVersion() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let host = rig.rig.host
        var spawned: [[String]] = []
        host.updateSpawn = { arguments, out in
            spawned.append(arguments)
            return HostDaemon.spawnDetached("/bin/sh", ["-c", "exit 0"], out: out)
        }
        let mac = Device("mac")
        try rig.allow(mac)
        let dialled = try await up(rig, mac)
        try dialled.send(UpdateWire.Update(id: "s1", version: HostVersion.string, by: "mac"))
        try await dialled.until { !results(dialled).isEmpty }
        #expect(results(dialled).map(\.outcome) == [.current], "a signed box isn't updated to its own version")

        var state = UpdateState.load(rig.rig.paths)
        state.pushed = .init(from: "0.0.1", to: HostVersion.string, by: "mac", at: rig.clock.now, unsigned: true)
        state.save(rig.rig.paths)
        try dialled.send(UpdateWire.Update(id: "s2", version: HostVersion.string, by: "mac"))
        try await dialled.until { results(dialled).count == 2 }
        #expect(results(dialled).last?.outcome == .started)
        #expect(spawned == [["update", "--by", "mac", "--force"]])
    }

    @Test func theBoxPullsTheFilesFromTheMacThenUpdatesFromThem() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let host = rig.rig.host
        let inbox = FileManager.default.temporaryDirectory.appendingPathComponent("kh-inbox-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: inbox) }
        host.updateInbox = inbox
        host.updateAsset = "kore-host-test.xz"
        var spawned: [[String]] = []
        var landed: [String: Data] = [:]
        host.updateSpawn = { arguments, out in
            spawned.append(arguments)
            for name in ["SHA256SUMS", "SHA256SUMS.sig", "kore-host-test.xz"] { landed[name] = try? Data(contentsOf: inbox.appendingPathComponent(name)) }
            return HostDaemon.spawnDetached("/bin/sh", ["-c", "echo 'error: kore-host-test.xz doesn'\\''t match its signed hash'; exit 1"], out: out)
        }
        let mac = Device("mac")
        try rig.allow(mac)
        let dialled = try await up(rig, mac)
        let files = [
            "SHA256SUMS": Data("# kore 99.0.0 sums\n".utf8), "SHA256SUMS.sig": Data(repeating: 7, count: 64),
            "kore-host-test.xz": Data((0..<(UpdateWire.pieceSize + 10)).map { UInt8($0 % 251) }),
        ]
        try dialled.send(UpdateWire.Update(id: "m1", version: "99.0.0", by: "Soumil's MacBook Air", from: UpdateWire.fromMac))
        var served = 0
        while spawned.isEmpty {
            try await dialled.until { dialled.decoded(UpdateWire.Get.self).filter { $0.t == UpdateWire.get }.count > served || !spawned.isEmpty }
            guard spawned.isEmpty else { break }
            let get = dialled.decoded(UpdateWire.Get.self).filter { $0.t == UpdateWire.get }[served]
            served += 1
            let file = try #require(files[get.name])
            let piece = file.subdata(in: get.offset..<min(file.count, get.offset + UpdateWire.pieceSize))
            try dialled.send(UpdateWire.Piece(id: "m1", name: get.name, offset: get.offset, total: file.count, data: piece.base64EncodedString()))
        }
        #expect(served == 4)
        #expect(spawned == [["update", "--file", inbox.appendingPathComponent("kore-host-test.xz").path, "--by", "Soumil's MacBook Air"]])
        #expect(landed == files)
        try await dialled.until { results(dialled).count == 2 }
        #expect(results(dialled).map(\.outcome) == [.started, .failed])
        #expect(results(dialled).last?.line == "kore-host-test.xz doesn't match its signed hash")
        #expect(!FileManager.default.fileExists(atPath: inbox.path))
    }

    @Test func aMacWithoutTheFileStopsThePull() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let host = rig.rig.host
        host.updateInbox = FileManager.default.temporaryDirectory.appendingPathComponent("kh-inbox-\(UUID().uuidString)")
        host.updateSpawn = { _, _ in Issue.record("spawned"); return nil }
        let mac = Device("mac")
        try rig.allow(mac)
        let dialled = try await up(rig, mac)
        try dialled.send(UpdateWire.Update(id: "m1", version: "99.0.0", by: "mac", from: UpdateWire.fromMac))
        try await dialled.until { dialled.types.contains(UpdateWire.get) }
        try dialled.send(UpdateWire.Piece(id: "m1", name: "SHA256SUMS", offset: 0, total: 0, data: ""))
        try await dialled.until { results(dialled).count == 2 }
        #expect(results(dialled).last == UpdateWire.Result(id: "m1", outcome: .failed, line: "mac has no SHA256SUMS to send"))
        #expect(!FileManager.default.fileExists(atPath: host.updateInbox.path))
        try dialled.send(UpdateWire.Update(id: "m2", version: HostVersion.string, by: "mac", from: UpdateWire.fromMac))
        try await dialled.until { results(dialled).count == 3 }
        #expect(results(dialled).last?.outcome == .current)
    }

    func serve(_ dialled: Dialled, id: String, _ file: Data, sha: String, noSum: Bool = false, until done: () -> Bool) async throws -> Int {
        var served = 0
        while !done() {
            try await dialled.until { dialled.decoded(UpdateWire.Get.self).filter { $0.t == UpdateWire.get }.count > served || done() || results(dialled).count > 1 }
            if done() || results(dialled).count > 1 { break }
            let get = dialled.decoded(UpdateWire.Get.self).filter { $0.t == UpdateWire.get }[served]
            served += 1
            let piece = file.subdata(in: get.offset..<min(file.count, get.offset + UpdateWire.pieceSize))
            try dialled.send(UpdateWire.Piece(
                id: id, name: get.name, offset: get.offset, total: file.count, data: piece.base64EncodedString(), sha256: get.offset == 0 && !noSum ? sha : nil))
        }
        return served
    }

    @Test func aFullMacPushesItsOwnBuildAndTheBoxChecksAndRunsIt() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let host = rig.rig.host
        let inbox = FileManager.default.temporaryDirectory.appendingPathComponent("kh-inbox-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: inbox) }
        host.updateInbox = inbox
        var spawned: [[String]] = []
        var landed: Data?
        let name = "kore-host-\(HostUpdate.platform)"
        host.updateSpawn = { arguments, out in
            spawned.append(arguments)
            landed = try? Data(contentsOf: inbox.appendingPathComponent(name))
            return HostDaemon.spawnDetached("/bin/sh", ["-c", "echo \"error: Soumil's MacBook Air's build doesn't run here as 99.0.0\"; exit 1"], out: out)
        }
        let mac = Device("mac")
        try rig.allow(mac)
        let dialled = try await up(rig, mac)
        #expect(host.welcome(control: .full).caps.contains(UpdateWire.pushCap))
        #expect(!host.welcome(control: .act).caps.contains(UpdateWire.pushCap))
        let build = Data((0..<(UpdateWire.pieceSize + 10)).map { UInt8($0 % 251) })
        let sha = SHA256.hash(data: build).map { String(format: "%02x", $0) }.joined()
        try dialled.send(UpdateWire.Push(id: "p1", version: "99.0.0", commit: String(repeating: "c", count: 40), by: "Soumil's MacBook Air"))
        let served = try await serve(dialled, id: "p1", build, sha: sha) { !spawned.isEmpty }
        #expect(served == 2)
        #expect(dialled.decoded(UpdateWire.Get.self).filter { $0.t == UpdateWire.get }.allSatisfy { $0.name == name })
        #expect(spawned == [["update", "--unsigned", inbox.appendingPathComponent(name).path, "--want", "99.0.0", "--sha256", sha, "--by", "Soumil's MacBook Air", "--commit", String(repeating: "c", count: 40), "--device", mac.id.uuidString.lowercased()]])
        #expect(landed == build)
        try await dialled.until { results(dialled).count == 2 }
        #expect(results(dialled).map(\.outcome) == [.started, .failed])
        #expect(results(dialled).last?.line == "Soumil's MacBook Air's build doesn't run here as 99.0.0")
    }

    @Test func aPushedBuildOlderThanTheBoxsGoesOnlyWhenPicked() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let host = rig.rig.host
        host.updateInbox = FileManager.default.temporaryDirectory.appendingPathComponent("kh-inbox-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: host.updateInbox) }
        host.updateSpawn = { _, _ in nil }
        let mac = Device("mac")
        try rig.allow(mac)
        let dialled = try await up(rig, mac)
        try dialled.send(UpdateWire.Push(id: "p1", version: "0.0.1", commit: nil, by: "mac"))
        try await dialled.until { !results(dialled).isEmpty }
        #expect(results(dialled).first == UpdateWire.Result(id: "p1", outcome: .older, line: "kore-host \(HostVersion.string) here is newer than 0.0.1"))
        #expect(!dialled.types.contains(UpdateWire.get))
        try dialled.send(UpdateWire.Push(id: "p2", version: "0.0.1", commit: nil, by: "mac", downgrade: true))
        try await dialled.until { dialled.types.contains(UpdateWire.get) }
        #expect(results(dialled).last == UpdateWire.Result(id: "p2", outcome: .started, line: "updating to 0.0.1 from mac"))
        try dialled.send(UpdateWire.Piece(id: "p2", name: "kore-host-\(HostUpdate.platform)", offset: 0, total: 4, data: Data("abcd".utf8).base64EncodedString()))
        try await dialled.until { results(dialled).count == 3 }
        #expect(results(dialled).last == UpdateWire.Result(id: "p2", outcome: .failed, line: "mac sent no checksum for its build"))
        #expect(!FileManager.default.fileExists(atPath: host.updateInbox.path))
    }

    @Test func aPhoneOrALesserGrantMayNotPushABuild() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        rig.rig.host.updateSpawn = { _, _ in Issue.record("spawned"); return nil }
        for device in [Device("pixel", kind: .phone), Device("other-mac")] {
            try rig.allow(device, owner: false)
            let dialled = try await up(rig, device)
            if device.kind == .mac {
                try rig.store.book.update { book in
                    for i in book.indices where book[i].id == device.id { book[i].abilities = [.read, .ask] }
                }
            }
            try dialled.send(UpdateWire.Push(id: "p1", version: "99.0.0", commit: nil, by: device.name))
            try await dialled.until { !results(dialled).isEmpty }
            #expect(results(dialled).first == UpdateWire.Result(id: "p1", outcome: .failed, line: "Putting a build on this box needs a Mac with full control."), "\(device.name)")
            #expect(!dialled.types.contains(UpdateWire.get))
        }
    }

    @Test func aPhoneMayNotUpdateTheBox() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        rig.rig.host.updateSpawn = { _, _ in Issue.record("spawned"); return nil }
        let phone = Device("pixel", kind: .phone)
        try rig.allow(phone)
        let dialled = try await up(rig, phone)
        try dialled.send(UpdateWire.Update(id: "u1", version: "99.0.0", by: "pixel"))
        try await dialled.until { !results(dialled).isEmpty }
        #expect(results(dialled).first?.outcome == .failed)
        try dialled.send(UpdateWire.Keep(on: true, by: "pixel"))
        try dialled.send(UpdateWire.Update(id: "u2", version: "0.0.1", by: "pixel"))
        try await dialled.until { results(dialled).count == 2 }
        #expect(UpdateState.load(rig.rig.paths).keptBy == nil)
    }

    @Test(arguments: ["claude", "codex"])
    func anUpdateWaitsForAChatsHeldSendOrPlanOffer(_ provider: String) throws {
        let rig = try HostRig()
        defer { rig.finish() }
        try rig.host.start()
        let backend = StreamStandIn()
        rig.host.services.backend = { _, _ in backend }
        let hc = try #require(rig.host.newChat(folder: rig.folder.path, provider: provider, modelId: nil))
        let chat = try #require(rig.host.live(hc))
        #expect(rig.host.restartBusy() == nil)
        chat.changeArsenalRecord { record in
            record.queue = [HeldSend(id: "h1", text: "after the limit")]
            return true
        }
        #expect(rig.host.restartBusy() == "1 chat is working")
        #expect(HostUpdate.chats(rig.paths)?.working == 1)
        chat.changeArsenalRecord { record in
            record.queue = []
            return true
        }
        #expect(rig.host.restartBusy() == nil)
        chat.approvals.offerImplementPlan = true
        #expect(rig.host.restartBusy() == "1 chat is working")
        chat.approvals.offerImplementPlan = false
        #expect(rig.host.restartBusy() == nil && HostUpdate.chats(rig.paths)?.working == 0)
    }

    @Test func chatsStateFollowsTheDaemonsChats() throws {
        let rig = try HostRig()
        defer { rig.finish() }
        try rig.host.start()
        _ = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: "haiku"))
        rig.host.noteChats()
        let words = try String(contentsOf: rig.paths.chatsState, encoding: .utf8).split(separator: " ").map(String.init)
        #expect(words.count == 5 && words[0] == "0" && words[1] == "0" && words[3] == "\(getpid())" && words[4] == "0\n")
        #expect(HostUpdate.chats(rig.paths).map { [$0.working, $0.open, $0.terminals] } == [0, 0, 0])
    }
}
